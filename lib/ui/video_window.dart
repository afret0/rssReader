import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/video_cache.dart';
import '../data/video_cache_engine.dart';
import '../data/video_source.dart';
import '../state/app_store.dart';
import 'rss_widgets.dart';
import 'video_save_as.dart';
import 'video_viewer.dart';

const videoWindowControlChannelName = 'rssreader/video_window';
const videoWindowNativeChannel = MethodChannel('rssreader/video_window_native');
const videoWindowHeartbeatGap = Duration(seconds: 2);
const videoWindowStaleAfter = Duration(seconds: 6);
const videoWindowResizeSaveDelay = Duration(milliseconds: 800);
const videoWindowFirstFrameTimeout = Duration(seconds: 3);
const videoWindowWarmIdleTTL = Duration(minutes: 3);
const videoWindowMinSize = Size(320, 240);
const videoWindowPrewarmArgs = '{"prewarm":true}';
const videoWindowPrewarmSize = Size(960, 540);

bool videoWindowPrewarmEnabled = true;

class VideoWindowResult {
  final Duration position;
  final bool playing;
  final bool ended;
  const VideoWindowResult({
    required this.position,
    required this.playing,
    this.ended = false,
  });
}

class VideoWindowArgs {
  final RssVideoRef ref;
  final String url;
  final Map<String, String> headers;
  final List<VideoQuality> qualities;
  final int quality;
  final Duration position;
  final bool playing;
  final double volume;
  final String author;
  final int feedServerId;
  final String biliCookie;
  final String weiboCookie;
  final bool shortLoop;
  final LinkOpenMode linkOpenMode;
  final bool prime;

  const VideoWindowArgs({
    required this.ref,
    required this.url,
    this.headers = const {},
    this.qualities = const [],
    this.quality = 0,
    this.position = Duration.zero,
    this.playing = true,
    this.volume = 1.0,
    this.author = '',
    this.feedServerId = 0,
    this.biliCookie = '',
    this.weiboCookie = '',
    this.shortLoop = true,
    this.linkOpenMode = LinkOpenMode.app,
    this.prime = false,
  });

  String encode() => jsonEncode({
    'provider': ref.provider.name,
    'id': ref.id,
    'pageUrl': ref.pageUrl,
    'posterUrl': ref.posterUrl,
    'streamUrl': ref.streamUrl,
    'streamUrlL': ref.streamUrlL,
    'url': url,
    'headers': headers,
    'qualities': [
      for (final q in qualities) {'id': q.id, 'label': q.label},
    ],
    'quality': quality,
    'positionMs': position.inMilliseconds,
    'playing': playing,
    'volume': volume,
    'author': author,
    'feedServerId': feedServerId,
    'biliCookie': biliCookie,
    'weiboCookie': weiboCookie,
    'shortLoop': shortLoop,
    'linkOpenMode': linkOpenMode.name,
    'prime': prime,
  });

  static VideoWindowArgs? decode(String raw) {
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final provider =
          VideoProvider.values.asNameMap()[map['provider'] as String? ?? ''];
      final id = map['id'] as String? ?? '';
      final url = map['url'] as String? ?? '';
      if (provider == null || id.isEmpty || url.isEmpty) return null;
      return VideoWindowArgs(
        ref: RssVideoRef(
          provider: provider,
          id: id,
          pageUrl: map['pageUrl'] as String? ?? '',
          posterUrl: map['posterUrl'] as String? ?? '',
          streamUrl: map['streamUrl'] as String? ?? '',
          streamUrlL: [
            for (final u in (map['streamUrlL'] as List? ?? const []))
              if (u is String) u,
          ],
        ),
        url: url,
        headers: {
          for (final e in (map['headers'] as Map? ?? const {}).entries)
            '${e.key}': '${e.value}',
        },
        qualities: [
          for (final q in (map['qualities'] as List? ?? const []))
            if (q is Map && q['id'] is int)
              VideoQuality(
                id: q['id'] as int,
                label: q['label'] as String? ?? '',
              ),
        ],
        quality: map['quality'] as int? ?? 0,
        position: Duration(milliseconds: map['positionMs'] as int? ?? 0),
        playing: map['playing'] as bool? ?? true,
        volume: (map['volume'] as num? ?? 1.0).toDouble(),
        author: map['author'] as String? ?? '',
        feedServerId: map['feedServerId'] as int? ?? 0,
        biliCookie: map['biliCookie'] as String? ?? '',
        weiboCookie: map['weiboCookie'] as String? ?? '',
        shortLoop: map['shortLoop'] as bool? ?? true,
        linkOpenMode:
            LinkOpenMode.values.asNameMap()[map['linkOpenMode'] as String? ?? ''] ??
                LinkOpenMode.app,
        prime: map['prime'] as bool? ?? false,
      );
    } catch (_) {
      return null;
    }
  }

  VideoStream get stream => VideoStream(
    url: url,
    headers: headers,
    qualities: qualities,
    quality: quality,
  );
}

