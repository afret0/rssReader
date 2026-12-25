import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../data/video_cache.dart';
import '../data/video_cache_engine.dart';
import '../data/video_window_db.dart';
import '../state/app_store.dart';
import '../video_gain.dart';
import 'theme.dart';
import 'video_viewer.dart';
import 'video_volume.dart';
import 'video_window.dart';

class _WindowVideoCache extends VideoCache {
  @override
  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async {
    try {
      final raw = await videoWindowCall('cache-lookup', {
        'videoKey': videoKey,
        'quality': quality,
      });
      if (raw is! Map) return null;
      final url = raw['url'] as String? ?? '';
      if (url.isEmpty) return null;
      return VideoCacheHit(
        url: url,
        quality: raw['quality'] as int? ?? 0,
        qualities: [
          for (final q in (raw['qualities'] as List? ?? const []))
            if (q is Map && q['id'] is int)
              VideoCacheQuality(
                id: q['id'] as int,
                label: q['label'] as String? ?? '',
              ),
        ],
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> streamUrl(VideoCacheSpec spec) async {
    try {
      final raw = await videoWindowCall('cache-stream', {
        'spec': videoCacheSpecJson(spec),
      });
      return raw is String && raw.isNotEmpty ? raw : null;
    } catch (_) {
      return null;
    }
  }

  @override
  void enqueue(VideoCacheSpec spec) {
    unawaited(
      videoWindowCall('cache-enqueue', {'spec': videoCacheSpecJson(spec)})
          .catchError((Object _) => null),
    );
  }
}

class _WindowStore extends AppStore {
  _WindowStore(super.db, {super.httpClient});

  @override
  Future<void> setVideoVolume(
    double volume, {
    String? author,
    int? feedServerId,
  }) async {
    final v = volume.isNaN ? 1.0 : volume.clamp(0.0, videoVolumeMax);
    videoVolume = v;
    videoVolumeNotifier.value = v;
    if (author != null && author.isNotEmpty && v > 0) {
      authorVolumes[author] = v;
    } else if (feedServerId != null && feedServerId > 0 && v > 0) {
      feedVolumes['$feedServerId'] = v;
    }
    await videoWindowCall('volume', {
      'value': v,
      'author': author,
      'feedServerId': feedServerId,
    });
  }

  @override
  Future<void> rememberVideoProgress(
    String videoKey, {
    required int positionMs,
    required int durationMs,
  }) async {
    await videoWindowCall('progress', {
      'key': videoKey,
      'p': positionMs,
      'd': durationMs,
    });
  }

  @override
  Future<void> resetVideoProgress(
    String videoKey, {
    required int durationMs,
  }) async {
    await videoWindowCall('progress-reset', {'key': videoKey, 'd': durationMs});
  }

  @override
  Future<void> markVideoGone(String videoKey) async {
    videoGone.add(videoKey);
    await videoWindowCall('gone', {'key': videoKey});
  }

  @override
  Future<void> clearVideoGone(String videoKey) async {
    videoGone.remove(videoKey);
  }
}

class VideoWindowApp extends StatefulWidget {
  final String arguments;
  final AppStore? store;
  const VideoWindowApp({super.key, required this.arguments, this.store});

  @override
  State<VideoWindowApp> createState() => _VideoWindowAppState();
}

class _VideoWindowAppState extends State<VideoWindowApp>
    with WidgetsBindingObserver {
  VideoWindowArgs? _args;
  AppStore? _store;
  VideoSession? _session;
  VideoWindowSelf? _self;
  Timer? _heartbeat;
  Timer? _resizeSave;
  int _gen = 0;
  bool _readySent = false;
  bool _selfClosed = false;
  bool _firstFrameSent = false;
  bool _releasedSent = false;
  bool _primedSent = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    videoCacheOverride = _WindowVideoCache();
    if (widget.arguments == videoWindowPrewarmArgs) {
      _self = videoWindowSelf();
      _self!.onMessage(_onHostMessage);
      return;
    }
    final args = VideoWindowArgs.decode(widget.arguments);
    if (args == null) {
      _error = '视频窗口参数无效';
      return;
    }
    _args = args;
    _self = videoWindowSelf();
    _self!.onMessage(_onHostMessage);
    _start(args);
  }

  void _start(VideoWindowArgs args) {
    final gen = ++_gen;
    _readySent = false;
    _firstFrameSent = false;
    _releasedSent = false;
    _primedSent = false;
    _selfClosed = false;
    _error = '';
    _heartbeat?.cancel();
    final oldStore = _store;
    final oldSession = _session;
    _session = null;
    _store = null;
    oldSession?.release();
    if (oldStore != null && widget.store == null) {
      unawaited(oldStore.db.close());
    }
    final store = widget.store ??
        _WindowStore(videoWindowDb(), httpClient: http.Client());
    store.biliSessdata = args.biliCookie;
    store.weiboCookie = args.weiboCookie;
    store.videoVolume = args.volume;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && gen == _gen) videoVolumeNotifier.value = args.volume;
    });
    store.videoShortLoop = args.shortLoop;
    store.linkOpenMode = args.linkOpenMode;
    if (args.author.isNotEmpty) {
      store.authorVolumes[args.author] = args.volume;
    } else if (args.feedServerId > 0) {
      store.feedVolumes['${args.feedServerId}'] = args.volume;
    }
    final session = VideoSession(
      store,
      args.ref,
      volumeAuthor: args.author,
      volumeFeedId: args.feedServerId,
    );
    _args = args;
    _store = store;
    _session = session;
    session.addListener(_onSession);
    _heartbeat = Timer.periodic(videoWindowHeartbeatGap, (_) => _beat());
    unawaited(() async {
      try {
        await session.bootFromStream(
          args.stream,
          startAt: args.position,
          autoplay: false,
        );
        if (gen != _gen || !mounted) return;
        if (args.prime) {
          final c = session.controller;
          if (c != null) {
            await applyVideoGain(c, 0);
            if (gen != _gen || !mounted) return;
            c.value = c.value.copyWith(volume: 0);
          }
          _maybeSendPrimed();
          return;
        }
        _maybeSendReady();
        final c = session.controller;
        if (c != null && !args.playing) {
          await videoFirstFrame(c);
          if (gen != _gen || !mounted || _firstFrameSent) return;
          _firstFrameSent = true;
          unawaited(
            videoWindowCall('first-frame', const {}).catchError((Object _) => null),
          );
        }
      } catch (e) {
        if (gen != _gen || !mounted) return;
        debugPrint('fail, 视频窗口起播失败, id: ${args.ref.id}, err: $e');
        _close(args.position);
      }
    }());
    if (mounted) setState(() {});
  }

  Future<Object?> _onHostMessage(MethodCall call) async {
    if (call.method == 'rss-video-open') {
      final args = VideoWindowArgs.decode(call.arguments as String? ?? '');
      if (args != null && mounted) _start(args);
    } else if (call.method == 'rss-video-close') {
      _releaseFromHost();
    } else if (call.method == 'rss-video-audio') {
      unawaited(_session?.unmuteHandoff());
    } else if (call.method == 'rss-video-meta') {
      final meta = VideoWindowArgs.decode(call.arguments as String? ?? '');
      final store = _store;
      if (meta != null && store != null && mounted) {
        store.videoVolume = meta.volume;
        store.videoShortLoop = meta.shortLoop;
        store.linkOpenMode = meta.linkOpenMode;
        store.biliSessdata = meta.biliCookie;
        store.weiboCookie = meta.weiboCookie;
        if (meta.author.isNotEmpty) {
          store.authorVolumes[meta.author] = meta.volume;
        } else if (meta.feedServerId > 0) {
          store.feedVolumes['${meta.feedServerId}'] = meta.volume;
        }
        videoVolumeNotifier.value = meta.volume;
        _session?.applyRemoteQualities(meta.qualities);
      }
    } else if (call.method == 'rss-video-pause') {
      final s = _session;
      final ms = int.tryParse(call.arguments as String? ?? '');
      if (s != null) {
        if (s.displayPlaying) s.togglePlay();
        final c = s.controller;
        if (ms != null && c != null && c.value.isInitialized) {
          final target = Duration(milliseconds: ms);
          final clamped = target > c.value.duration ? c.value.duration : target;
          if (clamped != c.value.position) {
            unawaited(seekVideoNow(c, clamped));
          }
        }
      }
      _beat();
    } else if (call.method == 'rss-video-toggle') {
      _session?.togglePlay();
      _beat();
    } else if (call.method == 'rss-video-play') {
      final ms = int.tryParse(call.arguments as String? ?? '') ?? 0;
      final session = _session;
      if (session != null && mounted) {
        unawaited(() async {
          await session.playFromHandoff(Duration(milliseconds: ms));
          if (!mounted) return;
          _firstFrameSent = true;
          unawaited(
            videoWindowCall('first-frame', const {}).catchError((Object _) => null),
          );
          await videoWindowCall('handoff-playing', {
            'positionMs':
                session.controller?.value.position.inMilliseconds ?? ms,
          }).catchError((Object _) => null);
          _beat();
        }());
      }
    }
    return null;
  }

  void _releaseFromHost() {
    final gen = _gen;
    _heartbeat?.cancel();
    _heartbeat = null;
    _resizeSave?.cancel();
    _resizeSave = null;
    unawaited(() async {
      if (!_selfClosed) {
        _selfClosed = true;
        try {
          await _self?.close();
        } catch (e) {
          debugPrint('skip, 视频窗口自隐失败, err: $e');
        }
      }
      final session = _session;
      final store = _store;
      await session?.fadeOutForRelease();
      session?.removeListener(_onSession);
      session?.release();
      if (store != null && widget.store == null) {
        unawaited(store.db.close());
      }
      if (gen != _gen) return;
      if (mounted) {
        setState(() {
          _args = null;
          _store = null;
          _session = null;
          _selfClosed = false;
        });
      }
      if (_releasedSent) return;
      _releasedSent = true;
      unawaited(
        videoWindowCall('released', const {}).catchError((Object _) => null),
      );
    }());
  }

  void _maybeSendReady() {
    if (_readySent || !mounted) return;
    final c = _session?.controller;
    if (c == null || !c.value.isInitialized || c.value.size.width <= 0) return;
    _readySent = true;
    unawaited(
      videoWindowCall('ready', const {}).catchError((Object _) => null),
    );
  }

  void _maybeSendPrimed() {
    if (_primedSent || !mounted) return;
    final c = _session?.controller;
    if (c == null || !c.value.isInitialized || c.value.size.width <= 0) return;
    _primedSent = true;
    unawaited(
      videoWindowCall('primed', const {}).catchError((Object _) => null),
    );
  }

  void _onSession() {
    if (!mounted) return;
    if (_args?.prime == true) {
      _maybeSendPrimed();
    } else {
      _maybeSendReady();
    }
    setState(() {});
  }

  @override
  void didChangeMetrics() {
    _resizeSave?.cancel();
    _resizeSave = Timer(videoWindowResizeSaveDelay, _reportWindowSize);
  }

  void _reportWindowSize() {
    if (!mounted) return;
    final view = View.of(context);
    final size = view.physicalSize / view.devicePixelRatio;
    if (size.isEmpty) return;
    unawaited(
      videoWindowCall('resized', {
        'width': size.width,
        'height': size.height,
      }).catchError((Object _) => null),
    );
  }

  void _beat() {
    final session = _session;
    if (session == null) return;
    unawaited(
      videoWindowCall('heartbeat', {
        'positionMs': session.progressPosition.inMilliseconds,
        'playing': session.displayPlaying,
        'ended': session.showReplay,
      }).catchError((Object _) => null),
    );
  }

  void _close(Duration position) {
    final session = _session;
    _heartbeat?.cancel();
    _heartbeat = null;
    _resizeSave?.cancel();
    _resizeSave = null;
    _reportWindowSize();
    final playing = session?.displayPlaying ?? false;
    final ended = session?.showReplay ?? false;
    session?.muteForExit();
    unawaited(() async {
      try {
        await videoWindowCall('closed', {
          'positionMs': position.inMilliseconds,
          'playing': playing,
          'ended': ended,
        });
      } catch (_) {}
    }());
  }

  @override
  void dispose() {
    _gen++;
    WidgetsBinding.instance.removeObserver(this);
    _resizeSave?.cancel();
    _heartbeat?.cancel();
    _session?.removeListener(_onSession);
    _session?.release();
    final store = _store;
    if (store != null && widget.store == null) {
      unawaited(store.db.close());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final args = _args;
    final store = _store;
    final session = _session;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildRssTheme(Brightness.dark),
      home: args == null || store == null || session == null
          ? Scaffold(
              backgroundColor: Colors.black,
              body: Center(
                child: Text(
                  _error.isEmpty ? '视频加载中…' : _error,
                  style: const TextStyle(color: Colors.white54, fontSize: 13),
                ),
              ),
            )
          : VideoViewerPage(
              key: ValueKey(_gen),
              store: store,
              ref: args.ref,
              session: session,
              showClose: false,
              onClose: _close,
              onOpenLink: (url) async {
                await videoWindowCall('open-page', {'url': url});
              },
              onCopyLink: (url) async {
                await videoWindowCall('copy-link', {'url': url});
              },
              onSaveAs: () async {
                await videoWindowCall('save-as', {});
              },
            ),
        );
  }
}