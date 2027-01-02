import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/bili_relay.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/data/video_source.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/media_net.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_image.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/ui/video_progress.dart';
import 'package:rss_reader/ui/video_viewer.dart';
import 'package:rss_reader/ui/video_save_as.dart';
import 'package:rss_reader/ui/video_volume.dart';
import 'package:rss_reader/ui/video_window.dart';
import 'package:rss_reader/ui/video_window_app.dart';
import 'package:rss_reader/video_gain.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _FakeLauncher extends UrlLauncherPlatform {
  final launched = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launched.add(url);
    return true;
  }
}

class _FakeSavePicker extends FilePickerPlatform {
  final calls = <({String name, Uint8List bytes, String? dir})>[];
  Uri? result;
  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls.add((name: fileName, bytes: bytes, dir: initialDirectory));
    final uri = result;
    if (uri != null) File(uri.toFilePath()).writeAsBytesSync(bytes);
    return uri;
  }
}

class _FakeVideoCache extends VideoCache {
  final enqueued = <VideoCacheSpec>[];
  final hits = <String, VideoCacheHit>{};
  VideoCacheHit? anyHit;
  String? Function(VideoCacheSpec spec)? streamUrlOverride;
  int clears = 0;

  @override
  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async =>
      quality == null ? anyHit : hits['$videoKey:$quality'];

  @override
  void enqueue(VideoCacheSpec spec) => enqueued.add(spec);

  @override
  Future<String?> streamUrl(VideoCacheSpec spec) async =>
      streamUrlOverride?.call(spec);

  @override
  Future<void> idle() async {}

  @override
  Future<int> bytes() async => 0;

  @override
  Future<void> clear() async => clears++;
}

class _FakeVideoWindowSelf implements VideoWindowSelf {
  static _FakeVideoWindowSelf? current;
  Future<Object?> Function(MethodCall call)? handler;
  Future<void> Function()? onCloseRoute;
  int closes = 0;

  _FakeVideoWindowSelf() {
    current = this;
  }

  @override
  Future<void> close() async {
    closes++;
    await onCloseRoute?.call();
  }

  @override
  void onMessage(Future<Object?> Function(MethodCall call) handler) {
    this.handler = handler;
  }
}

class _FakeVideoWindowTransport implements VideoWindowTransport {
  static _FakeVideoWindowTransport? current;
  final opened = <String>[];
  final replaced = <String>[];
  final sizes = <Size>[];
  final titles = <String>[];
  int closeSignals = 0;
  int closes = 0;
  int shows = 0;
  final playPositions = <Duration>[];
  bool holdPlay = false;
  bool open_ = false;
  static Object? openError;
  final _vanished = StreamController<void>.broadcast();

  _FakeVideoWindowTransport() {
    current = this;
  }

  void vanish() {
    open_ = false;
    _vanished.add(null);
  }

  @override
  bool get isOpen => open_;

  @override
  Stream<void> get onVanished => _vanished.stream;

  @override
  Future<void> open(
    String argsJson, {
    required Size size,
    required String title,
  }) async {
    final err = openError;
    if (err != null) {
      openError = null;
      throw err;
    }
    opened.add(argsJson);
    sizes.add(size);
    titles.add(title);
    open_ = true;
  }

  @override
  Future<void> replace(
    String argsJson, {
    required Size size,
    required String title,
  }) async {
    replaced.add(argsJson);
    sizes.add(size);
    titles.add(title);
  }

  @override
  Future<void> configure({required Size size, required String title}) async {
    sizes.add(size);
    titles.add(title);
  }

  final metas = <String>[];

  @override
  Future<void> sendMeta(String argsJson) async {
    metas.add(argsJson);
  }

  @override
  Future<void> show() async {
    shows++;
  }

  @override
  Future<void> sendPlay(Duration position) async {
    playPositions.add(position);
    if (holdPlay) return;
    final self = _FakeVideoWindowSelf.current;
    await self?.handler?.call(
      MethodCall('rss-video-play', position.inMilliseconds.toString()),
    );
  }

  int audioSignals = 0;
  int pauseSignals = 0;
  int toggleSignals = 0;
  final pausePositions = <Duration?>[];

  @override
  Future<void> sendAudio() async {
    audioSignals++;
    final handler = _FakeVideoWindowSelf.current?.handler;
    if (handler != null) {
      await handler(const MethodCall('rss-video-audio'));
    }
  }

  @override
  Future<void> sendPause([Duration? position]) async {
    pauseSignals++;
    pausePositions.add(position);
    final handler = _FakeVideoWindowSelf.current?.handler;
    if (handler != null) {
      await handler(
        MethodCall('rss-video-pause', position?.inMilliseconds.toString()),
      );
    }
  }

  @override
  Future<void> sendToggle() async {
    toggleSignals++;
    final handler = _FakeVideoWindowSelf.current?.handler;
    if (handler != null) {
      await handler(const MethodCall('rss-video-toggle'));
    }
  }

  @override
  Future<void> sendClose() async {
    closeSignals++;
    await _FakeVideoWindowSelf.current?.handler?.call(
      const MethodCall('rss-video-close'),
    );
  }

  @override
  Future<void> close() async {
    closes++;
    open_ = false;
  }
}

class _FakeVideoPlatform extends VideoPlayerPlatform {
  final _streams = <int, StreamController<VideoEvent>>{};
  final createdSources = <String>[];
  final playedIds = <int>[];
  final pausedIds = <int>[];
  final playingNow = <int>{};
  final seeks = <(int, Duration)>[];
  final volumes = <(int, double)>[];
  final speeds = <(int, double)>[];
  final loopCalls = <(int, bool)>[];
  final positions = <int, Duration>{};
  final autoProgress = <int>{};
  final _playClock = <int, DateTime>{};
  Size size = const Size(1280, 720);
  Duration duration = const Duration(seconds: 42);
  int hangCreates = 0;
  int _next = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = ++_next;
    createdSources.add(dataSource.uri ?? '');
    final c = StreamController<VideoEvent>();
    _streams[id] = c;
    if (hangCreates > 0) {
      hangCreates--;
      return id;
    }
    c.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: duration,
        size: size,
      ),
    );
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _streams[playerId]!.stream;

  @override
  Widget buildView(int playerId) => const SizedBox.expand();

  @override
  Future<void> dispose(int playerId) async {
    _streams.remove(playerId)?.close().ignore();
  }

  @override
  Future<void> play(int playerId) async {
    playedIds.add(playerId);
    playingNow.add(playerId);
    _playClock[playerId] = clock.now();
    _streams[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: true,
      ),
    );
  }

  @override
  Future<void> pause(int playerId) async {
    pausedIds.add(playerId);
    playingNow.remove(playerId);
    _freeze(playerId);
    _streams[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: false,
      ),
    );
  }

  void stall(int playerId) {
    _freeze(playerId);
    _streams[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: false,
      ),
    );
  }

  void freezeSilent(int playerId) {
    _playClock.remove(playerId);
  }

  void buffering(int playerId, bool on) {
    _streams[playerId]?.add(
      VideoEvent(
        eventType: on
            ? VideoEventType.bufferingStart
            : VideoEventType.bufferingEnd,
      ),
    );
  }

  void complete(int playerId) {
    _playClock.remove(playerId);
    positions[playerId] = duration;
    _streams[playerId]?.add(VideoEvent(eventType: VideoEventType.completed));
  }

  void emitInitialized(int playerId) {
    _streams[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: duration,
        size: size,
      ),
    );
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks.add((playerId, position));
    positions[playerId] = position;
    if (_playClock.containsKey(playerId)) _playClock[playerId] = clock.now();
  }

  void _freeze(int playerId) {
    final at = _playClock.remove(playerId);
    if (at != null && autoProgress.contains(playerId)) {
      positions[playerId] =
          (positions[playerId] ?? Duration.zero) + clock.now().difference(at);
    }
  }

  @override
  Future<Duration> getPosition(int playerId) async {
    final at = _playClock[playerId];
    final base = positions[playerId] ?? Duration.zero;
    if (at != null && autoProgress.contains(playerId)) {
      return base + clock.now().difference(at);
    }
    return base;
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {
    loopCalls.add((playerId, looping));
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {
    volumes.add((playerId, volume));
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {
    speeds.add((playerId, speed));
  }

  void fail(int playerId) {
    _streams[playerId]?.addError(
      PlatformException(code: 'VideoError', message: 'cdn 403'),
    );
  }

  double gainOf(int id) {
    for (final v in volumes.reversed) {
      if (v.$1 == id) return v.$2;
    }
    return 1.0;
  }

  bool audible(int id) => playingNow.contains(id) && gainOf(id) > 0.001;

  Future<void> closeAll() async {
    for (final c in _streams.values) {
      c.close().ignore();
    }
    _streams.clear();
  }
}

http.Response _json(Map<String, dynamic> body) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), 200);

VideoWindowHandler? _testVideoWindowHandler;

Future<void> _sendVideoWindowMessage(String method, Map<String, Object?> args) async {
  final handler = _testVideoWindowHandler;
  if (handler != null) await handler(method, args);
}