typedef VideoWindowCall = Future<Object?> Function(String method, Object? args);
VideoWindowCall? videoWindowCallOverride;

const _controlChannel = WindowMethodChannel(
  videoWindowControlChannelName,
  mode: ChannelMode.unidirectional,
);

Future<Object?> videoWindowCall(String method, [Object? args]) {
  final override = videoWindowCallOverride;
  if (override != null) return override(method, args);
  return _controlChannel.invokeMethod(method, args);
}

abstract class VideoWindowSelf {
  Future<void> close();
  void onMessage(Future<Object?> Function(MethodCall call) handler);
}

VideoWindowSelf Function()? videoWindowSelfOverride;

class _NativeVideoWindowSelf implements VideoWindowSelf {
  WindowController? _controller;

  Future<WindowController> _ensure() async =>
      _controller ??= await WindowController.fromCurrentEngine();

  @override
  Future<void> close() async {
    final c = await _ensure();
    await c.hide();
    try {
      await videoWindowNativeChannel.invokeMethod('close');
    } catch (e) {
      debugPrint('skip, 视频窗口原生关闭不可用, err: $e');
    }
  }

  @override
  void onMessage(Future<Object?> Function(MethodCall call) handler) {
    unawaited(_ensure().then((c) => c.setWindowMethodHandler(handler)));
  }
}

VideoWindowSelf videoWindowSelf() {
  final override = videoWindowSelfOverride;
  if (override != null) return override();
  return _NativeVideoWindowSelf();
}

abstract class VideoWindowTransport {
  bool get isOpen;
  Future<void> open(String argsJson, {required Size size, required String title});
  Future<void> replace(String argsJson, {required Size size, required String title});
  Future<void> configure({required Size size, required String title});
  Future<void> show();
  Future<void> sendPlay(Duration position);
  Future<void> sendMeta(String argsJson);
  Future<void> sendAudio();
  Future<void> sendPause([Duration? position]);
  Future<void> sendToggle();
  Future<void> sendClose();
  Future<void> close();
  Stream<void> get onVanished;
}

VideoWindowTransport Function()? videoWindowTransportFactory;

class _NativeVideoWindowTransport implements VideoWindowTransport {
  WindowController? _controller;
  StreamSubscription<void>? _vanishSub;
  final _vanished = StreamController<void>.broadcast();

  @override
  bool get isOpen => _controller != null;

  @override
  Stream<void> get onVanished => _vanished.stream;

  @override
  Future<void> open(
    String argsJson, {
    required Size size,
    required String title,
  }) async {
    final created = await WindowController.create(
      WindowConfiguration(arguments: argsJson, hiddenAtLaunch: true),
    );
    _controller = created;
    _vanishSub ??= onWindowsChanged.listen((_) => _checkAlive());
    await configure(size: size, title: title);
  }

  @override
  Future<void> configure({required Size size, required String title}) async {
    try {
      await videoWindowNativeChannel.invokeMethod('configure', {
        'width': size.width.round(),
        'height': size.height.round(),
        'title': title,
      });
    } catch (e) {
      debugPrint('skip, 视频窗口原生配置不可用, err: $e');
    }
  }

  @override
  Future<void> replace(
    String argsJson, {
    required Size size,
    required String title,
  }) async {
    final c = _controller;
    if (c == null) return;
    await c.invokeMethod('rss-video-open', argsJson);
    await configure(size: size, title: title);
    await c.hide();
  }

  @override
  Future<void> show() async {
    await _controller?.show();
  }

  @override
  Future<void> sendPlay(Duration position) async {
    final c = _controller;
    if (c == null) return;
    try {
      await c.invokeMethod('rss-video-play', position.inMilliseconds.toString());
    } catch (_) {}
  }

  @override
  Future<void> sendMeta(String argsJson) async {
    final c = _controller;
    if (c == null) return;
    try {
      await c.invokeMethod('rss-video-meta', argsJson);
    } catch (_) {}
  }

  @override
  Future<void> sendAudio() async {
    final c = _controller;
    if (c == null) return;
    try {
      await c.invokeMethod('rss-video-audio');
    } catch (_) {}
  }

  @override
  Future<void> sendPause([Duration? position]) async {
    final c = _controller;
    if (c == null) return;
    try {
      await c.invokeMethod(
        'rss-video-pause',
        position?.inMilliseconds.toString(),
      );
    } catch (_) {}
  }

  @override
  Future<void> sendToggle() async {
    final c = _controller;
    if (c == null) return;
    try {
      await c.invokeMethod('rss-video-toggle');
    } catch (_) {}
  }

  @override
  Future<void> sendClose() async {
    final c = _controller;
    if (c == null) return;
    try {
      await c.invokeMethod('rss-video-close');
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    _controller = null;
    await videoWindowNativeChannel.invokeMethod('close');
  }

  Future<void> _checkAlive() async {
    final c = _controller;
    if (c == null) return;
    final all = await WindowController.getAll();
    if (all.any((w) => w.windowId == c.windowId)) return;
    _controller = null;
    _vanished.add(null);
  }
}

Size clampVideoWindowSize(Size size, Size viewport) {
  final minW = videoWindowMinSize.width;
  final minH = videoWindowMinSize.height;
  return Size(
    size.width.clamp(minW, viewport.width < minW ? minW : viewport.width),
    size.height.clamp(minH, viewport.height < minH ? minH : viewport.height),
  );
}

Size videoWindowOpenSize(Size? remembered, Size viewport) {
  if (remembered == null) return clampVideoWindowSize(viewport * 0.75, viewport);
  return Size(
    remembered.width.clamp(videoWindowMinSize.width, double.infinity),
    remembered.height.clamp(videoWindowMinSize.height, double.infinity),
  );
}

typedef VideoWindowHandler = Future<Object?> Function(String method, Object? args);
void Function(VideoWindowHandler)? videoWindowHandlerInstallOverride;

class VideoWindowHost {
  AppStore? _store;
  VideoSession? _session;
  RssVideoRef? _ref;
  BuildContext? _openerContext;
  VideoWindowTransport? _transport;
  StreamSubscription<void>? _vanishSub;
  bool _handlerInstalled = false;
  Completer<VideoWindowResult>? _done;
  Timer? _watchdog;
  DateTime? _openedAt;
  DateTime? _lastBeat;
  Duration _lastPosition = Duration.zero;
  bool _lastPlaying = false;
  bool _lastEnded = false;
  bool _handoffPlaying = false;
  bool _swapReady = false;
  VideoWindowArgs? _primedArgs;
  bool _primeHot = false;
  int _warmGen = 0;
  Timer? _warmIdleTimer;
  bool _readyShown = false;
  bool _firstFrameSeen = false;
  bool _windowShown = false;
  Timer? _showFallback;
  Timer? _releaseTimer;
  Size? _openedSize;
  String? _ownerArticleId;
  VoidCallback? _storeListener;
  VoidCallback? _sessionListener;
  List<VideoQuality> _metaQualities = const [];

  bool get isOpen => _done != null && !_done!.isCompleted;
  AppStore? get store => _store;
  VideoSession? get session => _session;
  final ValueNotifier<bool> windowOpening = ValueNotifier<bool>(false);

  @visibleForTesting
  void reset() {
    _watchdog?.cancel();
    _watchdog = null;
    _vanishSub?.cancel();
    _vanishSub = null;
    _detachStoreListener();
    _detachSessionListener();
    _transport = null;
    _done = null;
    _handlerInstalled = false;
    _store = null;
    _session?.syncRemotePlaying(null);
    _session = null;
    _ref = null;
    _openerContext = null;
    _openedSize = null;
    _openedAt = null;
    _lastBeat = null;
    _ownerArticleId = null;
    _readyShown = false;
    _firstFrameSeen = false;
    _windowShown = false;
    windowOpening.value = false;
    _showFallback?.cancel();
    _showFallback = null;
    _handoffPlaying = false;
    _swapReady = false;
    _primedArgs = null;
    _primeHot = false;
    _warmGen++;
    _prewarmRun = null;
    _warmIdleTimer?.cancel();
    _warmIdleTimer = null;
    _releaseTimer?.cancel();
    _releaseTimer = null;
  }