Future<void> _openVideoWindowSurface(
  WidgetTester tester,
  AppStore store, {
  bool windowStore = false,
}) async {
  (VideoPlayerPlatform.instance as _FakeVideoPlatform).autoProgress.addAll([1, 2]);
  await tester.tap(find.byIcon(Icons.fullscreen));
  await tester.pump();
  await tester.pump();
  final argsJson = _FakeVideoWindowTransport.current!.opened.last;
  final nav = Navigator.of(tester.element(find.byType(ReaderPane)));
  unawaited(
    nav.push<void>(
      MaterialPageRoute(
        builder: (_) => VideoWindowApp(
          arguments: argsJson,
          store: windowStore ? null : store,
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
  await tester.pump();
  videoCacheOverride = _FakeVideoCache();
  _FakeVideoWindowSelf.current!.onCloseRoute = () async {
    nav.pop();
  };
}

Future<void> _pushVideoViewerPage(
  WidgetTester tester,
  AppStore store, {
  RssVideoRef ref = const RssVideoRef(
    provider: VideoProvider.weibo,
    id: 'Ru4TwcDrj',
    pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
  ),
}) async {
  final nav = Navigator.of(tester.element(find.byType(ReaderPane)));
  unawaited(
    nav.push<void>(
      MaterialPageRoute(builder: (_) => VideoViewerPage(store: store, ref: ref)),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

Future<void> _teardownVideo(
  WidgetTester tester,
  AppStore store,
  _FakeVideoPlatform fakePlatform,
) async {
  store.dispose();
  await tester.pump(const Duration(milliseconds: 20));
  await store.db.close();
  await fakePlatform.closeAll();
  await tester.pump();
  debugDefaultTargetPlatformOverride = null;
}

void _backgroundRoundTrip(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

const _weiboOk = {
  'ok': 1,
  'data': {
    'page_info': {
      'type': 'video',
      'urls': {
        'mp4_720p_mp4': 'https://f.video.weibocdn.com/fresh720.mp4',
        'mp4_hd_mp4': 'https://f.video.weibocdn.com/freshhd.mp4',
      },
      'media_info': {'stream_url': 'https://f.video.weibocdn.com/ld.mp4'},
    },
  },
};

const _weiboBigOk = {
  'ok': 1,
  'data': {
    'page_info': {
      'type': 'video',
      'duration': 200,
      'urls': {
        'mp4_720p_mp4': 'https://f.video.weibocdn.com/big720.mp4',
        'mp4_hd_mp4': 'https://f.video.weibocdn.com/bighd.mp4',
      },
      'media_info': {'stream_url': 'https://f.video.weibocdn.com/bigld.mp4'},
    },
  },
};

const _weiboHtml =
    '<video poster="https://example.com/poster.jpg" controls="">'
    '<source src="https://f.video.weibocdn.com/stale.mp4"/>'
    '<p>视频无法显示，请前往<a href="https://video.weibo.com/show?fid=1034%3A5371686376374334">微博视频</a>观看。</p>'
    '</video>';

const _biliHtml =
    '<iframe src="https://player.bilibili.com/player.html?aid=117732569777384&amp;bvid=BV1vJkez1Eec"></iframe>'
    '<br/><img src="https://example.com/cover.jpg"/><br/>干物妹派对，启动！';

void main() {
  setUpAll(() async {
    await biliRelay.ensureStarted();
  });
  tearDownAll(() async {
    await biliRelay.close();
  });

  setUp(() {
    videoCacheOverride = _FakeVideoCache();
    videoSeekTuneOverride = (_) async {};
    videoWindowHost.reset();
    videoWindowTransportFactory = _FakeVideoWindowTransport.new;
    videoWindowHandlerInstallOverride = (handler) {
      _testVideoWindowHandler = handler;
    };
    videoWindowCallOverride = (method, args) async {
      final handler = _testVideoWindowHandler;
      if (handler == null) return null;
      return handler(method, args);
    };
    videoWindowSelfOverride = _FakeVideoWindowSelf.new;
    videoWindowPrewarmEnabled = false;
  });

  tearDown(() {
    videoWindowPrewarmEnabled = true;
    videoCacheOverride = null;
    videoSeekTuneOverride = null;
    videoMuteOverride = null;
    videoWindowHost.reset();
    videoWindowTransportFactory = null;
    videoWindowHandlerInstallOverride = null;
    videoWindowCallOverride = null;
    videoWindowSelfOverride = null;
    _testVideoWindowHandler = null;
    _FakeVideoWindowTransport.current = null;
    _FakeVideoWindowTransport.openError = null;
    _FakeVideoWindowSelf.current = null;
  });

  group('id extraction', () {
    test('weibo bid from post links', () {
      expect(
        weiboBidFromLink('https://weibo.com/1835110811/Ru4TwcDrj'),
        'Ru4TwcDrj',
      );
      expect(
        weiboBidFromLink('https://weibo.com/1835110811/Ru4TwcDrj?x=1'),
        'Ru4TwcDrj',
      );
      expect(
        weiboBidFromLink('https://m.weibo.cn/detail/Ru4TwcDrj'),
        'Ru4TwcDrj',
      );
      expect(weiboBidFromLink('https://weibo.com/u/1835110811'), isNull);
      expect(weiboBidFromLink('https://example.com/a/b'), isNull);
      expect(weiboBidFromLink(''), isNull);
    });

    test('bilibili ids from page and player urls', () {
      expect(
        bilibiliVideoIdFromUrl('https://www.bilibili.com/video/BV1vJkez1Eec'),
        (bvid: 'BV1vJkez1Eec', aid: ''),
      );
      expect(
        bilibiliVideoIdFromUrl('https://www.bilibili.com/video/av12345'),
        (bvid: '', aid: '12345'),
      );
      expect(
        bilibiliVideoIdFromUrl(
          'https://player.bilibili.com/player.html?aid=117&bvid=BV1vJkez1Eec',
        ),
        (bvid: 'BV1vJkez1Eec', aid: '117'),
      );
      expect(
        bilibiliVideoIdFromUrl(
          'https://player.bilibili.com/player.html?aid=117',
        ),
        (bvid: '', aid: '117'),
      );
      expect(
        bilibiliVideoIdFromUrl('https://live.bilibili.com/9617484'),
        isNull,
      );
      expect(
        bilibiliVideoIdFromUrl('https://www.bilibili.com/read/cv123'),
        isNull,
      );
    });

    test('weibo video page detection', () {
      expect(
        isWeiboVideoPageUrl('https://video.weibo.com/show?fid=1034:123'),
        isTrue,
      );
      expect(isWeiboVideoPageUrl('https://weibo.com/1/abc'), isFalse);
    });

    test('youtube ids from nocookie, watch and short links', () {
      expect(
        youtubeVideoIdFromUrl(
          'https://www.youtube-nocookie.com/embed/eMlx5fFNoYc',
        ),
        'eMlx5fFNoYc',
      );
      expect(
        youtubeVideoIdFromUrl('https://www.youtube.com/embed/hnK2hHmoE88'),
        'hnK2hHmoE88',
      );
      expect(
        youtubeVideoIdFromUrl('https://www.youtube.com/watch?v=eMlx5fFNoYc'),
        'eMlx5fFNoYc',
      );
      expect(
        youtubeVideoIdFromUrl('https://youtu.be/eMlx5fFNoYc'),
        'eMlx5fFNoYc',
      );
      expect(
        youtubeVideoIdFromUrl('https://www.youtube.com/shorts/eMlx5fFNoYc'),
        'eMlx5fFNoYc',
      );
      expect(
        youtubeVideoIdFromUrl('https://www.youtube.com/watch?v=short'),
        isNull,
      );
      expect(youtubeVideoIdFromUrl('https://example.com/embed/eMlx5fFNoYc'), isNull);
      expect(youtubeVideoIdFromUrl(''), isNull);
    });
  });

    test('douyin aweme id from video and share links', () {
      expect(
        douyinAwemeIdFromLink('https://www.douyin.com/video/7716432921237962601'),
        '7716432921237962601',
      );
      expect(
        douyinAwemeIdFromLink(
          'https://www.iesdouyin.com/share/video/7716432921237962601/',
        ),
        '7716432921237962601',
      );
      expect(
        douyinAwemeIdFromLink(
          'https://www.douyin.com/user/MS4wLjABAAAAYfuddmk2IzZFIlf8vLgHv8RCqQOSYX9GvRhNpQu0NLQ',
        ),
        isNull,
      );
      expect(
        douyinAwemeIdFromLink('https://weibo.com/1835110811/Ru4TwcDrj'),
        isNull,
      );
    });

  Uint8List mp4Box(String type, List<int> payload) {
    final b = BytesBuilder();
    final head = ByteData(4)..setUint32(0, 8 + payload.length);
    b.add(head.buffer.asUint8List());
    for (var i = 0; i < 4; i++) {
      b.addByte(type.codeUnitAt(i));
    }
    b.add(payload);
    return b.takeBytes();
  }

  Uint8List mp4Trak(String format, {int w = 0, int h = 0, int pad = 0}) {
    final entry = Uint8List(format == 'mp4a' ? 36 : 86);
    final ed = ByteData.sublistView(entry);
    ed.setUint32(0, entry.length);
    for (var i = 0; i < 4; i++) {
      entry[4 + i] = format.codeUnitAt(i);
    }
    if (format == 'mp4a') {
      ed.setUint16(24, 2);
      ed.setUint16(26, 16);
      ed.setUint32(32, 44100 << 16);
    } else {
      ed.setUint16(32, w);
      ed.setUint16(34, h);
    }
    final stsd = mp4Box('stsd', [0, 0, 0, 0, 0, 0, 0, 1, ...entry]);
    final stbl = mp4Box('stbl', [...stsd, ...List.filled(pad, 0)]);
    final minf = mp4Box('minf', stbl);
    final mdia = mp4Box('mdia', minf);
    return mp4Box('trak', mdia);
  }

  Uint8List mp4WithDims(
    int w,
    int h, {
    int moovPad = 0,
    bool audioFirst = false,
    int stblPad = 0,
    int audioPad = 0,
  }) {
    final video = mp4Trak('avc1', w: w, h: h, pad: stblPad);
    final audio = mp4Trak('mp4a', pad: audioPad);
    final traks = [
      if (audioFirst) audio,
      video,
      if (!audioFirst) audio,
    ];
    final moov = mp4Box('moov', [
      for (final t in traks) ...t,
      ...List.filled(moovPad, 0),
    ]);
    return Uint8List.fromList([...mp4Box('ftyp', [0, 0, 0, 0]), ...moov]);
  }

  group('resolver', () {
    test('weibo picks highest quality and sends mobile api headers', () async {
      late http.Request seen;
      final resolver = VideoResolver(MockClient((req) async {
        seen = req;
        return _json(_weiboOk);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      expect(stream.url, 'https://f.video.weibocdn.com/fresh720.mp4');
      expect(seen.url.host, 'm.weibo.cn');
      expect(seen.url.queryParameters['id'], 'Ru4TwcDrj');
      expect(seen.headers['X-Requested-With'], 'XMLHttpRequest');
      expect(seen.headers['Referer'], 'https://m.weibo.cn/detail/Ru4TwcDrj');
      expect(stream.headers['Referer'], 'https://weibo.com/');
      expect(stream.headers['User-Agent'], contains('Mozilla/5.0'));
    });

    test('weibo falls back to media_info when urls missing', () async {
      final resolver = VideoResolver(
        MockClient(
          (req) async => _json({
            'ok': 1,
            'data': {
              'page_info': {
                'type': 'video',
                'media_info': {
                  'stream_url_hd': 'https://f.video.weibocdn.com/hd.mp4',
                },
              },
            },
          }),
        ),
      );
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'x',
          pageUrl: '',
        ),
      );
      expect(stream.url, 'https://f.video.weibocdn.com/hd.mp4');
      expect(stream.headers['Referer'], 'https://weibo.com/');
    });

    test('weibo sends login cookie to show api only', () async {
      late http.Request seen;
      final resolver = VideoResolver(MockClient((req) async {
        seen = req;
        return _json(_weiboOk);
      }));
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final stream = await resolver.resolve(ref, weiboCookie: 'SUB=abc; SUBP=def');
      expect(seen.headers['Cookie'], 'SUB=abc; SUBP=def');
      expect(stream.headers.containsKey('Cookie'), isFalse);
      await resolver.resolve(ref);
      expect(seen.headers.containsKey('Cookie'), isFalse);
    });

    test('weibo adds higher numeric tiers when present', () async {
      final resolver = VideoResolver(
        MockClient(
          (req) async => _json({
            'ok': 1,
            'data': {
              'page_info': {
                'type': 'video',
                'urls': {
                  'mp4_1080p_mp4': 'https://f.video.weibocdn.com/1080.mp4',
                  'mp4_720p_mp4': 'https://f.video.weibocdn.com/720.mp4',
                  'mp4_hd_mp4': 'https://f.video.weibocdn.com/hd.mp4',
                },
                'media_info': {
                  'stream_url': 'https://f.video.weibocdn.com/ld.mp4',
                },
              },
            },
          }),
        ),
      );
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'x',
        pageUrl: '',
      );
      final stream = await resolver.resolve(ref);
      expect(stream.url, 'https://f.video.weibocdn.com/1080.mp4');
      expect(stream.qualities.map((q) => q.id), [1080, 720, 480, 360]);
      expect(stream.qualities.first.label, '1080p');
      final picked = await resolver.resolve(ref, quality: 720);
      expect(picked.url, 'https://f.video.weibocdn.com/720.mp4');
      expect(picked.quality, 720);
    });

    test('weibo not ok or no video throws', () async {
      final notOk = VideoResolver(
        MockClient((req) async => _json({'ok': 0})),
      );
      expect(
        () => notOk.resolve(
          const RssVideoRef(
            provider: VideoProvider.weibo,
            id: 'x',
            pageUrl: '',
          ),
        ),
        throwsA(isA<VideoResolveException>()),
      );
      final noVideo = VideoResolver(
        MockClient(
          (req) async => _json({
            'ok': 1,
            'data': {'page_info': null},
          }),
        ),
      );
      expect(
        () => noVideo.resolve(
          const RssVideoRef(
            provider: VideoProvider.weibo,
            id: 'x',
            pageUrl: '',
          ),
        ),
        throwsA(isA<VideoResolveException>()),
      );
    });

    test('bilibili chains view then playurl with html5 platform', () async {
      final seen = <Uri>[];
      final resolver = VideoResolver(MockClient((req) async {
        seen.add(req.url);
        if (req.url.path.contains('/view')) {
          return _json({
            'code': 0,
            'data': {'cid': 999, 'bvid': 'BV1vJkez1Eec', 'aid': 117},
          });
        }
        return _json({
          'code': 0,
          'data': {
            'durl': [
              {'url': 'https://cn-gddg.bilivideo.com/stream.mp4'},
            ],
          },
        });
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.bilibili,
          id: 'BV1vJkez1Eec',
          pageUrl: 'https://www.bilibili.com/video/BV1vJkez1Eec',
        ),
      );
      expect(stream.url, 'https://cn-gddg.bilivideo.com/stream.mp4');
      expect(seen, hasLength(2));
      expect(seen[0].queryParameters['bvid'], 'BV1vJkez1Eec');
      expect(seen[1].queryParameters['cid'], '999');
      expect(seen[1].queryParameters['platform'], 'html5');
      expect(seen[1].queryParameters['qn'], '120');
      expect(stream.headers['Referer'], 'https://www.bilibili.com');
    });

    test('bilibili error code throws', () async {
      final resolver = VideoResolver(
        MockClient(
          (req) async => _json({'code': -412, 'message': '风控'}),
        ),
      );
      expect(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.bilibili,
            id: 'BV1x',
            pageUrl: '',
          ),
        ),
        throwsA(isA<VideoResolveException>()),
      );
    });

    test('douyin probes stored url and plays it when ok', () async {
      final seen = <String>[];
      final resolver = VideoResolver(MockClient((req) async {
        if (req.headers['Range'] != 'bytes=0-1') {
          return http.Response('', 403);
        }
        seen.add('${req.method} ${req.url}');
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '7716432921237962601',
          pageUrl: 'https://www.douyin.com/video/7716432921237962601',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?video_id=v0200f',
        ),
      );
      expect(seen, [
        'GET https://www.douyin.com/aweme/v1/play/?video_id=v0200f',
      ]);
      expect(stream.url, 'https://www.douyin.com/aweme/v1/play/?video_id=v0200f');
      expect(stream.qualities, isEmpty);
      expect(stream.headers['User-Agent'], isNotNull);
    });

    test('douyin follows redirect and skips dead cdn line', () async {
      final seen = <String>[];
      final resolver = VideoResolver(MockClient((req) async {
        seen.add(req.url.toString());
        final u = req.url.toString();
        if (u.contains('file_id=bad') || u.contains('badcdn')) {
          if (req.url.path.contains('/aweme/v1/play')) {
            return http.Response('', 302, headers: {
              'location': 'https://badcdn.example/v.mp4',
            });
          }
          return http.Response('403 Forbidden', 403);
        }
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://goodcdn.example/v.mp4',
          });
        }
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=bad',
          streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=good'],
        ),
      );
      expect(stream.url, 'https://goodcdn.example/v.mp4');
      expect(seen, containsAll(<String>[
        'https://www.douyin.com/aweme/v1/play/?file_id=bad',
        'https://badcdn.example/v.mp4',
        'https://www.douyin.com/aweme/v1/play/?file_id=good',
        'https://goodcdn.example/v.mp4',
      ]));
    });

    test('douyin plays a ready later line without waiting a dead earlier line',
        () async {
      final resolver = VideoResolver(MockClient((req) async {
        final u = req.url.toString();
        if (u.contains('file_id=slow') || u.contains('slowcdn')) {
          if (req.url.path.contains('/aweme/v1/play')) {
            return http.Response('', 302, headers: {
              'location': 'https://slowcdn.example/v.mp4',
            });
          }
          await Future<void>.delayed(const Duration(seconds: 2));
          return http.Response('', 206);
        }
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://fastcdn.example/v.mp4',
          });
        }
        return http.Response('', 206);
      }));
      final sw = Stopwatch()..start();
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=slow',
          streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=fast'],
        ),
      );
      expect(stream.url, 'https://fastcdn.example/v.mp4');
      expect(sw.elapsedMilliseconds, lessThan(1500));
    });

    test('douyin grace window keeps feed order when earlier line lands soon',
        () async {
      final resolver = VideoResolver(MockClient((req) async {
        final u = req.url.toString();
        if (u.contains('file_id=slow') || u.contains('slowcdn')) {
          if (req.url.path.contains('/aweme/v1/play')) {
            return http.Response('', 302, headers: {
              'location': 'https://slowcdn.example/v.mp4',
            });
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return http.Response('', 206);
        }
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://fastcdn.example/v.mp4',
          });
        }
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=slow',
          streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=fast'],
        ),
      );
      expect(stream.url, 'https://slowcdn.example/v.mp4');
    });

    test('douyin skips video-only dash lines and keeps audio backups',
        () async {
      final seen = <String>[];
      final resolver = VideoResolver(MockClient((req) async {
        seen.add(req.url.toString());
        final u = req.url.toString();
        if (u.contains('file_id=hd') || u.contains('badcdn')) {
          if (req.url.path.contains('/aweme/v1/play')) {
            return http.Response('', 302, headers: {
              'location': 'https://badcdn.example/v.mp4',
            });
          }
          return http.Response('403 Forbidden', 403);
        }
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://goodcdn.example/v.mp4',
          });
        }
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=hd',
          streamUrlL: [
            'https://www.douyin.com/aweme/v1/play/dash/?file_id=hd',
            'https://www.douyin.com/aweme/v1/play/?file_id=sd',
          ],
        ),
      );
      expect(stream.url, 'https://goodcdn.example/v.mp4');
      expect(seen.where((u) => u.contains('/play/dash/')), isEmpty);
      final urls = stream.cache!.parts.single.urls;
      expect(urls.first, 'https://goodcdn.example/v.mp4');
      expect(urls, contains('https://www.douyin.com/aweme/v1/play/?file_id=sd'));
      expect(urls.any((u) => u.contains('/play/dash/')), isFalse);
    });

    test('douyin resolves relative redirect location against play url',
        () async {
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': '/cdn/v.mp4?token=x',
          });
        }
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      expect(stream.url, 'https://www.douyin.com/cdn/v.mp4?token=x');
    });

    test('douyin follows multi-hop redirect chain to final cdn', () async {
      final resolver = VideoResolver(MockClient((req) async {
        final u = req.url.toString();
        if (u == 'https://www.douyin.com/aweme/v1/play/?file_id=a') {
          return http.Response('', 302, headers: {
            'location': 'https://v5-e.douyinvod.com/x.mp4',
          });
        }
        if (u == 'https://v5-e.douyinvod.com/x.mp4') {
          return http.Response('', 302, headers: {
            'location': 'https://gslb.example/y.mp4',
          });
        }
        if (u == 'https://gslb.example/y.mp4') {
          return http.Response('', 302, headers: {'location': '/final.mp4'});
        }
        return http.Response('', u == 'https://gslb.example/final.mp4' ? 206 : 404);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      expect(stream.url, 'https://gslb.example/final.mp4');
    });

    test('douyin redirect loop beyond max hops fails', () async {
      final resolver = VideoResolver(
        MockClient((req) async => http.Response('', 302, headers: {
          'location': 'https://loop.example/next',
        })),
      );
      await expectLater(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.douyin,
            id: '1',
            pageUrl: 'https://www.douyin.com/video/1',
            streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
          ),
        ),
        throwsA(
          isA<VideoResolveException>().having(
            (e) => e.sourceGone,
            'gone',
            false,
          ),
        ),
      );
    });

    test('douyin parallel probes keep feed order over speed', () async {
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.toString().contains('file_id=slow')) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=slow',
          streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=fast'],
        ),
      );
      expect(
        stream.url,
        'https://www.douyin.com/aweme/v1/play/?file_id=slow',
      );
    });

    test('douyin returns on first good line without waiting others', () async {
      final hang = Completer<void>();
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.toString().contains('file_id=hang')) {
          await hang.future;
        }
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=good',
          streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=hang'],
        ),
      );
      expect(
        stream.url,
        'https://www.douyin.com/aweme/v1/play/?file_id=good',
      );
      expect(hang.isCompleted, isFalse);
      hang.complete();
    });

    test('douyin probes all lines beyond nine', () async {
      final resolver = VideoResolver(MockClient((req) async {
        final n = int.parse(req.url.queryParameters['file_id']!);
        return http.Response('', n >= 9 ? 206 : 403);
      }));
      final stream = await resolver.resolve(
        RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=0',
          streamUrlL: [
            for (var i = 1; i < 12; i++)
              'https://www.douyin.com/aweme/v1/play/?file_id=$i',
          ],
        ),
      );
      expect(stream.url, 'https://www.douyin.com/aweme/v1/play/?file_id=9');
    });

    test('douyin all lines dead retries each line once then throws', () async {
      final hits = <String, int>{};
      final resolver = VideoResolver(MockClient((req) async {
        hits.update(req.url.toString(), (v) => v + 1, ifAbsent: () => 1);
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location':
                'https://badcdn.example/${req.url.queryParameters['file_id']}.mp4',
          });
        }
        return http.Response('', 403);
      }));
      await expectLater(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.douyin,
            id: '1',
            pageUrl: 'https://www.douyin.com/video/1',
            streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
            streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=b'],
          ),
        ),
        throwsA(
          isA<VideoResolveException>().having(
            (e) => e.sourceGone,
            'gone',
            false,
          ),
        ),
      );
      expect(hits.values.every((n) => n == 2), isTrue);
      expect(hits, hasLength(4));
    });

    test('douyin retry pass recovers a line that 403ed on the first pass',
        () async {
      final hits = <String, int>{};
      final resolver = VideoResolver(MockClient((req) async {
        final u = req.url.toString();
        if (req.headers['Range'] != 'bytes=0-1') {
          return http.Response('', 403);
        }
        hits.update(u, (v) => v + 1, ifAbsent: () => 1);
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location':
                'https://badcdn.example/${req.url.queryParameters['file_id']}.mp4',
          });
        }
        if (hits[u] == 1) return http.Response('', 403);
        return http.Response('', 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      expect(stream.url, 'https://badcdn.example/a.mp4');
      expect(hits['https://badcdn.example/a.mp4'], 2);
    });

    test('douyin all play 404 marks source gone', () async {
      final resolver = VideoResolver(
        MockClient((req) async => http.Response('', 404)),
      );
      await expectLater(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.douyin,
            id: '1',
            pageUrl: 'https://www.douyin.com/video/1',
            streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
            streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=b'],
          ),
        ),
        throwsA(
          isA<VideoResolveException>().having(
            (e) => e.sourceGone,
            'gone',
            true,
          ),
        ),
      );
    });

    test('douyin mixed 404 and cdn 403 stays generic failure', () async {
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.queryParameters['file_id'] == 'a') {
          return http.Response('', 404);
        }
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://badcdn.example/b.mp4',
          });
        }
        return http.Response('', 403);
      }));
      await expectLater(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.douyin,
            id: '1',
            pageUrl: 'https://www.douyin.com/video/1',
            streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
            streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=b'],
          ),
        ),
        throwsA(
          isA<VideoResolveException>().having(
            (e) => e.sourceGone,
            'gone',
            false,
          ),
        ),
      );
    });

    test('douyin without stored url throws', () async {
      final resolver = VideoResolver(MockClient((req) async => http.Response('', 200)));
      expect(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.douyin,
            id: '1',
            pageUrl: 'https://www.douyin.com/video/1',
          ),
        ),
        throwsA(isA<VideoResolveException>()),
      );
    });

    test('douyin exposes probed resolutions as quality tiers', () async {
      final bodies = {'a': mp4WithDims(1080, 1920), 'b': mp4WithDims(720, 1280)};
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location':
                'https://cdn.example/${req.url.queryParameters['file_id']}.mp4',
          });
        }
        final fid = req.url.pathSegments.last.replaceAll('.mp4', '');
        return http.Response.bytes(bodies[fid]!, 206);
      }));
      final ref = RssVideoRef(
        provider: VideoProvider.douyin,
        id: '1',
        pageUrl: 'https://www.douyin.com/video/1',
        streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=b'],
      );
      final stream = await resolver.resolve(ref);
      await stream.probeQualities();
      expect(stream.quality, 0);
      expect(stream.cache!.quality, 0);
      expect(stream.cache!.relay, isTrue);
      expect(
        stream.qualities.map((q) => '${q.id}:${q.label}'),
        ['0:1080P', '1:720P'],
      );
      final switched = await resolver.resolve(ref, quality: 1);
      expect(switched.url, 'https://cdn.example/b.mp4');
      expect(switched.quality, 1);
      expect(switched.cache!.quality, 1);
      expect(switched.qualities, hasLength(2));
    });

    test('douyin tier probe walks past a big audio trak to the video trak',
        () async {
      final ranges = <String>[];
      final big = mp4WithDims(
        2160,
        3840,
        audioFirst: true,
        audioPad: 300 * 1024,
      );
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://cdn.example/a.mp4',
          });
        }
        final range = req.headers['Range']!;
        if (range != 'bytes=0-1') ranges.add(range);
        final parts = range.substring('bytes='.length).split('-');
        final start = int.parse(parts[0]);
        final end = int.parse(parts[1]) + 1;
        return http.Response.bytes(
          big.sublist(start, end < big.length ? end : big.length),
          206,
        );
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      await stream.probeQualities();
      expect(stream.qualities.single.label, '2160P');
      expect(ranges, hasLength(3));
      expect(ranges[0], 'bytes=0-262143');
      int span(String r) {
        final p = r.substring('bytes='.length).split('-');
        return int.parse(p[1]) - int.parse(p[0]) + 1;
      }

      expect(span(ranges[1]), 8);
      expect(span(ranges[2]), greaterThan(8));
      expect(span(ranges[2]), lessThanOrEqualTo(256 * 1024));
      expect(
        ranges[1].substring('bytes='.length).split('-')[0],
        ranges[2].substring('bytes='.length).split('-')[0],
      );
    });

    test('douyin audio-first file reads dims from the video trak', () async {
      final body = mp4WithDims(1080, 1920, audioFirst: true);
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://cdn.example/a.mp4',
          });
        }
        return http.Response.bytes(body, 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      await stream.probeQualities();
      expect(stream.qualities.single.label, '1080P');
    });

    test('douyin resolve returns before tier probing and publishes tiers later',
        () async {
      final gate = Completer<void>();
      final body = mp4WithDims(1080, 1920);
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://cdn.example/a.mp4',
          });
        }
        if (req.headers['Range'] != 'bytes=0-1') await gate.future;
        return http.Response.bytes(body, 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      expect(stream.url, 'https://cdn.example/a.mp4');
      expect(stream.qualities, isEmpty);
      expect(stream.qualitiesProbe, isNotNull);
      var notified = 0;
      stream.onQualities = () => notified++;
      var done = false;
      final probing = stream.probeQualities().then((_) => done = true);
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);
      gate.complete();
      await probing;
      expect(stream.qualities.single.label, '1080P');
      expect(notified, 1);
      final again = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      expect(again.qualities.single.label, '1080P');
      expect(again.qualitiesProbe, isNull);
    });

    test('douyin audio-only lines produce no tiers but still play', () async {
      final body = Uint8List.fromList([
        ...mp4Box('ftyp', [0, 0, 0, 0]),
        ...mp4Box('moov', mp4Trak('mp4a')),
      ]);
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location': 'https://cdn.example/a.mp4',
          });
        }
        return http.Response.bytes(body, 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
        ),
      );
      expect(stream.url, 'https://cdn.example/a.mp4');
      await stream.probeQualities();
      expect(stream.qualities, isEmpty);
    });

    test('douyin dead lines stay out of tiers and duplicates get suffix',
        () async {
      final bodies = {'a': mp4WithDims(1080, 1920), 'c': mp4WithDims(720, 1280)};
      final resolver = VideoResolver(MockClient((req) async {
        if (req.url.path.contains('/aweme/v1/play')) {
          return http.Response('', 302, headers: {
            'location':
                'https://cdn.example/${req.url.queryParameters['file_id']}.mp4',
          });
        }
        final fid = req.url.pathSegments.last.replaceAll('.mp4', '');
        if (fid == 'b') return http.Response('', 403);
        if (fid == 'd') return http.Response.bytes(bodies['c']!, 206);
        return http.Response.bytes(bodies[fid]!, 206);
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.douyin,
          id: '1',
          pageUrl: 'https://www.douyin.com/video/1',
          streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
          streamUrlL: [
            'https://www.douyin.com/aweme/v1/play/?file_id=b',
            'https://www.douyin.com/aweme/v1/play/?file_id=c',
            'https://www.douyin.com/aweme/v1/play/?file_id=d',
          ],
        ),
      );
      expect(stream.quality, 0);
      await stream.probeQualities();
      expect(
        stream.qualities.map((q) => '${q.id}:${q.label}'),
        ['0:1080P', '2:720P', '3:720P·2'],
      );
    });

    test('youtube resolve throws without network', () async {
      var hits = 0;
      final resolver = VideoResolver(MockClient((req) async {
        hits++;
        return http.Response('', 200);
      }));
      await expectLater(
        () => resolver.resolve(
          const RssVideoRef(
            provider: VideoProvider.youtube,
            id: 'eMlx5fFNoYc',
            pageUrl: 'https://www.youtube.com/watch?v=eMlx5fFNoYc',
          ),
        ),
        throwsA(isA<VideoResolveException>()),
      );
      expect(hits, 0);
    });
  });

  group('parse', () {
    test('weibo video tag becomes card with bid from article link', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        _weiboHtml,
        holder,
        articleLink: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      expect(blocks, hasLength(1));
      final ref = blocks.single.video!;
      expect(blocks.single.kind, BlockKind.video);
      expect(ref.provider, VideoProvider.weibo);
      expect(ref.id, 'Ru4TwcDrj');
      expect(ref.posterUrl, 'https://example.com/poster.jpg');
      expect(ref.pageUrl, startsWith('https://video.weibo.com/show'));
      for (final b in blocks) {
        expect(b.plainText.contains('视频无法显示'), isFalse);
      }
      holder.dispose();
    });

    test('weibo video without article link keeps page fallback', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(_weiboHtml, holder);
      final ref = blocks.single.video!;
      expect(ref.playable, isFalse);
      expect(ref.pageUrl, startsWith('https://video.weibo.com/show'));
      holder.dispose();
    });

    test('bilibili iframe becomes card', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(_biliHtml, holder);
      final videos = blocks
          .where((b) => b.kind == BlockKind.video)
          .toList();
      expect(videos, hasLength(1));
      expect(videos.single.video!.id, 'BV1vJkez1Eec');
      expect(
        videos.single.video!.pageUrl,
        'https://www.bilibili.com/video/BV1vJkez1Eec',
      );
      expect(
        videos.single.video!.posterUrl,
        'https://example.com/cover.jpg',
      );
      expect(blocks.where((b) => b.kind == BlockKind.image), isEmpty);
      holder.dispose();
    });

    test('bilibili dynamic cover merges into video card', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '你们什么关系我自有判断<br/>-<br/>'
        '<img src="https://example.com/cover.jpg"/><br/>'
        '视频地址：<a href="https://www.bilibili.com/video/BV1qopb6TE5y">链接</a>',
        holder,
      );
      expect(blocks.map((b) => b.kind), [
        BlockKind.paragraph,
        BlockKind.paragraph,
        BlockKind.video,
      ]);
      expect(blocks[0].plainText, '你们什么关系我自有判断');
      expect(blocks[1].plainText, '-');
      expect(blocks[2].video!.posterUrl, 'https://example.com/cover.jpg');
      expect(blocks[2].video!.id, 'BV1qopb6TE5y');
      holder.dispose();
    });

    test('bilibili label dropped even without cover', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '视频地址：<a href="https://www.bilibili.com/video/BV1qopb6TE5y">链接</a>',
        holder,
      );
      expect(blocks, hasLength(1));
      expect(blocks.single.kind, BlockKind.video);
      expect(blocks.single.video!.posterUrl, isEmpty);
      holder.dispose();
    });

    test('non-adjacent image stays separate from bilibili card', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<img src="https://example.com/photo.jpg"/><p>中间文字</p>'
        '<a href="https://www.bilibili.com/video/BV1qopb6TE5y">链接</a>',
        holder,
      );
      expect(blocks.map((b) => b.kind), [
        BlockKind.image,
        BlockKind.paragraph,
        BlockKind.video,
      ]);
      expect(blocks[2].video!.posterUrl, isEmpty);
      holder.dispose();
    });

    test('standalone bilibili link becomes card, inline link stays text', () {
      final holder = LinkCursorHolder();
      final standalone = parseHtmlBlocks(
        '视频地址：<a href="https://www.bilibili.com/video/BV1sxCuzbEp">链接</a>',
        holder,
      );
      expect(
        standalone.where((b) => b.kind == BlockKind.video),
        hasLength(1),
      );
      final inline = parseHtmlBlocks(
        '<p>看这个 <a href="https://www.bilibili.com/video/BV1sxCuzbEp">视频</a> 不错</p>',
        holder,
      );
      expect(inline.where((b) => b.kind == BlockKind.video), isEmpty);
      expect(inline.single.kind, BlockKind.paragraph);
      holder.dispose();
    });

    test('top-level text and links flow into one paragraph', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '很开心<a href="https://m.weibo.cn/search?containerid=1">#剧集悬案#</a>'
        ' 和【白朗】入围2026<a href="https://weibo.com/n/大会">@微博视界大会</a>'
        '，让好作品发光！<br/><img src="https://example.com/p.jpg"/>',
        holder,
      );
      expect(blocks.map((b) => b.kind), [
        BlockKind.paragraph,
        BlockKind.image,
      ]);
      expect(
        blocks[0].plainText,
        '很开心#剧集悬案# 和【白朗】入围2026@微博视界大会，让好作品发光！',
      );
      expect(blocks[0].spans.whereType<RssLinkSpan>(), hasLength(2));
      expect(blocks[0].spans.first.toPlainText(), '很开心');
      holder.dispose();
    });

    test('container inline run merges across spans until block child', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<div>前文<span>中间<a href="https://example.com/x">链接</a></span>'
        '后文<p>段</p>尾文</div>',
        holder,
      );
      expect(blocks.map((b) => b.kind), [
        BlockKind.paragraph,
        BlockKind.paragraph,
        BlockKind.paragraph,
      ]);
      expect(blocks[0].plainText, '前文中间链接后文');
      expect(blocks[0].spans.whereType<RssLinkSpan>(), hasLength(1));
      expect(blocks[1].plainText, '段');
      expect(blocks[2].plainText, '尾文');
      holder.dispose();
    });

    test('relative image and link urls resolve against article link', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<img src="/img/a.png"/><img src="//cdn.example.com/b.png"/>'
        '<a href="/post/1">相对链接</a><a href="#top">锚</a>',
        holder,
        articleLink: 'https://example.com/post/9',
      );
      expect(blocks[0].imageUrl, 'https://example.com/img/a.png');
      expect(blocks[1].imageUrl, 'https://cdn.example.com/b.png');
      final links = blocks[2].spans.whereType<RssLinkSpan>().toList();
      expect(links, hasLength(1));
      expect(links.single.href, 'https://example.com/post/1');
      holder.dispose();
    });

    test('video nested in paragraph does not leak fallback text', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<p>前文$_weiboHtml后文</p>',
        holder,
        articleLink: 'https://weibo.com/1/Ru4TwcDrj',
      );
      for (final b in blocks) {
        expect(b.plainText.contains('视频无法显示'), isFalse);
      }
      holder.dispose();
    });

    test('douyin video tag becomes card with direct url and poster', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<video controls preload="metadata" poster="https://p3.example/cover.jpeg">'
        '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v0200f&amp;sign=x"></source>'
        '</video>',
        holder,
        articleLink: 'https://www.douyin.com/video/7716432921237962601',
      );
      expect(blocks, hasLength(1));
      final ref = blocks.single.video!;
      expect(blocks.single.kind, BlockKind.video);
      expect(ref.provider, VideoProvider.douyin);
      expect(ref.id, '7716432921237962601');
      expect(ref.posterUrl, 'https://p3.example/cover.jpeg');
      expect(
        ref.streamUrl,
        'https://www.douyin.com/aweme/v1/play/?video_id=v0200f&sign=x',
      );
      expect(ref.label, '抖音视频');
      holder.dispose();
    });

    test('douyin card keeps all backup lines in order', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<video controls>'
        '<source src="https://www.douyin.com/aweme/v1/play/?file_id=a&amp;sign=1"></source>'
        '<source src="https://www.douyin.com/aweme/v1/play/?file_id=b"></source>'
        '<source src="https://www.douyin.com/aweme/v1/play/?file_id=a&amp;sign=1"></source>'
        '</video>',
        holder,
        articleLink: 'https://www.douyin.com/video/7716432921237962601',
      );
      final ref = blocks.single.video!;
      expect(ref.streamUrl, 'https://www.douyin.com/aweme/v1/play/?file_id=a&sign=1');
      expect(ref.streamUrlL, ['https://www.douyin.com/aweme/v1/play/?file_id=b']);
      holder.dispose();
    });

    test('douyin videos in one article get distinct cache ids', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<video controls poster="https://p3.example/a.jpeg">'
        '<source src="https://www.douyin.com/aweme/v1/play/?file_id=a"></source>'
        '</video>'
        '<p>gap</p>'
        '<video controls poster="https://p3.example/b.jpeg">'
        '<source src="https://www.douyin.com/aweme/v1/play/?file_id=b"></source>'
        '</video>'
        '<p>gap</p>'
        '<video controls poster="https://p3.example/c.jpeg">'
        '<source src="https://www.douyin.com/aweme/v1/play/?file_id=c"></source>'
        '</video>',
        holder,
        articleLink: 'https://www.douyin.com/video/7716432921237962601',
      );
      final ids = blocks
          .where((b) => b.kind == BlockKind.video)
          .map((b) => b.video!.id)
          .toList();
      expect(ids, [
        '7716432921237962601',
        '7716432921237962601#1',
        '7716432921237962601#2',
      ]);
      expect(ids.toSet().length, 3);
      holder.dispose();
    });

    test('weibo article link keeps weibo provider for video tags', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        _weiboHtml,
        holder,
        articleLink: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      expect(blocks.single.video!.provider, VideoProvider.weibo);
      holder.dispose();
    });

    test('youtube double iframe dedups into one unplayable card', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<iframe width="650" height="350" src="https://www.youtube-nocookie.com/embed/eMlx5fFNoYc"></iframe><br/>'
        '<iframe width="640" height="360" src="https://www.youtube-nocookie.com/embed/eMlx5fFNoYc"></iframe><br/>',
        holder,
        articleLink: 'https://www.youtube.com/watch?v=eMlx5fFNoYc',
      );
      expect(blocks, hasLength(1));
      final ref = blocks.single.video!;
      expect(ref.provider, VideoProvider.youtube);
      expect(ref.id, 'eMlx5fFNoYc');
      expect(ref.playable, isFalse);
      expect(ref.pageUrl, 'https://www.youtube.com/watch?v=eMlx5fFNoYc');
      expect(ref.posterUrl, isEmpty);
      holder.dispose();
    });

    test('youtube thumbnail merges into card poster', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<iframe src="https://www.youtube-nocookie.com/embed/hnK2hHmoE88"></iframe><br/>'
        '<img src="https://i.ytimg.com/vi/hnK2hHmoE88/maxresdefault.jpg"/><br/>',
        holder,
        articleLink: 'https://www.youtube.com/watch?v=hnK2hHmoE88',
      );
      expect(blocks, hasLength(1));
      final ref = blocks.single.video!;
      expect(ref.provider, VideoProvider.youtube);
      expect(
        ref.posterUrl,
        'https://i.ytimg.com/vi/hnK2hHmoE88/maxresdefault.jpg',
      );
      expect(blocks.where((b) => b.kind == BlockKind.image), isEmpty);
      holder.dispose();
    });

    test('youtube card inside paragraph becomes video block', () {
      final holder = LinkCursorHolder();
      final blocks = parseHtmlBlocks(
        '<p><iframe src="https://www.youtube.com/embed/eMlx5fFNoYc"></iframe></p>',
        holder,
      );
      expect(blocks, hasLength(1));
      expect(blocks.single.kind, BlockKind.video);
      expect(blocks.single.video!.id, 'eMlx5fFNoYc');
      holder.dispose();
    });
    test('bbc skip-nav region is stripped only for bbc links', () {
      const html = '<p>真实正文第一段</p>'
          '<p>Skip content and continue reading</p>'
          '<ul><li><a href="https://www.bbc.com/news">相关导航</a></li></ul>'
          '<p>End of content</p>'
          '<p>真实正文第二段</p>';
      final holder = LinkCursorHolder();
      final bbc = parseHtmlBlocks(
        html,
        holder,
        articleLink: 'https://www.bbc.com/news/articles/c123',
      );
      expect(
        bbc
            .map((b) => b.plainText.trim())
            .where((t) => t.isNotEmpty)
            .toList(),
        ['真实正文第一段', '真实正文第二段'],
      );
      final other = parseHtmlBlocks(
        html,
        holder,
        articleLink: 'https://example.com/post',
      );
      expect(
        other.any(
          (b) => b.plainText.contains('Skip content and continue reading'),
        ),
        isTrue,
      );
      holder.dispose();
    });
  });

  group('widget', () {
    Future<AppStore> seedStore(
      http.Client client,
      String html,
      String link, {
      String title = 'VideoTitle',
    }) async {
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(db, httpClient: client);
      await store.init();
      await store.db.insertFeed(
        FeedsCompanion.insert(
          id: 'f1',
          url: 'https://f.example/feed',
          title: const Value('F'),
          serverId: const Value(7),
          createAt: 1,
        ),
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-11',
          feedId: 'f1',
          title: title,
          link: Value(link),
          contentHtml: Value(html),
          publishedAt: 1,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      store.videoPreload = false;
      return store;
    }

    Future<(AppStore, _FakeVideoPlatform)> inlinePlayingVideo(
      WidgetTester tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      return (store, fakePlatform);
    }

    Future<(AppStore, _FakeVideoPlatform)> inlineLongVideo(
      WidgetTester tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(minutes: 12);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      return (store, fakePlatform);
    }

    testWidgets('long video records progress and resumes after article switch', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlineLongVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 120);
      await tester.pump(const Duration(seconds: 6));
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 120000);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.seeks, contains((2, const Duration(seconds: 120))));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('short video does not record progress', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 20);
      await tester.pump(const Duration(seconds: 6));
      expect(store.videoProgress, isEmpty);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('ended long video resets progress to zero', (tester) async {
      final (store, fakePlatform) = await inlineLongVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 120);
      await tester.pump(const Duration(seconds: 6));
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 120000);
      fakePlatform.complete(1);
      await tester.pump();
      await tester.pump();
      expect(store.videoProgress['weibo:Ru4TwcDrj']!.positionMs, 0);
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), isNull);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('eof-holding video is not auto-replayed by the watchdog', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlineLongVideo(tester);
      fakePlatform.positions[1] =
          fakePlatform.duration - const Duration(milliseconds: 100);
      fakePlatform.stall(1);
      await tester.pump();
      final playsBefore = fakePlatform.playedIds.length;
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(fakePlatform.playedIds.length, playsBefore);
      expect(find.byIcon(Icons.replay), findsWidgets);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('keep-open eof with stuck buffering latches ended and shows replay', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(minutes: 12);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      await tester.pump();
      expect(session.displayPlaying, isTrue);
      fakePlatform.positions[1] =
          fakePlatform.duration - const Duration(milliseconds: 100);
      await tester.pump(const Duration(milliseconds: 200));
      expect(session.controller!.value.position, fakePlatform.duration - const Duration(milliseconds: 100));
      videoBufferedOverride = (_) async => 0.0;
      addTearDown(() => videoBufferedOverride = null);
      fakePlatform.buffering(1, true);
      await tester.pump();
      expect(session.controller!.value.isBuffering, isTrue);
      expect(session.controller!.value.isPlaying, isTrue);
      fakePlatform.stall(1);
      await tester.pump(const Duration(milliseconds: 200));
      expect(session.controller!.value.isBuffering, isTrue);
      expect(session.controller!.value.isPlaying, isFalse);
      expect(session.controller!.value.isCompleted, isFalse);
      expect(session.ended, isTrue);
      expect(session.displayPlaying, isFalse);
      expect(session.showReplay, isTrue);
      final playsBefore = fakePlatform.playedIds.length;
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(fakePlatform.playedIds.length, playsBefore);
      expect(session.ended, isTrue);
      session.release();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('replay glyph clears once playback runs below the end', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      fakePlatform.duration = const Duration(minutes: 12);
      fakePlatform.complete(1);
      await tester.pump();
      expect(session.showReplay, isTrue);
      fakePlatform.positions[1] = const Duration(seconds: 17);
      await session.controller!.play();
      await tester.pump(const Duration(milliseconds: 200));
      expect(session.controller!.value.isPlaying, isTrue);
      expect(session.showReplay, isFalse);
      session.release();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('released session stays silent even if a late play echo revives mpv', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      await session.controller!.play();
      await tester.pump(const Duration(milliseconds: 120));
      expect(fakePlatform.audible(1), isTrue);
      session.release();
      await tester.pump(const Duration(milliseconds: 20));
      expect(fakePlatform.gainOf(1), 0);
      await fakePlatform.play(1);
      await tester.pump();
      expect(fakePlatform.audible(1), isFalse);
      expect(VideoSession.anyPlaying, isFalse);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('handoff play at the end keeps the video finished', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      fakePlatform.duration = const Duration(minutes: 12);
      await session.controller!.seekTo(fakePlatform.duration);
      await tester.pump();
      final playedBefore = fakePlatform.playedIds.length;
      unawaited(session.playFromHandoff(fakePlatform.duration));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(fakePlatform.playedIds.length, playedBefore);
      expect(session.showReplay, isTrue);
      expect(session.displayPlaying, isFalse);
      session.release();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('replay stays hidden while content plays past the reported end', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      fakePlatform.duration = const Duration(minutes: 12);
      fakePlatform.positions[1] = fakePlatform.duration;
      await session.controller!.play();
      await tester.pump(const Duration(milliseconds: 200));
      expect(session.controller!.value.isCompleted, isTrue);
      expect(session.controller!.value.isPlaying, isTrue);
      expect(session.showReplay, isFalse);
      expect(session.displayPlaying, isTrue);
      expect(session.atEof, isFalse);
      expect(session.ended, isFalse);
      await session.controller!.pause();
      await tester.pump();
      expect(session.showReplay, isTrue);
      session.release();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('stuck ended latch clears when playback resumes at the clamped end', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      fakePlatform.duration = const Duration(minutes: 12);
      fakePlatform.complete(1);
      await tester.pump();
      expect(session.showReplay, isTrue);
      fakePlatform.positions[1] = fakePlatform.duration;
      await session.controller!.play();
      await tester.pump(const Duration(milliseconds: 200));
      expect(session.controller!.value.isPlaying, isTrue);
      expect(session.showReplay, isFalse);
      expect(session.displayPlaying, isTrue);
      session.release();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('pause and article switch flush the latest progress', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlineLongVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 120);
      await tester.pump(const Duration(seconds: 6));
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 120000);
      fakePlatform.positions[1] = const Duration(seconds: 180);
      await tester.pump(const Duration(seconds: 1));
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 120000);
      await tester.tapAt(tester.getCenter(find.byType(VideoPlayer)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 180000);
      await tester.tapAt(tester.getCenter(find.byType(VideoPlayer)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      fakePlatform.positions[1] = const Duration(seconds: 240);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 240000);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('inline video menu offers save-as and opens the save panel', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      final picker = _FakeSavePicker();
      final prevPicker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = picker;
      videoSaveAsFetchOverride = (urls, headers) async =>
          Uint8List.fromList([1, 2, 3]);
      await tester.tapAt(
        tester.getCenter(find.byType(VideoPlayer)),
        buttons: kSecondaryButton,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('打开原网页'), findsOneWidget);
      expect(find.text('复制视频链接'), findsOneWidget);
      expect(find.text('视频另存为'), findsOneWidget);
      await tester.tap(find.text('视频另存为'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(picker.calls, hasLength(1));
      expect(picker.calls.single.bytes, isEmpty);
      expect(picker.calls.single.name, 'fresh720.mp4');
      videoSaveAsFetchOverride = null;
      FilePickerPlatform.instance = prevPicker;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('bilibili card without poster fetches cover from view api', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClearBiliCoverCache();
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final seen = <Uri>[];
      final store = await seedStore(
        MockClient((req) async {
          seen.add(req.url);
          return _json({
            'code': 0,
            'data': {
              'pic': 'https://i0.hdslb.com/bfs/archive/c.jpg',
              'cid': 7,
            },
          });
        }),
        '<p><iframe src="https://player.bilibili.com/player.html?bvid=BV1vJkez1Eec"></iframe></p>',
        'https://www.ithome.com/0/123.htm',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(seen.any((u) => u.path == '/x/web-interface/view'), isTrue);
      expect(find.textContaining('播放视频'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(VideoBlock),
          matching: find.byType(RssFallbackImage),
        ),
        findsOneWidget,
      );
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
      debugClearBiliCoverCache();
    });

    testWidgets('bilibili cover fetch failure keeps the compact bar', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClearBiliCoverCache();
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json({'code': -404, 'message': '啥都木有'})),
        '<p><iframe src="https://player.bilibili.com/player.html?bvid=BV1vJkez1Eec"></iframe></p>',
        'https://www.ithome.com/0/123.htm',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('播放视频'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(VideoBlock),
          matching: find.byType(RssFallbackImage),
        ),
        findsNothing,
      );
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
      debugClearBiliCoverCache();
    });

    testWidgets('weibo card plays inline with controls and fullscreen entry', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(
        fakePlatform.createdSources,
        contains('https://f.video.weibocdn.com/fresh720.mp4'),
      );
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      final windowArgs = VideoWindowArgs.decode(
        _FakeVideoWindowTransport.current!.opened.single,
      )!;
      expect(windowArgs.url, 'https://f.video.weibocdn.com/fresh720.mp4');
      expect(windowArgs.playing, isFalse);
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.pausedIds, contains(1));
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      await _sendVideoWindowMessage('closed', {
        'positionMs': 3000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(fakePlatform.playedIds.last, 1);
      expect(fakePlatform.seeks.last, (1, const Duration(seconds: 3)));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('playing fullscreen stays hidden until the child actually plays', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      fakePlatform.autoProgress.addAll([1, 2]);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      transport.holdPlay = true;
      final nav = Navigator.of(tester.element(find.byType(ReaderPane)));
      unawaited(
        nav.push<void>(
          MaterialPageRoute(
            builder: (_) => VideoWindowApp(
              arguments: transport.opened.last,
              store: store,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(transport.playPositions, hasLength(1));
      await tester.pump(const Duration(milliseconds: 300));
      expect(transport.shows, 0);
      await _FakeVideoWindowSelf.current!.handler!(
        const MethodCall('rss-video-play', '2000'),
      );
      transport.holdPlay = false;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2000));
      await tester.pump();
      expect(transport.shows, greaterThanOrEqualTo(1));
      nav.pop();
      await tester.pump(const Duration(milliseconds: 400));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen handoff carries playing state and resumes on close', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      final args = VideoWindowArgs.decode(transport.opened.single)!;
      expect(args.playing, isTrue);
      expect(args.position, const Duration(seconds: 2));
      expect(fakePlatform.createdSources, hasLength(1));
      fakePlatform.pausedIds.clear();
      expect(transport.shows, 0);
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.playPositions.last, const Duration(milliseconds: 2000));
      expect(transport.shows, 0);
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      expect(transport.shows, 0);
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      expect(transport.audioSignals, 1);
      expect(transport.pauseSignals, 0);
      expect(fakePlatform.pausedIds, contains(1));
      expect(fakePlatform.pausedIds, isNot(contains(2)));
      expect(fakePlatform.volumes, contains((1, 0.0)));
      fakePlatform.volumes.clear();
      await _sendVideoWindowMessage('closed', {
        'positionMs': 9000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(fakePlatform.seeks.last, (1, const Duration(seconds: 9)));
      expect(fakePlatform.playedIds.last, 1);
      expect(transport.closeSignals, greaterThanOrEqualTo(1));
      expect(fakePlatform.volumes.first.$2, lessThan(0.2));
      await tester.pump(const Duration(milliseconds: 150));
      expect(fakePlatform.volumes, contains((1, 1.0)));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('late heartbeat after close does not re-mirror the inline session', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 2000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      await _sendVideoWindowMessage('heartbeat', {
        'positionMs': 2000,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('hidden window resize is not remembered', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('resized', {'width': 300.0, 'height': 300.0});
      await tester.pump();
      expect(store.videoWindowSize, isNull);
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 0});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await _sendVideoWindowMessage('resized', {
        'width': 1400.0,
        'height': 900.0,
      });
      await tester.pump();
      expect(store.videoWindowSize, const Size(1400, 900));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('enter exits the mobile fullscreen page', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await _pushVideoViewerPage(tester, store);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('playing handoff sends the exact position once, no lead or re-seek', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      fakePlatform.pausedIds.clear();
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      expect(transport.shows, 0);
      expect(transport.playPositions, hasLength(1));
      expect(transport.playPositions.single, const Duration(seconds: 2));
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 0});
      await tester.pump();
      expect(transport.playPositions, hasLength(1));
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      expect(fakePlatform.pausedIds, contains(1));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('inline toggle proxies to the fullscreen child and mirrors back', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await _openVideoWindowSurface(tester, store);
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      final pagePause = find.descendant(
        of: find.byType(VideoViewerPage),
        matching: find.byIcon(Icons.pause),
      );
      expect(pagePause, findsOneWidget);
      final playBefore = find.byIcon(Icons.play_arrow).evaluate().length;
      videoWindowHost.remoteToggle();
      await tester.pump();
      expect(transport.toggleSignals, 1);
      expect(fakePlatform.pausedIds, contains(2));
      await _sendVideoWindowMessage('heartbeat', {
        'positionMs': 2000,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      expect(pagePause, findsNothing);
      expect(
        find.byIcon(Icons.play_arrow).evaluate().length,
        greaterThan(playBefore),
      );
      await tester.pump(const Duration(milliseconds: 200));
      await _FakeVideoWindowSelf.current!.onCloseRoute?.call();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 5));
      videoWindowHost.reset();
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('mirrored fullscreen playing never replays the paused inline video', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await _openVideoWindowSurface(tester, store);
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      expect(fakePlatform.pausedIds, contains(1));
      await _sendVideoWindowMessage('heartbeat', {
        'positionMs': 2000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      final playsBefore =
          fakePlatform.playedIds.where((id) => id == 1).length;
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(fakePlatform.playedIds.where((id) => id == 1).length, playsBefore);
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('closing during the entry fade never unmutes the child after exit', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final audioBefore = transport.audioSignals;
      expect(fakePlatform.playingNow, contains(1));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 2000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump();
      expect(
        transport.audioSignals,
        audioBefore,
        reason: 'child must not be unmuted after the window closed',
      );
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen entry and exit never leave two windows audible', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      void check() {
        expect(
          fakePlatform.audible(1) && fakePlatform.audible(2),
          isFalse,
          reason:
              'main playing=${fakePlatform.playingNow.contains(1)} '
              'gain=${fakePlatform.gainOf(1)} | '
              'child playing=${fakePlatform.playingNow.contains(2)} '
              'gain=${fakePlatform.gainOf(2)}',
        );
      }

      Future<void> step([Duration d = Duration.zero]) async {
        await tester.pump(d);
        check();
      }

      await tester.pump(const Duration(milliseconds: 120));
      await _openVideoWindowSurface(tester, store);
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('ready', {});
      await step();
      await _sendVideoWindowMessage('first-frame', {});
      await step();
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      for (var i = 0; i < 12; i++) {
        await step(const Duration(milliseconds: 20));
      }
      expect(transport.shows, greaterThanOrEqualTo(1));
      await _FakeVideoWindowSelf.current!.onCloseRoute?.call();
      for (var i = 0; i < 30; i++) {
        await step(const Duration(milliseconds: 40));
      }
      await step(const Duration(milliseconds: 1600));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen show waits for rendered progress at the handoff position', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(transport.shows, 0);
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('waitRenderedAt holds while buffering and releases on a rendered frame', (
      tester,
    ) async {
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      await session.controller!.seekTo(const Duration(seconds: 1));
      fakePlatform.autoProgress.add(1);
      fakePlatform.buffering(1, true);
      await tester.pump();
      var done = false;
      unawaited(
        session.waitRenderedAt(const Duration(seconds: 1)).then((_) {
          done = true;
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(done, isFalse);
      fakePlatform.buffering(1, false);
      await tester.pump(const Duration(milliseconds: 120));
      expect(done, isFalse);
      await tester.pump(const Duration(milliseconds: 300));
      expect(done, isTrue);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
    });

    testWidgets('exit keeps the muted child window until the inline video renders', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await _openVideoWindowSurface(tester, store);
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      final closesBefore = transport.closeSignals;
      fakePlatform.buffering(1, true);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 2000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(transport.closeSignals, closesBefore);
      fakePlatform.buffering(1, false);
      await tester.pump(const Duration(milliseconds: 120));
      expect(transport.closeSignals, greaterThan(closesBefore));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('control button hover scales and tints elegantly', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      final icon = find.byIcon(Icons.fullscreen);
      double scaleOf() => tester
          .widget<Transform>(
            find.ancestor(of: icon, matching: find.byType(Transform)).first,
          )
          .transform
          .getMaxScaleOnAxis();
      expect(scaleOf(), 1.0);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(icon));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(scaleOf(), greaterThan(1.05));
      await mouse.moveTo(const Offset(5, 5));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(scaleOf(), 1.0);
      await mouse.removePointer();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('enter opens fullscreen from the inline video', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(videoWindowHost.isOpen, isTrue);
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen and rotate buttons keep a 56px hit area', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      expect(
        tester.getSize(
          find
              .ancestor(
                of: find.byIcon(Icons.fullscreen),
                matching: find.byType(GestureDetector),
              )
              .first,
        ),
        const Size(56, 56),
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      expect(
        tester.getSize(
          find
              .ancestor(
                of: find.byIcon(Icons.screen_rotation),
                matching: find.byType(GestureDetector),
              )
              .first,
        ),
        const Size(56, 56),
      );
      await tester.pump(const Duration(milliseconds: 3100));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen double-click closes and undoes the first tap', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await _openVideoWindowSurface(tester, store);
      await tester.pump(const Duration(milliseconds: 1600));
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.shows, greaterThanOrEqualTo(1));
      await tester.pump(const Duration(milliseconds: 600));
      final rect = tester.getRect(
        find.descendant(
          of: find.byType(VideoViewerPage),
          matching: find.byType(VideoPlayer),
        ),
      );
      final off = rect.centerLeft + Offset(rect.width * 0.15, 0);
      fakePlatform.pausedIds.clear();
      await tester.tapAt(off);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(2));
      fakePlatform.playedIds.clear();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(off);
      await tester.pump();
      expect(fakePlatform.playedIds, contains(2));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(VideoViewerPage), findsNothing);
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('returning from fullscreen while playing restores play intent', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      expect(find.byIcon(Icons.play_arrow), findsWidgets);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      final args = VideoWindowArgs.decode(transport.opened.single)!;
      expect(args.playing, isFalse);
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 2000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen window shows only after the first frame renders', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      fakePlatform.pausedIds.clear();
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.playPositions.last, const Duration(milliseconds: 2000));
      expect(transport.shows, 0);
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      expect(transport.shows, 0);
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 9000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen window falls back to show without a first frame', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      expect(transport.shows, 0);
      await tester.pump(videoWindowFirstFrameTimeout);
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 3000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('rapid fullscreen exit waits for the fade before pausing', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      await _sendVideoWindowMessage('closed', {
        'positionMs': 3000,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(fakePlatform.volumes, contains((1, 0.0)));
      expect(fakePlatform.playedIds.last, 1);
      expect(
        find.descendant(
          of: find.byType(VideoBlock),
          matching: find.byIcon(Icons.pause),
        ),
        findsOneWidget,
      );
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen keeps inline playing and window hidden until ready', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      expect(videoWindowHost.isOpen, isTrue);
      expect(transport.shows, 0);
      fakePlatform.pausedIds.clear();
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen closed paused leaves inline paused', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('ready', {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      final playsBefore = fakePlatform.playedIds.length;
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(fakePlatform.playedIds.length, playsBefore);
      expect(
        find.descendant(
          of: find.byType(VideoBlock),
          matching: find.byIcon(Icons.pause),
        ),
        findsNothing,
      );
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('switching article closes the video window and stops audio', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'Other',
          link: const Value('https://example.com/other'),
          contentHtml: const Value('<p>text</p>'),
          publishedAt: 2,
          fetchedAt: 2,
        ),
      ]);
      await store.reloadArticles();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      expect(videoWindowHost.isOpen, isTrue);
      expect(transport.closeSignals, 0);
      final playsBefore = fakePlatform.playedIds.length;
      await store.openArticle('mf-12');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(videoWindowHost.isOpen, isFalse);
      expect(transport.closeSignals, greaterThanOrEqualTo(1));
      expect(fakePlatform.playedIds.length, playsBefore);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen window vanish resumes from last heartbeat', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('heartbeat', {
        'positionMs': 7000,
        'playing': true,
        'ended': false,
      });
      _FakeVideoWindowTransport.current!.vanish();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(fakePlatform.seeks.last, (1, const Duration(seconds: 7)));
      expect(fakePlatform.playedIds.last, 1);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen heartbeat timeout resumes from last heartbeat', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('heartbeat', {
        'positionMs': 4000,
        'playing': true,
        'ended': false,
      });
      await tester.pump(const Duration(seconds: 7));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(fakePlatform.seeks.last, (1, const Duration(seconds: 4)));
      expect(fakePlatform.playedIds.last, 1);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen second open replaces window and sizes to 0.75', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.opened, hasLength(1));
      expect(transport.sizes.single, const Size(600, 450));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(transport.opened, hasLength(1));
      expect(transport.replaced, hasLength(1));
      expect(transport.sizes.last, const Size(600, 450));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('exited fullscreen window stays hidden and reopen reuses it sized', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await _openVideoWindowSurface(tester, store);
      final transport = _FakeVideoWindowTransport.current!;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      await _sendVideoWindowMessage('released', const {});
      await tester.pump();
      expect(transport.closes, 0);
      expect(transport.isOpen, isTrue);
      expect(videoWindowHost.isOpen, isFalse);
      await store.setVideoWindowSize(const Size(500, 400));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final reopened = _FakeVideoWindowTransport.current!;
      expect(identical(reopened, transport), isTrue);
      expect(reopened.replaced, hasLength(1));
      expect(reopened.sizes.last, const Size(500, 400));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('inline boot primes mpv and hot fullscreen skips the re-boot', (
      tester,
    ) async {
      videoWindowPrewarmEnabled = true;
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.opened.single, videoWindowPrewarmArgs);
      expect(transport.shows, 0);
      expect(videoWindowHost.isOpen, isFalse);
      expect(transport.replaced, hasLength(1));
      final prime = VideoWindowArgs.decode(transport.replaced.single)!;
      expect(prime.prime, isTrue);
      expect(prime.playing, isFalse);
      expect(prime.ref.id, 'Ru4TwcDrj');
      await _sendVideoWindowMessage('primed', {});
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(identical(_FakeVideoWindowTransport.current, transport), isTrue);
      expect(transport.opened, hasLength(1));
      expect(transport.replaced, hasLength(1));
      expect(transport.metas, hasLength(1));
      expect(transport.sizes.last, const Size(600, 450));
      expect(transport.playPositions.single, const Duration(seconds: 2));
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 2000});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.shows, greaterThanOrEqualTo(1));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 2500,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 150));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('boot seeks to the start position so the initial precise seek cannot hang', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      expect(fakePlatform.seeks, contains((1, Duration.zero)));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('pause/play toggles do not re-prime the fullscreen child', (
      tester,
    ) async {
      videoWindowPrewarmEnabled = true;
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      final transport = _FakeVideoWindowTransport.current!;
      await _sendVideoWindowMessage('primed', {});
      await tester.pump();
      final primesAfterBoot = transport.replaced.length;
      await tester.tap(find.byIcon(Icons.pause).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.play_arrow).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(transport.replaced.length, primesAfterBoot);
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('paused hot fullscreen shows immediately at the exact position', (
      tester,
    ) async {
      videoWindowPrewarmEnabled = true;
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 4);
      await tester.pump(const Duration(milliseconds: 120));
      final transport = _FakeVideoWindowTransport.current!;
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await _sendVideoWindowMessage('primed', {});
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(transport.replaced.every((j) => VideoWindowArgs.decode(j)!.prime),
          isTrue);
      expect(transport.pausePositions.last, const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 20));
      expect(transport.shows, greaterThanOrEqualTo(1));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 4000,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('preloaded paused video primes mpv without playing', (
      tester,
    ) async {
      videoWindowPrewarmEnabled = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(fakePlatform.playedIds, isEmpty);
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.replaced, isNotEmpty);
      final prime = VideoWindowArgs.decode(transport.replaced.last)!;
      expect(prime.prime, isTrue);
      expect(prime.playing, isFalse);
      expect(prime.ref.id, 'Ru4TwcDrj');
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('primed child window stays muted until the host plays', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final args = const VideoWindowArgs(
        ref: RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
        url: 'https://f.video.weibocdn.com/fresh720.mp4',
        playing: false,
        prime: true,
        volume: 1.0,
      ).encode();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: VideoWindowApp(arguments: args, store: store),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      expect(fakePlatform.gainOf(1), 0);
      expect(fakePlatform.audible(1), isFalse);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('primed hidden child never autoplays on foreground resume', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final args = const VideoWindowArgs(
        ref: RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
        url: 'https://f.video.weibocdn.com/fresh720.mp4',
        playing: false,
        prime: true,
        volume: 1.0,
      ).encode();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: VideoWindowApp(arguments: args, store: store),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      _backgroundRoundTrip(tester);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, isEmpty);
      expect(fakePlatform.gainOf(1), 0);
      expect(fakePlatform.audible(1), isFalse);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('paused fullscreen child stays paused across background resume', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final args = const VideoWindowArgs(
        ref: RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
        url: 'https://f.video.weibocdn.com/fresh720.mp4',
        playing: false,
        volume: 1.0,
      ).encode();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: VideoWindowApp(arguments: args, store: store),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      _backgroundRoundTrip(tester);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, isEmpty);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('paused landscape overlay stays paused across background resume', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(store, ref);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: VideoLandscapeOverlay(
            store: store,
            ref: ref,
            session: session,
            onClose: () {},
          ),
        ),
      );
      unawaited(
        session.bootFromStream(
          VideoStream(url: 'https://f.video.weibocdn.com/fresh720.mp4'),
          autoplay: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      _backgroundRoundTrip(tester);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, isEmpty);
      session.release();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('warm idle TTL releases the primed mpv but keeps the engine', (
      tester,
    ) async {
      videoWindowPrewarmEnabled = true;
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.pump(const Duration(milliseconds: 20));
      final transport = _FakeVideoWindowTransport.current!;
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await _sendVideoWindowMessage('primed', {});
      await tester.pump();
      expect(transport.closeSignals, 0);
      await tester.pump(videoWindowWarmIdleTTL);
      await tester.pump(const Duration(milliseconds: 20));
      expect(transport.closeSignals, greaterThanOrEqualTo(1));
      expect(transport.open_, isTrue);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(VideoWindowArgs.decode(transport.replaced.last)!.prime, isFalse);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('prewarm is skipped on mobile', (tester) async {
      videoWindowPrewarmEnabled = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await videoWindowHost.prewarm();
      expect(_FakeVideoWindowTransport.current, isNull);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('vanished prewarm window is recreated on fullscreen', (
      tester,
    ) async {
      videoWindowPrewarmEnabled = true;
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.opened.single, videoWindowPrewarmArgs);
      transport.vanish();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(transport.opened, hasLength(2));
      expect(transport.opened.last, contains('weibo'));
      expect(transport.replaced, hasLength(1));
      expect(VideoWindowArgs.decode(transport.replaced.single)!.prime, isTrue);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('prewarmed idle child renders the player when opened', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final argsJson = _FakeVideoWindowTransport.current!.opened.last;
      videoWindowHost.reset();
      final nav = Navigator.of(tester.element(find.byType(ReaderPane)));
      unawaited(
        nav.push<void>(
          MaterialPageRoute(
            builder: (_) => VideoWindowApp(
              arguments: videoWindowPrewarmArgs,
              store: store,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('视频加载中…'), findsOneWidget);
      expect(find.byType(VideoViewerPage), findsNothing);
      await _FakeVideoWindowSelf.current!.handler!(
        MethodCall('rss-video-open', argsJson),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.text('视频加载中…'), findsNothing);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      nav.pop();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 20));
      videoWindowHost.reset();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen resize is remembered globally across reopen', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.sizes.single, const Size(600, 450));
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await _sendVideoWindowMessage('handoff-playing', {'positionMs': 0});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await _sendVideoWindowMessage('resized', {
        'width': 1400.0,
        'height': 900.0,
      });
      await tester.pump();
      expect(store.videoWindowSize, const Size(1400, 900));
      expect(
        await store.db.readSetting(AppStore.videoWindowSizeKey),
        '1400x900',
      );
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      transport.vanish();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(transport.opened, hasLength(2));
      expect(transport.sizes.last, const Size(1400, 900));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen resize survives restart via settings', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.setVideoWindowSize(const Size(1024, 768));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      expect(
        _FakeVideoWindowTransport.current!.sizes.single,
        const Size(1024, 768),
      );
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
      videoWindowHost.reset();
      final db2 = AppDb(NativeDatabase.memory());
      final store2 = AppStore(db2, httpClient: MockClient((_) async => _json(_weiboOk)));
      await store2.db.writeSetting(AppStore.videoWindowSizeKey, '1024x768');
      await store2.init();
      expect(store2.videoWindowSize, const Size(1024, 768));
      store2.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db2.close();
      await tester.pump();
    });

    testWidgets('fullscreen open-size echo does not overwrite memory', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('resized', {
        'width': 600.0,
        'height': 450.0,
      });
      await tester.pump();
      expect(store.videoWindowSize, isNull);
      expect(await store.db.readSetting(AppStore.videoWindowSizeKey), isNull);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen open failure falls back to inline', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      _FakeVideoWindowTransport.openError = Exception('boom');
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(_FakeVideoWindowTransport.current!.opened, isEmpty);
      expect(videoWindowHost.isOpen, isFalse);
      expect(find.byType(VideoPlayer), findsOneWidget);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen window proxies volume and gone to main store', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('volume', {
        'value': 0.3,
        'author': 'a',
        'feedServerId': 7,
      });
      await tester.pump();
      expect(store.videoVolume, 0.3);
      await _sendVideoWindowMessage('gone', {'key': 'weibo:xyz'});
      await tester.pump();
      expect(store.isVideoGone('weibo:xyz'), isTrue);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen window proxies progress to main store', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      await _sendVideoWindowMessage('progress', {
        'key': 'weibo:Ru4TwcDrj',
        'p': 120000,
        'd': 720000,
      });
      await tester.pump();
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), 120000);
      await _sendVideoWindowMessage('progress-reset', {
        'key': 'weibo:Ru4TwcDrj',
        'd': 720000,
      });
      await tester.pump();
      expect(store.videoResumePositionMs('weibo:Ru4TwcDrj'), isNull);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen sub-app records progress through the main store', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlineLongVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 150);
      await tester.pump(const Duration(milliseconds: 150));
      await _openVideoWindowSurface(tester, store, windowStore: true);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      fakePlatform.autoProgress.clear();
      await tester.pump(const Duration(seconds: 6));
      expect(
        store.videoResumePositionMs('weibo:Ru4TwcDrj'),
        greaterThanOrEqualTo(150000),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen sub-app window store proxies volume to main', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await _openVideoWindowSurface(tester, store, windowStore: true);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      final fsVolume = find.descendant(
        of: find.byType(VideoViewerPage),
        matching: find.byIcon(Icons.volume_up),
      );
      await tester.tap(fsVolume);
      await tester.pump();
      final rect = tester.getRect(find.byType(Slider));
      final down = await tester.startGesture(rect.center);
      await down.moveBy(const Offset(0, 40));
      await tester.pump();
      await down.moveBy(const Offset(0, 200));
      await tester.pump();
      await down.up();
      await tester.pump();
      expect(store.videoVolume, 0);
      expect(fakePlatform.volumes.last, (2, 0.0));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(_FakeVideoWindowSelf.current!.closes, 1);
      expect(_FakeVideoWindowTransport.current!.closes, 0);
      expect(_FakeVideoWindowTransport.current!.isOpen, isTrue);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('boot seeds controller volume before the initialized auto-apply', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(0.38, feedServerId: 7);
      videoGainApplierOverride = (c, gain) async {};
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.volumes, contains((1, 0.38)));
      expect(fakePlatform.volumes.where((e) => e.$2 == 1.0), isEmpty);
      videoGainApplierOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('volume changed in the window applies inline on close', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.setVideoVolume(0.55, feedServerId: 7);
      await tester.pump();
      final gains = <int, List<double>>{};
      final controllers = <int, VideoPlayerController>{};
      videoGainApplierOverride = (c, gain) async {
        gains.putIfAbsent(c.playerId, () => []).add(gain);
        controllers[c.playerId] = c;
      };
      await _openVideoWindowSurface(tester, store, windowStore: true);
      final fsVolume = find.descendant(
        of: find.byType(VideoViewerPage),
        matching: find.byIcon(Icons.volume_up),
      );
      await tester.tap(fsVolume);
      await tester.pump();
      final rect = tester.getRect(find.byType(Slider));
      final down = await tester.startGesture(rect.center);
      await down.moveBy(const Offset(0, 40));
      await tester.pump();
      await down.moveBy(const Offset(0, 200));
      await tester.pump();
      await down.up();
      await tester.pump();
      expect(store.videoVolume, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(gains[1], contains(0.0));
      expect(controllers[1]!.value.volume, 0.0);
      videoGainApplierOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('window adjust then pause-resume keeps the new volume', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.setVideoVolume(0.55, feedServerId: 7);
      await tester.pump();
      final windowGains = <int, List<double>>{};
      VideoPlayerController? windowController;
      videoGainApplierOverride = (c, gain) async {
        windowGains.putIfAbsent(c.playerId, () => []).add(gain);
        windowController = c;
      };
      addTearDown(() => videoGainApplierOverride = null);
      await _openVideoWindowSurface(tester, store, windowStore: true);
      await tester.pump(const Duration(milliseconds: 1400));
      final page = find.byType(VideoViewerPage);
      final fsVolume = find.descendant(
        of: page,
        matching: find.byIcon(Icons.volume_up),
      );
      await tester.tap(fsVolume);
      await tester.pump();
      final rect = tester.getRect(find.byType(Slider));
      final half = await tester.startGesture(rect.center);
      await half.moveBy(const Offset(0, 20));
      await tester.pump();
      await half.moveBy(const Offset(0, 22));
      await tester.pump();
      await half.up();
      await tester.pump();
      final adjusted = videoVolumeNotifier.value;
      expect(adjusted, lessThan(0.5));
      expect(adjusted, greaterThan(0.1));
      await tester.tapAt(tester.getRect(page).topCenter + const Offset(0, 8));
      await tester.pump();
      await tester.tap(
        find.descendant(of: page, matching: find.byIcon(Icons.pause)).first,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      windowGains[windowController!.playerId]!.clear();
      await tester.tap(
        find
            .descendant(of: page, matching: find.byIcon(Icons.play_arrow))
            .first,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(videoVolumeNotifier.value, adjusted);
      expect(windowController!.value.volume, adjusted);
      expect(windowGains[windowController!.playerId], contains(adjusted));
      videoGainApplierOverride = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('paused window play re-asserts gain after a stale reset', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.setVideoVolume(0.3, feedServerId: 7);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.pause).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final windowGains = <int, List<double>>{};
      VideoPlayerController? windowController;
      videoGainApplierOverride = (c, gain) async {
        windowGains.putIfAbsent(c.playerId, () => []).add(gain);
        windowController = c;
      };
      await _openVideoWindowSurface(tester, store, windowStore: true);
      final id = windowController!.playerId;
      await fakePlatform.setVolume(id, 1.0);
      windowController!.value = windowController!.value.copyWith(volume: 1.0);
      windowGains[id]!.clear();
      await tester.tap(
        find
            .descendant(
              of: find.byType(VideoViewerPage),
              matching: find.byIcon(Icons.play_arrow),
            )
            .first,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(windowGains[id], contains(0.3));
      expect(windowController!.value.volume, 0.3);
      videoGainApplierOverride = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen window inherits the inline volume', (tester) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.setVideoVolume(0.3, feedServerId: 7);
      await tester.pump();
      final windowGains = <int, List<double>>{};
      VideoPlayerController? windowController;
      videoGainApplierOverride = (c, gain) async {
        windowGains.putIfAbsent(c.playerId, () => []).add(gain);
        windowController = c;
      };
      addTearDown(() => videoGainApplierOverride = null);
      videoVolumeNotifier.value = 1.0;
      await _openVideoWindowSurface(tester, store, windowStore: true);
      await tester.pump(const Duration(milliseconds: 1400));
      await tester.pump();
      expect(videoVolumeNotifier.value, 0.3);
      expect(windowController, isNotNull);
      expect(windowController!.value.volume, 0.3);
      expect(windowGains[windowController!.playerId], contains(0.3));
      videoGainApplierOverride = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen trackpad swipe right pops, left and short do not', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await _pushVideoViewerPage(tester, store);

      final center = tester.getCenter(find.byType(VideoViewerPage));
      var gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.trackpad,
      );
      await gesture.panZoomUpdate(center, pan: const Offset(-120, 0));
      await gesture.up();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsOneWidget);

      gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.trackpad,
      );
      await gesture.panZoomUpdate(center, pan: const Offset(79, 0));
      await gesture.up();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsOneWidget);

      gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.trackpad,
      );
      await gesture.panZoomUpdate(center, pan: const Offset(80, 0));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(find.byType(VideoPlayer), findsOneWidget);

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('fullscreen mouse back button pops, forward button does not', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await _pushVideoViewerPage(tester, store);

      final center = tester.getCenter(find.byType(VideoViewerPage));
      var gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
        buttons: kForwardMouseButton,
      );
      await gesture.up();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsOneWidget);

      gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
        buttons: kBackMouseButton,
      );
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(find.byType(VideoPlayer), findsOneWidget);

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
      'fullscreen top bar keeps more button at right edge and title centered',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        final fakePlatform = _FakeVideoPlatform();
        VideoPlayerPlatform.instance = fakePlatform;
        final store = await seedStore(
          MockClient((req) async => _json(_weiboOk)),
          _weiboHtml,
          'https://weibo.com/1835110811/Ru4TwcDrj',
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildRssTheme(Brightness.dark),
            home: Scaffold(body: ReaderPane(store: store)),
          ),
        );
        await tester.pump();
        await tester.pump();
        await _pushVideoViewerPage(tester, store);
        final page = find.byType(VideoViewerPage);
        final pageRect = tester.getRect(page);
        final more = tester.getRect(
          find.descendant(of: page, matching: find.byIcon(Icons.more_horiz)),
        );
        expect(more.center.dx, closeTo(pageRect.right - 28, 1));
        final title = tester.getRect(
          find.descendant(of: page, matching: find.text('微博视频')),
        );
        expect(title.center.dx, closeTo(pageRect.center.dx, 1));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        store.dispose();
        await tester.pump(const Duration(milliseconds: 20));
        await store.db.close();
        await fakePlatform.closeAll();
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets('douyin card plays stored direct url inline', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls preload="metadata" poster="https://p3.example/cover.jpeg">'
        '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v0200f"></source>'
        '</video>',
        'https://www.douyin.com/video/7716432921237962601',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(
        fakePlatform.createdSources,
        contains('https://www.douyin.com/aweme/v1/play/?video_id=v0200f'),
      );
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('deleted douyin video hints cause and keeps badge', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fake = _FakeLauncher();
      UrlLauncherPlatform.instance = fake;
      var requests = 0;
      final store = await seedStore(
        MockClient((req) async {
          requests++;
          return http.Response('', 404);
        }),
        '<video controls poster="https://p3.example/cover.jpeg">'
        '<source src="https://www.douyin.com/aweme/v1/play/?video_id=dead"></source>'
        '</video>',
        'https://www.douyin.com/video/7716611802474519013',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('视频已被作者删除或设为私密'), findsOneWidget);
      expect(find.text('视频加载失败'), findsNothing);
      expect(find.text('已删除'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final badgeRect = tester
          .getRect(find.text('已删除'))
          .expandToInclude(tester.getRect(find.byIcon(Icons.error_outline)));
      final posterRect = tester.getRect(find.byType(Image).first);
      expect((badgeRect.center.dx - posterRect.center.dx).abs(), lessThan(1));
      expect((badgeRect.center.dy - posterRect.center.dy).abs(), lessThan(1));
      final requestsAfterFail = requests;
      await tester.tap(find.text('已删除'), warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(requests, requestsAfterFail);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.text('视频已被作者删除或设为私密'), findsOneWidget);
      expect(find.text('抖音视频'), findsNothing);
      expect(fake.launched, isEmpty);
      expect(store.isVideoGone('douyin:7716611802474519013'), isTrue);
      final store2 = AppStore(
        store.db,
        httpClient: MockClient((req) async => http.Response('', 404)),
      );
      await store2.init();
      expect(store2.isVideoGone('douyin:7716611802474519013'), isTrue);
      store2.dispose();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('已删除'), findsOneWidget);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('switching article rebuilds video block instead of old session', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'VideoTitle2',
          link: const Value('https://www.douyin.com/video/222'),
          contentHtml: const Value(
            '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=b"></source></video>',
          ),
          publishedAt: 2,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        contains('https://www.douyin.com/aweme/v1/play/?video_id=a'),
      );
      expect(find.byType(VideoPlayer), findsOneWidget);
      await store.openArticle('mf-12');
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoPlayer), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        contains('https://www.douyin.com/aweme/v1/play/?video_id=b'),
      );
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('desktop pager pauses video when another article opens', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'Plain',
          contentHtml: const Value('<p>plain body</p>'),
          publishedAt: 2,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      await store.openArticle('mf-12');
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('desktop next-article switch pauses cached previous page', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'Plain',
          contentHtml: const Value('<p>plain body</p>'),
          publishedAt: 0,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      await store.openArticle('mf-12');
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoBlock, skipOffstage: false), findsOneWidget);
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('global space after article flip does not resume the previous video', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'Plain',
          contentHtml: const Value('<p>plain body</p>'),
          publishedAt: 0,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await store.openArticle('mf-12');
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoBlock, skipOffstage: false), findsOneWidget);
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      final handled = VideoSession.toggleGlobal();
      await tester.pump();
      expect(handled, isFalse);
      expect(fakePlatform.playedIds, isNot(contains(1)));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('global space resumes the paused visible current video', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.tap(find.byKey(const Key('reader-copy-link')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      fakePlatform.pausedIds.clear();
      expect(VideoSession.toggleGlobal(), isTrue);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      expect(VideoSession.toggleGlobal(), isTrue);
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('global space after flip plays the new article video, not the stale claim', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'SecondVideo',
          link: const Value('https://weibo.com/1835110811/Ru4TwcDrjB'),
          contentHtml: Value(_weiboHtml),
          publishedAt: 0,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      store.videoPreload = true;
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await store.openArticle('mf-12');
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(fakePlatform.pausedIds, contains(1));
      expect(fakePlatform.createdSources.length, 2);
      fakePlatform.playedIds.clear();
      expect(VideoSession.toggleGlobal(), isTrue);
      await tester.pump();
      expect(fakePlatform.playedIds, contains(2));
      expect(fakePlatform.playedIds, isNot(contains(1)));
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('errored video is paused through the bridge on article switch', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final bridged = <String>[];
      videoPauseOverride = (c) async {
        bridged.add(c.dataSource);
        await c.pause();
      };
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-12',
          feedId: 'f1',
          title: 'Plain12',
          contentHtml: const Value('<p>plain body 12</p>'),
          publishedAt: 12,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.fail(1);
      await tester.pump();
      await tester.pump();
      bridged.clear();
      await store.openArticle('mf-12');
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(bridged.where((u) => u.contains('video_id=a')), isNotEmpty);
      videoPauseOverride = null;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('vertical reader autoplays a fully visible video', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('VideoTitle').hitTestable().first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(fakePlatform.playedIds, isNotEmpty);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('far article switch pauses evicted video before async dispose', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 206)),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await store.db.insertArticlesBatch([
        for (var i = 12; i <= 15; i++)
          ArticlesCompanion.insert(
            id: 'mf-$i',
            feedId: 'f1',
            title: 'Plain$i',
            contentHtml: Value('<p>plain body $i</p>'),
            publishedAt: i,
            fetchedAt: 1,
          ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      await store.openArticle('mf-15');
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoBlock, skipOffstage: false), findsNothing);
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('bilibili merged poster card plays inline', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.path.contains('/view')) {
            return _json({
              'code': 0,
              'data': {'cid': 999, 'bvid': 'BV1vJkez1Eec', 'aid': 117},
            });
          }
          return _json({
            'code': 0,
            'data': {
              'durl': [
                {'url': 'https://cn-gddg.bilivideo.com/stream.mp4'},
              ],
            },
          });
        }),
        _biliHtml,
        'https://www.bilibili.com/video/BV1vJkez1Eec',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('播放视频 · b站视频'), findsNothing);
      expect(find.text('干物妹派对，启动！'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(
        fakePlatform.createdSources,
        contains('https://cn-gddg.bilivideo.com/stream.mp4'),
      );
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('resolve failure shows snackbar without opening browser',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fake = _FakeLauncher();
      UrlLauncherPlatform.instance = fake;
      final store = await seedStore(
        MockClient((req) async => _json({'ok': 0})),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(fake.launched, isEmpty);
      expect(find.text('视频加载失败'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 400));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('unplayable weibo card opens page directly', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fake = _FakeLauncher();
      UrlLauncherPlatform.instance = fake;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        '',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(
        fake.launched,
        contains('https://video.weibo.com/show?fid=1034%3A5371686376374334'),
      );
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('youtube card tap opens watch page without playing', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fake = _FakeLauncher();
      UrlLauncherPlatform.instance = fake;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => http.Response('', 200)),
        '<iframe src="https://www.youtube-nocookie.com/embed/eMlx5fFNoYc"></iframe><br/>'
        '<iframe src="https://www.youtube-nocookie.com/embed/eMlx5fFNoYc"></iframe>',
        'https://www.youtube.com/watch?v=eMlx5fFNoYc',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('播放视频 · YouTube 视频'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      expect(find.byType(VideoPlayer), findsNothing);
      expect(
        fake.launched,
        contains('https://www.youtube.com/watch?v=eMlx5fFNoYc'),
      );
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('playing second video pauses the first', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml<p>中间文字</p>$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoBlock), findsNWidgets(2));
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, [1]);
      fakePlatform.pausedIds.clear();
      await tester.drag(find.byType(ReaderPane), const Offset(0, -150));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(fakePlatform.pausedIds, isEmpty);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));
      expect(fakePlatform.pausedIds, contains(1));
      expect(fakePlatform.playedIds, contains(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('adjacent videos merge into one carousel with counter', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(PageView), findsOneWidget);
      expect(find.text('1/2'), findsOneWidget);
      expect(find.byType(ListView), findsOneWidget);
      expect(find.byType(VideoBlock), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(fakePlatform.playedIds, contains(1));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(PageView)));
      await tester.pump();
      final arrow = find.byIcon(Icons.chevron_right);
      expect(arrow, findsOneWidget);
      final hit = find
          .ancestor(of: arrow, matching: find.byType(GestureDetector))
          .first;
      expect(tester.getSize(hit), const Size(60, 60));
      await tester.tapAt(tester.getCenter(arrow) + const Offset(25, 0));
      await tester.pumpAndSettle();
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('carousel page switch pauses the playing video immediately', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.pausedIds, contains(1));
      expect(find.byType(VideoPlayer), findsNothing);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));
      expect(fakePlatform.playedIds, contains(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('carousel advances to the next video when one finishes', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      expect(store.videoAutoplay, isFalse);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.complete(1);
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.createdSources, hasLength(2));
      expect(fakePlatform.playedIds, contains(2));
      final playsBefore = fakePlatform.playedIds.length;
      fakePlatform.complete(2);
      await tester.pump();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.playedIds.length, playsBefore);
      expect(find.byIcon(Icons.replay), findsWidgets);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('carousel preloads the next video so finishing reuses it', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(fakePlatform.createdSources, hasLength(2));
      expect(fakePlatform.playedIds, isNot(contains(2)));
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.complete(1);
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.playedIds, contains(2));
      expect(fakePlatform.createdSources, hasLength(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('carousel short videos skip looping and advance on finish', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 12);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      expect(store.videoShortLoop, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(fakePlatform.loopCalls, isNot(contains((1, true))));
      fakePlatform.positions[1] = const Duration(seconds: 12);
      await tester.pump(const Duration(milliseconds: 120));
      expect(fakePlatform.loopCalls, isNot(contains((1, true))));
      fakePlatform.complete(1);
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.playedIds, contains(2));
      expect(fakePlatform.loopCalls, isNot(contains((2, true))));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('finished video off the current carousel page does not advance', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.text('2/2'), findsOneWidget);
      fakePlatform.complete(1);
      await tester.pump();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('2/2'), findsOneWidget);
      expect(fakePlatform.createdSources, hasLength(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('video separated by text or image stays standalone', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml<p>中间文字</p>$_weiboHtml'
        '<img src="https://x.example/a.jpg"/>$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(PageView), findsNothing);
      expect(find.byType(VideoBlock), findsNWidgets(3));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('video pauses when scrolled out of viewport', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      await tester.pump(const Duration(milliseconds: 350));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('offscreen pause routes through the pauseVideoNow bridge', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final bridged = <VideoPlayerController>[];
      videoPauseOverride = (c) async {
        bridged.add(c);
        await c.pause();
      };
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      bridged.clear();
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.pump();
      expect(bridged, isNotEmpty);
      expect(fakePlatform.pausedIds, contains(1));
      await tester.pump(const Duration(milliseconds: 350));
      videoPauseOverride = null;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preload waits while another video is playing', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml<p>中间文字</p>$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoBlock), findsNWidgets(2));
      expect(fakePlatform.createdSources, isEmpty);
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, [1]);
      await store.setVideoPreloadNet(MediaNet.wifi);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      fakePlatform.complete(1);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay off by default keeps poster until tapped', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(store.videoAutoplay, isFalse);
      expect(fakePlatform.createdSources, isEmpty);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay boots visible video and resumes after scroll back', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        contains('https://f.video.weibocdn.com/fresh720.mp4'),
      );
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.drag(scrollable, const Offset(0, 700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.pump(const Duration(milliseconds: 350));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('restart-restored article does not autoplay until opened', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final first = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await first.setVideoAutoplay(true);
      final db = first.db;
      first.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      final store = AppStore(
        db,
        httpClient: MockClient((req) async => _json(_weiboOk)),
      );
      await store.init();
      store.videoPreload = false;
      expect(store.selectedFromRestore, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      await store.openArticle('mf-11');
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        contains('https://f.video.weibocdn.com/fresh720.mp4'),
      );
      expect(fakePlatform.playedIds, contains(1));
      await tester.pump(const Duration(milliseconds: 350));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('restart-restored video manually played resumes on scroll back', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final first = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await first.setVideoAutoplay(true);
      final db = first.db;
      first.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      final store = AppStore(
        db,
        httpClient: MockClient((req) async => _json(_weiboOk)),
      );
      await store.init();
      store.videoPreload = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, isEmpty);
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(store.selectedFromRestore, isTrue);
      fakePlatform.pausedIds.clear();
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.drag(scrollable, const Offset(0, 700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.pump(const Duration(milliseconds: 350));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('looping video at the wrap boundary still resumes on scroll back', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 12);
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.loopCalls, contains((1, true)));
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.positions[1] = const Duration(seconds: 12);
      await tester.pump(const Duration(milliseconds: 120));
      fakePlatform.playedIds.clear();
      await tester.drag(scrollable, const Offset(0, 700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('manually paused video does not auto-resume on scroll back', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.tap(find.byType(VideoPlayer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(fakePlatform.pausedIds, contains(1));
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.drag(scrollable, const Offset(0, 700));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, [1]);
      await tester.pump(const Duration(milliseconds: 350));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay waits until video scrolls into view', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$filler$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -570));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      await tester.drag(scrollable, const Offset(0, -600));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('turning autoplay on while reading boots visible video', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      store.setVideoAutoplay(true).ignore();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('tapping surface toggles play/pause and space resumes', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.pausedIds.clear();
      await tester.tap(find.byType(VideoPlayer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('controls auto-hide after 3s while playing', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('buffering stall keeps pause icon and hides play glyph', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.pause), findsOneWidget);
      fakePlatform.pausedIds.clear();
      fakePlatform.stall(1);
      await tester.pump();
      expect(fakePlatform.pausedIds, isEmpty);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      fakePlatform.pausedIds.clear();
      await tester.tap(find.byType(VideoPlayer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(fakePlatform.pausedIds, contains(1));
      await tester.pump();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('pausing a stalled video shows play in the bar and center', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.pause), findsOneWidget);
      fakePlatform.stall(1);
      await tester.pump();
      expect(find.byIcon(Icons.pause), findsOneWidget);
      fakePlatform.pausedIds.clear();
      await tester.tap(find.byType(VideoPlayer), warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(fakePlatform.pausedIds, contains(1));
      expect(find.byIcon(Icons.pause), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsNWidgets(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('pausing a stalled fullscreen video shows play in both bars', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await _openVideoWindowSurface(tester, store);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      fakePlatform.stall(2);
      await tester.pump();
      final pauseInPage = find.descendant(
        of: find.byType(VideoViewerPage),
        matching: find.byIcon(Icons.pause),
      );
      expect(pauseInPage, findsOneWidget);
      fakePlatform.pausedIds.clear();
      await tester.tap(pauseInPage);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(2));
      expect(
        find.descendant(
          of: find.byType(VideoViewerPage),
          matching: find.byIcon(Icons.pause),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(VideoViewerPage),
          matching: find.byIcon(Icons.play_arrow),
        ),
        findsNWidgets(2),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('playback error keeps the picture and tap resumes where it was', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      fakePlatform.positions[1] = const Duration(seconds: 12);
      await tester.pump(const Duration(milliseconds: 150));
      fakePlatform.fail(1);
      await tester.pump();
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(VideoBlock),
          matching: find.byType(RssFallbackImage),
        ),
        findsNothing,
      );

      fakePlatform.createdSources.clear();
      fakePlatform.seeks.clear();
      final rect = tester.getRect(find.byType(VideoPlayer));
      await tester.tapAt(
        Offset(rect.left + rect.width * 0.5, rect.top + rect.height * 0.25),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.seeks.last.$2, const Duration(seconds: 12));
      expect(fakePlatform.playedIds, contains(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('failed manual retry on an errored video shows a snackbar', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var broken = false;
      final store = await seedStore(
        MockClient((req) async => _json(broken ? {'ok': 0} : _weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.fail(1);
      await tester.pump();
      broken = true;
      final rect = tester.getRect(find.byType(VideoPlayer));
      await tester.tapAt(
        Offset(rect.left + rect.width * 0.5, rect.top + rect.height * 0.25),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      await tester.pump();
      expect(find.text('视频加载失败'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 400));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('long press at either edge opens the menu, no rewind or 2x', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.speeds.clear();
      fakePlatform.seeks.clear();
      fakePlatform.pausedIds.clear();

      final rect = tester.getRect(find.byType(VideoPlayer));
      final right = Offset(
        rect.left + rect.width * 0.9,
        rect.top + rect.height * 0.3,
      );
      final gesture = await tester.startGesture(right);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('打开原网页'), findsOneWidget);
      expect(fakePlatform.speeds.where((s) => s.$2 != 1.0), isEmpty);
      expect(fakePlatform.seeks, isEmpty);
      expect(fakePlatform.pausedIds, isEmpty);
      expect(find.byKey(const Key('video-speed-badge')), findsNothing);
      await gesture.up();
      await tester.pump();
      await tester.tapAt(
        Offset(rect.left + rect.width * 0.5, rect.top + 4),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final left = Offset(
        rect.left + rect.width * 0.1,
        rect.top + rect.height * 0.3,
      );
      final leftGesture = await tester.startGesture(left);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('打开原网页'), findsOneWidget);
      expect(fakePlatform.speeds.where((s) => s.$2 != 1.0), isEmpty);
      expect(fakePlatform.seeks, isEmpty);
      expect(fakePlatform.pausedIds, isEmpty);
      expect(find.byKey(const Key('video-speed-badge')), findsNothing);
      await leftGesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('desktop bottom-bar tap reveals hidden controls without pausing', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen), findsNothing);
      fakePlatform.pausedIds.clear();
      final rect = tester.getRect(find.byType(VideoPlayer));
      await tester.tapAt(rect.bottomCenter - const Offset(0, 10));
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(fakePlatform.pausedIds, isEmpty);
      fakePlatform.pausedIds.clear();
      await tester.tapAt(rect.center);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('bottom-zone tap never pauses while controls are shown', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);
      fakePlatform.pausedIds.clear();
      final rect = tester.getRect(find.byType(VideoPlayer));
      final inMargin = rect.bottomCenter -
          Offset(
            0,
            RssSpacing.lg + 56 + RssSpacing.xs +
                VideoSpeedSurface.bottomTapMargin / 2,
          );
      await tester.tapAt(inMargin);
      await tester.pump();
      expect(fakePlatform.pausedIds, isEmpty);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);
      await tester.tapAt(rect.center);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('touch tap toggles playback and reveals hidden controls', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(find.byIcon(Icons.screen_rotation), findsNothing);
      fakePlatform.pausedIds.clear();
      await tester.tap(find.byType(VideoPlayer));
      await tester.pump();
      expect(find.byIcon(Icons.screen_rotation), findsOneWidget);
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.tap(find.byType(VideoPlayer));
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('surface tap pauses at once, no double-tap wait', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final rect = tester.getRect(find.byType(VideoPlayer));
      final off = rect.centerLeft + Offset(rect.width * 0.15, 0);
      fakePlatform.pausedIds.clear();
      await tester.tapAt(off);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('double tap off center opens fullscreen and undoes the tap', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final rect = tester.getRect(find.byType(VideoPlayer));
      final off = rect.centerLeft + Offset(rect.width * 0.15, 0);
      fakePlatform.pausedIds.clear();
      await tester.tapAt(off);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(off);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(_FakeVideoWindowTransport.current!.opened, hasLength(1));
      videoWindowHost.reset();
      await tester.pump(const Duration(milliseconds: 200));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('center taps stay single-only, two taps toggle twice', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final center = tester.getRect(find.byType(VideoPlayer)).center;
      fakePlatform.pausedIds.clear();
      await tester.tapAt(center);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(center);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(_FakeVideoWindowTransport.current, isNull);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('touch uses rotate overlay instead of fullscreen page', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen), findsNothing);
      expect(find.byIcon(Icons.screen_rotation), findsOneWidget);
      await tester.tap(find.byIcon(Icons.screen_rotation));
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoLandscapeOverlay), findsOneWidget);
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(find.byType(RotatedBox), findsOneWidget);
      expect(fakePlatform.createdSources, hasLength(1));
      await tester.tap(
        find.descendant(
          of: find.byType(VideoLandscapeOverlay),
          matching: find.byIcon(Icons.close),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoLandscapeOverlay), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('double-tap toggles landscape overlay on touch', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoLandscapeOverlay), findsNothing);
      final rect = tester.getRect(find.byType(VideoPlayer));
      final off = rect.centerLeft + Offset(rect.width * 0.15, 0);
      await tester.tapAt(off);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(off);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(VideoLandscapeOverlay), findsOneWidget);
      expect(find.byType(VideoViewerPage), findsNothing);
      final overlayRect = tester.getRect(
        find.descendant(
          of: find.byType(VideoLandscapeOverlay),
          matching: find.byType(VideoPlayer),
        ),
      );
      final overlayOff =
          overlayRect.centerLeft + Offset(overlayRect.width * 0.15, 0);
      await tester.tapAt(overlayOff);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(overlayOff);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(VideoLandscapeOverlay), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('desktop double-click toggles the fullscreen window', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      final rect = tester.getRect(find.byType(VideoPlayer));
      final off = rect.centerLeft + Offset(rect.width * 0.15, 0);
      await tester.tapAt(off);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(off);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(videoWindowHost.isOpen, isTrue);
      final transport = _FakeVideoWindowTransport.current!;
      expect(transport.opened, hasLength(1));
      final nav = Navigator.of(tester.element(find.byType(ReaderPane)));
      unawaited(
        nav.push<void>(
          MaterialPageRoute(
            builder: (_) => VideoWindowApp(
              arguments: transport.opened.last,
              store: store,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      videoCacheOverride = _FakeVideoCache();
      _FakeVideoWindowSelf.current!.onCloseRoute = () async {
    nav.pop();
  };
      final page = find.byType(VideoViewerPage);
      expect(page, findsOneWidget);
      final pageRect = tester.getRect(
        find.descendant(of: page, matching: find.byType(VideoPlayer)),
      );
      final pageOff = pageRect.centerLeft + Offset(pageRect.width * 0.15, 0);
      await tester.tapAt(pageOff);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(pageOff);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(VideoViewerPage), findsNothing);
      expect(videoWindowHost.isOpen, isFalse);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('landscape overlay bars respect rotated safe area and corners', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(393, 851);
      tester.view.devicePixelRatio = 1.0;
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 20);
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 20);
      addTearDown(tester.view.reset);
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
        title: '很长很长的视频标题' * 12,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.screen_rotation));
      await tester.pump();
      await tester.pump();
      final overlay = find.byType(VideoLandscapeOverlay);
      Rect rectOf(IconData icon) => tester.getRect(
        find.descendant(of: overlay, matching: find.byIcon(icon)).first,
      );
      final close = rectOf(Icons.close);
      final exit = rectOf(Icons.screen_rotation);
      final play = rectOf(Icons.pause);
      final volume = rectOf(Icons.volume_up);
      expect(close.top, greaterThanOrEqualTo(44));
      expect(play.top, greaterThanOrEqualTo(44));
      expect(exit.bottom, lessThanOrEqualTo(851 - 20));
      expect(volume.bottom, lessThanOrEqualTo(851 - 20));
      expect(close.top, closeTo(play.top, 0.01));
      final volumeGroup = tester.getRect(
        find.descendant(of: overlay, matching: find.byType(RssVideoVolume)),
      );
      expect(exit.bottom, closeTo(volumeGroup.bottom, 0.01));
      expect(exit.left, closeTo(close.left, 0.01));
      expect(volume.left, closeTo(play.left, 0.01));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(overlay, findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('fullscreen bar gap tap does not toggle playback', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await _openVideoWindowSurface(tester, store);
      final page = find.byType(VideoViewerPage);
      final timeText = find.descendant(
        of: page,
        matching: find.byWidgetPredicate(
          (w) => w is Text && (w.data ?? '').contains(' / '),
        ),
      );
      final progress = find.descendant(
        of: page,
        matching: find.byType(RssVideoProgress),
      );
      final gapX =
          (tester.getRect(timeText).right + tester.getRect(progress).left) / 2;
      final gapY = tester.getRect(progress).center.dy;
      fakePlatform.pausedIds.clear();
      await tester.tapAt(Offset(gapX, gapY));
      await tester.pump();
      expect(fakePlatform.pausedIds, isEmpty);
      expect(
        find.descendant(of: page, matching: find.byIcon(Icons.pause)),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('video stays within article column and resize persists', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final before = tester.getSize(find.byType(VideoPlayer));
      expect(before.width, closeTo(720 * 16 / 9, 1));
      final block = tester.getRect(find.byType(VideoBlock));
      expect(block.center.dx, closeTo(720, 1));
      await tester.dragFrom(
        Offset(block.right - 4, block.center.dy),
        const Offset(-300, 0),
      );
      await tester.pump();
      await tester.pump();
      const key = 'weibo:Ru4TwcDrj';
      expect(store.videoWidths[key], isNotNull);
      final raw = await store.db.readSetting(AppStore.videoWidthsKey);
      expect(raw, contains(key));
      final after = tester.getSize(find.byType(VideoPlayer));
      expect(after.width, lessThan(before.width));
      final shrunk = tester.getRect(find.byType(VideoBlock));
      await tester.dragFrom(
        Offset(shrunk.right - 4, shrunk.center.dy),
        const Offset(600, 0),
      );
      await tester.pump();
      await tester.pump();
      final grown = tester.getSize(find.byType(VideoPlayer));
      expect(grown.width, closeTo(720 * 16 / 9, 1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('portrait video fits height cap inline', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.size = const Size(720, 1280);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final box = tester.getSize(find.byType(VideoPlayer));
      expect(box.height, closeTo(480, 1));
      expect(box.width, closeTo(270, 1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('poster decode width stays stable while the aspect tween runs', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.size = const Size(720, 1280);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final posterFinder = find.descendant(
        of: find.byKey(const ValueKey('video-poster-layer')),
        matching: find.byType(RssFallbackImage),
      );
      final midWidth = tester.widget<RssFallbackImage>(posterFinder).cacheWidth;
      final midBox = tester.getSize(find.byType(VideoPlayer));
      await tester.pump(const Duration(milliseconds: 100));
      final laterWidth = tester.widget<RssFallbackImage>(posterFinder).cacheWidth;
      expect(laterWidth, midWidth);
      expect(midBox.width, greaterThan(271));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester.widget<RssFallbackImage>(posterFinder).cacheWidth,
        midWidth,
      );
      expect(tester.getSize(find.byType(VideoPlayer)).width, closeTo(270, 1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('paused fullscreen shows central play and controls', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.tapAt(tester.getCenter(find.byType(VideoPlayer)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      fakePlatform.playedIds.clear();
      await _openVideoWindowSurface(tester, store);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      final inPage = find.descendant(
        of: find.byType(VideoViewerPage),
        matching: find.byIcon(Icons.play_arrow),
      );
      expect(inPage, findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byType(VideoViewerPage),
          matching: find.byIcon(Icons.close),
        ),
        findsNothing,
      );
      await tester.tap(inPage.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(fakePlatform.playedIds, isNotEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('quality switch keeps position and playing state', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      await session.controller!.seekTo(const Duration(seconds: 5));
      await session.switchQuality(480);
      expect(fakePlatform.createdSources, hasLength(2));
      expect(
        fakePlatform.createdSources.last,
        'https://f.video.weibocdn.com/freshhd.mp4',
      );
      expect(session.controller!.value.position, const Duration(seconds: 5));
      expect(session.stream!.quality, 480);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('fullscreen handoff syncs to the sent position while hidden', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      fakePlatform.autoProgress.add(1);
      await session.controller!.seekTo(const Duration(seconds: 5));
      fakePlatform.seeks.clear();
      unawaited(session.playFromHandoff(const Duration(seconds: 6)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(fakePlatform.seeks.last, (1, const Duration(seconds: 6)));
      expect(
        session.controller!.value.position,
        greaterThanOrEqualTo(const Duration(seconds: 6)),
      );
      unawaited(session.playFromHandoff(const Duration(seconds: 30)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(fakePlatform.seeks.last, (1, const Duration(seconds: 30)));
      expect(fakePlatform.volumes.last.$2, 0.0);
      unawaited(session.unmuteHandoff());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(fakePlatform.volumes.last.$2, 1.0);
      session.release();
      await tester.pump(const Duration(milliseconds: 150));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('seek framedrop tuning applies to every new controller', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final tuned = <VideoPlayerController>[];
      videoSeekTuneOverride = (c) async => tuned.add(c);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      expect(tuned, [session.controller]);
      final first = session.controller;
      await session.switchQuality(480);
      expect(tuned, hasLength(2));
      expect(tuned.last, session.controller);
      expect(tuned.last, isNot(same(first)));
      videoSeekTuneOverride = null;
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('quality switch during buffering stall keeps playing', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
      );
      await session.boot();
      await session.controller!.seekTo(const Duration(seconds: 5));
      fakePlatform.stall(1);
      await tester.pump();
      expect(session.controller!.value.isPlaying, false);
      await session.switchQuality(480);
      expect(session.controller!.value.isPlaying, true);
      expect(fakePlatform.playedIds, contains(2));
      expect(session.controller!.value.position, const Duration(seconds: 5));
      session.togglePlay();
      await tester.pump();
      await session.switchQuality(720);
      expect(session.controller!.value.isPlaying, false);
      expect(fakePlatform.playedIds, isNot(contains(3)));
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('boot and quality switch apply remembered source volume', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(0.3, feedServerId: 7);
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
        volumeFeedId: 7,
      );
      await session.boot();
      expect(fakePlatform.volumes, contains((1, 0.3)));
      await session.switchQuality(480);
      expect(fakePlatform.volumes, contains((2, 0.3)));
      session.setVolume(0);
      expect(store.videoVolume, 0);
      expect(fakePlatform.volumes.last, (2, 0.0));
      expect(store.feedVolume(7), 0.3);
      session.setVolume(0.3);
      expect(fakePlatform.volumes.last, (2, 0.3));
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('author volume applies on boot and survives restart', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(0.3, author: 'A');
      await store.setVideoVolume(1.0);
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(store, ref, volumeAuthor: 'A');
      await session.boot();
      await tester.pump();
      expect(fakePlatform.volumes, contains((1, 0.3)));
      expect(store.videoVolume, 0.3);
      expect(videoVolumeNotifier.value, 0.3);
      await session.switchQuality(480);
      expect(fakePlatform.volumes, contains((2, 0.3)));
      final store2 = AppStore(
        store.db,
        httpClient: MockClient((req) async => _json(_weiboOk)),
      );
      await store2.init();
      expect(store2.authorVolume('A'), 0.3);
      store2.dispose();
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('volume records per author, zero and empty author do not', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(store, ref, volumeAuthor: 'A');
      await session.boot();
      expect(fakePlatform.volumes, contains((1, 1.0)));
      expect(store.authorVolumes, isEmpty);
      session.setVolume(0.6);
      await tester.pump();
      expect(store.authorVolume('A'), 0.6);
      expect(store.authorVolumesAt['A'], isNotNull);
      session.setVolume(0);
      await tester.pump();
      expect(store.videoVolume, 0);
      expect(store.authorVolume('A'), 0.6);
      session.release();
      final anon = VideoSession(store, ref);
      await anon.boot();
      anon.setVolume(0.2);
      await tester.pump();
      expect(store.authorVolumes.keys, ['A']);
      expect(store.videoVolume, 0.2);
      anon.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('unremembered source boots at 100% after another was boosted', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(1.5, author: 'A');
      expect(store.videoVolume, 1.5);
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        ref,
        volumeAuthor: 'B',
        volumeFeedId: 7,
      );
      await session.boot();
      await tester.pump();
      expect(fakePlatform.volumes, contains((1, 1.0)));
      expect(store.videoVolume, 1.0);
      expect(videoVolumeNotifier.value, 1.0);
      expect(store.authorVolume('B'), isNull);
      expect(store.feedVolume(7), isNull);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('author-less source remembers volume per feed', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final gains = <double>[];
      videoGainApplierOverride = (c, gain) async => gains.add(gain);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(store, ref, volumeFeedId: 7);
      await session.boot();
      expect(gains.last, 1.0);
      session.setVolume(1.4);
      await tester.pump();
      expect(gains.last, 1.4);
      expect(store.feedVolume(7), 1.4);
      expect(store.feedVolumesAt['7'], isNotNull);
      expect(store.authorVolumes, isEmpty);
      session.setVolume(0);
      await tester.pump();
      expect(store.videoVolume, 0);
      expect(store.feedVolume(7), 1.4);
      session.release();

      final store2 = AppStore(
        store.db,
        httpClient: MockClient((req) async => _json(_weiboOk)),
      );
      await store2.init();
      expect(store2.feedVolume(7), 1.4);
      store2.dispose();

      final again = VideoSession(store, ref, volumeFeedId: 7);
      await again.boot();
      expect(gains.last, 1.4);
      again.release();
      final otherFeed = VideoSession(store, ref, volumeFeedId: 8);
      await otherFeed.boot();
      expect(gains.last, 1.0);
      otherFeed.release();
      videoGainApplierOverride = null;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('author record wins over feed record, adjust writes author', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final gains = <double>[];
      videoGainApplierOverride = (c, gain) async => gains.add(gain);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(1.2, feedServerId: 7);
      await store.setVideoVolume(1.5, author: 'A');
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(
        store,
        ref,
        volumeAuthor: 'A',
        volumeFeedId: 7,
      );
      await session.boot();
      expect(gains.last, 1.5);
      session.setVolume(1.4);
      await tester.pump();
      expect(store.authorVolume('A'), 1.4);
      expect(store.feedVolume(7), 1.2);
      session.release();
      videoGainApplierOverride = null;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preload keeps global volume, boot adopts author record', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(0.4, author: 'B');
      await store.setVideoVolume(1.0);
      const ref = RssVideoRef(
        provider: VideoProvider.weibo,
        id: 'Ru4TwcDrj',
        pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      final session = VideoSession(store, ref, volumeAuthor: 'B');
      await session.preload();
      expect(fakePlatform.volumes, contains((1, 0.4)));
      expect(store.videoVolume, 1.0);
      expect(videoVolumeNotifier.value, 1.0);
      session.togglePlay();
      await tester.pump();
      expect(store.videoVolume, 0.4);
      expect(videoVolumeNotifier.value, 0.4);
      expect(fakePlatform.playedIds, contains(1));
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('volume icon opens vertical panel, drag persists across restart', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(0.4, feedServerId: 7);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.volume_down), findsOneWidget);
      expect(fakePlatform.volumes, contains((1, 0.4)));
      expect(find.byType(Slider), findsNothing);

      await tester.tap(find.byIcon(Icons.volume_down));
      await tester.pump();
      expect(find.byKey(const Key('rss-video-volume-panel')), findsOneWidget);
      final rect = tester.getRect(find.byType(Slider));
      expect(rect.height, greaterThan(rect.width));
      final down = await tester.startGesture(rect.center);
      await down.moveBy(const Offset(0, 40));
      await tester.pump();
      await down.moveBy(const Offset(0, 200));
      await tester.pump();
      await down.up();
      await tester.pump();
      expect(store.videoVolume, 0);
      expect(videoVolumeNotifier.value, 0);
      expect(find.byIcon(Icons.volume_off), findsOneWidget);
      expect(fakePlatform.volumes.last, (1, 0.0));
      expect(await store.db.readSetting(AppStore.videoVolumeKey), '0.0');

      final store2 = AppStore(
        store.db,
        httpClient: MockClient((req) async => _json(_weiboOk)),
      );
      await store2.init();
      expect(store2.videoVolume, 0);
      store2.dispose();

      await tester.dragFrom(rect.center, Offset(0, -rect.height * 0.2));
      await tester.pump();
      expect(store.videoVolume, greaterThan(0));
      expect(fakePlatform.volumes.last.$1, 1);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('volume panel slider drags and persists level', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(Slider), findsNothing);
      await tester.tap(find.byIcon(Icons.volume_up));
      await tester.pump();
      expect(find.byType(Slider), findsOneWidget);

      final rect = tester.getRect(find.byType(Slider));
      await tester.dragFrom(rect.center, Offset(0, rect.height * 0.2));
      await tester.pump();
      final v = store.videoVolume;
      expect(v, greaterThan(0.05));
      expect(v, lessThan(1.0));
      expect(fakePlatform.volumes.last.$1, 1);
      expect(fakePlatform.volumes.last.$2, moreOrLessEquals(v));
      expect(await store.db.readSetting(AppStore.videoVolumeKey), '$v');
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('volume icon and panel slider show hand cursor', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(Slider), findsNothing);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.volume_up)));
      await tester.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.click,
      );

      await tester.tap(find.byIcon(Icons.volume_up));
      await tester.pump();
      await mouse.moveTo(tester.getCenter(find.byType(Slider)));
      await tester.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.click,
      );

      await tester.tapAt(const Offset(1, 1));
      await tester.pump();
      expect(find.byType(Slider), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('fullscreen volume panel adjusts shared session', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await _openVideoWindowSurface(tester, store);
      expect(find.byType(VideoViewerPage), findsOneWidget);
      final fsVolume = find.descendant(
        of: find.byType(VideoViewerPage),
        matching: find.byIcon(Icons.volume_up),
      );
      expect(fsVolume, findsOneWidget);
      await tester.tap(fsVolume);
      await tester.pump();
      expect(find.byKey(const Key('rss-video-volume-panel')), findsOneWidget);
      final rect = tester.getRect(find.byType(Slider));
      final down = await tester.startGesture(rect.center);
      await down.moveBy(const Offset(0, 40));
      await tester.pump();
      await down.moveBy(const Offset(0, 200));
      await tester.pump();
      await down.up();
      await tester.pump();
      expect(store.videoVolume, 0);
      expect(fakePlatform.volumes.last, (2, 0.0));
      expect(
        find.descendant(
          of: find.byType(VideoViewerPage),
          matching: find.byIcon(Icons.volume_off),
        ),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byType(VideoViewerPage), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('slider boosts past 100% and survives restart', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final gains = <double>[];
      videoGainApplierOverride = (c, gain) async => gains.add(gain);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(Slider), findsNothing);
      await tester.tap(find.byIcon(Icons.volume_up));
      await tester.pump();
      expect(find.text('100%'), findsOneWidget);

      final panelRect = tester.getRect(
        find.byKey(const Key('rss-video-volume-panel')),
      );
      final btnRect = tester.getRect(find.byIcon(Icons.volume_up));
      expect(panelRect.top, greaterThanOrEqualTo(0));
      expect(panelRect.bottom, lessThanOrEqualTo(600));
      expect(panelRect.left, greaterThanOrEqualTo(0));
      expect(panelRect.right, lessThanOrEqualTo(800));
      expect(
        panelRect.bottom <= btnRect.top || panelRect.top >= btnRect.bottom,
        isTrue,
      );

      final rect = tester.getRect(find.byType(Slider));
      final up = await tester.startGesture(rect.center);
      await up.moveBy(const Offset(0, -40));
      await tester.pump();
      await up.moveBy(const Offset(0, -200));
      await tester.pump();
      await up.up();
      await tester.pump();
      expect(store.videoVolume, videoVolumeMax);
      expect(gains.last, videoVolumeMax);
      expect(find.text('150%'), findsOneWidget);
      expect(
        await store.db.readSetting(AppStore.videoVolumeKey),
        '$videoVolumeMax',
      );

      final store2 = AppStore(
        store.db,
        httpClient: MockClient((req) async => _json(_weiboOk)),
      );
      await store2.init();
      expect(store2.videoVolume, videoVolumeMax);
      store2.dispose();
      expect(gains.last, videoVolumeMax);
      videoGainApplierOverride = null;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('boot and quality switch apply boosted volume', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final gains = <double>[];
      videoGainApplierOverride = (c, gain) async => gains.add(gain);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(1.5, feedServerId: 7);
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
        volumeFeedId: 7,
      );
      await session.boot();
      expect(gains, [1.5]);
      await session.switchQuality(480);
      expect(gains.last, 1.5);
      videoGainApplierOverride = null;
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('gain caps at 100% when kernel exposes no media_kit player', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await store.setVideoVolume(1.5, feedServerId: 7);
      final session = VideoSession(
        store,
        const RssVideoRef(
          provider: VideoProvider.weibo,
          id: 'Ru4TwcDrj',
          pageUrl: 'https://weibo.com/1835110811/Ru4TwcDrj',
        ),
        volumeFeedId: 7,
      );
      await session.boot();
      expect(store.videoVolume, 1.5);
      expect(fakePlatform.volumes.last.$2, 1.0);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('progress bar keeps moving after quality switch', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();

      final played = find.byKey(const Key('rss-video-progress-played'));
      double playedWidth() => tester.getSize(played).width;

      fakePlatform.positions[1] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      final before = playedWidth();
      fakePlatform.positions[1] = const Duration(seconds: 4);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      expect(playedWidth(), greaterThan(before));

      await tester.tap(find.byIcon(Icons.hd_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('480p'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));

      fakePlatform.positions[2] = const Duration(seconds: 6);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      final afterSwitch = playedWidth();
      fakePlatform.positions[2] = const Duration(seconds: 8);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      expect(playedWidth(), greaterThan(afterSwitch));

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('fullscreen progress bar keeps moving after quality switch', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await _openVideoWindowSurface(tester, store);
      expect(find.byType(VideoViewerPage), findsOneWidget);

      final inPage = find.byType(VideoViewerPage);
      final played = find.descendant(
        of: inPage,
        matching: find.byKey(const Key('rss-video-progress-played')),
      );
      double playedWidth() => tester.getSize(played).width;

      fakePlatform.positions[2] = const Duration(seconds: 2);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      final before = playedWidth();
      fakePlatform.positions[2] = const Duration(seconds: 4);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      expect(playedWidth(), greaterThan(before));

      await tester.tap(
        find.descendant(of: inPage, matching: find.byIcon(Icons.hd_outlined)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('480p'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(3));
      expect(find.byType(VideoViewerPage), findsOneWidget);

      fakePlatform.positions[3] = const Duration(seconds: 6);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      final afterSwitch = playedWidth();
      fakePlatform.positions[3] = const Duration(seconds: 8);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      expect(playedWidth(), greaterThan(afterSwitch));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    test('dedupeVideoQualities collapses same-resolution tiers', () {
      const tiers = [
        VideoQuality(id: 112, label: '高清 1080P+'),
        VideoQuality(id: 80, label: '高清 1080P'),
        VideoQuality(id: 74, label: '高清 720P60'),
        VideoQuality(id: 64, label: '高清 720P'),
        VideoQuality(id: 32, label: '清晰 480P'),
        VideoQuality(id: 16, label: '流畅 360P'),
      ];
      final onPlus = dedupeVideoQualities(tiers, 112);
      expect(onPlus.map((q) => q.id), [112, 74, 32, 16]);
      expect(onPlus.map((q) => q.label), [
        '高清 1080P',
        '高清 720P',
        '清晰 480P',
        '流畅 360P',
      ]);
      final onPlain = dedupeVideoQualities(tiers, 80);
      expect(onPlain.map((q) => q.id), [80, 74, 32, 16]);
      final on720 = dedupeVideoQualities(tiers, 64);
      expect(on720.map((q) => q.id), [112, 64, 32, 16]);
    });

    test('plainVideoQualityLabel keeps 360P intact', () {
      expect(plainVideoQualityLabel('流畅 360P'), '流畅 360P');
      expect(plainVideoQualityLabel('高清 1080P+'), '高清 1080P');
      expect(plainVideoQualityLabel('高清 1080P60'), '高清 1080P');
      expect(plainVideoQualityLabel('高清 1080P 高码率'), '高清 1080P');
    });

    test('bilibili resolver sends cookie and exposes qualities', () async {
      final seen = <String, Map<String, String>>{};
      final client = MockClient((req) async {
        seen[req.url.path] = req.headers;
        if (req.url.path.contains('view')) {
          return _json({'code': 0, 'data': {'cid': 7}});
        }
        return _json({
          'code': 0,
          'data': {
            'quality': 80,
            'accept_quality': [80, 64],
            'accept_description': ['高清 1080P', '高清 720P'],
            'durl': [
              {'url': 'https://cn-gddg.bilivideo.com/stream.mp4'},
            ],
          },
        });
      });
      final stream = await VideoResolver(client).resolve(
        const RssVideoRef(
          provider: VideoProvider.bilibili,
          id: 'BV1vJkez1Eec',
          pageUrl: 'https://www.bilibili.com/video/BV1vJkez1Eec',
        ),
        quality: 80,
        biliCookie: 'SESS-ABC',
      );
      final playHeaders = seen.entries
          .firstWhere((e) => e.key.contains('playurl'))
          .value;
      expect(playHeaders['Cookie'], contains('SESSDATA=SESS-ABC'));
      expect(stream.qualities.map((q) => q.id), [80, 64]);
      expect(stream.quality, 80);
    });

    test('bilibili logged-in resolves dash into local mpd manifest', () async {
      final seen = <Uri>[];
      final stream = await VideoResolver(_biliDashClient(seen: seen)).resolve(
        _biliRef,
        biliCookie: 'ck',
      );
      final play = seen.firstWhere((u) => u.path.contains('playurl'));
      expect(play.queryParameters['fnval'], '16');
      expect(play.queryParameters['fourk'], '1');
      expect(play.queryParameters.containsKey('platform'), isFalse);
      expect(stream.quality, 112);
      expect(stream.qualities.map((q) => q.id), [112]);
      expect(stream.qualities.first.label, '高清 1080P');
      expect(stream.url, startsWith('file://'));
      expect(stream.url, endsWith('.mp4'));
      expect(stream.headers, isEmpty);
      final path = stream.manifestPath!;
      addTearDown(() {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      });
      final mpd = File(path).readAsStringSync();
      expect(mpd, contains('avc1.640033'));
      expect(mpd, isNot(contains('hev1')));
      expect(mpd, isNot(contains('cdn.example')));
      final baseUrls = RegExp(
        r'<BaseURL>(.*?)</BaseURL>',
      ).allMatches(mpd).map((m) => m.group(1)!).toList();
      expect(baseUrls, hasLength(2));
      for (final u in baseUrls) {
        expect(u, startsWith('http://127.0.0.1:'));
      }
      expect(biliRelay.debugRegistered(baseUrls[0]), [
        'https://cdn.example/v112avc.m4s?e=1&upsig=b',
        'https://cdn.example/v112avc-backup.m4s?e=1&upsig=b2',
      ]);
      expect(biliRelay.debugRegistered(baseUrls[1]), [
        'https://cdn.example/a192.m4s?e=1&upsig=e',
      ]);
      expect(mpd, contains('indexRange="1082-1629"'));
      expect(mpd, contains('Initialization range="0-1081"'));
      expect(mpd, contains('mediaPresentationDuration="PT212.393S"'));
      expect(mpd, contains('id="30280"'));
    });

    test('bilibili dash quality param picks requested tier', () async {
      final stream = await VideoResolver(_biliDashClient()).resolve(
        _biliRef,
        quality: 80,
        biliCookie: 'ck',
      );
      expect(stream.quality, 80);
      final path = stream.manifestPath!;
      expect(path, contains('_80_'));
      addTearDown(() {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      });
      final mpd = File(path).readAsStringSync();
      final baseUrls = RegExp(
        r'<BaseURL>(.*?)</BaseURL>',
      ).allMatches(mpd).map((m) => m.group(1)!).toList();
      expect(biliRelay.debugRegistered(baseUrls[0])!.first, contains('v80.m4s'));
      expect(mpd, contains('avc1.640032'));
      expect(mpd, isNot(contains('v112')));
    });

    test('bilibili dash absent falls back to html5', () async {
      final seen = <Uri>[];
      final stream = await VideoResolver(
        _biliDashClient(dash: false, seen: seen),
      ).resolve(_biliRef, biliCookie: 'ck');
      final plays = seen.where((u) => u.path.contains('playurl')).toList();
      expect(plays, hasLength(2));
      expect(plays[0].queryParameters['fnval'], '16');
      expect(plays[1].queryParameters['platform'], 'html5');
      expect(stream.url, 'https://cdn.example/fallback.mp4');
      expect(stream.manifestPath, isNull);
    });

    test('bilibili dash api error falls back to html5', () async {
      final client = MockClient((req) async {
        if (req.url.path.contains('/view')) {
          return _json({
            'code': 0,
            'data': {'cid': 999, 'bvid': 'BV1vJkez1Eec', 'aid': 117},
          });
        }
        if (req.url.queryParameters['fnval'] == '16') {
          return _json({'code': -412, 'message': '风控'});
        }
        return _json({
          'code': 0,
          'data': {
            'quality': 64,
            'durl': [
              {'url': 'https://cdn.example/fallback.mp4'},
            ],
          },
        });
      });
      final stream = await VideoResolver(client).resolve(
        _biliRef,
        biliCookie: 'ck',
      );
      expect(stream.url, 'https://cdn.example/fallback.mp4');
      expect(stream.manifestPath, isNull);
    });

    test('bilibili pgc guest resolves preview via ep_id', () async {
      final seen = <Uri>[];
      final resolver = VideoResolver(MockClient((req) async {
        seen.add(req.url);
        if (req.url.path.contains('/view')) {
          return _json({
            'code': 0,
            'data': {
              'cid': 44490688033,
              'bvid': 'BV1Fdm2zMECq',
              'redirect_url':
                  'https://www.bilibili.com/bangumi/play/ep8960998?theme=movie',
            },
          });
        }
        return _json({
          'code': 0,
          'result': {
            'is_preview': 1,
            'quality': 32,
            'timelength': 33000,
            'accept_quality': [80, 64, 32, 16],
            'accept_description': ['高清 1080P', '高清 720P', '清晰 480P', '流畅 360P'],
            'durl': [
              {'url': 'https://upos.example/preview.mp4', 'size': 18785389},
            ],
          },
        });
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.bilibili,
          id: 'BV1Fdm2zMECq',
          pageUrl: 'https://www.bilibili.com/video/BV1Fdm2zMECq',
        ),
      );
      expect(stream.url, 'https://upos.example/preview.mp4');
      expect(stream.quality, 32);
      final play = seen.firstWhere((u) => u.path.contains('playurl'));
      expect(play.host, 'api.bilibili.com');
      expect(play.path, '/pgc/player/web/playurl');
      expect(play.queryParameters['ep_id'], '8960998');
      expect(play.queryParameters['fnval'], '1');
      expect(stream.cache!.sizeBytes, 18785389);
    });

    test('bilibili pgc login resolves dash via ep_id', () async {
      final seen = <Uri>[];
      final resolver = VideoResolver(MockClient((req) async {
        seen.add(req.url);
        if (req.url.path.contains('/view')) {
          return _json({
            'code': 0,
            'data': {
              'cid': 999,
              'bvid': 'BV1Fdm2zMECq',
              'redirect_url': 'https://www.bilibili.com/bangumi/play/ep8960998',
            },
          });
        }
        return _json({
          'code': 0,
          'result': _biliDashPayload()['data'],
        });
      }));
      final stream = await resolver.resolve(
        const RssVideoRef(
          provider: VideoProvider.bilibili,
          id: 'BV1Fdm2zMECq',
          pageUrl: 'https://www.bilibili.com/video/BV1Fdm2zMECq',
        ),
        biliCookie: 'ck',
      );
      expect(stream.url, startsWith('file://'));
      expect(stream.quality, 112);
      final play = seen.firstWhere((u) => u.path.contains('playurl'));
      expect(play.path, '/pgc/player/web/playurl');
      expect(play.queryParameters['ep_id'], '8960998');
      expect(play.queryParameters['fnval'], '16');
      addTearDown(() {
        final f = File(stream.manifestPath!);
        if (f.existsSync()) f.deleteSync();
      });
    });

    testWidgets('preload initializes a visible video without playing it', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(store.videoPreload, isTrue);
      expect(store.videoPreloadLimit, 2);
      expect(store.videoPreloadCellular, isFalse);
      expect(store.videoPrefetch, isTrue);
      expect(store.imagePrefetch, isTrue);
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(
        fakePlatform.createdSources,
        contains('https://f.video.weibocdn.com/fresh720.mp4'),
      );
      expect(fakePlatform.playedIds, isEmpty);
      final cache = videoCacheOverride as _FakeVideoCache;
      expect(cache.enqueued.single.videoKey, 'weibo:Ru4TwcDrj');
      expect(cache.enqueued.single.parts.single.urls, [
        'https://f.video.weibocdn.com/fresh720.mp4',
      ]);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('tapping a preloaded video plays it without a second resolve', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(fakePlatform.createdSources, hasLength(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preload off keeps the poster until the card is tapped', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      expect(find.byType(VideoPlayer), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      expect((videoCacheOverride as _FakeVideoCache).enqueued, isEmpty);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('wifi-only skips visible preload on cellular, tap still plays', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      (videoCacheOverride as _FakeVideoCache).lastMetered = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      expect((videoCacheOverride as _FakeVideoCache).enqueued, isEmpty);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay warms the decoder on cellular even wifi-only preload', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final para = '<p>${'字' * 120}</p>';
      final longHtml = '${para * 30}$_weiboHtml';
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        longHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      store.videoAutoplay = true;
      (videoCacheOverride as _FakeVideoCache).lastMetered = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      final top = tester.getRect(find.byType(RssFallbackImage).first).top;
      await tester.drag(
        find.byType(Scrollable).last,
        Offset(0, -(top - 560)),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preload plays the cached file when the whole video is local', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final cache = videoCacheOverride as _FakeVideoCache;
      cache.hits['weibo:Ru4TwcDrj:720'] = VideoCacheHit(
        url: Uri.file('/tmp/rss_cached_video.mp4').toString(),
        quality: 720,
        qualities: const [VideoCacheQuality(id: 720, label: '720p')],
      );
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources.single,
        Uri.file('/tmp/rss_cached_video.mp4').toString(),
      );
      expect(cache.enqueued, isEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preload failure stays silent and a manual tap still plays', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var failing = true;
      final store = await seedStore(
        MockClient(
          (req) async => failing
              ? http.Response('', 500)
              : _json(_weiboOk),
        ),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(VideoPlayer), findsNothing);
      expect(find.text('视频加载失败'), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      failing = false;
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preload never exceeds the concurrency limit', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClearBiliCoverCache();
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final gates = <Completer<void>>[];
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.path.contains('/view')) {
            final gate = Completer<void>();
            gates.add(gate);
            await gate.future;
            return _json({
              'code': 0,
              'data': {'cid': 999, 'bvid': 'BV1vJkez1Eec', 'aid': 117},
            });
          }
          return _json({
            'code': 0,
            'data': {
              'quality': 64,
              'durl': [
                {'url': 'https://cdn.example/fallback.mp4'},
              ],
            },
          });
        }),
        '<iframe src="https://player.bilibili.com/player.html?bvid=BV1"></iframe>'
        '<img src="https://example.com/c1.jpg"/>'
        '<p>隔开两个视频</p>'
        '<iframe src="https://player.bilibili.com/player.html?bvid=BV2"></iframe>'
        '<img src="https://example.com/c2.jpg"/>',
        'https://example.com/post',
      );
      store.videoPreload = true;
      store.videoPreloadLimit = 1;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(gates, hasLength(1));
      expect(fakePlatform.createdSources, isEmpty);
      gates.first.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(gates, hasLength(2));
      gates.last.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
      debugClearBiliCoverCache();
    });

    testWidgets('autoplay plays the preloaded video with a single controller', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      store.videoAutoplay = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay on a preloaded video reflects the playing state', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      store.videoAutoplay = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('big video preload warms a paused controller without playing', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final cache = videoCacheOverride as _FakeVideoCache;
      cache.streamUrlOverride = (spec) => 'http://127.0.0.1:9/vc/big';
      final store = await seedStore(
        MockClient((req) async => _json(_weiboBigOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, ['http://127.0.0.1:9/vc/big']);
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(fakePlatform.playedIds, isEmpty);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('tapping a preloaded big video plays without a second resolve', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final cache = videoCacheOverride as _FakeVideoCache;
      cache.streamUrlOverride = (spec) => 'http://127.0.0.1:9/vc/big';
      final store = await seedStore(
        MockClient((req) async => _json(_weiboBigOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.playedIds, isEmpty);
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      expect(fakePlatform.createdSources, hasLength(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay plays a preloaded big video with a single controller', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final cache = videoCacheOverride as _FakeVideoCache;
      cache.streamUrlOverride = (spec) => 'http://127.0.0.1:9/vc/big';
      final store = await seedStore(
        MockClient((req) async => _json(_weiboBigOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      store.videoAutoplay = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('completed video shows a replay button that restarts from zero', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.complete(1);
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.replay), findsNWidgets(2));
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      await tester.tap(find.byIcon(Icons.replay).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(fakePlatform.seeks, contains((1, Duration.zero)));
      expect(fakePlatform.playedIds.last, 1);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('short video loops natively without a manual restart', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 15);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.loopCalls, contains((1, true)));
      final seeksBefore = fakePlatform.seeks.length;
      final playsBefore = fakePlatform.playedIds.length;
      fakePlatform.positions[1] = const Duration(seconds: 15);
      await tester.pump(const Duration(milliseconds: 120));
      fakePlatform.positions[1] = Duration.zero;
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 150));
      expect(fakePlatform.seeks.length, seeksBefore);
      expect(fakePlatform.playedIds.length, playsBefore);
      expect(find.byIcon(Icons.replay), findsNothing);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('looping video the player paused at eof still gets a watchdog play', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 12);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.loopCalls, contains((1, true)));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      fakePlatform.stall(1);
      fakePlatform.positions[1] = const Duration(seconds: 12);
      await tester.pump();
      fakePlatform.playedIds.clear();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('video just over the short limit keeps the replay button', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 16);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.loopCalls, contains((1, false)));
      fakePlatform.seeks.clear();
      fakePlatform.complete(1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(fakePlatform.seeks, isNot(contains((1, Duration.zero))));
      expect(find.byIcon(Icons.replay), findsWidgets);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('short loop switch off stops looping and applies again live', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 12);
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoShortLoop(false).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.loopCalls, contains((1, false)));
      fakePlatform.seeks.clear();
      fakePlatform.complete(1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(fakePlatform.seeks, isNot(contains((1, Duration.zero))));
      expect(find.byIcon(Icons.replay), findsWidgets);
      store.setVideoShortLoop(true).ignore();
      await tester.pump();
      expect(fakePlatform.loopCalls.last, (1, true));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('cold tap plays immediately even with an empty demuxer buffer', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      videoBufferedOverride = (_) async => 0.1;
      addTearDown(() => videoBufferedOverride = null);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.playedIds,
        contains(1),
        reason: 'play must not wait for the demuxer buffer to fill',
      );
      videoBufferedOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('horizontal drag on a single video scrubs progress', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      fakePlatform.seeks.clear();
      final surface = find.byType(VideoSpeedSurface);
      final gesture = await tester.startGesture(
        tester.getCenter(surface),
        kind: PointerDeviceKind.touch,
      );
      await gesture.moveBy(const Offset(60, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(140, 0));
      await tester.pump();
      expect(find.byKey(const Key('video-speed-badge')), findsOneWidget);
      expect(fakePlatform.seeks, isNotEmpty);
      await gesture.up();
      await tester.pump();
      expect(find.byKey(const Key('video-speed-badge')), findsNothing);
      final forward = fakePlatform.seeks.last.$2;
      fakePlatform.seeks.clear();
      final back = await tester.startGesture(
        tester.getCenter(surface),
        kind: PointerDeviceKind.touch,
      );
      await back.moveBy(const Offset(-60, 0));
      await tester.pump();
      await back.moveBy(const Offset(-60, 0));
      await tester.pump();
      expect(find.byKey(const Key('video-speed-badge')), findsOneWidget);
      await back.up();
      await tester.pump();
      expect(fakePlatform.seeks, isNotEmpty);
      expect(fakePlatform.seeks.last.$2 < forward, isTrue);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('autoplay plays immediately without a start buffer gate', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      videoBufferedOverride = (_) async => 0.1;
      addTearDown(() => videoBufferedOverride = null);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(
        fakePlatform.playedIds,
        contains(1),
        reason: 'autoplay must play as soon as the controller initializes, '
            'matching a manual tap',
      );
      expect(
        tester
            .widgetList<Icon>(find.byIcon(Icons.play_arrow))
            .where((i) => (i.size ?? 0) > 30),
        isEmpty,
        reason: 'no central play glyph once autoplay started',
      );
      videoBufferedOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('store notice never steals playback back after a claim', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      videoBufferedOverride = (_) async => 0.1;
      addTearDown(() => videoBufferedOverride = null);
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml<p>中间文字</p>$_weiboHtml',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(
        fakePlatform.playedIds,
        contains(1),
        reason: 'first autoplay start must not wait for a buffer gate',
      );
      await tester.drag(find.byType(ReaderPane), const Offset(0, -500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));
      expect(
        fakePlatform.pausedIds,
        contains(1),
        reason: 'the second video must claim playback away from the first',
      );
      expect(fakePlatform.playedIds, contains(2));
      fakePlatform.playedIds.clear();
      store.notifyListeners();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.playedIds,
        isNot(contains(1)),
        reason:
            'autoplayResume must not steal playback back '
            'after another video claimed it',
      );
      videoBufferedOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('underrun right after autoplay start resumes once buffer refills', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 20);
      VideoPlayerPlatform.instance = fakePlatform;
      var buffered = 0.1;
      videoBufferedOverride = (_) async => buffered;
      addTearDown(() => videoBufferedOverride = null);
      final store = await seedStore(
        MockClient((req) async => http.Response.bytes(
          [0, 0],
          206,
          headers: {'content-range': 'bytes 0-1/4000000'},
        )),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(
        fakePlatform.playedIds,
        contains(1),
        reason: 'autoplay must start immediately despite an empty buffer',
      );
      final playsBefore = fakePlatform.playedIds.length;
      fakePlatform.buffering(1, true);
      buffered = 3.0;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(
        fakePlatform.playedIds.length,
        greaterThan(playsBefore),
        reason: 'rebuffer self-heal must resume playback once the buffer refills',
      );
      fakePlatform.buffering(1, false);
      await tester.pump();
      videoBufferedOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('pausing during a rebuffer resume never restarts playback', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.duration = const Duration(seconds: 20);
      VideoPlayerPlatform.instance = fakePlatform;
      final probeEntered = Completer<void>();
      final probeGate = Completer<void>();
      videoBufferedOverride = (_) async {
        if (!probeEntered.isCompleted) probeEntered.complete();
        await probeGate.future;
        return 5.0;
      };
      addTearDown(() {
        videoBufferedOverride = null;
        if (!probeGate.isCompleted) probeGate.complete();
      });
      final store = await seedStore(
        MockClient((req) async => http.Response.bytes(
          [0, 0],
          206,
          headers: {'content-range': 'bytes 0-1/4000000'},
        )),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.buffering(1, true);
      await tester.pump();
      expect(probeEntered.isCompleted, isTrue);
      await tester.tap(find.byType(VideoSpeedSurface).first);
      await tester.pump();
      final playsBefore = fakePlatform.playedIds.length;
      probeGate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(
        fakePlatform.playedIds.length,
        playsBefore,
        reason: 'a user pause during a rebuffer probe must not be overridden by the resume',
      );
      fakePlatform.buffering(1, false);
      await tester.pump();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('late pause echo is healed by the intent watchdog', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.playedIds.clear();
      fakePlatform.stall(1);
      await tester.pump();
      expect(fakePlatform.playedIds, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(
        fakePlatform.playedIds,
        contains(1),
        reason: 'intent playing while mpv paused must re-assert play promptly',
      );
      expect(fakePlatform.createdSources.length, 1);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('late play echo after re-background is silenced to match the paused UI', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      void lock() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      }

      void unlock() {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }

      lock();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      VideoPlayerController? echoC;
      videoPlayOverride = (c) async {
        echoC = c;
        await Future.delayed(const Duration(milliseconds: 600));
        await c.play();
      };
      addTearDown(() => videoPlayOverride = null);
      unlock();
      await tester.pump();
      await tester.pump();
      lock();
      await tester.pump();
      fakePlatform.pausedIds.clear();
      await tester.pump(const Duration(milliseconds: 700));
      expect(echoC, isNotNull);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump();
      expect(
        echoC!.value.isPlaying,
        isFalse,
        reason: 'intent paused must silence a late play echo',
      );
      expect(fakePlatform.pausedIds, contains(1));
      videoPlayOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('native-only play echo is re-paused through the player probe', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.pausedIds.clear();
      fakePlatform.playedIds.clear();
      videoPlayingProbeOverride = (_) async => true;
      addTearDown(() => videoPlayingProbeOverride = null);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.pausedIds,
        contains(1),
        reason: 'mpv playing against a paused intent must re-assert pause',
      );
      expect(fakePlatform.playedIds, isNot(contains(1)));
      videoPlayingProbeOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('frozen position with stale playing flag re-asserts play then recovers', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      var buffered = 10.0;
      videoBufferedOverride = (_) async => buffered;
      addTearDown(() => videoBufferedOverride = null);
      fakePlatform.playedIds.clear();
      fakePlatform.freezeSilent(1);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
        buffered += 2;
      }
      expect(
        fakePlatform.playedIds,
        contains(1),
        reason: 'position frozen while value.isPlaying stale true must re-assert play',
      );
      expect(fakePlatform.createdSources.length, 1);
      for (var i = 0; i < 18; i++) {
        await tester.pump(const Duration(seconds: 1));
        buffered += 2;
      }
      expect(
        fakePlatform.createdSources.length,
        greaterThanOrEqualTo(2),
        reason: 'growing buffer must not exempt a frozen non-buffering video from recover',
      );
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('global space pauses and resumes without video focus', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        RssApp(
          store: store,
          prefs: DbUpdatePrefs(store.db),
          checkUpdates: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.tap(find.byKey(const Key('reader-copy-link')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      fakePlatform.pausedIds.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      fakePlatform.playedIds.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.tap(find.byType(TextField).first);
      await tester.pump();
      fakePlatform.pausedIds.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fakePlatform.pausedIds, isEmpty);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('opening fullscreen shows button spinner and dims the video', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final transport = _FakeVideoWindowTransport.current!;
      transport.holdPlay = true;
      expect(videoWindowHost.windowOpening.value, isTrue);
      expect(find.byKey(const Key('video-opening-dim')), findsOneWidget);
      expect(find.byIcon(Icons.fullscreen), findsNothing);
      await _sendVideoWindowMessage('ready', {});
      await _sendVideoWindowMessage('first-frame', {});
      await tester.pump();
      expect(transport.shows, 0);
      expect(videoWindowHost.windowOpening.value, isTrue);
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(videoWindowHost.windowOpening.value, isFalse);
      expect(find.byKey(const Key('video-opening-dim')), findsNothing);
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);
      transport.holdPlay = false;
      videoWindowHost.reset();
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('window boot ignores remembered progress and follows the handoff position', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      await store.rememberVideoProgress(
        'weibo:Ru4TwcDrj',
        positionMs: 300000,
        durationMs: 720000,
      );
      await _openVideoWindowSurface(tester, store);
      final childSeeks = fakePlatform.seeks
          .where((s) => s.$1 == 2)
          .map((s) => s.$2)
          .toList();
      expect(childSeeks, isNot(contains(const Duration(seconds: 300))));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 0,
        'playing': false,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      videoWindowHost.reset();
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('rendered-frame settle holds the window on a static position past the floor', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 5);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump();
      final argsJson = _FakeVideoWindowTransport.current!.opened.last;
      final nav = Navigator.of(tester.element(find.byType(ReaderPane)));
      unawaited(
        nav.push<void>(
          MaterialPageRoute(
            builder: (_) => VideoWindowApp(arguments: argsJson, store: store),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      _FakeVideoWindowSelf.current!.onCloseRoute = () async {
        nav.pop();
      };
      fakePlatform.autoProgress.removeAll([1, 2]);
      fakePlatform.freezeSilent(2);
      fakePlatform.positions[2] = const Duration(milliseconds: 5130);
      final transport = _FakeVideoWindowTransport.current!;
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(
        transport.shows,
        0,
        reason: 'a static position past the floor is not a rendered frame',
      );
      expect(videoWindowHost.windowOpening.value, isTrue);
      fakePlatform.autoProgress.add(2);
      fakePlatform.play(2);
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(transport.shows, greaterThanOrEqualTo(1));
      await _sendVideoWindowMessage('closed', {
        'positionMs': 5600,
        'playing': true,
        'ended': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 300));
      videoWindowHost.reset();
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fully cached douyin starts without any network resolve', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var resolveBeforePlay = false;
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.toString().contains('douyin') &&
              fakePlatform.playedIds.isEmpty) {
            resolveBeforePlay = true;
          }
          return http.Response('no network expected', 500);
        }),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      store.videoPrefetch = false;
      store.videoPreload = false;
      store.imagePrefetch = false;
      store.imagePreload = false;
      store.imageFullPrefetch = false;
      (videoCacheOverride as _FakeVideoCache).anyHit = const VideoCacheHit(
        url: 'file:///tmp/cached_douyin.mp4',
        quality: 0,
        qualities: [],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        ['file:///tmp/cached_douyin.mp4'],
      );
      expect(resolveBeforePlay, isFalse);
      expect(fakePlatform.playedIds, contains(1));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('cached douyin with empty sidecar tiers probes the hd menu', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final bodies = {
        'a': mp4WithDims(1080, 1920),
        'b': mp4WithDims(1024, 576),
      };
      var resolveBeforePlay = false;
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.toString().contains('douyin') &&
              fakePlatform.playedIds.isEmpty) {
            resolveBeforePlay = true;
          }
          if (req.url.path.contains('/aweme/v1/play')) {
            return http.Response('', 302, headers: {
              'location':
                  'https://cdn.example/${req.url.queryParameters['file_id']}.mp4',
            });
          }
          final fid = req.url.pathSegments.last.replaceAll('.mp4', '');
          final b = bodies[fid];
          if (b == null) return http.Response('unexpected', 500);
          return http.Response.bytes(b, 206);
        }),
        '<video controls>'
            '<source src="https://www.douyin.com/aweme/v1/play/?file_id=a"></source>'
            '<source src="https://www.douyin.com/aweme/v1/play/?file_id=b"></source>'
            '</video>',
        'https://www.douyin.com/video/111',
      );
      store.videoPrefetch = false;
      store.videoPreload = false;
      store.imagePrefetch = false;
      store.imagePreload = false;
      store.imageFullPrefetch = false;
      (videoCacheOverride as _FakeVideoCache).anyHit = const VideoCacheHit(
        url: 'file:///tmp/cached_douyin.mp4',
        quality: 1,
        qualities: [],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.hd_outlined), findsNothing);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        ['file:///tmp/cached_douyin.mp4'],
      );
      expect(resolveBeforePlay, isFalse);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byIcon(Icons.hd_outlined).evaluate().isNotEmpty) break;
      }
      expect(find.byIcon(Icons.hd_outlined), findsOneWidget);
      await tester.tap(find.byIcon(Icons.hd_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('1080P'), findsOneWidget);
      expect(find.text('576P · 当前'), findsOneWidget);
      await tester.tap(find.text('576P · 当前'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('fullscreen gets the hd menu when tiers probe in after open', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final bodies = {
        'a': mp4WithDims(1080, 1920),
        'b': mp4WithDims(1024, 576),
      };
      final gate = Completer<void>();
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.path.contains('/aweme/v1/play')) {
            return http.Response('', 302, headers: {
              'location':
                  'https://cdn.example/${req.url.queryParameters['file_id']}.mp4',
            });
          }
          if (req.headers['Range'] == 'bytes=0-262143') await gate.future;
          final fid = req.url.pathSegments.last.replaceAll('.mp4', '');
          final b = bodies[fid];
          if (b == null) return http.Response('unexpected', 500);
          return http.Response.bytes(b, 206);
        }),
        '<video controls>'
            '<source src="https://www.douyin.com/aweme/v1/play/?file_id=a"></source>'
            '<source src="https://www.douyin.com/aweme/v1/play/?file_id=b"></source>'
            '</video>',
        'https://www.douyin.com/video/111',
      );
      store.videoPrefetch = false;
      store.videoPreload = false;
      store.imagePrefetch = false;
      store.imagePreload = false;
      store.imageFullPrefetch = false;
      (videoCacheOverride as _FakeVideoCache).anyHit = const VideoCacheHit(
        url: 'file:///tmp/cached_douyin.mp4',
        quality: 1,
        qualities: [],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.hd_outlined), findsNothing);
      await _openVideoWindowSurface(tester, store);
      final child = find.byType(VideoWindowApp);
      expect(
        find.descendant(of: child, matching: find.byIcon(Icons.hd_outlined)),
        findsNothing,
      );
      final transport = _FakeVideoWindowTransport.current!;
      gate.complete();
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (transport.metas.isNotEmpty) break;
      }
      expect(transport.metas, isNotEmpty);
      await _FakeVideoWindowSelf.current!.handler!(
        MethodCall('rss-video-meta', transport.metas.last),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.descendant(of: child, matching: find.byIcon(Icons.hd_outlined)),
        findsOneWidget,
      );
      await _FakeVideoWindowSelf.current!.onCloseRoute?.call();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 5));
      videoWindowHost.reset();
      await tester.pump(const Duration(milliseconds: 300));
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('douyin plays through the relay without a competing download', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final fakeCache = videoCacheOverride as _FakeVideoCache;
      fakeCache.streamUrlOverride = (spec) =>
          spec.relay ? 'http://127.0.0.1:9/vc/t/${spec.videoKey}' : null;
      final store = await seedStore(
        MockClient((req) async => http.Response.bytes(
          [0, 0],
          206,
          headers: {'content-range': 'bytes 0-1/4000000'},
        )),
        '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>',
        'https://www.douyin.com/video/111',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        contains('http://127.0.0.1:9/vc/t/douyin:111'),
      );
      expect(fakeCache.enqueued, isEmpty);
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('mid-play underrun resumes once the buffer refills', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.createdSources.clear();
      final playsBefore = fakePlatform.playedIds.length;
      var buffered = 0.2;
      videoBufferedOverride = (_) async => buffered;
      addTearDown(() => videoBufferedOverride = null);
      fakePlatform.buffering(1, true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(fakePlatform.playedIds.length, playsBefore);
      buffered = 3.0;
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump();
      expect(fakePlatform.playedIds.length, playsBefore + 1);
      expect(fakePlatform.createdSources, isEmpty);
      fakePlatform.buffering(1, false);
      await tester.pump();
      videoBufferedOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('stall watchdog counts buffer growth as progress', (
      tester,
    ) async {
      final (store, fakePlatform) = await inlinePlayingVideo(tester);
      fakePlatform.positions[1] = const Duration(seconds: 12);
      fakePlatform.buffering(1, true);
      await tester.pump(const Duration(milliseconds: 150));
      fakePlatform.createdSources.clear();
      var buffered = 1.0;
      videoBufferedOverride = (_) async => buffered;
      addTearDown(() => videoBufferedOverride = null);
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      buffered = 5.0;
      for (var i = 0; i < 2; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      fakePlatform.buffering(1, false);
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      videoBufferedOverride = null;
      await _teardownVideo(tester, store, fakePlatform);
    });

    testWidgets('long volume drag keeps controls visible past auto-hide', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();

      await tester.tap(find.byIcon(Icons.volume_up));
      await tester.pump();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(Slider)),
      );
      await gesture.moveBy(const Offset(0, 24));
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 900));
        await gesture.moveBy(const Offset(0, 8));
        await tester.pump();
      }
      expect(find.byType(Slider), findsOneWidget);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(store.videoVolume, lessThan(1.0));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('completed video is not auto-resumed by autoplay', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      fakePlatform.complete(1);
      fakePlatform.positions[1] = const Duration(seconds: 41);
      await tester.pump(const Duration(milliseconds: 150));
      fakePlatform.playedIds.clear();
      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -400));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.drag(scrollable, const Offset(0, 400));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(fakePlatform.playedIds, isEmpty);
      expect(find.byIcon(Icons.replay), findsWidgets);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('frozen playback recovers once after the stall timeout', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      fakePlatform.positions[1] = const Duration(seconds: 12);
      await tester.pump(const Duration(milliseconds: 150));
      fakePlatform.createdSources.clear();
      fakePlatform.seeks.clear();
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.seeks.last.$2, const Duration(seconds: 12));
      expect(fakePlatform.playedIds, contains(2));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('stall recover failure drops frozen controller to poster', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      fakePlatform.positions[1] = const Duration(seconds: 12);
      await tester.pump(const Duration(milliseconds: 150));
      fakePlatform.hangCreates = 2;
      for (var i = 0; i < 38; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      fakePlatform.createdSources.clear();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.playedIds, contains(4));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay failure is silent and retries after scroll back', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var fail = true;
      final filler = List.generate(30, (i) => '<p>段落$i</p>').join();
      final store = await seedStore(
        MockClient(
          (req) async => fail ? http.Response('', 500) : _json(_weiboOk),
        ),
        '$_weiboHtml$filler',
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isEmpty);
      expect(find.text('视频加载失败'), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);

      final scrollable = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(scrollable, const Offset(0, -700));
      await tester.pump();
      await tester.pump();
      fail = false;
      await tester.drag(scrollable, const Offset(0, 700));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(
        fakePlatform.createdSources,
        contains('https://f.video.weibocdn.com/fresh720.mp4'),
      );
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('silent autoplay failure retries twice five seconds apart', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var fail = true;
      var attempts = 0;
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.host == 'm.weibo.cn') attempts++;
          return fail ? http.Response('', 500) : _json(_weiboOk);
        }),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(attempts, 1);
      expect(find.text('视频加载失败'), findsNothing);

      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(attempts, 1);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump();
      expect(attempts, 2);

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump();
      expect(attempts, 3);

      await tester.pump(const Duration(seconds: 20));
      await tester.pump();
      await tester.pump();
      expect(attempts, 3);
      expect(fakePlatform.createdSources, isEmpty);

      fail = false;
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('silent autoplay failure self-heals on its own cooldown timer', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var fail = true;
      var attempts = 0;
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.host == 'm.weibo.cn') attempts++;
          return fail ? http.Response('', 500) : _json(_weiboOk);
        }),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(attempts, 1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump();
      expect(attempts, 2);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump();
      expect(attempts, 3);
      await tester.pump(const Duration(seconds: 20));
      await tester.pump();
      fail = false;
      await tester.pump();
      await tester.pump();
      expect(attempts, 3, reason: 'cooldown not elapsed yet');
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(attempts, 4, reason: 'cooldown timer fires without external events');
      expect(fakePlatform.playedIds, contains(1));
      expect(find.text('视频加载失败'), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('manual play failure retries without the autoplay switch', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      var fail = true;
      var attempts = 0;
      final store = await seedStore(
        MockClient((req) async {
          if (req.url.host == 'm.weibo.cn') attempts++;
          return fail ? http.Response('', 500) : _json(_weiboOk);
        }),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(attempts, 0);

      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(attempts, 1);
      expect(find.text('视频加载失败'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(attempts, 1);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump();
      expect(attempts, 2, reason: 'manual failure retries with autoplay off');

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump();
      expect(attempts, 3);

      await tester.pump(const Duration(seconds: 20));
      await tester.pump();
      await tester.pump();
      expect(attempts, 3, reason: 'budget spent, cooldown pending');

      fail = false;
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(attempts, 4, reason: 'cooldown retry fires without another tap');
      expect(fakePlatform.playedIds, contains(1));
      fakePlatform.autoProgress.add(1);

      await tester.pump(const Duration(seconds: 30));
      await tester.pump();
      expect(attempts, 4, reason: 'success stops retries');
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('play and replay route through lock-bypass bridges', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final bridgedPlays = <VideoPlayerController>[];
      final bridgedSeeks = <(VideoPlayerController, Duration)>[];
      videoPlayOverride = (c) async {
        bridgedPlays.add(c);
        await c.play();
      };
      videoSeekOverride = (c, at) async {
        bridgedSeeks.add((c, at));
        await c.seekTo(at);
      };
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(bridgedPlays, isNotEmpty);
      expect(fakePlatform.playedIds, contains(1));

      fakePlatform.complete(1);
      await tester.pump();
      await tester.pump();
      bridgedPlays.clear();
      bridgedSeeks.clear();
      final rect = tester.getRect(find.byType(VideoPlayer));
      await tester.tapAt(
        Offset(rect.left + rect.width * 0.5, rect.top + rect.height * 0.25),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(bridgedSeeks.map((e) => e.$2), contains(Duration.zero));
      expect(bridgedPlays, isNotEmpty);
      expect(fakePlatform.playedIds.last, 1);
      videoPlayOverride = null;
      videoSeekOverride = null;
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('lock/background pauses playback, foreground auto-resumes', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      void lock() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      }

      void unlock() {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }

      fakePlatform.pausedIds.clear();
      fakePlatform.playedIds.clear();
      lock();
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      expect(find.byIcon(Icons.pause), findsNothing);

      unlock();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      fakePlatform.pausedIds.clear();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(fakePlatform.pausedIds, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      fakePlatform.playedIds.clear();
      lock();
      await tester.pump();
      unlock();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, isEmpty);

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('android pauses on inactive and resumes on foreground', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      fakePlatform.pausedIds.clear();
      fakePlatform.playedIds.clear();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(fakePlatform.pausedIds, contains(1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('paused video repaints its frame after background resume', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.playedIds, contains(1));
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      fakePlatform.playedIds.clear();

      final muteCalls = <(int, bool)>[];
      videoMuteOverride = (c, muted) async {
        muteCalls.add((c.playerId, muted));
      };

      void lock() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      }

      void unlock() {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }

      fakePlatform.seeks.clear();
      lock();
      await tester.pump();
      unlock();
      await tester.pump();
      expect(fakePlatform.seeks, isEmpty);
      expect(muteCalls, contains((1, true)));
      await tester.pump(const Duration(milliseconds: 300));
      expect(fakePlatform.seeks, contains((1, Duration.zero)));
      expect(fakePlatform.playedIds, isNot(contains(1)));
      final firstRepaints = fakePlatform.seeks.length;
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 1500));
      expect(fakePlatform.seeks.length, greaterThan(firstRepaints));
      await tester.pump(const Duration(milliseconds: 700));
      expect(muteCalls, contains((1, false)));

      fakePlatform.seeks.clear();
      lock();
      await tester.pump();
      unlock();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.play_arrow).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2600));
      expect(fakePlatform.seeks, isEmpty);

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('preloaded paused video keeps poster until first frame', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final store = await seedStore(
        MockClient((req) async => _json(_weiboOk)),
        _weiboHtml,
        'https://weibo.com/1835110811/Ru4TwcDrj',
      );
      store.videoPreload = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, isNotEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      final poster = find.byWidgetPredicate(
        (w) => w is RssFallbackImage && w.url == 'https://example.com/poster.jpg',
      );
      expect(poster, findsOneWidget);
      expect(
        find.descendant(of: find.byType(ImageFiltered), matching: poster),
        findsNothing,
      );

      await tester.tap(find.byIcon(Icons.play_arrow).first);
      await tester.pump();
      await tester.pump();
      await fakePlatform.seekTo(1, const Duration(seconds: 1));
      for (var i = 0; i < 20 && poster.evaluate().isNotEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(poster, findsNothing);
      expect(find.byType(ImageFiltered), findsNothing);

      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await store.db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('bili relay', () {
    test('attaches browser headers, forwards range, fails over 403', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final seen = <HttpRequest>[];
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        seen.add(req);
        if (req.uri.path == '/bad') {
          req.response.statusCode = 403;
          await req.response.close();
          return;
        }
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes 0-1/100');
        req.response.add([1, 2]);
        await req.response.close();
      });
      final relay = BiliRelay();
      await relay.ensureStarted();
      final url = relay.register([
        'http://127.0.0.1:${upstream.port}/bad',
        'http://127.0.0.1:${upstream.port}/good',
      ]);
      final client = HttpClient();
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('range', 'bytes=0-1');
      final resp = await req.close();
      expect(resp.statusCode, 206);
      expect(resp.headers.value('content-range'), 'bytes 0-1/100');
      final bytes = await resp.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(bytes, [1, 2]);
      expect(seen.map((r) => r.uri.path), ['/bad', '/good']);
      final good = seen[1];
      expect(good.headers.value('user-agent'), contains('Mozilla/5.0'));
      expect(good.headers.value('referer'), 'https://www.bilibili.com');
      expect(good.headers.value('range'), 'bytes=0-1');
      client.close(force: true);
      await relay.close();
      await upstream.close(force: true);
      HttpOverrides.global = prevOverrides;
    });
  });

  group('dash session', () {
    testWidgets('video session deletes dash manifests on switch and release', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(db, httpClient: _biliDashClient());
      await store.init();
      store.biliSessdata = 'ck';
      final session = VideoSession(store, _biliRef);
      await session.boot();
      final first = session.stream!.manifestPath!;
      expect(File(first).existsSync(), isTrue);
      expect(fakePlatform.createdSources.single, startsWith('file://'));
      await session.switchQuality(80);
      final second = session.stream!.manifestPath!;
      expect(second, isNot(first));
      expect(File(first).existsSync(), isFalse);
      expect(File(second).existsSync(), isTrue);
      session.release();
      expect(File(second).existsSync(), isFalse);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('init timeout retry', () {
    const dyRef = RssVideoRef(
      provider: VideoProvider.douyin,
      id: '1',
      pageUrl: 'https://www.douyin.com/video/1',
      streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
    );

    testWidgets('init timeout retries once and plays', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.hangCreates = 1;
      VideoPlayerPlatform.instance = fakePlatform;
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(
        db,
        httpClient: MockClient((req) async => http.Response('', 206)),
      );
      await store.init();
      final session = VideoSession(store, dyRef);
      final booting = session.boot();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(session.controller, isNull);
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      await tester.pump();
      await booting;
      expect(fakePlatform.createdSources, hasLength(2));
      expect(fakePlatform.playedIds, [2]);
      expect(session.controller, isNotNull);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('init timeout twice surfaces failure', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.hangCreates = 2;
      VideoPlayerPlatform.instance = fakePlatform;
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(
        db,
        httpClient: MockClient((req) async => http.Response('', 206)),
      );
      await store.init();
      final session = VideoSession(store, dyRef);
      Object? bootErr;
      final booting = session.boot().then<void>(
        (_) {},
        onError: (Object e) {
          bootErr = e;
        },
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      await tester.pump();
      await booting;
      expect(bootErr, isA<VideoResolveException>());
      expect(fakePlatform.createdSources, hasLength(2));
      expect(fakePlatform.playedIds, isEmpty);
      expect(session.controller, isNull);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('dash init timeout fallback', () {
    test('forceProgressive skips dash and resolves html5', () async {
      final seen = <Uri>[];
      final stream = await VideoResolver(
        _biliDashClient(seen: seen),
      ).resolve(_biliRef, biliCookie: 'ck', forceProgressive: true);
      final plays = seen.where((u) => u.path.contains('playurl')).toList();
      expect(plays, hasLength(1));
      expect(plays.single.queryParameters['platform'], 'html5');
      expect(plays.single.queryParameters['fnval'], '1');
      expect(stream.url, 'https://cdn.example/fallback.mp4');
      expect(stream.manifestPath, isNull);
    });

    testWidgets('dash init timeout twice falls back to progressive', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.hangCreates = 2;
      VideoPlayerPlatform.instance = fakePlatform;
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(db, httpClient: _biliDashClient());
      await store.init();
      store.biliSessdata = 'ck';
      final session = VideoSession(store, _biliRef);
      final booting = session.boot();
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.createdSources.single, startsWith('file://'));
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      await tester.pump();
      await booting;
      expect(fakePlatform.createdSources, hasLength(3));
      expect(fakePlatform.createdSources[0], startsWith('file://'));
      expect(fakePlatform.createdSources[1], startsWith('file://'));
      expect(fakePlatform.createdSources[2], 'https://cdn.example/fallback.mp4');
      expect(fakePlatform.playedIds, [3]);
      expect(session.controller, isNotNull);
      expect(session.stream!.manifestPath, isNull);
      session.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('offscreen boot race', () {
    const refA = RssVideoRef(
      provider: VideoProvider.douyin,
      id: 'a',
      pageUrl: 'https://www.douyin.com/video/a',
      streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
    );
    const refB = RssVideoRef(
      provider: VideoProvider.douyin,
      id: 'b',
      pageUrl: 'https://www.douyin.com/video/b',
      streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=b',
    );

    testWidgets('offscreen boot completion neither claims nor plays', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(
        db,
        httpClient: MockClient((req) async => http.Response('', 206)),
      );
      await store.init();
      store.videoPreload = false;
      final a = VideoSession(store, refA);
      await a.boot();
      await tester.pump();
      expect(fakePlatform.playedIds, [1]);
      fakePlatform.pausedIds.clear();
      final b = VideoSession(store, refB);
      var allowed = true;
      b.playbackAllowed = () => allowed;
      fakePlatform.hangCreates = 1;
      final booting = b.boot();
      await tester.pump();
      expect(fakePlatform.createdSources, hasLength(2));
      allowed = false;
      fakePlatform.emitInitialized(2);
      await tester.pump();
      await booting;
      expect(fakePlatform.playedIds, [1]);
      expect(fakePlatform.pausedIds, isNot(contains(1)));
      expect(a.autoPaused, isFalse);
      expect(b.displayPlaying, isFalse);
      expect(b.autoPaused, isTrue);
      a.release();
      b.release();
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('autoplay boot held offscreen stays silent until scrolled back', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      fakePlatform.hangCreates = 1;
      VideoPlayerPlatform.instance = fakePlatform;
      final body = List.filled(
        40,
        '<p>long paragraph giving the reader scroll extent</p>',
      ).join();
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(
        db,
        httpClient: MockClient((req) async => http.Response('', 206)),
      );
      await store.init();
      await store.db.insertFeed(
        FeedsCompanion.insert(
          id: 'f1',
          url: 'https://f.example/feed',
          title: const Value('F'),
          serverId: const Value(7),
          createAt: 1,
        ),
      );
      await store.db.insertArticlesBatch([
        ArticlesCompanion.insert(
          id: 'mf-11',
          feedId: 'f1',
          title: 'VideoTitle',
          link: const Value('https://www.douyin.com/video/111'),
          contentHtml: Value(
            '<video controls><source src="https://www.douyin.com/aweme/v1/play/?video_id=a"></source></video>$body',
          ),
          publishedAt: 1,
          fetchedAt: 1,
        ),
      ]);
      await store.reloadArticles();
      await store.openArticle('mf-11');
      store.videoPreload = false;
      store.setVideoAutoplay(true).ignore();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(body: ReaderPane(store: store)),
        ),
      );
      await tester.pump();
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(fakePlatform.createdSources, hasLength(1));
      expect(fakePlatform.playedIds, isEmpty);
      final content = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(Scrollable),
          )
          .last;
      await tester.drag(content, const Offset(0, -700));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      fakePlatform.emitInitialized(1);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(fakePlatform.playedIds, isEmpty);
      await tester.drag(content, const Offset(0, 700));
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(fakePlatform.playedIds, contains(1));
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('dispose mid-load', () {
    const dyRef = RssVideoRef(
      provider: VideoProvider.douyin,
      id: '1',
      pageUrl: 'https://www.douyin.com/video/1',
      streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
    );

    testWidgets('release during resolve never plays or notifies', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakePlatform = _FakeVideoPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      final gate = Completer<void>();
      final db = AppDb(NativeDatabase.memory());
      final store = AppStore(
        db,
        httpClient: MockClient((req) async {
          await gate.future;
          return http.Response('', 206);
        }),
      );
      await store.init();
      final session = VideoSession(store, dyRef);
      Object? bootErr;
      final booting = session.boot().then<void>(
        (_) {},
        onError: (Object e) {
          bootErr = e;
        },
      );
      await tester.pump();
      session.release();
      gate.complete();
      await tester.pump();
      await tester.pump();
      await booting;
      expect(bootErr, isNull);
      expect(fakePlatform.createdSources, isEmpty);
      expect(fakePlatform.playedIds, isEmpty);
      expect(session.controller, isNull);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
      await fakePlatform.closeAll();
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });
}

const _biliRef = RssVideoRef(
  provider: VideoProvider.bilibili,
  id: 'BV1vJkez1Eec',
  pageUrl: 'https://www.bilibili.com/video/BV1vJkez1Eec',
);

Map<String, dynamic> _biliDashPayload() => {
  'code': 0,
  'data': {
    'timelength': 212393,
    'accept_quality': [112, 80],
    'accept_description': ['高清 1080P+', '高清 1080P'],
    'dash': {
      'video': [
        {
          'id': 112,
          'codecid': 12,
          'codecs': 'hev1.1.6.L150.90',
          'bandwidth': 5000000,
          'width': 1920,
          'height': 1080,
          'frame_rate': '30',
          'base_url': 'https://cdn.example/v112hevc.m4s?e=1&upsig=a',
          'segment_base': {
            'initialization': '0-1081',
            'index_range': '1082-1629',
          },
        },
        {
          'id': 112,
          'codecid': 7,
          'codecs': 'avc1.640033',
          'bandwidth': 6000000,
          'width': 1920,
          'height': 1080,
          'frame_rate': '30',
          'base_url': 'https://cdn.example/v112avc.m4s?e=1&upsig=b',
          'backup_url': [
            'https://cdn.example/v112avc-backup.m4s?e=1&upsig=b2',
          ],
          'segment_base': {
            'initialization': '0-1081',
            'index_range': '1082-1629',
          },
        },
        {
          'id': 80,
          'codecid': 7,
          'codecs': 'avc1.640032',
          'bandwidth': 2632421,
          'width': 1920,
          'height': 1080,
          'frame_rate': '30',
          'base_url': 'https://cdn.example/v80.m4s?e=1&upsig=c',
          'segment_base': {
            'initialization': '0-1081',
            'index_range': '1082-1629',
          },
        },
      ],
      'audio': [
        {
          'id': 30216,
          'codecs': 'mp4a.40.5',
          'bandwidth': 67000,
          'base_url': 'https://cdn.example/a64.m4s?e=1&upsig=d',
          'segment_base': {'initialization': '0-933', 'index_range': '934-1481'},
        },
        {
          'id': 30280,
          'codecs': 'mp4a.40.2',
          'bandwidth': 204082,
          'base_url': 'https://cdn.example/a192.m4s?e=1&upsig=e',
          'segment_base': {'initialization': '0-933', 'index_range': '934-1481'},
        },
      ],
    },
  },
};

http.Client _biliDashClient({bool dash = true, List<Uri>? seen}) =>
    MockClient((req) async {
      seen?.add(req.url);
      if (req.url.path.contains('/view')) {
        return _json({
          'code': 0,
          'data': {'cid': 999, 'bvid': 'BV1vJkez1Eec', 'aid': 117},
        });
      }
      if (req.url.queryParameters['fnval'] == '16') {
        return _json(
          dash
              ? _biliDashPayload()
              : {
                  'code': 0,
                  'data': {
                    'durl': [
                      {'url': 'https://cdn.example/fallback.mp4'},
                    ],
                  },
                },
        );
      }
      return _json({
        'code': 0,
        'data': {
          'quality': 64,
          'durl': [
            {'url': 'https://cdn.example/fallback.mp4'},
          ],
        },
      });
    });