  void _maybeShowWindow() {
    final ok = _handoffPlaying
        ? (_swapReady && _firstFrameSeen)
        : (_swapReady || _firstFrameSeen);
    if (_readyShown && ok) {
      _swapReady = true;
      _showFallback?.cancel();
      _showFallback = null;
      debugPrint(
        'done, 全屏亮窗, playing: $_handoffPlaying, '
        'pos: ${_lastPosition.inMilliseconds}ms',
      );
      _windowShown = true;
      windowOpening.value = false;
      unawaited(_transport?.show());
    }
  }

  void _armShowFallback() {
    _showFallback?.cancel();
    final done = _done;
    _showFallback = Timer(videoWindowFirstFrameTimeout, () {
      if (!_readyShown || _swapReady) return;
      if (done == null || done.isCompleted) return;
      debugPrint(
        'skip, 视频窗口交接信号超时回落直接亮窗, '
        'timeout: ${videoWindowFirstFrameTimeout.inMilliseconds}ms, '
        'firstFrame: $_firstFrameSeen',
      );
      _swapReady = true;
      _firstFrameSeen = true;
      unawaited(() async {
        final s = _session;
        final playingNow = s == null
            ? _handoffPlaying
            : !s.userPaused && !s.ended;
        await _pauseInlineForHandoff();
        if (done.isCompleted) return;
        final t = _transport;
        if (t != null) {
          unawaited(playingNow ? t.sendAudio() : t.sendPause());
        }
        _maybeShowWindow();
      }());
    });
  }

  Future<void> _pauseInlineForHandoff() async {
    await _session?.pauseForWindow();
  }

  bool isOwner(VideoSession s) => isOpen && identical(_session, s);

  void remoteToggle() {
    if (!_swapReady && (_session?.displayPlaying ?? false)) {
      unawaited(_pauseInlineForHandoff());
    }
    unawaited(_transport?.sendToggle());
  }

  void releaseWindowAudio() {
    _releaseTimer?.cancel();
    _releaseTimer = null;
    _stopWindowAudio();
  }

  void _attachStoreListener(AppStore store) {
    _detachStoreListener();
    _ownerArticleId = store.selectedArticleId;
    void listener() {
      if (!isOpen) return;
      if (store.selectedArticleId != _ownerArticleId) {
        _finish(VideoWindowResult(position: _lastPosition, playing: false));
        _stopWindowAudio();
      }
    }

    _storeListener = listener;
    store.addListener(listener);
  }

  void _detachStoreListener() {
    final listener = _storeListener;
    if (listener != null) _store?.removeListener(listener);
    _storeListener = null;
  }

  void _attachSessionListener(VideoSession session) {
    _detachSessionListener();
    _metaQualities = session.stream?.qualities ?? const [];
    void listener() {
      if (!isOpen) return;
      final q = session.stream?.qualities ?? const [];
      if (q.isEmpty || videoQualitiesSame(q, _metaQualities)) return;
      _metaQualities = q;
      unawaited(_sendQualitiesMeta());
    }

    _sessionListener = listener;
    session.addListener(listener);
  }

  void _detachSessionListener() {
    final listener = _sessionListener;
    if (listener != null) _session?.removeListener(listener);
    _sessionListener = null;
  }

  Future<void> _sendQualitiesMeta() async {
    final session = _session;
    final store = _store;
    final ref = _ref;
    final t = _transport;
    if (session == null || store == null || ref == null || t == null) return;
    final stream = session.stream;
    final c = session.controller;
    final args = VideoWindowArgs(
      ref: ref,
      url: stream?.url ?? c?.dataSource ?? '',
      headers: stream?.headers ?? const {},
      qualities: stream?.qualities ?? const [],
      quality: stream?.quality ?? 0,
      position: c?.value.position ?? Duration.zero,
      playing: session.displayPlaying,
      volume: store.videoVolume,
      author: session.volumeAuthor,
      feedServerId: session.volumeFeedId,
      biliCookie: store.biliSessdata,
      weiboCookie: store.weiboCookie,
      shortLoop: store.videoShortLoop,
      linkOpenMode: store.linkOpenMode,
    );
    try {
      await t.sendMeta(args.encode());
    } catch (e) {
      debugPrint('skip, 全屏画质同步失败, id: ${ref.id}, err: $e');
    }
  }

  void _stopWindowAudio() {
    final t = _transport;
    if (t == null) return;
    unawaited(t.sendClose());
  }

  Future<void>? _prewarmRun;

  Future<void> prewarm() async {
    if (!videoWindowPrewarmEnabled || kIsWeb) return;
    final p = defaultTargetPlatform;
    if (p != TargetPlatform.macOS &&
        p != TargetPlatform.windows &&
        p != TargetPlatform.linux) {
      return;
    }
    if (isOpen) return;
    final existing = _transport;
    if (existing != null && existing.isOpen) return;
    final run = _prewarmRun;
    if (run != null) return run;
    final fresh = _prewarmImpl();
    _prewarmRun = fresh;
    try {
      await fresh;
    } finally {
      _prewarmRun = null;
    }
  }

  Future<void> _prewarmImpl() async {
    _installHandler();
    final t = (videoWindowTransportFactory ?? _NativeVideoWindowTransport.new)();
    _transport = t;
    unawaited(_vanishSub?.cancel());
    _vanishSub = t.onVanished.listen((_) => _finishFromLast());
    try {
      await t.open(
        videoWindowPrewarmArgs,
        size: videoWindowPrewarmSize,
        title: 'rssReader',
      );
      debugPrint('done, 视频窗口预热完成');
    } catch (e) {
      debugPrint('skip, 视频窗口预热失败, err: $e');
      _transport = null;
    }
  }

  Future<void> warm(VideoSession session) async {
    if (!videoWindowPrewarmEnabled || kIsWeb) return;
    final p = defaultTargetPlatform;
    if (p != TargetPlatform.macOS &&
        p != TargetPlatform.windows &&
        p != TargetPlatform.linux) {
      return;
    }
    if (isOpen) return;
    final c = session.controller;
    final stream = session.stream;
    if (c == null ||
        !c.value.isInitialized ||
        session.hasError ||
        stream == null ||
        stream.url.isEmpty) {
      return;
    }
    final gen = ++_warmGen;
    final store = session.store;
    final args = VideoWindowArgs(
      ref: session.ref,
      url: stream.url,
      headers: stream.headers,
      qualities: stream.qualities,
      quality: stream.quality,
      position: c.value.position,
      playing: false,
      volume: store.videoVolume,
      author: session.volumeAuthor,
      feedServerId: session.volumeFeedId,
      biliCookie: store.biliSessdata,
      weiboCookie: store.weiboCookie,
      shortLoop: store.videoShortLoop,
      linkOpenMode: store.linkOpenMode,
      prime: true,
    );
    _primedArgs = args;
    _primeHot = false;
    _warmIdleTimer?.cancel();
    _warmIdleTimer = null;
    try {
      var t = _transport;
      if (t == null || !t.isOpen) {
        await prewarm();
        t = _transport;
      }
      if (gen != _warmGen || isOpen || t == null || !t.isOpen) {
        debugPrint('skip, 视频预boot让位, id: ${session.ref.id}, open: $isOpen');
        return;
      }
      await t.replace(
        args.encode(),
        size: videoWindowPrewarmSize,
        title: 'rssReader',
      );
    } catch (e) {
      debugPrint('skip, 视频窗口预boot失败, id: ${session.ref.id}, err: $e');
    }
  }

  void _releaseWarmIdle() {
    _warmIdleTimer?.cancel();
    _warmIdleTimer = null;
    if (isOpen || !_primeHot) return;
    debugPrint('done, 预boot空闲超时释放解码器');
    _primedArgs = null;
    _primeHot = false;
    _stopWindowAudio();
  }

  Future<VideoWindowResult> open({
    required AppStore store,
    required VideoSession session,
    required RssVideoRef ref,
    required Size viewport,
    required BuildContext context,
    String author = '',
    int feedServerId = 0,
    bool? playing,
  }) async {
    if (isOpen) {
      _finish(
        VideoWindowResult(position: _lastPosition, playing: false),
      );
    }
    _store = store;
    _session = session;
    _ref = ref;
    _openerContext = context;
    _attachStoreListener(store);
    _attachSessionListener(session);
    _installHandler();
    final stream = session.stream;
    final c = session.controller;
    final handoffPlaying = playing ?? session.displayPlaying;
    _handoffPlaying = handoffPlaying;
    _swapReady = false;
    _readyShown = false;
    _firstFrameSeen = false;
    _windowShown = false;
    _warmGen++;
    _showFallback?.cancel();
    _showFallback = null;
    final args = VideoWindowArgs(
      ref: ref,
      url: stream?.url ?? c?.dataSource ?? '',
      headers: stream?.headers ?? const {},
      qualities: stream?.qualities ?? const [],
      quality: stream?.quality ?? 0,
      position: c?.value.position ?? Duration.zero,
      playing: handoffPlaying,
      volume: store.videoVolume,
      author: author,
      feedServerId: feedServerId,
      biliCookie: store.biliSessdata,
      weiboCookie: store.weiboCookie,
      shortLoop: store.videoShortLoop,
      linkOpenMode: store.linkOpenMode,
    );
    if (args.url.isEmpty) {
      return VideoWindowResult(position: args.position, playing: handoffPlaying);
    }
    final done = Completer<VideoWindowResult>();
    _done = done;
    _lastPosition = args.position;
    _lastPlaying = handoffPlaying;
    _lastEnded = false;
    _lastBeat = clock.now();
    _openedAt = clock.now();
    final transport = _transport ??=
        (videoWindowTransportFactory ?? _NativeVideoWindowTransport.new)();
    unawaited(_vanishSub?.cancel());
    _vanishSub = transport.onVanished.listen((_) => _finishFromLast());
    final size = videoWindowOpenSize(store.videoWindowSize, viewport);
    _openedSize = size;
    windowOpening.value = true;
    final primed = _primedArgs;
    final hot = _primeHot &&
        primed != null &&
        transport.isOpen &&
        primed.ref.provider == ref.provider &&
        primed.ref.id == ref.id &&
        primed.url == args.url &&
        primed.quality == args.quality;
    try {
      if (hot) {
        await transport.configure(size: size, title: ref.label);
        await transport.sendMeta(args.encode());
        _readyShown = true;
        if (handoffPlaying) {
          debugPrint(
            'done, 全屏热交接发播, pos: ${args.position.inMilliseconds}ms',
          );
          unawaited(transport.sendPlay(args.position));
          _armShowFallback();
        } else {
          unawaited(_pauseInlineForHandoff());
          unawaited(transport.sendPause(args.position));
          _swapReady = true;
          _firstFrameSeen = true;
          _maybeShowWindow();
        }
      } else if (transport.isOpen) {
        _primedArgs = null;
        _primeHot = false;
        await transport.replace(args.encode(), size: size, title: ref.label);
      } else {
        await transport.open(args.encode(), size: size, title: ref.label);
      }
    } catch (e) {
      debugPrint('fail, 视频窗口打开失败, id: ${ref.id}, err: $e');
      _transport = null;
      _finish(VideoWindowResult(position: args.position, playing: handoffPlaying));
      return done.future;
    }
    _watchdog?.cancel();
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      final beat = _lastBeat;
      final opened = _openedAt;
      if (beat == null || opened == null) return;
      final now = clock.now();
      if (now.difference(opened) < videoWindowStaleAfter) return;
      if (now.difference(beat) > videoWindowStaleAfter) _finishFromLast();
    });
    return done.future;
  }

  void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    final install = videoWindowHandlerInstallOverride;
    if (install != null) {
      install(_handle);
      return;
    }
    unawaited(_controlChannel.setMethodCallHandler((call) async {
      return _handle(call.method, call.arguments);
    }));
  }

  Future<Object?> _handle(String method, Object? raw) async {
    if (method == 'released') {
      if (isOpen) return null;
      _primedArgs = null;
      _primeHot = false;
      _warmIdleTimer?.cancel();
      _warmIdleTimer = null;
      debugPrint('done, 视频窗口退场保留隐藏复用');
      return null;
    }
    if (method == 'primed') {
      if (isOpen) return null;
      _primeHot = true;
      _warmIdleTimer?.cancel();
      _warmIdleTimer = Timer(videoWindowWarmIdleTTL, _releaseWarmIdle);
      debugPrint('done, 视频窗口预boot就绪');
      return null;
    }
    final args = raw is Map ? raw : const {};
    final store = _store;
    final done = _done;
    if (done == null || done.isCompleted) return null;
    switch (method) {
      case 'heartbeat':
        _lastBeat = clock.now();
        _lastPosition = Duration(
          milliseconds: args['positionMs'] as int? ?? 0,
        );
        _lastPlaying = args['playing'] as bool? ?? false;
        _lastEnded = args['ended'] as bool? ?? false;
        _session?.syncRemotePlaying(_lastPlaying);
        return null;
      case 'ready':
        if (_readyShown) return null;
        _readyShown = true;
        _lastBeat = clock.now();
        final inline = _session;
        final t = _transport;
        if (_handoffPlaying && t != null) {
          final pos = inline?.controller?.value.position ?? _lastPosition;
          debugPrint(
            'done, 全屏交接发播, pos: ${pos.inMilliseconds}ms',
          );
          _firstFrameSeen = false;
          unawaited(t.sendPlay(pos));
        } else {
          unawaited(inline?.pauseForWindow());
        }
        _maybeShowWindow();
        _armShowFallback();
        return null;
      case 'first-frame':
        _firstFrameSeen = true;
        _maybeShowWindow();
        return null;
      case 'handoff-playing':
        _handoffPlaying = true;
        final inline = _session;
        final t = _transport;
        final mainPos =
            inline?.controller?.value.position ?? _lastPosition;
        final childPos = Duration(
          milliseconds: args['positionMs'] as int? ?? 0,
        );
        final drift = mainPos - childPos;
        debugPrint(
          'done, 全屏主窗暂停交接, pos: ${mainPos.inMilliseconds}ms, '
          'drift: ${drift.inMilliseconds}ms',
        );
        final playingNow = inline == null
            ? _handoffPlaying
            : !inline.userPaused && !inline.ended;
        unawaited(() async {
          await _pauseInlineForHandoff();
          if (done.isCompleted) return;
          if (t != null) {
            unawaited(playingNow ? t.sendAudio() : t.sendPause());
          }
          _swapReady = true;
          _maybeShowWindow();
        }());
        return null;
      case 'closed':
        if (_done != null && !_done!.isCompleted) {
          if (!_readyShown) {
            _finish(
              VideoWindowResult(
                position: _lastPosition,
                playing: _handoffPlaying,
              ),
            );
            _stopWindowAudio();
          } else {
            _finish(
              VideoWindowResult(
                position: Duration(
                  milliseconds: args['positionMs'] as int? ?? 0,
                ),
                playing: args['playing'] as bool? ?? false,
                ended: args['ended'] as bool? ?? false,
              ),
            );
            _releaseTimer?.cancel();
            _releaseTimer = Timer(
              const Duration(milliseconds: 1500),
              _stopWindowAudio,
            );
          }
        }
        return null;
      case 'resized':
        final w = (args['width'] as num? ?? 0).toDouble();
        final h = (args['height'] as num? ?? 0).toDouble();
        final size = Size(
          w.clamp(videoWindowMinSize.width, double.infinity),
          h.clamp(videoWindowMinSize.height, double.infinity),
        );
        if (!isOpen || store == null || !_windowShown) {
          debugPrint('skip, 视频窗口未亮窗不记尺寸, size: $size');
          return null;
        }
        if (size == _openedSize && store.videoWindowSize == null) {
          debugPrint('skip, 视频窗口尺寸回声不记录, size: $size');
          return null;
        }
        await store.setVideoWindowSize(size);
        return null;
      case 'volume':
        if (store != null) {
          final v = (args['value'] as num? ?? 1.0).toDouble();
          await store.setVideoVolume(
            v,
            author: args['author'] as String?,
            feedServerId: args['feedServerId'] as int?,
          );
        }
        return null;
      case 'progress':
        final key = args['key'] as String? ?? '';
        if (store != null && key.isNotEmpty) {
          await store.rememberVideoProgress(
            key,
            positionMs: args['p'] as int? ?? 0,
            durationMs: args['d'] as int? ?? 0,
          );
        }
        return null;
      case 'progress-reset':
        final key = args['key'] as String? ?? '';
        if (store != null && key.isNotEmpty) {
          await store.resetVideoProgress(
            key,
            durationMs: args['d'] as int? ?? 0,
          );
        }
        return null;
      case 'gone':
        final key = args['key'] as String? ?? '';
        if (store != null && key.isNotEmpty) {
          await store.markVideoGone(key);
        }
        return null;
      case 'open-page':
        final url = args['url'] as String? ?? '';
        final ctx = _openerContext;
        if (store != null && url.isNotEmpty && ctx != null && ctx.mounted) {
          unawaited(openRssLink(store, url));
        }
        return null;
      case 'copy-link':
        final url = args['url'] as String? ?? '';
        final ctx = _openerContext;
        if (url.isNotEmpty && ctx != null && ctx.mounted) {
          await copyText(ctx, url);
        }
        return null;
      case 'save-as':
        final ctx = _openerContext;
        final store = _store;
        final ref = _ref;
        final session = _session;
        if (store != null && ref != null && session != null && ctx != null && ctx.mounted) {
          await saveVideoAs(ctx, store: store, ref: ref, session: session);
        }
        return null;
      case 'cache-lookup':
        final hit = await videoCache.lookup(
          args['videoKey'] as String? ?? '',
          quality: args['quality'] as int?,
        );
        if (hit == null) return null;
        return {
          'url': hit.url,
          'quality': hit.quality,
          'qualities': [
            for (final q in hit.qualities) {'id': q.id, 'label': q.label},
          ],
        };
      case 'cache-stream':
        final spec = _specFromJson(args['spec']);
        if (spec == null) return null;
        return videoCache.streamUrl(spec);
      case 'cache-enqueue':
        final spec = _specFromJson(args['spec']);
        if (spec != null) videoCache.enqueue(spec);
        return null;
    }
    return null;
  }

  void _finishFromLast() {
    _primedArgs = null;
    _primeHot = false;
    _warmIdleTimer?.cancel();
    _warmIdleTimer = null;
    if (!isOpen) return;
    _finish(
      VideoWindowResult(
        position: _lastPosition,
        playing: _readyShown ? _lastPlaying : _handoffPlaying,
        ended: _readyShown ? _lastEnded : false,
      ),
    );
    _stopWindowAudio();
  }

  void _finish(VideoWindowResult result) {
    final done = _done;
    if (done == null || done.isCompleted) return;
    _watchdog?.cancel();
    _watchdog = null;
    _showFallback?.cancel();
    _showFallback = null;
    _detachStoreListener();
    _detachSessionListener();
    _session?.syncRemotePlaying(null);
    windowOpening.value = false;
    done.complete(result);
  }
}

final videoWindowHost = VideoWindowHost();

VideoCacheSpec? _specFromJson(Object? raw) {
  if (raw is! Map) return null;
  final videoKey = raw['videoKey'] as String? ?? '';
  if (videoKey.isEmpty) return null;
  return VideoCacheSpec(
    videoKey: videoKey,
    quality: raw['quality'] as int? ?? 0,
    parts: [
      for (final p in (raw['parts'] as List? ?? const []))
        if (p is Map)
          VideoCachePart(
            role: p['role'] as String? ?? '',
            urls: [
              for (final u in (p['urls'] as List? ?? const []))
                if (u is String) u,
            ],
          ),
    ],
    headers: {
      for (final e in (raw['headers'] as Map? ?? const {}).entries)
        '${e.key}': '${e.value}',
    },
    manifestTemplate: raw['manifestTemplate'] as String?,
    qualities: [
      for (final q in (raw['qualities'] as List? ?? const []))
        if (q is Map && q['id'] is int)
          VideoCacheQuality(
            id: q['id'] as int,
            label: q['label'] as String? ?? '',
          ),
    ],
    durationMs: raw['durationMs'] as int?,
    sizeBytes: raw['sizeBytes'] as int?,
    trigger: raw['trigger'] as String? ?? 'play',
    allowMetered: raw['allowMetered'] as bool? ?? false,
  );
}

Map<String, Object?> videoCacheSpecJson(VideoCacheSpec spec) => {
  'videoKey': spec.videoKey,
  'quality': spec.quality,
  'parts': [
    for (final p in spec.parts) {'role': p.role, 'urls': p.urls},
  ],
  'headers': spec.headers,
  'manifestTemplate': spec.manifestTemplate,
  'qualities': [
    for (final q in spec.qualities) {'id': q.id, 'label': q.label},
  ],
  'durationMs': spec.durationMs,
  'sizeBytes': spec.sizeBytes,
  'trigger': spec.trigger,
  'allowMetered': spec.allowMetered,
};