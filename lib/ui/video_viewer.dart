import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../data/bili_manifest.dart';
import '../data/video_cache.dart';
import '../data/video_cache_engine.dart';
import '../data/video_progress_sync.dart';
import '../data/video_source.dart';
import '../state/app_store.dart';
import '../video_gain.dart';
import '../window_setup.dart';
import 'asset_resize.dart';
import 'image_fallback.dart';
import 'rss_image.dart';
import 'rss_widgets.dart';
import 'swipe_back_scope.dart';
import 'theme.dart';
import 'video_progress.dart';
import 'video_save_as.dart';
import 'video_volume.dart';
import 'video_window.dart';

const videoAutoplayRetryLimit = 2;
const videoAutoplayRetryGap = Duration(seconds: 5);
const videoAutoplayRetryCooldown = Duration(seconds: 30);
const videoShortLoopMax = Duration(seconds: 15);
const videoEofSlack = Duration(milliseconds: 250);
const videoResumeBufferPoll = Duration(milliseconds: 50);
const videoResumeBufferSeconds = 3.0;
const videoResumeBufferWaitCap = Duration(seconds: 20);
const videoAspectAnim = Duration(milliseconds: 350);
const videoPosterFadeAnim = Duration(milliseconds: 220);

VideoPlayerController? _activeInlineController;

final Map<String, Future<String>> _biliCoverFetches = {};

@visibleForTesting
void debugClearBiliCoverCache() => _biliCoverFetches.clear();

String _fmtVideoTime(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

class VideoSession extends ChangeNotifier {
  final AppStore store;
  final RssVideoRef ref;
  final String volumeAuthor;
  final int volumeFeedId;
  VideoPlayerController? controller;
  VideoStream? stream;
  bool starting = false;
  bool preloading = false;
  Future<void>? _preloadRun;
  bool switching = false;
  bool Function()? playbackAllowed;
  bool Function()? foregroundAllowed;
  bool userPaused = false;
  bool autoPaused = false;
  bool ended = false;
  bool carouselLinked = false;
  bool? _loopApplied;
  bool _loopRestarted = false;
  Duration lastPosition = Duration.zero;
  Duration lastDuration = Duration.zero;
  double? lastAspect;
  bool _playingIntent = false;
  int _gen = 0;
  int _progressWriteAt = 0;
  bool _resumeChecked = false;
  bool _playedOnce = false;

  static const progressWriteGapMs = 5000;

  String get _videoKey => '${ref.provider.name}:${ref.id}';

  static final Map<VideoPlayerController, VideoSession> _byController = {};
  static final Set<VideoSession> _sessions = {};
  static bool _lifecycleInstalled = false;
  static final Set<VoidCallback> _foregroundWake = {};

  static void _installLifecycle() {
    if (_lifecycleInstalled) return;
    _lifecycleInstalled = true;
    WidgetsBinding.instance.addObserver(_VideoBackgroundObserver());
  }

  static void registerForegroundWake(VoidCallback cb) =>
      _foregroundWake.add(cb);
  static void unregisterForegroundWake(VoidCallback cb) =>
      _foregroundWake.remove(cb);

  static void _pauseAllForBackground(String state) {
    var paused = 0;
    for (final s in _sessions.toList()) {
      s._cancelFrameRepaint();
      s._flushProgress();
      final c = s.controller;
      if (c == null || !s.mayBeAudible) continue;
      s.autoPaused = true;
      unawaited(pauseVideoNow(c));
      s.notifyListeners();
      paused++;
    }
    if (paused > 0) {
      debugPrint(
        'done, 切后台暂停播放, state: $state, paused: $paused, '
        'sessions: ${_sessions.length}',
      );
    }
  }

  static void _wakeAllForForeground() {
    for (final cb in _foregroundWake.toList()) {
      cb();
    }
    for (final s in _sessions.toList()) {
      s._scheduleFrameRepaint();
    }
  }

  static const frameRepaintDelays = [
    Duration(milliseconds: 300),
    Duration(milliseconds: 1000),
    Duration(milliseconds: 2500),
  ];
  static const frameRepaintUnmuteGrace = Duration(milliseconds: 600);
  final List<Timer> _repaintTimers = [];

  void _cancelFrameRepaint() {
    for (final t in _repaintTimers) {
      t.cancel();
    }
    _repaintTimers.clear();
  }

  void _scheduleFrameRepaint() {
    _cancelFrameRepaint();
    if (_released || displayPlaying) return;
    final c = controller;
    if (c == null || !c.value.isInitialized || hasError) return;
    final gen = _gen;
    debugPrint(
      'done, 后台返回补画暂停帧, provider: ${ref.provider.name}, id: ${ref.id}, '
      'position: ${c.value.position.inMilliseconds}ms',
    );
    unawaited(setVideoMuteNow(c, true));
    for (final delay in frameRepaintDelays) {
      _repaintTimers.add(
        Timer(delay, () {
          if (_released || gen != _gen || !identical(controller, c)) return;
          if (displayPlaying || hasError || !c.value.isInitialized) return;
          unawaited(seekVideoNow(c, c.value.position));
        }),
      );
    }
    _repaintTimers.add(
      Timer(frameRepaintDelays.last + frameRepaintUnmuteGrace, () {
        if (_released || gen != _gen || !identical(controller, c)) return;
        unawaited(setVideoMuteNow(c, false));
      }),
    );
  }

  static bool get anyPlaying {
    for (final s in _sessions) {
      if (s.displayPlaying) return true;
    }
    return false;
  }

  static bool toggleGlobal() {
    if (videoWindowHost.isOpen) {
      videoWindowHost.remoteToggle();
      return true;
    }
    for (final s in _sessions) {
      if (!s._released && s.displayPlaying) {
        s.togglePlay();
        return true;
      }
    }
    for (final s in _sessions) {
      if (!s._released &&
          !s.ended &&
          s.controller != null &&
          (s.foregroundAllowed?.call() ?? false)) {
        s.togglePlay();
        return true;
      }
    }
    return false;
  }

  bool get nativeLooping => _loopApplied == true;

  bool? remotePlaying;

  void syncRemotePlaying(bool? v) {
    if (remotePlaying == v) return;
    remotePlaying = v;
    notifyListeners();
  }

  void applyRemoteQualities(List<VideoQuality> tiers) {
    final s = stream;
    if (_released || s == null || tiers.isEmpty) return;
    if (videoQualitiesSame(s.qualities, tiers)) return;
    s.qualities = tiers;
    notifyListeners();
  }

  bool get _atEnd =>
      !nativeLooping &&
      (controller?.value.isCompleted ?? false) &&
      !(controller?.value.isPlaying ?? false);

  bool get displayPlaying {
    final remote = remotePlaying;
    if (remote != null) return remote;
    final c = controller;
    if (c == null || !c.value.isInitialized) return false;
    return _playingIntent &&
        !userPaused &&
        !autoPaused &&
        !ended &&
        !_atEnd;
  }

  bool get showReplay => ended || _atEnd;

  bool get atEof {
    final c = controller;
    if (c == null || !c.value.isInitialized || c.value.duration <= Duration.zero) {
      return ended;
    }
    if (nativeLooping) return false;
    return ended ||
        (!c.value.isPlaying &&
            (c.value.isCompleted ||
                c.value.position >= c.value.duration - videoEofSlack));
  }

  bool get _shortLoopWanted {
    final c = controller;
    if (carouselLinked ||
        !store.videoShortLoop ||
        c == null ||
        !c.value.isInitialized) {
      return false;
    }
    final d = c.value.duration;
    return d > Duration.zero && d <= videoShortLoopMax;
  }

  void syncShortLoop() {
    if (_released) return;
    final c = controller;
    if (c == null || !c.value.isInitialized) return;
    final want = _shortLoopWanted;
    if (_loopApplied == want) return;
    _loopApplied = want;
    unawaited(c.setLooping(want));
  }

  void _observeEnded() {
    final c = controller;
    if (c == null || !c.value.isInitialized) return;
    if (nativeLooping) {
      if (c.value.position < c.value.duration) _loopRestarted = false;
      return;
    }
    final eofByPosition =
        c.value.duration > Duration.zero &&
        !c.value.isPlaying &&
        c.value.position >= c.value.duration - videoEofSlack;
    final atEnd = c.value.isCompleted || eofByPosition;
    if (!atEnd ||
        c.value.isPlaying ||
        (c.value.isBuffering && !eofByPosition)) {
      if (c.value.position < c.value.duration) _loopRestarted = false;
      if (ended && c.value.isPlaying) {
        ended = false;
        _playingIntent = true;
        notifyListeners();
      }
      return;
    }
    if (_shortLoopWanted &&
        !userPaused &&
        !autoPaused &&
        !starting &&
        !switching &&
        !preloading) {
      if (!_loopRestarted) {
        _loopRestarted = true;
        unawaited(_loopFromZero(c));
      }
      return;
    }
    if (ended) return;
    ended = true;
    _playingIntent = false;
    unawaited(
      store.resetVideoProgress(
        _videoKey,
        durationMs: c.value.duration.inMilliseconds,
      ),
    );
    notifyListeners();
  }

  Duration _resumeStart(Duration requested) {
    if (_resumeChecked) return requested;
    _resumeChecked = true;
    if (requested > Duration.zero) return requested;
    final ms = store.videoResumePositionMs(_videoKey);
    if (ms == null || ms <= 0) return requested;
    debugPrint('done, 视频续播定位, key: $_videoKey, position: ${ms}ms');
    return Duration(milliseconds: ms);
  }

  void _recordProgressTick() {
    if (_released || !displayPlaying || starting || switching || preloading) {
      return;
    }
    _playedOnce = true;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _progressWriteAt < progressWriteGapMs) return;
    _flushProgress();
  }

  void _flushProgress() {
    if (remotePlaying != null) return;
    if (_released || ended || !_playedOnce) return;
    final c = controller;
    if (c == null || !c.value.isInitialized || c.value.hasError) return;
    final d = c.value.duration.inMilliseconds;
    if (d <= VideoProgressSync.localMinDurationMs) return;
    final p = c.value.position.inMilliseconds;
    if (p <= 0 || p >= d) return;
    _progressWriteAt = DateTime.now().millisecondsSinceEpoch;
    unawaited(
      store.rememberVideoProgress(_videoKey, positionMs: p, durationMs: d),
    );
  }

  Future<void> _loopFromZero(VideoPlayerController c) async {
    final gen = _gen;
    ended = false;
    await pauseVideoNow(c);
    if (_released || gen != _gen || !identical(controller, c)) return;
    await seekVideoNow(c, Duration.zero);
    if (_released || gen != _gen || !identical(controller, c)) return;
    if (userPaused || autoPaused) return;
    await playVideoNow(c);
    if (_released) return;
    notifyListeners();
  }

  bool get hasError => controller?.value.hasError ?? false;

  bool get mayBeAudible => controller != null && (displayPlaying || hasError);

  Duration get progressDuration {
    final c = controller;
    if (c != null && c.value.isInitialized && c.value.duration > Duration.zero) {
      return c.value.duration;
    }
    return lastDuration;
  }

  Duration get progressPosition {
    final c = controller;
    if (c != null && c.value.isInitialized && c.value.duration > Duration.zero) {
      return c.value.position;
    }
    return lastPosition;
  }

  Duration get _resumeAt {
    if (lastPosition <= Duration.zero) return Duration.zero;
    if (lastDuration > Duration.zero && lastPosition >= lastDuration) {
      return Duration.zero;
    }
    return lastPosition;
  }

  static const stallTimeout = Duration(seconds: 15);
  Duration _stallPos = Duration.zero;
  DateTime? _stallSince;
  bool _stallRecovering = false;
  bool _stallProbing = false;
  double _stallBuffered = -1;
  int _echoChecks = 0;
  int _stallPlayChecks = 0;
  bool _stallPlayReissued = false;
  bool _echoPauseBusy = false;
  Timer? _stallTimer;
  bool _released = false;

  @override
  void notifyListeners() {
    super.notifyListeners();
    _ensureStallWatch();
  }

  void _ensureStallWatch() {
    if (_released) return;
    final echoWatch =
        (autoPaused || userPaused) && !ended && controller != null;
    if ((displayPlaying || echoWatch) &&
        remotePlaying == null &&
        !_handoffBusy &&
        !starting &&
        !switching &&
        !preloading) {
      _stallTimer ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => checkStall(),
      );
    } else {
      _stallTimer?.cancel();
      _stallTimer = null;
    }
  }

  void checkStall() {
    _ensureStallWatch();
    final c = controller;
    if (c != null && c.value.isInitialized && atEof && !ended && !nativeLooping) {
      _observeEnded();
    }
    if (!displayPlaying &&
        (autoPaused || userPaused) &&
        !ended &&
        remotePlaying == null &&
        !_handoffBusy &&
        !starting &&
        !switching &&
        !preloading &&
        c != null &&
        c.value.isInitialized &&
        !_echoPauseBusy) {
      _echoPauseBusy = true;
      unawaited(_silenceEchoPlay(c));
    }
    if (c == null ||
        !c.value.isInitialized ||
        !displayPlaying ||
        atEof ||
        remotePlaying != null ||
        _handoffBusy ||
        starting ||
        switching ||
        preloading) {
      _stallSince = null;
      _stallRecovering = false;
      _stallBuffered = -1;
      _echoChecks = 0;
      _stallPlayChecks = 0;
      _stallPlayReissued = false;
      return;
    }
    if (!c.value.isPlaying) {
      _echoChecks++;
      if (_echoChecks >= 2) {
        _echoChecks = 0;
        debugPrint(
          'done, 意图在播但播放器暂停补发播放, provider: ${ref.provider.name}, '
          'id: ${ref.id}, position: ${c.value.position.inMilliseconds}ms, '
          'buffering: ${c.value.isBuffering}',
        );
        unawaited(playVideoNow(c));
      }
    } else {
      _echoChecks = 0;
    }
    final at = c.value.position;
    final now = clock.now();
    if (at != _stallPos) {
      _stallPos = at;
      _stallSince = now;
      _stallRecovering = false;
      _stallBuffered = -1;
      _stallPlayChecks = 0;
      _stallPlayReissued = false;
      return;
    }
    _stallSince ??= now;
    if (_stallBuffered < 0) unawaited(_markStallBuffered(c, at));
    if (!c.value.isBuffering && c.value.isPlaying && !_stallPlayReissued) {
      _stallPlayChecks++;
      if (_stallPlayChecks >= 3) {
        _stallPlayReissued = true;
        debugPrint(
          'done, 位置停住疑似暂停回声补发播放, provider: ${ref.provider.name}, '
          'id: ${ref.id}, position: ${at.inMilliseconds}ms',
        );
        unawaited(playVideoNow(c));
      }
    }
    final stalled = now.difference(_stallSince!);
    if (_stallRecovering || stalled < stallTimeout) return;
    unawaited(_recoverIfFrozen(c, at, stalled));
  }

  Future<void> _silenceEchoPlay(VideoPlayerController c) async {
    try {
      final bool playing;
      try {
        playing = await videoActualPlaying(
          c,
        ).timeout(const Duration(seconds: 2), onTimeout: () => false);
      } catch (_) {
        return;
      }
      if (_released ||
          !identical(controller, c) ||
          displayPlaying ||
          remotePlaying != null ||
          _handoffBusy ||
          starting ||
          switching ||
          preloading ||
          !playing) {
        return;
      }
      debugPrint(
        'done, 意图已停但播放器仍在播补发暂停, provider: ${ref.provider.name}, '
        'id: ${ref.id}, position: ${c.value.position.inMilliseconds}ms, '
        'valuePlaying: ${c.value.isPlaying}',
      );
      await pauseVideoNow(c);
    } finally {
      _echoPauseBusy = false;
    }
  }

  Future<void> _markStallBuffered(VideoPlayerController c, Duration at) async {
    final buffered = await videoBufferedSeconds(c);
    if (_released || !identical(controller, c) || c.value.position != at) return;
    if (_stallBuffered < 0) _stallBuffered = buffered;
  }

  Future<void> _recoverIfFrozen(
    VideoPlayerController c,
    Duration at,
    Duration stalled,
  ) async {
    if (_stallRecovering || _stallProbing) return;
    _stallProbing = true;
    try {
      final buffered = await videoBufferedSeconds(c);
      if (_released || !identical(controller, c) || !displayPlaying) return;
      if (c.value.position != at) return;
      if (_stallBuffered < 0) {
        _stallBuffered = buffered;
        _stallSince = clock.now();
        return;
      }
      if (c.value.isBuffering && buffered > _stallBuffered + 0.05) {
        debugPrint(
          'skip, 位置停住但缓冲仍在增长不重取流, provider: ${ref.provider.name}, '
          'id: ${ref.id}, buffered: ${_stallBuffered.toStringAsFixed(2)} -> '
          '${buffered.toStringAsFixed(2)}s, stall: ${stalled.inSeconds}s',
        );
        _stallBuffered = buffered;
        _stallSince = clock.now();
        return;
      }
      if (_stallRecovering) return;
      _stallRecovering = true;
      debugPrint(
        'fail, 播放失速自动重取流, provider: ${ref.provider.name}, id: ${ref.id}, '
        'position: ${at.inMilliseconds}ms, stall: ${stalled.inSeconds}s, '
        'buffered: ${buffered.toStringAsFixed(2)}s',
      );
      unawaited(
        recover(surfaceFailure: true).catchError((Object e) {
          if (_released) return;
          debugPrint(
            'fail, 失速重取流失败回退封面, provider: ${ref.provider.name}, '
            'id: ${ref.id}, err: $e',
          );
          dropController();
          recoverDropped = true;
          notifyListeners();
        }),
      );
    } finally {
      _stallProbing = false;
    }
  }

  int _rebufferGen = 0;
  bool _rebufferWaiting = false;

  void _onControllerValue() {
    _ensureStallWatch();
    _observeEnded();
    _maybeResumeRebuffer();
  }

  void _maybeResumeRebuffer() {
    final c = controller;
    if (c == null || !c.value.isInitialized || _released) return;
    if (!c.value.isBuffering ||
        !displayPlaying ||
        atEof ||
        starting ||
        switching ||
        preloading ||
        _rebufferWaiting) {
      return;
    }
    _rebufferWaiting = true;
    final gen = ++_rebufferGen;
    unawaited(() async {
      final sw = Stopwatch()..start();
      final deadline = clock.now().add(videoResumeBufferWaitCap);
      while (!_released &&
          gen == _rebufferGen &&
          identical(controller, c) &&
          c.value.isBuffering &&
          displayPlaying &&
          !atEof &&
          clock.now().isBefore(deadline)) {
        final buffered = await videoBufferedSeconds(c);
        if (buffered >= videoResumeBufferSeconds) {
          if (!_released &&
              gen == _rebufferGen &&
              identical(controller, c) &&
              displayPlaying &&
              !atEof) {
            await playVideoNow(c);
            debugPrint(
              'done, 播中缓冲补足续播, provider: ${ref.provider.name}, '
              'id: ${ref.id}, buffered: ${buffered.toStringAsFixed(2)}s, '
              'wait: ${sw.elapsedMilliseconds}ms',
            );
          }
          break;
        }
        await Future<void>.delayed(videoResumeBufferPoll);
      }
      if (gen == _rebufferGen) _rebufferWaiting = false;
    }());
  }

  bool recoverDropped = false;

  void dropController() {
    final old = controller;
    if (old == null) return;
    old.removeListener(_onControllerValue);
    old.removeListener(_recordProgressTick);
    _byController.remove(old);
    if (identical(_activeInlineController, old)) {
      _activeInlineController = null;
    }
    controller = null;
    starting = false;
    switching = false;
    preloading = false;
    _stallSince = null;
    _stallRecovering = false;
    unawaited(pauseVideoNow(old));
    unawaited(disposeVideoNow(old));
    notifyListeners();
  }

  VideoSession(
    this.store,
    this.ref, {
    this.volumeAuthor = '',
    this.volumeFeedId = 0,
  }) {
    _sessions.add(this);
    _installLifecycle();
  }

  VideoResolver get _resolver => VideoResolver(store.httpClient);

  double? get _rememberedVolume => store.rememberedVolume(
    author: volumeAuthor,
    feedServerId: volumeFeedId,
  );

  double get _startVolume => _rememberedVolume ?? videoVolumeDefault;

  Future<void> _applyGain(VideoPlayerController c, double gain) async {
    await applyVideoGain(c, gain);
    final v = videoGainSupported ? gain : gain.clamp(0.0, 1.0);
    if (c.value.volume != v) c.value = c.value.copyWith(volume: v);
  }

  void _adoptVolume() {
    final v = _startVolume;
    if (v != store.videoVolume) unawaited(store.setVideoVolume(v));
    final c = controller;
    if (c != null && c.value.isInitialized) {
      unawaited(_applyGain(c, v));
    }
  }

  Future<void> boot() async {
    if (_released) return;
    _adoptVolume();
    final live = controller;
    if (live != null && live.value.isInitialized && !hasError) {
      _playingIntent = true;
      userPaused = false;
      autoPaused = false;
      claimPlayback();
      if (showReplay) {
        ended = false;
        await seekVideoNow(live, Duration.zero);
      }
      notifyListeners();
      await playVideoNow(live);
      return;
    }
    final run = _preloadRun;
    if (run != null) {
      await run;
      final c = controller;
      if (c != null && c.value.isInitialized) {
        if (!(playbackAllowed?.call() ?? true)) {
          _playingIntent = false;
          autoPaused = true;
          notifyListeners();
          return;
        }
        _adoptVolume();
        _playingIntent = true;
        userPaused = false;
        autoPaused = false;
        claimPlayback();
        if (showReplay) {
          ended = false;
          await seekVideoNow(c, Duration.zero);
        }
        notifyListeners();
        await playVideoNow(c);
        return;
      }
    }
    _playingIntent = true;
    return _load(null, _resumeAt, autoplay: true);
  }

  Future<void> recover({bool surfaceFailure = false}) {
    if (_released) return Future.value();
    _playingIntent = true;
    userPaused = false;
    autoPaused = false;
    ended = false;
    starting = true;
    notifyListeners();
    return _load(null, _resumeAt, autoplay: true, surfaceFailure: surfaceFailure);
  }

  VideoStream? _presetStream;

  Future<void> bootFromStream(
    VideoStream stream, {
    Duration startAt = Duration.zero,
    bool autoplay = true,
  }) {
    if (_released) return Future.value();
    _resumeChecked = true;
    _presetStream = stream;
    _adoptVolume();
    _playingIntent = autoplay;
    userPaused = false;
    autoPaused = false;
    starting = true;
    notifyListeners();
    return _load(null, startAt, autoplay: autoplay, stage: '窗口起播');
  }

  Future<void> preload() async {
    if (_released || preloading || controller != null) return;
    preloading = true;
    final run = _load(
      null,
      Duration.zero,
      autoplay: false,
      claim: false,
      stage: '预加载',
    );
    _preloadRun = run;
    try {
      await run;
    } catch (_) {
    } finally {
      _preloadRun = null;
      preloading = false;
    }
  }

  Future<void> switchQuality(int q) async {
    if (_released) return;
    final c = controller;
    final at = c?.value.position ?? Duration.zero;
    final atEnd = c != null && c.value.isInitialized && at >= c.value.duration;
    switching = true;
    notifyListeners();
    await _load(
      q,
      at,
      autoplay: _playingIntent && !atEnd && !ended,
      surfaceFailure: false,
    );
    switching = false;
    notifyListeners();
  }

  static const initTimeout = Duration(seconds: 10);
  static const initAttempts = 2;

  Future<
    ({
      VideoPlayerController controller,
      VideoStream stream,
      int resolveMs,
    })?
  >
  _resolveAndInit(int? quality, int gen, Stopwatch sw) async {
    final cacheKey = '${ref.provider.name}:${ref.id}';
    var forceProgressive = false;
    for (var attempt = 1; ; attempt++) {
      final preset = _presetStream;
      _presetStream = null;
      VideoStream? preCached;
      if (preset == null &&
          quality == null &&
          !forceProgressive &&
          ref.provider == VideoProvider.douyin) {
        final pre = await videoCache.lookup(cacheKey);
        if (_released || gen != _gen) return null;
        if (pre != null) {
          preCached = _cachedStream(pre);
          debugPrint(
            'done, 命中整片缓存零网络起播, provider: ${ref.provider.name}, '
            'id: ${ref.id}, quality: ${pre.quality}',
          );
        }
      }
      var stream = preset ??
          preCached ??
          await _resolveStream(
            quality,
            cacheKey,
            forceProgressive: forceProgressive,
          );
      if (_released || gen != _gen) {
        deleteBiliManifest(stream.manifestPath);
        return null;
      }
      final spec = preset != null ? null : stream.cache;
      if (spec != null) {
        final hit = await videoCache.lookup(cacheKey, quality: stream.quality);
        if (_released || gen != _gen) {
          deleteBiliManifest(stream.manifestPath);
          return null;
        }
        if (hit != null) {
          deleteBiliManifest(stream.manifestPath);
          stream = _cachedStream(hit);
        } else {
          final relay = await videoCache.streamUrl(spec);
          if (_released || gen != _gen) {
            deleteBiliManifest(stream.manifestPath);
            return null;
          }
          if (relay != null) {
            deleteBiliManifest(stream.manifestPath);
            stream = VideoStream(
              url: relay,
              qualities: stream.qualities,
              quality: stream.quality,
              qualitiesProbe: stream.qualitiesProbe,
              cache: spec,
            );
          } else {
            videoCache.enqueue(spec);
          }
        }
      }
      final next = stream.url.startsWith('file:')
          ? videoCacheController(stream.url)
          : VideoPlayerController.networkUrl(
              Uri.parse(stream.url),
              httpHeaders: stream.headers,
            );
      final seed = _startVolume;
      next.value = next.value.copyWith(
        volume: videoGainSupported ? seed : seed.clamp(0.0, 1.0),
      );
      try {
        await next.initialize().timeout(initTimeout);
        try {
          await tuneVideoSeek(next);
        } catch (e) {
          debugPrint(
            'skip, 快进跳帧设置失败, provider: ${ref.provider.name}, '
            'id: ${ref.id}, err: $e',
          );
        }
        return (
          controller: next,
          stream: stream,
          resolveMs: sw.elapsedMilliseconds,
        );
      } on TimeoutException {
        debugPrint(
          'skip, 视频初始化超时, provider: ${ref.provider.name}, id: ${ref.id}, '
          'attempt: $attempt/$initAttempts, '
          'timeout: ${initTimeout.inSeconds}s, url: ${stream.url}',
        );
        unawaited(disposeVideoNow(next));
        deleteBiliManifest(stream.manifestPath);
        if (_released || gen != _gen) return null;
        if (attempt >= initAttempts) {
          if (stream.manifestPath != null && !forceProgressive) {
            forceProgressive = true;
            attempt = 0;
            debugPrint(
              'skip, DASH初始化两次超时回落progressive, '
              'provider: ${ref.provider.name}, id: ${ref.id}',
            );
            continue;
          }
          throw VideoResolveException('video init timeout');
        }
      } catch (e) {
        unawaited(disposeVideoNow(next));
        deleteBiliManifest(stream.manifestPath);
        rethrow;
      }
    }
  }

  Future<VideoStream> _resolveStream(
    int? quality,
    String cacheKey, {
    bool forceProgressive = false,
  }) async {
    try {
      return await _resolver.resolve(
        ref,
        quality: quality,
        biliCookie: store.biliSessdata.isEmpty ? null : store.biliSessdata,
        weiboCookie: store.weiboCookie.isEmpty ? null : store.weiboCookie,
        forceProgressive: forceProgressive,
      );
    } catch (e) {
      final hit = await videoCache.lookup(cacheKey, quality: quality);
      if (hit == null) rethrow;
      debugPrint(
        'done, 取流失败回落本地缓存, provider: ${ref.provider.name}, '
        'id: ${ref.id}, quality: ${hit.quality}, err: $e',
      );
      return _cachedStream(hit);
    }
  }

  VideoStream _cachedStream(VideoCacheHit hit) {
    final cacheKey = '${ref.provider.name}:${ref.id}';
    return VideoStream(
      url: hit.url,
      qualities: [
        for (final q in hit.qualities) VideoQuality(id: q.id, label: q.label),
      ],
      quality: hit.quality,
      qualitiesProbe: hit.qualities.isNotEmpty
          ? null
          : () async {
              final resolved = await _resolveStream(null, cacheKey);
              if (resolved.cache == null) return resolved.qualities;
              await resolved.probeQualities();
              final tiers = resolved.qualities;
              deleteBiliManifest(resolved.manifestPath);
              return tiers;
            },
    );
  }

  Future<void> waitRenderedAt(
    Duration target, {
    Duration cap = const Duration(milliseconds: 2500),
  }) async {
    final gen = _gen;
    final deadline = clock.now().add(cap);
    final dur = controller?.value.duration ?? Duration.zero;
    final progress = target + const Duration(milliseconds: 120);
    final floor = dur > Duration.zero && progress > dur ? dur : progress;
    var smooth = 0;
    Duration? prev;
    while (!_released && gen == _gen && clock.now().isBefore(deadline)) {
      final c = controller;
      final v = c?.value;
      if (c != null &&
          v != null &&
          v.isInitialized &&
          !v.isBuffering &&
          v.position >= floor) {
        if (dur > Duration.zero && v.position >= dur) return;
        final p = v.position;
        final last = prev;
        if (last == null) {
          prev = p;
        } else if (p > last) {
          if (p - last <= const Duration(milliseconds: 250)) {
            smooth++;
            if (smooth >= 3) return;
          } else {
            smooth = 0;
          }
          prev = p;
        }
      } else {
        smooth = 0;
        prev = null;
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    debugPrint(
      'skip, 交接等渲染帧超时先继续, id: ${ref.id}, '
      'pos: ${controller?.value.position.inMilliseconds}ms, '
      'target: ${target.inMilliseconds}ms',
    );
  }

  Future<void> waitPlayable({
    Duration cap = const Duration(milliseconds: 1500),
  }) async {
    final gen = _gen;
    final deadline = clock.now().add(cap);
    while (!_released && gen == _gen && clock.now().isBefore(deadline)) {
      final c = controller;
      if (c != null &&
          c.value.isInitialized &&
          c.value.isPlaying &&
          !c.value.isBuffering) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    debugPrint('skip, 退全屏等内联可播超时先继续, id: ${ref.id}');
  }

  void _kickQualityProbe(VideoStream stream, int gen) {
    if (stream.qualitiesProbe == null || stream.qualities.isNotEmpty) return;
    stream.onQualities = () {
      if (_released || gen != _gen || !identical(this.stream, stream)) return;
      unawaited(
        videoCache.rememberQualities(
          '${ref.provider.name}:${ref.id}',
          stream.quality,
          [
            for (final q in stream.qualities)
              VideoCacheQuality(id: q.id, label: q.label),
          ],
        ),
      );
      notifyListeners();
    };
    unawaited(
      stream.probeQualities().catchError((Object e) {
        debugPrint(
          'skip, 画质档后台探测失败, provider: ${ref.provider.name}, '
          'id: ${ref.id}, err: $e',
        );
      }),
    );
  }

  Future<void> _load(
    int? quality,
    Duration startAt, {
    required bool autoplay,
    bool claim = true,
    String stage = '起播',
    bool surfaceFailure = true,
  }) async {
    if (_released) return;
    startAt = _resumeStart(startAt);
    final gen = ++_gen;
    VideoPlayerController? next;
    VideoStream? stream;
    final sw = Stopwatch()..start();
    var resolveMs = -1;
    try {
      final ready = await _resolveAndInit(quality, gen, sw);
      if (ready == null) return;
      next = ready.controller;
      stream = ready.stream;
      resolveMs = ready.resolveMs;
      if (_released || gen != _gen) {
        await next.dispose();
        deleteBiliManifest(stream.manifestPath);
        return;
      }
      final gain = _startVolume;
      await _applyGain(next, gain);
      if (_released || gen != _gen) {
        await next.dispose();
        deleteBiliManifest(stream.manifestPath);
        return;
      }
      if (startAt > Duration.zero) {
        await seekVideoNow(
          next,
          startAt > next.value.duration ? next.value.duration : startAt,
        );
        if (_released || gen != _gen) {
          await next.dispose();
          deleteBiliManifest(stream.manifestPath);
          return;
        }
      }
      final old = controller;
      final oldManifest = this.stream?.manifestPath;
      old?.removeListener(_onControllerValue);
      old?.removeListener(_recordProgressTick);
      controller = next;
      ended = false;
      _loopApplied = null;
      _loopRestarted = false;
      next.addListener(_onControllerValue);
      next.addListener(_recordProgressTick);
      syncShortLoop();
      _byController[next] = this;
      this.stream = stream;
      final audible = autoplay && (playbackAllowed?.call() ?? true);
      if (autoplay && !audible) {
        _playingIntent = false;
        autoPaused = true;
        debugPrint(
          'skip, 起播完成时已离屏不抢播放, provider: ${ref.provider.name}, '
          'id: ${ref.id}, stage: $stage',
        );
      }
      starting = false;
      if (old != null) {
        _byController.remove(old);
        if (identical(_activeInlineController, old)) {
          _activeInlineController = null;
        }
        unawaited(pauseVideoNow(old));
        unawaited(disposeVideoNow(old));
      }
      deleteBiliManifest(oldManifest);
      if (claim && (!autoplay || audible)) claimPlayback();
      unawaited(store.clearVideoGone('${ref.provider.name}:${ref.id}'));
      notifyListeners();
      debugPrint(
        'done, 视频$stage, provider: ${ref.provider.name}, id: ${ref.id}, '
        'resolve: ${resolveMs}ms, init: ${sw.elapsedMilliseconds - resolveMs}ms',
      );
      if (audible) {
        if (_released || gen != _gen) {
          unawaited(disposeVideoNow(next));
          deleteBiliManifest(stream.manifestPath);
          return;
        }
        if (!next.value.isPlaying && displayPlaying) {
          if (playbackAllowed?.call() ?? true) {
            await playVideoNow(next);
            await seekVideoNow(next, startAt);
          } else {
            autoPaused = true;
            notifyListeners();
          }
        }
      }
      _kickQualityProbe(stream, gen);
    } catch (e) {
      unawaited(disposeVideoNow(next));
      deleteBiliManifest(stream?.manifestPath);
      if (gen != _gen) return;
      debugPrint(
        'fail, 视频$stage失败, provider: ${ref.provider.name}, id: ${ref.id}, '
        'resolve: ${resolveMs}ms, cost: ${sw.elapsedMilliseconds}ms, err: $e',
      );
      starting = false;
      switching = false;
      if (_released) return;
      if (controller == null || surfaceFailure) {
        notifyListeners();
        rethrow;
      }
      notifyListeners();
    }
  }

  void claimPlayback() {
    final c = controller;
    if (c == null) return;
    final prev = _activeInlineController;
    if (prev != null && !identical(prev, c)) {
      final owner = _byController[prev];
      if (owner != null && !identical(owner, this)) {
        owner.autoPaused = true;
        owner.notifyListeners();
      }
      unawaited(pauseVideoNow(prev));
    }
    _activeInlineController = c;
  }

  void togglePlay() {
    if (videoWindowHost.isOwner(this)) {
      videoWindowHost.remoteToggle();
      return;
    }
    cancelVolumeFade();
    final c = controller;
    if (c == null) return;
    if (hasError) {
      unawaited(recover());
      return;
    }
    if (!c.value.isInitialized) return;
    if (displayPlaying) {
      _playingIntent = false;
      userPaused = true;
      _flushProgress();
      notifyListeners();
      unawaited(pauseVideoNow(c));
    } else {
      _adoptVolume();
      _playingIntent = true;
      userPaused = false;
      autoPaused = false;
      claimPlayback();
      if (showReplay) {
        ended = false;
        unawaited(seekVideoNow(c, Duration.zero));
      }
      notifyListeners();
      unawaited(playVideoNow(c));
    }
  }

  void autoplayResume() {
    final c = controller;
    if (c == null ||
        !c.value.isInitialized ||
        ended ||
        (!nativeLooping && c.value.isCompleted)) {
      return;
    }
    _adoptVolume();
    _playingIntent = true;
    autoPaused = false;
    claimPlayback();
    notifyListeners();
    unawaited(playVideoNow(c));
  }

  void seekBy(Duration delta) {
    final c = controller;
    if (c == null || !c.value.isInitialized) return;
    seekTo(c.value.position + delta);
  }

  void seekTo(Duration target) {
    final c = controller;
    if (c == null || !c.value.isInitialized) return;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (target > c.value.duration ? c.value.duration : target);
    if (clamped < c.value.duration) ended = false;
    unawaited(seekVideoNow(c, clamped));
  }

  void setVolume(double v) {
    cancelVolumeFade();
    final volume = v.clamp(0.0, videoVolumeMax);
    unawaited(
      store.setVideoVolume(
        volume,
        author: volumeAuthor,
        feedServerId: volumeFeedId,
      ),
    );
    final c = controller;
    if (c != null && c.value.isInitialized) {
      unawaited(_applyGain(c, volume));
    }
  }

  int _fadeGen = 0;
  Timer? _fadeTimer;
  Completer<void>? _fadeDone;

  void cancelVolumeFade() {
    _fadeGen++;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    final done = _fadeDone;
    _fadeDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> _fadeVolume(
    VideoPlayerController c,
    double from,
    double to,
  ) {
    cancelVolumeFade();
    final gen = _fadeGen;
    final done = Completer<void>();
    _fadeDone = done;
    const steps = 6;
    var i = 0;
    void step() {
      i++;
      if (gen != _fadeGen || _released || controller != c) {
        if (!done.isCompleted) done.complete();
        return;
      }
      final t = i / steps;
      final eased = t * t * (3 - 2 * t);
      unawaited(applyVideoGain(c, from + (to - from) * eased));
      if (i >= steps) {
        if (!done.isCompleted) done.complete();
        return;
      }
      _fadeTimer = Timer(const Duration(milliseconds: 16), step);
    }

    _fadeTimer = Timer(const Duration(milliseconds: 16), step);
    return done.future;
  }

  Future<void> _fadeIn(VideoPlayerController c, double target) async {
    final gen = _fadeGen + 1;
    await _fadeVolume(c, 0, target);
    if (gen == _fadeGen && !_released && controller == c) {
      await _applyGain(c, target);
    }
  }

  Future<void> fadeOutForRelease() async {
    final c = controller;
    if (c == null || !c.value.isInitialized || !displayPlaying) return;
    await _fadeVolume(c, c.value.volume, 0);
    if (!_released && controller == c) {
      c.value = c.value.copyWith(volume: 0);
    }
  }

  Future<void> _handoffTail = Future<void>.value();
  bool _handoffBusy = false;

  Future<void> _runHandoff(Future<void> Function() body) {
    final run = _handoffTail.then((_) async {
      if (_released) return;
      _handoffBusy = true;
      try {
        await body();
      } finally {
        _handoffBusy = false;
        if (!_released) _ensureStallWatch();
      }
    });
    _handoffTail = run.then((_) {}, onError: (Object _) {});
    return run;
  }

  Future<void> pauseForWindow() => _runHandoff(_pauseForWindowImpl);

  Future<void> _pauseForWindowImpl() async {
    final c = controller;
    if (c == null || !c.value.isInitialized || !displayPlaying) {
      autoPaused = true;
      notifyListeners();
      if (c != null) unawaited(pauseVideoNow(c));
      return;
    }
    final target = c.value.volume;
    await _fadeVolume(c, target, 0);
    if (_released || controller != c) return;
    autoPaused = true;
    notifyListeners();
    c.value = c.value.copyWith(volume: 0);
    await pauseVideoNow(c);
    if (!_released && controller == c) unawaited(_applyGain(c, target));
  }

  Future<void> resumeFromWindow(
    VideoWindowResult result, {
    Duration? openedAt,
  }) => _runHandoff(() => _resumeFromWindowImpl(result, openedAt: openedAt));

  Future<void> _resumeFromWindowImpl(
    VideoWindowResult result, {
    Duration? openedAt,
  }) async {
    autoPaused = false;
    final c = controller;
    if (c != null &&
        c.value.isInitialized &&
        result.position != (openedAt ?? result.position)) {
      final target = result.position > c.value.duration
          ? c.value.duration
          : result.position;
      await seekVideoNow(c, target);
    }
    final resultAtEnd =
        result.ended ||
        (c != null &&
            c.value.isInitialized &&
            c.value.duration > Duration.zero &&
            result.position >= c.value.duration - videoEofSlack);
    if (resultAtEnd) {
      ended = true;
      _playingIntent = false;
      if (c != null && c.value.isInitialized) {
        unawaited(_applyGain(c, store.videoVolume));
      }
    } else if (result.playing && c != null && c.value.isInitialized) {
      _playingIntent = true;
      userPaused = false;
      ended = false;
      claimPlayback();
      await applyVideoGain(c, 0);
      c.value = c.value.copyWith(volume: 0);
      await playVideoNow(c);
      if (!_released && controller == c) {
        unawaited(_fadeIn(c, store.videoVolume));
      }
    } else {
      _playingIntent = false;
      userPaused = true;
      if (c != null && c.value.isInitialized) {
        unawaited(_applyGain(c, store.videoVolume));
      }
    }
    if (_released) return;
    notifyListeners();
  }

  Future<void> playFromHandoff(Duration position) =>
      _runHandoff(() => _playFromHandoffImpl(position));

  Future<void> _playFromHandoffImpl(Duration position) async {
    autoPaused = false;
    final c = controller;
    if (c != null && c.value.isInitialized) {
      final target = position > c.value.duration ? c.value.duration : position;
      if (c.value.duration > Duration.zero &&
          target >= c.value.duration - videoEofSlack) {
        ended = true;
        _playingIntent = false;
        userPaused = false;
        notifyListeners();
        return;
      }
      final drift = target - c.value.position;
      if (drift != Duration.zero) {
        await seekVideoNow(c, target);
      }
      _playingIntent = true;
      userPaused = false;
      ended = false;
      tapSuppressUntil = clock.now().add(const Duration(milliseconds: 450));
      claimPlayback();
      await applyVideoGain(c, 0);
      c.value = c.value.copyWith(volume: 0);
      final buffered = await videoBufferedSeconds(c);
      debugPrint(
        'done, 全屏交接起播, id: ${ref.id}, drift: ${drift.inMilliseconds}ms, '
        'buffered: ${buffered.isFinite ? '${(buffered * 1000).round()}ms' : 'inf'}, '
        'pos: ${c.value.position.inMilliseconds}ms',
      );
      await playVideoNow(c);
      await waitRenderedAt(target);
    }
    if (_released) return;
    notifyListeners();
  }

  void muteForExit() {
    final c = controller;
    if (c == null) return;
    cancelVolumeFade();
    unawaited(applyVideoGain(c, 0));
    c.value = c.value.copyWith(volume: 0);
  }

  DateTime? tapSuppressUntil;

  void tapToggle() {
    final until = tapSuppressUntil;
    if (until != null && clock.now().isBefore(until)) return;
    togglePlay();
  }

  Future<void> unmuteHandoff() async {
    final c = controller;
    if (_released || c == null || !c.value.isInitialized) return;
    await _fadeIn(c, _startVolume);
  }

  void release() {
    if (_released) return;
    _flushProgress();
    _released = true;
    cancelVolumeFade();
    _gen++;
    _sessions.remove(this);
    _cancelFrameRepaint();
    _stallTimer?.cancel();
    _stallTimer = null;
    final c = controller;
    if (c != null) {
      c.removeListener(_onControllerValue);
      c.removeListener(_recordProgressTick);
      _byController.remove(c);
      if (identical(_activeInlineController, c)) {
        _activeInlineController = null;
      }
      unawaited(applyVideoGain(c, 0).catchError((Object _) {}));
      unawaited(pauseVideoNow(c));
    }
    unawaited(disposeVideoNow(c));
    deleteBiliManifest(stream?.manifestPath);
    controller = null;
    super.dispose();
  }
}

class _VideoBackgroundObserver extends WidgetsBindingObserver {
  static bool get _mobile {
    if (kIsWeb) return false;
    final platform = defaultTargetPlatform;
    return platform == TargetPlatform.android || platform == TargetPlatform.iOS;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        VideoSession._pauseAllForBackground(state.name);
      case AppLifecycleState.inactive:
        if (_mobile) VideoSession._pauseAllForBackground(state.name);
      case AppLifecycleState.resumed:
        VideoSession._wakeAllForForeground();
    }
  }
}

class VideoBlock extends StatefulWidget {
  final AppStore store;
  final RssVideoRef ref;
  final double capHeight;
  final bool active;
  final bool resizable;
  final String author;
  final int feedServerId;
  final void Function(Size size)? onNatural;
  final void Function(double aspect)? onAspect;
  final bool carouselLinked;
  final bool preloadHint;
  final VoidCallback? onEnded;
  final ValueListenable<int>? playSignal;
  const VideoBlock({
    super.key,
    required this.store,
    required this.ref,
    required this.capHeight,
    this.active = true,
    this.resizable = true,
    this.author = '',
    this.feedServerId = 0,
    this.onNatural,
    this.onAspect,
    this.carouselLinked = false,
    this.preloadHint = false,
    this.onEnded,
    this.playSignal,
  });

  @override
  State<VideoBlock> createState() => _VideoBlockState();
}

class _VideoBlockState extends State<VideoBlock>
    with SingleTickerProviderStateMixin {
  late final VideoSession _session = VideoSession(
    widget.store,
    widget.ref,
    volumeAuthor: widget.author,
    volumeFeedId: widget.feedServerId,
  );
  Size? _posterNatural;
  String? _biliCover;
  bool _firstFrameSeen = false;
  bool _posterFading = false;
  bool _posterFadeDone = false;
  double? _reportedAspect;
  double? _followTarget;
  double? _followAspect;
  bool _followQueued = false;
  bool _followRetargetPending = false;
  bool _followEnabled = false;
  bool _controlsVisible = true;
  bool _lent = false;
  bool _bootFailed = false;
  bool _preloadFailed = false;
  int _autoRetries = 0;
  bool _manualRetry = false;
  Timer? _autoRetryTimer;
  Timer? _autoCooldownTimer;
  bool _goneShown = false;
  bool _endedSeen = false;
  ValueListenable<int>? _playSignalBound;
  String? _warmSig;
  static final Map<String, int> _preloadsBySource = {};
  static final Set<_VideoBlockState> _preloadWaiting = {};
  Ticker? _visibilityTicker;
  Timer? _hideTimer;
  VideoPlayerController? _listened;
  final FocusNode _focus = FocusNode();
  final List<ScrollPosition> _scrollPositions = [];
  bool _autoplayCheckQueued = false;
  OverlayEntry? _landscapeEntry;

  AppStore get store => widget.store;
  RssVideoRef get ref => widget.ref;
  String get _videoKey => '${ref.provider.name}:${ref.id}';
  bool get _playableHere => !kIsWeb && ref.playable;
  bool get _touchUi =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  VideoPlayerController? get _controller => _session.controller;
  String get _effectivePoster =>
      ref.posterUrl.isNotEmpty ? ref.posterUrl : (_biliCover ?? '');

  @override
  void initState() {
    super.initState();
    _goneShown = store.isVideoGone(_videoKey);
    _session.carouselLinked = widget.carouselLinked;
    _bindPlaySignal();
    _session.playbackAllowed = _audibleAllowed;
    _session.foregroundAllowed = _foregroundAllowed;
    _session.addListener(_onSession);
    store.addListener(_onStoreNotice);
    VideoSession.registerForegroundWake(_resumeAfterBackground);
    _queueMediaCheck();
    unawaited(_loadBiliCover());
  }

  void _resumeAfterBackground() {
    if (!mounted || _lent || !_playableHere || !widget.active) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    if (!_session.autoPaused) return;
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    if (_session.userPaused ||
        _session.ended ||
        (!_session.nativeLooping && c.value.isCompleted)) {
      return;
    }
    final rect = _globalRect();
    if (rect == null) return;
    final inter = rect.intersect(_visibleRect());
    if (inter.width * inter.height < rect.width * rect.height * 0.5) return;
    _session.autoplayResume();
  }

  Future<void> _loadBiliCover() async {
    if (ref.posterUrl.isNotEmpty ||
        ref.provider != VideoProvider.bilibili ||
        kIsWeb) {
      return;
    }
    final key = _videoKey;
    try {
      final url = await (_biliCoverFetches[key] ??= VideoResolver(
        store.httpClient,
      ).bilibiliCover(ref.id));
      if (!mounted || url.isEmpty) return;
      setState(() {
        _biliCover = url;
        _reportedAspect = null;
      });
    } catch (e) {
      _biliCoverFetches.remove(key);
      debugPrint('skip, b站封面获取失败保持小条, id: ${ref.id}, err: $e');
    }
  }

  void _bindPlaySignal() {
    if (identical(_playSignalBound, widget.playSignal)) return;
    _playSignalBound?.removeListener(_onPlaySignal);
    _playSignalBound = widget.playSignal;
    _playSignalBound?.addListener(_onPlaySignal);
  }

  void _onPlaySignal() {
    if (!mounted || _lent || !_playableHere || !widget.active) return;
    unawaited(_boot(silent: true));
  }

  @override
  void didUpdateWidget(VideoBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bindPlaySignal();
    if (oldWidget.carouselLinked != widget.carouselLinked) {
      _session.carouselLinked = widget.carouselLinked;
      _session.syncShortLoop();
    }
    if (oldWidget.ref.posterUrl != widget.ref.posterUrl) {
      _posterNatural = null;
      _reportedAspect = null;
    }
    if (oldWidget.active && !widget.active) {
      _silenceIfAudible();
    } else if (!oldWidget.active && widget.active) {
      _queueMediaCheck();
    }
    if (!oldWidget.preloadHint && widget.preloadHint) {
      _queueMediaCheck();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _bindScrollPositions();
    if (_lent) return;
    if (!TickerMode.valuesOf(context).enabled) {
      _silenceIfAudible();
    }
  }

  void _silenceIfAudible() {
    final c = _controller;
    if (c == null || !_session.mayBeAudible) return;
    _session.autoPaused = true;
    unawaited(pauseVideoNow(c));
  }

  @override
  void dispose() {
    _preloadWaiting.remove(this);
    _landscapeEntry?.remove();
    _landscapeEntry = null;
    _hideTimer?.cancel();
    _autoRetryTimer?.cancel();
    _autoCooldownTimer?.cancel();
    _focus.dispose();
    _playSignalBound?.removeListener(_onPlaySignal);
    VideoSession.unregisterForegroundWake(_resumeAfterBackground);
    _session.removeListener(_onSession);
    store.removeListener(_onStoreNotice);
    for (final p in _scrollPositions) {
      p.removeListener(_onScrollActivity);
    }
    _listened?.removeListener(_onTick);
    _visibilityTicker?.dispose();
    _session.release();
    super.dispose();
  }

  void _bindScrollPositions() {
    final found = <ScrollPosition>[];
    var scrollable = Scrollable.maybeOf(context);
    while (scrollable != null) {
      found.add(scrollable.position);
      scrollable = scrollable.context
          .findAncestorStateOfType<ScrollableState>();
    }
    for (final p in _scrollPositions) {
      if (!found.contains(p)) p.removeListener(_onScrollActivity);
    }
    for (final p in found) {
      if (!_scrollPositions.contains(p)) p.addListener(_onScrollActivity);
    }
    _scrollPositions
      ..clear()
      ..addAll(found);
    _queueMediaCheck();
  }

  void _onSession() {
    if (!mounted) return;
    final c = _controller;
    if (!identical(_listened, c)) {
      _listened?.removeListener(_onTick);
      _listened = c;
      c?.addListener(_onTick);
      _firstFrameSeen = false;
      _posterFading = false;
      _posterFadeDone = false;
    }
    if (_session.recoverDropped) {
      _session.recoverDropped = false;
      _bootFailed = true;
      _lastBootFailAt = clock.now();
      _scheduleAutoRetry();
    }
    final ended = _session.ended;
    if (ended != _endedSeen) {
      _endedSeen = ended;
      if (ended) widget.onEnded?.call();
    }
    _maybeWarmWindow();
    setState(() {});
  }

  void _maybeWarmWindow() {
    if (!isDesktopWindow || !widget.active) return;
    final c = _session.controller;
    if (c == null || !c.value.isInitialized || _session.hasError) return;
    final claimed = _activeInlineController;
    if (claimed != null && !identical(claimed, c)) return;
    final sig = '${identityHashCode(c)}';
    if (sig == _warmSig) return;
    _warmSig = sig;
    unawaited(videoWindowHost.warm(_session));
  }

  void _onCardTap() {
    if (!_playableHere) {
      unawaited(openRssLink(store, ref.pageUrl));
      return;
    }
    if (_goneShown) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('视频已被作者删除或设为私密')),
      );
      return;
    }
    if (_session.starting) return;
    _bootFailed = false;
    _resetAutoRetry();
    setState(() => _session.starting = true);
    unawaited(_boot());
  }

  Future<void> _boot({bool recover = false, bool silent = false}) async {
    try {
      if (recover) {
        await _session.recover(surfaceFailure: true);
      } else {
        await _session.boot();
      }
      if (!mounted) return;
      _resetAutoRetry();
      _lastBootFailAt = null;
      _maybeWarmWindow();
      _focus.requestFocus();
      _controlsVisible = true;
      _restartHideTimer();
    } catch (e) {
      if (!mounted) return;
      _bootFailed = true;
      _lastBootFailAt = clock.now();
      final gone = e is VideoResolveException && e.sourceGone;
      if (gone) unawaited(store.markVideoGone(_videoKey));
      setState(() {});
      if (silent) {
        if (!gone) _scheduleAutoRetry();
        return;
      }
      _resetAutoRetry();
      if (!gone) {
        _manualRetry = true;
        _scheduleAutoRetry();
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(gone ? '视频已被作者删除或设为私密' : '视频加载失败'),
        ),
      );
    }
  }

  void _onTick() {
    if (!mounted) return;
    _rememberProgress();
    _session.syncShortLoop();
    _session.checkStall();
    _maybeWarmWindow();
    final playing = _session.mayBeAudible;
    if (playing) {
      if (_session.displayPlaying) _session.autoPaused = false;
      final ticker = _visibilityTicker ??= createTicker((_) => _checkVisible());
      if (!ticker.isActive) ticker.start();
      if (!_lent && _controlsVisible && _hideTimer == null) _restartHideTimer();
    } else {
      _visibilityTicker?.stop();
      _hideTimer?.cancel();
      _hideTimer = null;
      _controlsVisible = true;
      _wakePreloadWaiting();
      _queueMediaCheck();
    }
    setState(() {});
  }

  void _rememberProgress() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    if (c.value.position > Duration.zero) {
      _session.lastPosition = c.value.position;
      if (!_firstFrameSeen) {
        _firstFrameSeen = true;
        _posterFading = true;
        _posterFadeDone = false;
      }
    }
    if (c.value.duration > Duration.zero) {
      _session.lastDuration = c.value.duration;
    }
    if (c.value.aspectRatio > 0) _session.lastAspect = c.value.aspectRatio;
  }

  void _restartHideTimer() {
    if (!_session.displayPlaying) return;
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      _hideTimer = null;
      if (mounted && _session.displayPlaying) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _pokeControls() {
    if (!mounted) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    if (_session.displayPlaying) _restartHideTimer();
  }

  void _onSurfaceTap() {
    _focus.requestFocus();
    _pokeControls();
    _tapChangedPlayback = !_session.hasError;
    _playOrRecover();
  }

  bool _tapChangedPlayback = false;

  void _undoSurfaceTap() {
    if (!_tapChangedPlayback) return;
    _tapChangedPlayback = false;
    _session.tapToggle();
  }

  void _playOrRecover() {
    if (_session.hasError) {
      setState(() => _session.starting = true);
      unawaited(_boot(recover: true));
      return;
    }
    _session.tapToggle();
  }

  bool _audibleAllowed() {
    if (!mounted) return false;
    if (_lent) return true;
    if (!TickerMode.valuesOf(context).enabled) return false;
    final rect = _globalRect();
    if (rect == null) return false;
    return rect.overlaps(_visibleRect());
  }

  bool _foregroundAllowed() {
    if (!mounted || _lent || !_playableHere || !widget.active) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    final rect = _globalRect();
    if (rect == null) return false;
    return rect.overlaps(_visibleRect());
  }

  Rect? _globalRect() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
  }

  Rect _visibleRect() {
    var visible = Offset.zero & MediaQuery.sizeOf(context);
    var scrollable = Scrollable.maybeOf(context);
    while (scrollable != null) {
      final viewport = scrollable.context.findRenderObject();
      if (viewport is RenderBox && viewport.hasSize) {
        visible = visible.intersect(
          MatrixUtils.transformRect(
            viewport.getTransformTo(null),
            Offset.zero & viewport.size,
          ),
        );
      }
      scrollable = scrollable.context
          .findAncestorStateOfType<ScrollableState>();
    }
    return visible;
  }

  void _checkVisible() {
    final c = _controller;
    if (_lent) return;
    if (!mounted || c == null || !_session.mayBeAudible) return;
    final rect = _globalRect();
    if (rect == null) return;
    if (!rect.overlaps(_visibleRect())) {
      _session.autoPaused = true;
      unawaited(pauseVideoNow(c));
    }
  }

  void _onStoreNotice() {
    if (!mounted) return;
    final gone = store.isVideoGone(_videoKey);
    if (gone != _goneShown) {
      setState(() => _goneShown = gone);
    }
    _session.syncShortLoop();
    _queueMediaCheck();
  }

  void _onScrollActivity() {
    _queueMediaCheck();
  }

  void _queueMediaCheck() {
    if (!mounted || _autoplayCheckQueued) return;
    _autoplayCheckQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoplayCheckQueued = false;
      _maybeAutoplay();
      _maybePreload();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _maybePreload() {
    if (!mounted || _lent || !store.videoPreload || !_playableHere) return;
    final neighbor = widget.preloadHint && !widget.active;
    if (!widget.active && !neighbor) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    if (!store.videoPreloadCellular &&
        videoCache.lastMetered &&
        !store.videoAutoplay) {
      return;
    }
    if (_controller != null ||
        _session.starting ||
        _session.preloading ||
        _session.switching) {
      return;
    }
    if (_preloadFailed || store.isVideoGone(_videoKey)) return;
    if (!neighbor && VideoSession.anyPlaying) {
      _preloadWaiting.add(this);
      return;
    }
    final source = widget.ref.provider.name;
    if ((_preloadsBySource[source] ?? 0) >= store.videoPreloadLimit) {
      _preloadWaiting.add(this);
      return;
    }
    if (!neighbor) {
      final rect = _globalRect();
      if (rect == null || !rect.overlaps(_visibleRect())) {
        _preloadFailed = false;
        return;
      }
    }
    _preloadsBySource[source] = (_preloadsBySource[source] ?? 0) + 1;
    unawaited(
      _session.preload().whenComplete(() {
        final left = (_preloadsBySource[source] ?? 1) - 1;
        if (left <= 0) {
          _preloadsBySource.remove(source);
        } else {
          _preloadsBySource[source] = left;
        }
        _wakePreloadWaiting();
        if (!mounted) return;
        if (_controller == null) _preloadFailed = true;
        _queueMediaCheck();
      }),
    );
  }

  static void _wakePreloadWaiting() {
    final waiting = _preloadWaiting.toList();
    _preloadWaiting.clear();
    for (final state in waiting) {
      if (state.mounted) state._queueMediaCheck();
    }
  }

  void _resetAutoRetry() {
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _autoCooldownTimer?.cancel();
    _autoCooldownTimer = null;
    _autoRetries = 0;
    _manualRetry = false;
  }

  bool get _retryEnabled => _manualRetry || store.videoAutoplay;

  void _scheduleAutoRetry() {
    if (_autoRetries >= videoAutoplayRetryLimit) {
      _scheduleCooldownRetry();
      return;
    }
    if (_autoRetryTimer != null) return;
    if (!mounted || _lent || !widget.active || !_retryEnabled) return;
    _autoRetryTimer = Timer(videoAutoplayRetryGap, () {
      _autoRetryTimer = null;
      if (!mounted || _lent || !widget.active || !_retryEnabled) return;
      if (_session.starting ||
          _session.preloading ||
          _session.switching) {
        return;
      }
      if (_session.displayPlaying || _session.userPaused || _session.atEof) {
        return;
      }
      _autoRetries++;
      setState(() => _session.starting = true);
      unawaited(_boot(recover: _controller != null, silent: true));
    });
  }

  void _scheduleCooldownRetry() {
    _autoCooldownTimer?.cancel();
    _autoCooldownTimer = null;
    final failAt = _lastBootFailAt;
    if (failAt == null) return;
    if (!mounted || _lent || !widget.active || !_retryEnabled) return;
    final left = videoAutoplayRetryCooldown - clock.now().difference(failAt);
    _autoCooldownTimer = Timer(left.isNegative ? Duration.zero : left, () {
      _autoCooldownTimer = null;
      if (!mounted || _lent || !widget.active || !_retryEnabled) return;
      if (_manualRetry && !store.videoAutoplay) {
        if (_session.starting ||
            _session.preloading ||
            _session.switching) {
          return;
        }
        if (_session.displayPlaying || _session.userPaused || _session.atEof) {
          return;
        }
        _autoRetries = 0;
        setState(() => _session.starting = true);
        unawaited(_boot(recover: _controller != null, silent: true));
        return;
      }
      _queueMediaCheck();
    });
  }

  String? _lastAutoplaySkip;
  DateTime? _lastBootFailAt;

  bool get _retryCooldownElapsed =>
      _lastBootFailAt != null &&
      clock.now().difference(_lastBootFailAt!) >= videoAutoplayRetryCooldown;

  void _skipAutoplay(String reason) {
    if (_lastAutoplaySkip == reason) return;
    _lastAutoplaySkip = reason;
    debugPrint('skip, 自动播放未触发, id: ${ref.id}, 判定: $reason');
  }

  void _maybeAutoplay() {
    if (!mounted || _lent || !store.videoAutoplay || !_playableHere) {
      _skipAutoplay(
        '入口: autoplay=${store.videoAutoplay}, playable=$_playableHere, '
        'lent=$_lent, mounted=$mounted',
      );
      return;
    }
    if (!widget.active) {
      _skipAutoplay('active=false');
      return;
    }
    if (store.selectedFromRestore && !_session.autoPaused) {
      _skipAutoplay('重启恢复未交互');
      return;
    }
    if (!TickerMode.valuesOf(context).enabled) {
      _skipAutoplay('tickermode=false');
      return;
    }
    if (_session.starting ||
        _session.preloading ||
        _session.switching) {
      _skipAutoplay(
        '在途: starting=${_session.starting}, '
        'preloading=${_session.preloading}, switching=${_session.switching}',
      );
      return;
    }
    final c = _controller;
    final rect = _globalRect();
    if (rect == null) {
      _skipAutoplay('rect=null');
      return;
    }
    if (rect.top >= MediaQuery.sizeOf(context).height) {
      _skipAutoplay('屏外下: top=${rect.top}, 屏高=${MediaQuery.sizeOf(context).height}');
      _bootFailed = false;
      _preloadFailed = false;
      _resetAutoRetry();
      return;
    }
    final visible = _visibleRect();
    if (!rect.overlaps(visible)) {
      _skipAutoplay('不相交: rect=$rect, visible=$visible');
      _silenceIfAudible();
      _bootFailed = false;
      _preloadFailed = false;
      _resetAutoRetry();
      return;
    }
    if (_session.hasError) {
      if (_retryCooldownElapsed) _resetAutoRetry();
      _skipAutoplay('hasError 重试=$_autoRetries');
      _scheduleAutoRetry();
      return;
    }
    if (c == null && store.isVideoGone(_videoKey)) {
      _skipAutoplay('已删除标记');
      return;
    }
    if (c == null && _bootFailed) {
      if (!_retryCooldownElapsed) {
        _skipAutoplay('bootFailed 重试=$_autoRetries/$videoAutoplayRetryLimit');
        _scheduleAutoRetry();
        return;
      }
      _bootFailed = false;
      _resetAutoRetry();
    }
    if (c != null &&
        (!c.value.isInitialized ||
            c.value.isPlaying ||
            c.value.isBuffering ||
            (!_session.nativeLooping && c.value.isCompleted) ||
            _session.ended ||
            _session.userPaused ||
            (!_session.nativeLooping &&
                c.value.position >= c.value.duration))) {
      _skipAutoplay(
        '控制器态: init=${c.value.isInitialized}, playing=${c.value.isPlaying}, '
        'buffering=${c.value.isBuffering}, completed=${c.value.isCompleted}, '
        'ended=${_session.ended}, userPaused=${_session.userPaused}, '
        'atEnd=${c.value.position >= c.value.duration}',
      );
      return;
    }
    final inter = rect.intersect(visible);
    if (inter.width * inter.height < rect.width * rect.height * 0.5) {
      _skipAutoplay(
        '可见不足50%: inter=${inter.width}x${inter.height}, '
        'rect=${rect.width}x${rect.height}, visible=$visible',
      );
      return;
    }
    _lastAutoplaySkip = null;
    if (c == null) {
      setState(() => _session.starting = true);
      unawaited(_boot(silent: true));
    } else if (!_session.displayPlaying && !_session.userPaused) {
      _session.autoplayResume();
      _focus.requestFocus();
    }
  }

  void _enterFullscreen() {
    if (_landscapeEntry != null) {
      _closeLandscape();
      return;
    }
    if (_lent || _controller == null) return;
    if (_touchUi) {
      _openLandscape();
    } else {
      unawaited(_openFullscreen());
    }
  }

  Future<void> _openFullscreen() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() => _lent = true);
    if (isDesktopWindow) {
      final at = c.value.position;
      final playing = _session.displayPlaying;
      final result = await videoWindowHost.open(
        store: store,
        session: _session,
        ref: ref,
        viewport: MediaQuery.of(context).size,
        context: context,
        author: widget.author,
        feedServerId: widget.feedServerId,
        playing: playing,
      );
      if (!mounted) return;
      setState(() => _lent = false);
      try {
        await _session.resumeFromWindow(result, openedAt: at);
        if (result.playing) {
          await _session.waitPlayable();
        }
      } finally {
        videoWindowHost.releaseWindowAudio();
      }
      if (!mounted) return;
      _warmSig = null;
      _maybeWarmWindow();
      _pokeControls();
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) =>
            VideoViewerPage(store: store, ref: ref, session: _session),
      ),
    );
    if (!mounted) return;
    setState(() => _lent = false);
    if (!_session.displayPlaying) _session.userPaused = true;
    _session.claimPlayback();
    _pokeControls();
  }

  void _openLandscape() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    if (_landscapeEntry != null) return;
    setState(() => _lent = true);
    final entry = OverlayEntry(
      builder: (_) => VideoLandscapeOverlay(
        store: store,
        ref: ref,
        session: _session,
        onClose: _closeLandscape,
      ),
    );
    _landscapeEntry = entry;
    Overlay.of(context).insert(entry);
  }

  void _closeLandscape() {
    _landscapeEntry?.remove();
    _landscapeEntry = null;
    if (!mounted) return;
    setState(() => _lent = false);
    if (!_session.displayPlaying) _session.userPaused = true;
    _session.claimPlayback();
    _pokeControls();
  }

  Future<void> _showMenu(Offset pos) async {
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('open', '打开原网页'),
      rowMenuItem('copy', '复制视频链接'),
      if (!kIsWeb) rowMenuItem('save', '视频另存为'),
    ]);
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        unawaited(openRssLink(store, ref.pageUrl));
      case 'copy':
        final url = _controller?.dataSource ?? ref.pageUrl;
        if (url.isNotEmpty) await copyText(context, url);
      case 'save':
        await saveVideoAs(context, store: store, ref: ref, session: _session);
    }
  }

  Future<void> _showQualityMenu(Offset pos) async {
    final stream = _session.stream;
    if (stream == null || stream.qualities.isEmpty) return;
    final q = await showRowMenu<String>(context, pos, [
      for (final quality in stream.qualities)
        rowMenuItem(
          quality.id.toString(),
          quality.id == stream.quality
              ? '${quality.label} · 当前'
              : quality.label,
        ),
    ]);
    if (!mounted || q == null) return;
    final id = int.parse(q);
    if (id == stream.quality) return;
    await _session.switchQuality(id);
  }

  @override
  Widget build(BuildContext context) {
    final videoKey = _videoKey;
    return LayoutBuilder(
      builder: (context, constraints) {
        final c = _controller;
        final poster = _posterNatural;
        final posterAspect = (poster != null && poster.height > 0)
            ? poster.width / poster.height
            : null;
        final videoAspect =
            (c != null && c.value.isInitialized && c.value.aspectRatio > 0)
            ? c.value.aspectRatio
            : null;
        final target =
            videoAspect ?? _session.lastAspect ?? posterAspect ?? 16 / 9;
        if (store.videoAutoplay || store.videoPreload) _queueMediaCheck();
        _queueAspectReport(target);
        return TweenAnimationBuilder<double>(
          tween: Tween<double>(end: target),
          duration: videoAspectAnim,
          curve: Curves.easeInOutCubic,
          builder: (context, aspect, _) {
            _queueGeometryFollow(target, aspect);
            final hi = math.min(constraints.maxWidth, widget.capHeight * aspect);
            return ResizableAssetBox(
              assetId: videoKey,
              maxWidth: hi,
              storedWidth: widget.resizable ? store.videoWidths[videoKey] : null,
              onResize: widget.resizable
                  ? (w) => unawaited(store.setVideoWidth(videoKey, w))
                  : null,
              builder: (context, width) => _card(
                width,
                aspect,
                constraints.maxWidth,
              ),
            );
          },
        );
      },
    );
  }

  void _queueAspectReport(double target) {
    final cb = widget.onAspect;
    if (cb == null || target == _reportedAspect) return;
    _reportedAspect = target;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) cb(target);
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _queueGeometryFollow(double target, double aspect) {
    final retarget = target != _followTarget;
    final resized = aspect != _followAspect;
    _followTarget = target;
    _followAspect = aspect;
    if (!retarget && !resized) return;
    if (retarget) {
      _followEnabled = false;
      _followRetargetPending = true;
    }
    if (_followQueued) return;
    _followQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followQueued = false;
      final retarget = _followRetargetPending;
      _followRetargetPending = false;
      _followGeometry(retarget);
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _followGeometry(bool retarget) {
    if (!mounted || _lent) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    ScrollPosition? position;
    for (final p in _scrollPositions) {
      if (p.axis == Axis.vertical) {
        position = p;
        break;
      }
    }
    if (position == null || !position.hasContentDimensions) return;
    final viewportBox = position.context.notificationContext?.findRenderObject();
    if (viewportBox is! RenderBox || !viewportBox.hasSize) return;
    final viewport = MatrixUtils.transformRect(
      viewportBox.getTransformTo(null),
      Offset.zero & viewportBox.size,
    );
    final rect = _globalRect();
    if (rect == null) return;
    if (retarget) {
      _followEnabled =
          rect.height <= viewport.height + 0.5 &&
          rect.top >= viewport.top - 0.5 &&
          rect.bottom <= viewport.bottom + 0.5;
      return;
    }
    if (!_followEnabled) return;
    if (position.isScrollingNotifier.value || !rect.overlaps(viewport)) {
      _followEnabled = false;
      return;
    }
    if (rect.height > viewport.height + 0.5) return;
    final delta = rect.bottom > viewport.bottom
        ? rect.bottom - viewport.bottom
        : rect.top < viewport.top
        ? rect.top - viewport.top
        : 0.0;
    if (delta.abs() < 0.5) return;
    final next = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((next - position.pixels).abs() < 0.5) return;
    position.jumpTo(next);
  }

  Widget _card(double? width, double aspect, double decodeWidth) {
    final c = _controller;
    final initialized = c != null;
    final Widget body = initialized
        ? SelectionContainer.disabled(
            child: _player(c, width, aspect, decodeWidth),
          )
        : _poster(width, decodeWidth);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): _onSurfaceTap,
        const SingleActivator(LogicalKeyboardKey.enter): _enterFullscreen,
        const SingleActivator(LogicalKeyboardKey.numpadEnter): _enterFullscreen,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _session.seekBy(const Duration(seconds: -5)),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _session.seekBy(const Duration(seconds: 5)),
      },
      child: Focus(
        focusNode: _focus,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onHover: (_) => _pokeControls(),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: initialized ? _onSurfaceTap : _onCardTap,
            child: body,
          ),
        ),
      ),
    );
  }

  Widget _poster(double? stored, double decodeWidth) {
    final t = inkOf(context);
    final poster = _effectivePoster;
    final body = poster.isEmpty
        ? Container(
            height: 56,
            decoration: BoxDecoration(
              color: t.surfaceAlt,
              borderRadius: RssRadius.field,
            ),
            padding: const EdgeInsets.symmetric(horizontal: RssSpacing.md),
            child: Row(
              children: [
                if (_goneShown)
                  _VideoBadge(
                    label: '已删除',
                    background: t.danger,
                    emphasized: true,
                  )
                else if (_session.starting)
                  const SizedBox(
                    width: 32,
                    height: 32,
                    child: Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                else
                  const _PlayGlyph(size: 32),
                const SizedBox(width: RssSpacing.md),
                Text(
                  _goneShown ? '视频已被作者删除或设为私密' : '播放视频 · ${ref.label}',
                  style: TextStyle(fontSize: 13, color: t.ink),
                ),
              ],
            ),
          )
        : LayoutBuilder(
            builder: (context, constraints) {
              final avail = stored ?? constraints.maxWidth;
              final natural = _posterNatural;
              final naturalAspect = (natural == null || natural.height <= 0)
                  ? null
                  : natural.width / natural.height;
              return TweenAnimationBuilder<double>(
                tween: Tween<double>(end: naturalAspect ?? avail / 120),
                duration: videoAspectAnim,
                curve: Curves.easeInOutCubic,
                builder: (context, aspect, _) {
                  final width = math.min(avail, widget.capHeight * aspect);
                  final height = natural == null ? 120.0 : width / aspect;
                  return Center(
                child: ClipRRect(
                  borderRadius: RssRadius.field,
                  child: SizedBox(
                    width: width,
                    height: height,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        RssFallbackImage(
                          url: poster,
                          tier: RssImageTier.display,
                          cacheWidth:
                              (decodeWidth *
                                      MediaQuery.devicePixelRatioOf(context))
                                  .ceil(),
                          width: width,
                          height: height,
                          fit: BoxFit.cover,
                          onNatural: (s) {
                            if (!mounted) return;
                            if (_posterNatural == null ||
                                _posterNatural!.width != s.width ||
                                _posterNatural!.height != s.height) {
                              setState(() => _posterNatural = s);
                              widget.onNatural?.call(s);
                              _queueMediaCheck();
                            }
                          },
                          loadingBuilder: (context, child, progress) {
                            if (progress == null) return child;
                            return Container(
                              height: 120,
                              alignment: Alignment.center,
                              color: t.surfaceAlt,
                              child: const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            );
                          },
                          errorBuilder: (context, error, stack) => Container(
                            height: 120,
                            alignment: Alignment.center,
                            color: t.surfaceAlt,
                            child: Icon(
                              Icons.broken_image_outlined,
                              size: 24,
                              color: t.inkFaint,
                            ),
                          ),
                        ),
                        if (_goneShown)
                          _VideoBadge(
                            label: '已删除',
                            background: t.danger,
                            emphasized: true,
                          )
                        else if (_session.starting)
                          Container(
                            width: 56,
                            height: 56,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.55),
                              shape: BoxShape.circle,
                            ),
                            padding: const EdgeInsets.all(16),
                            child: const CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white70,
                            ),
                          )
                        else
                          const _PlayGlyph(size: 56),
                        if (!_goneShown)
                          Positioned(
                            top: RssSpacing.sm,
                            right: RssSpacing.sm,
                            child: _VideoBadge(label: ref.label),
                          ),
                      ],
                    ),
                  ),
                ),
                  );
                },
              );
            },
          );
    return body;
  }

  Widget _player(
    VideoPlayerController c,
    double? stored,
    double boxAspect,
    double decodeWidth,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = stored ?? constraints.maxWidth;
        final height = width / boxAspect;
        final stream = _session.stream;
        final posterUrl = _effectivePoster;
        final cacheW =
            (decodeWidth * MediaQuery.devicePixelRatioOf(context)).ceil();
        Widget posterLayer() => Positioned.fill(
          key: const ValueKey('video-poster-layer'),
          child: AnimatedOpacity(
            opacity: _posterFading ? 0.0 : 1.0,
            duration: videoPosterFadeAnim,
            curve: Curves.easeOut,
            onEnd: () {
              if (!mounted || !_posterFading) return;
              setState(() => _posterFadeDone = true);
            },
            child: IgnorePointer(
              child: RssFallbackImage(
                url: posterUrl,
                tier: RssImageTier.display,
                cacheWidth: cacheW,
                width: width,
                height: height,
                fit: BoxFit.cover,
              ),
            ),
          ),
        );
        return Align(
          child: ClipRRect(
            borderRadius: RssRadius.field,
            child: SizedBox(
              width: width,
              height: height,
              child: ColoredBox(
                color: Colors.black,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: width,
                      height: height,
                      child: VideoSpeedSurface(
                        session: _session,
                        scrubEnabled: !widget.carouselLinked,
                        onTap: _onSurfaceTap,
                        onDoubleTap: _touchUi
                            ? _openLandscape
                            : () => unawaited(_openFullscreen()),
                        onDoubleTapUndo: _undoSurfaceTap,
                        onMenu: (pos) => unawaited(_showMenu(pos)),
                        onInteract: _pokeControls,
                        bottomInset: RssSpacing.lg +
                            56 +
                            RssSpacing.xs +
                            VideoSpeedSurface.bottomTapMargin,
                        onBottomTap: () {
                          _focus.requestFocus();
                          _pokeControls();
                        },
                        child: VideoPlayer(c),
                      ),
                    ),
                    if ((!_firstFrameSeen ||
                            (_posterFading && !_posterFadeDone)) &&
                        (!c.value.hasError || _session.starting) &&
                        posterUrl.isNotEmpty)
                      posterLayer(),
                    if (c.value.isBuffering || _session.switching)
                      const IgnorePointer(
                        child: SizedBox(
                          width: 28,
                          height: 28,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white54,
                          ),
                        ),
                      ),
                    if (!_session.displayPlaying &&
                        !c.value.isBuffering &&
                        !_session.switching)
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: _session.tapToggle,
                          child: _PlayGlyph(
                            size: 56,
                            replay: _session.showReplay,
                          ),
                        ),
                      ),
                    Positioned(
                      top: RssSpacing.sm,
                      right: RssSpacing.sm,
                      child: IgnorePointer(
                        child: _VideoBadge(label: ref.label),
                      ),
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: videoWindowHost.windowOpening,
                      builder: (_, opening, _) {
                        if (!opening ||
                            !_lent ||
                            !videoWindowHost.isOwner(_session)) {
                          return const SizedBox.shrink();
                        }
                        return const Positioned.fill(
                          key: Key('video-opening-dim'),
                          child: IgnorePointer(
                            child: ColoredBox(
                              color: Colors.black26,
                              child: Center(
                                child: SizedBox(
                                  width: 28,
                                  height: 28,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white54,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    if (_controlsVisible)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerDown: (_) => _pokeControls(),
                          onPointerMove: (_) => _pokeControls(),
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.bottomCenter,
                                end: Alignment.topCenter,
                                colors: [Colors.black54, Colors.transparent],
                              ),
                            ),
                            padding: const EdgeInsets.fromLTRB(
                              RssSpacing.sm,
                              RssSpacing.lg,
                              RssSpacing.sm,
                              RssSpacing.xs,
                            ),
                            child: Row(
                              children: [
                                _ctrlButton(
                                  icon: _session.displayPlaying
                                      ? Icons.pause
                                      : _session.showReplay
                                      ? Icons.replay
                                      : Icons.play_arrow,
                                  label: _session.displayPlaying
                                      ? '暂停'
                                      : _session.showReplay
                                      ? '重播'
                                      : '播放',
                                  onTap: () => _session.togglePlay(),
                                ),
                                const SizedBox(width: RssSpacing.xs),
                                if (width >= 480) ...[
                                  Text(
                                    '${_fmtVideoTime(c.value.position)} / '
                                    '${_fmtVideoTime(c.value.duration)}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                    ),
                                  ),
                                  const SizedBox(width: RssSpacing.sm),
                                ],
                                Expanded(
                                  child: RssVideoProgress(
                                    c,
                                    fallbackPosition: _session.lastPosition,
                                    fallbackDuration: _session.lastDuration,
                                  ),
                                ),
                                const SizedBox(width: RssSpacing.xs),
                                RssVideoVolume(
                                  session: _session,
                                  onInteract: _pokeControls,
                                ),
                                if (stream != null &&
                                    stream.qualities.isNotEmpty) ...[
                                  const SizedBox(width: RssSpacing.xs),
                                  Builder(
                                    builder: (anchor) => _ctrlButton(
                                      icon: Icons.hd_outlined,
                                      label: '画质',
                                      onTap: () {
                                        final box =
                                            anchor.findRenderObject()
                                                as RenderBox;
                                        unawaited(
                                          _showQualityMenu(
                                            box.localToGlobal(
                                              Offset(0, box.size.height),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                ],
                                const SizedBox(width: RssSpacing.sm),
                                if (_touchUi)
                                  _ctrlButton(
                                    icon: Icons.screen_rotation,
                                    label: '横屏播放',
                                    size: 56,
                                    onTap: _openLandscape,
                                  )
                                else
                                  ValueListenableBuilder<bool>(
                                    valueListenable:
                                        videoWindowHost.windowOpening,
                                    builder: (_, opening, _) {
                                      if (opening &&
                                          _lent &&
                                          videoWindowHost.isOwner(_session)) {
                                        return const SizedBox(
                                          width: 56,
                                          height: 56,
                                          child: Center(
                                            child: SizedBox(
                                              width: 22,
                                              height: 22,
                                              child:
                                                  CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white54,
                                              ),
                                            ),
                                          ),
                                        );
                                      }
                                      return _ctrlButton(
                                        icon: Icons.fullscreen,
                                        label: '全屏播放',
                                        size: 56,
                                        onTap: () =>
                                            unawaited(_openFullscreen()),
                                      );
                                    },
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _ctrlButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    double size = 40,
  }) {
    return _CtrlButton(icon: icon, label: label, onTap: onTap, size: size);
  }
}

class _CtrlButton extends StatefulWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final double size;
  const _CtrlButton({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.size,
  });

  @override
  State<_CtrlButton> createState() => _CtrlButtonState();
}

class _CtrlButtonState extends State<_CtrlButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final accent = inkOf(context).accentText;
    return Semantics(
      label: widget.label,
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: SizedBox(
            width: widget.size,
            height: widget.size,
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: _hover ? 1.0 : 0.0),
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOut,
              builder: (context, t, _) => Transform.scale(
                scale: 1 + 0.1 * t,
                child: Container(
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withValues(alpha: 0.12 * t),
                  ),
                  child: Icon(
                    widget.icon,
                    color: Color.lerp(Colors.white, accent, t),
                    size: 22,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayGlyph extends StatelessWidget {
  final double size;
  final bool replay;
  const _PlayGlyph({required this.size, this.replay = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        shape: BoxShape.circle,
      ),
      child: Icon(
        replay ? Icons.replay : Icons.play_arrow,
        color: Colors.white,
        size: size * 0.62,
      ),
    );
  }
}

class _VideoBadge extends StatelessWidget {
  final String label;
  final Color? background;
  final bool emphasized;
  const _VideoBadge({
    required this.label,
    this.background,
    this.emphasized = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: emphasized ? RssSpacing.md : RssSpacing.sm,
        vertical: emphasized ? 5 : 2,
      ),
      decoration: BoxDecoration(
        color: background ?? Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (emphasized) ...[
            const Icon(Icons.error_outline, size: 16, color: Colors.white),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(
              color: Colors.white,
              fontSize: emphasized ? 14 : 11,
              fontWeight: emphasized ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

class VideoViewerPage extends StatefulWidget {
  final AppStore store;
  final RssVideoRef ref;
  final VideoSession? session;
  final Duration initialPosition;
  final VideoStream? initialStream;
  final void Function(Duration position)? onClose;
  final Future<void> Function(String url)? onOpenLink;
  final Future<void> Function(String url)? onCopyLink;
  final Future<void> Function()? onSaveAs;
  final bool showClose;
  const VideoViewerPage({
    super.key,
    required this.store,
    required this.ref,
    this.session,
    this.initialPosition = Duration.zero,
    this.initialStream,
    this.onClose,
    this.onOpenLink,
    this.onCopyLink,
    this.onSaveAs,
    this.showClose = true,
  });

  @override
  State<VideoViewerPage> createState() => _VideoViewerPageState();
}

class _VideoViewerPageState extends State<VideoViewerPage> {
  VideoSession? _owned;
  VideoSession get _session =>
      widget.session ?? (_owned ??= VideoSession(widget.store, widget.ref));
  Object? _error;
  bool _controlsVisible = true;
  Timer? _hideTimer;
  VideoPlayerController? _listened;
  final FocusNode _focus = FocusNode();

  VideoPlayerController? get _controller => _session.controller;

  @override
  void initState() {
    super.initState();
    _session.addListener(_onSession);
    VideoSession.registerForegroundWake(_wakeForeground);
    if (widget.session != null) {
      if (_session.displayPlaying) _restartHideTimer();
    } else {
      unawaited(_bootOwned());
    }
  }

  void _wakeForeground() {
    if (!mounted) return;
    if (!_session.autoPaused) return;
    if (_session.userPaused || _session.ended) return;
    _session.autoplayResume();
  }

  Future<void> _bootOwned() async {
    try {
      final preset = widget.initialStream;
      if (preset != null) {
        await _session.bootFromStream(
          preset,
          startAt: widget.initialPosition,
        );
      } else {
        await _session.boot();
        if (!mounted) return;
        final at = widget.initialPosition;
        final c = _controller;
        if (at > Duration.zero && c != null) {
          await seekVideoNow(c, at > c.value.duration ? c.value.duration : at);
        }
      }
      if (!mounted) return;
      _restartHideTimer();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e);
      final gone = e is VideoResolveException && e.sourceGone;
      if (gone) {
        unawaited(
          widget.store.markVideoGone(
            '${widget.ref.provider.name}:${widget.ref.id}',
          ),
        );
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(gone ? '视频已被作者删除或设为私密' : '视频加载失败'),
        ),
      );
      if (widget.onClose != null) {
        _close();
      } else {
        Navigator.of(context).maybePop();
      }
    }
  }

  void _onSession() {
    if (!mounted) return;
    final c = _controller;
    if (!identical(_listened, c)) {
      _listened?.removeListener(_onTick);
      _listened = c;
      c?.addListener(_onTick);
    }
    setState(() {});
  }

  void _onTick() {
    if (!mounted) return;
    _session.checkStall();
    final playing = _session.displayPlaying;
    if (playing) {
      if (_controlsVisible && _hideTimer == null) _restartHideTimer();
    } else {
      _hideTimer?.cancel();
      _hideTimer = null;
      _controlsVisible = true;
    }
    setState(() {});
  }

  void _restartHideTimer() {
    if (!_session.displayPlaying) return;
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      _hideTimer = null;
      if (mounted && _session.displayPlaying) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _pokeControls() {
    if (!mounted) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    if (_session.displayPlaying) _restartHideTimer();
  }

  void _onSurfaceTap() {
    _pokeControls();
    _tapChangedPlayback = !_session.hasError;
    if (_session.hasError) {
      unawaited(_session.recover());
      return;
    }
    _session.tapToggle();
  }

  bool _tapChangedPlayback = false;

  void _undoSurfaceTap() {
    if (!_tapChangedPlayback) return;
    _tapChangedPlayback = false;
    _session.tapToggle();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _focus.dispose();
    VideoSession.unregisterForegroundWake(_wakeForeground);
    _session.removeListener(_onSession);
    _listened?.removeListener(_onTick);
    _owned?.release();
    super.dispose();
  }

  Future<void> _showMenu(BuildContext anchor) async {
    final box = anchor.findRenderObject() as RenderBox;
    final pos = box.localToGlobal(Offset(0, box.size.height));
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('open', '打开原网页'),
      rowMenuItem('copy', '复制视频链接'),
      if (!kIsWeb) rowMenuItem('save', '视频另存为'),
    ]);
    if (!mounted || action == null) return;
    switch (action) {
      case 'save':
        final save = widget.onSaveAs;
        if (save != null) {
          await save();
        } else {
          await saveVideoAs(
            context,
            store: widget.store,
            ref: widget.ref,
            session: _session,
          );
        }
      case 'open':
        final open = widget.onOpenLink;
        if (open != null) {
          unawaited(open(widget.ref.pageUrl));
        } else {
          unawaited(openRssLink(widget.store, widget.ref.pageUrl));
        }
      case 'copy':
        final url = widget.onCopyLink != null
            ? widget.ref.pageUrl
            : _controller?.dataSource;
        if (url != null && url.isNotEmpty && mounted) {
          final copy = widget.onCopyLink;
          if (copy != null) {
            await copy(url);
          } else {
            await copyText(context, url);
          }
        }
    }
  }

  Future<void> _showQualityMenu(BuildContext anchor) async {
    final stream = _session.stream;
    if (stream == null || stream.qualities.isEmpty) return;
    final box = anchor.findRenderObject() as RenderBox;
    final pos = box.localToGlobal(Offset(0, box.size.height));
    final q = await showRowMenu<String>(context, pos, [
      for (final quality in stream.qualities)
        rowMenuItem(
          quality.id.toString(),
          quality.id == stream.quality
              ? '${quality.label} · 当前'
              : quality.label,
        ),
    ]);
    if (!mounted || q == null) return;
    final id = int.parse(q);
    if (id == stream.quality) return;
    await _session.switchQuality(id);
  }

  void _close() {
    final at = _controller?.value.position ?? Duration.zero;
    final onClose = widget.onClose;
    if (onClose != null) {
      onClose(at);
      return;
    }
    Navigator.of(context).pop(at);
  }

  String _fmt(Duration d) => _fmtVideoTime(d);

  @override
  Widget build(BuildContext context) {
    return SwipeBackScope(onBack: _close, child: _buildPage(context));
  }

  Widget _buildPage(BuildContext context) {
    final safe = MediaQuery.paddingOf(context);
    final c = _controller;
    final stream = _session.stream;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
        const SingleActivator(LogicalKeyboardKey.enter): _close,
        const SingleActivator(LogicalKeyboardKey.numpadEnter): _close,
        const SingleActivator(LogicalKeyboardKey.space): _onSurfaceTap,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _session.seekBy(const Duration(seconds: -5)),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _session.seekBy(const Duration(seconds: 5)),
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              Positioned.fill(
                child: MouseRegion(
                  onHover: (_) => _pokeControls(),
                  child: VideoSpeedSurface(
                    session: _session,
                    onTap: _onSurfaceTap,
                    onDoubleTap: _close,
                    onDoubleTapUndo: _undoSurfaceTap,
                    onInteract: _pokeControls,
                    bottomInset: safe.bottom +
                        RssSpacing.sm +
                        40 +
                        VideoSpeedSurface.bottomTapMargin,
                    onBottomTap: _pokeControls,
                    child: c == null
                        ? Center(
                            child: _error != null
                                ? const Icon(
                                    Icons.error_outline,
                                    color: Colors.white38,
                                    size: 40,
                                  )
                                : const SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white54,
                                    ),
                                  ),
                          )
                        : Center(
                            child: AspectRatio(
                              aspectRatio: c.value.aspectRatio,
                              child: VideoPlayer(c),
                            ),
                          ),
                  ),
                ),
              ),
              if (c != null &&
                  (c.value.isBuffering || _session.switching))
                const Center(
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white54,
                    ),
                  ),
                ),
              if (c != null &&
                  c.value.isInitialized &&
                  !_session.displayPlaying &&
                  !c.value.isBuffering &&
                  !_session.switching)
                Center(
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: _session.tapToggle,
                      child: _PlayGlyph(size: 56, replay: _session.showReplay),
                    ),
                  ),
                ),
              if (_controlsVisible)
                Positioned(
                  top: safe.top + RssSpacing.sm,
                  left: RssSpacing.sm,
                  right: RssSpacing.sm,
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (_) => _pokeControls(),
                    onPointerMove: (_) => _pokeControls(),
                    child: Row(
                    children: [
                      if (widget.showClose)
                        _barButton(icon: Icons.close, label: '关闭', onTap: _close)
                      else
                        const SizedBox(width: 40, height: 40),
                      Expanded(
                        child: Center(
                          child: Text(
                            widget.ref.label,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 13,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      Builder(
                        builder: (anchor) => _barButton(
                          icon: Icons.more_horiz,
                          label: '更多',
                          onTap: () => _showMenu(anchor),
                        ),
                      ),
                    ],
                    ),
                  ),
                ),
              if (_controlsVisible &&
                  c != null &&
                  (c.value.isInitialized || _session.hasError))
                Positioned(
                  left: RssSpacing.sm,
                  right: RssSpacing.sm,
                  bottom: safe.bottom + RssSpacing.sm,
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (_) => _pokeControls(),
                    onPointerMove: (_) => _pokeControls(),
                    child: Row(
                      children: [
                        _barButton(
                          icon: _session.displayPlaying
                              ? Icons.pause
                              : _session.showReplay
                              ? Icons.replay
                              : Icons.play_arrow,
                          label: _session.displayPlaying
                              ? '暂停'
                              : _session.showReplay
                              ? '重播'
                              : '播放',
                          onTap: () => _session.togglePlay(),
                        ),
                        const SizedBox(width: RssSpacing.sm),
                        Text(
                          '${_fmt(_session.progressPosition)} / '
                          '${_fmt(_session.progressDuration)}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(width: RssSpacing.sm),
                        Expanded(
                          child: RssVideoProgress(
                            c,
                            fallbackPosition: _session.lastPosition,
                            fallbackDuration: _session.lastDuration,
                          ),
                        ),
                        if (stream != null && stream.qualities.isNotEmpty) ...[
                          const SizedBox(width: RssSpacing.sm),
                          Builder(
                            builder: (anchor) => _barButton(
                              icon: Icons.hd_outlined,
                              label: '画质',
                              onTap: () => _showQualityMenu(anchor),
                            ),
                          ),
                        ],
                        const SizedBox(width: RssSpacing.sm),
                        RssVideoVolume(
                          session: _session,
                          buttonSize: 40,
                          iconSize: 22,
                          filled: true,
                          onInteract: _pokeControls,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _barButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Semantics(
      label: label,
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.45),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
        ),
      ),
    );
  }
}

class VideoLandscapeOverlay extends StatefulWidget {
  final AppStore store;
  final RssVideoRef ref;
  final VideoSession session;
  final VoidCallback onClose;
  const VideoLandscapeOverlay({
    super.key,
    required this.store,
    required this.ref,
    required this.session,
    required this.onClose,
  });

  @override
  State<VideoLandscapeOverlay> createState() => _VideoLandscapeOverlayState();
}

class _VideoLandscapeOverlayState extends State<VideoLandscapeOverlay> {
  bool _controlsVisible = true;
  Timer? _hideTimer;
  VideoPlayerController? _listened;
  final FocusNode _focus = FocusNode();

  VideoSession get _session => widget.session;
  VideoPlayerController? get _controller => _session.controller;

  @override
  void initState() {
    super.initState();
    _session.addListener(_onSession);
    VideoSession.registerForegroundWake(_wakeForeground);
    _listened = _controller;
    _listened?.addListener(_onTick);
    if (_session.displayPlaying) _restartHideTimer();
  }

  void _wakeForeground() {
    if (!mounted) return;
    if (!_session.autoPaused) return;
    if (_session.userPaused || _session.ended) return;
    _session.autoplayResume();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _focus.dispose();
    VideoSession.unregisterForegroundWake(_wakeForeground);
    _session.removeListener(_onSession);
    _listened?.removeListener(_onTick);
    super.dispose();
  }

  void _onSession() {
    if (!mounted) return;
    final c = _controller;
    if (!identical(_listened, c)) {
      _listened?.removeListener(_onTick);
      _listened = c;
      c?.addListener(_onTick);
    }
    setState(() {});
  }

  void _onTick() {
    if (!mounted) return;
    _session.checkStall();
    if (_session.displayPlaying) {
      if (_controlsVisible && _hideTimer == null) _restartHideTimer();
    } else {
      _hideTimer?.cancel();
      _hideTimer = null;
      _controlsVisible = true;
    }
    setState(() {});
  }

  void _restartHideTimer() {
    if (!_session.displayPlaying) return;
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      _hideTimer = null;
      if (mounted && _session.displayPlaying) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _pokeControls() {
    if (!mounted) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    if (_session.displayPlaying) _restartHideTimer();
  }

  void _onSurfaceTap() {
    _pokeControls();
    _tapChangedPlayback = !_session.hasError;
    if (_session.hasError) {
      unawaited(_session.recover());
      return;
    }
    _session.tapToggle();
  }

  bool _tapChangedPlayback = false;

  void _undoSurfaceTap() {
    if (!_tapChangedPlayback) return;
    _tapChangedPlayback = false;
    _session.tapToggle();
  }

  Widget _barButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Semantics(
      label: label,
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.45),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safe = MediaQuery.paddingOf(context);
    final insetLeft = safe.top;
    final insetRight = safe.bottom;
    final insetTop = safe.right;
    final insetBottom = safe.left;
    final c = _controller;
    final stream = _session.stream;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
        const SingleActivator(LogicalKeyboardKey.enter): widget.onClose,
        const SingleActivator(LogicalKeyboardKey.numpadEnter): widget.onClose,
        const SingleActivator(LogicalKeyboardKey.space): _onSurfaceTap,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _session.seekBy(const Duration(seconds: -5)),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _session.seekBy(const Duration(seconds: 5)),
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: SizedBox.expand(
          child: ColoredBox(
            color: Colors.black,
            child: Center(
              child: RotatedBox(
                quarterTurns: 1,
                child: SizedBox(
                  width: size.height,
                  height: size.width,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: VideoSpeedSurface(
                          session: _session,
                          onTap: _onSurfaceTap,
                          onDoubleTap: widget.onClose,
                          onDoubleTapUndo: _undoSurfaceTap,
                          onInteract: _pokeControls,
                          bottomInset: insetBottom +
                              RssSpacing.sm +
                              40 +
                              VideoSpeedSurface.bottomTapMargin,
                          onBottomTap: _pokeControls,
                          child: c == null
                              ? const Center(
                                  child: SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white54,
                                    ),
                                  ),
                                )
                              : Center(
                                  child: AspectRatio(
                                    aspectRatio: c.value.aspectRatio <= 0
                                        ? 16 / 9
                                        : c.value.aspectRatio,
                                    child: VideoPlayer(c),
                                  ),
                                ),
                        ),
                      ),
                      if (c != null &&
                          (c.value.isBuffering || _session.switching))
                        const Center(
                          child: SizedBox(
                            width: 28,
                            height: 28,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white54,
                            ),
                          ),
                        ),
                      if (c != null &&
                          c.value.isInitialized &&
                          !_session.displayPlaying &&
                          !c.value.isBuffering &&
                          !_session.switching)
                        Center(
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: _session.tapToggle,
                              child: _PlayGlyph(
                                size: 56,
                                replay: _session.showReplay,
                              ),
                            ),
                          ),
                        ),
                      if (_controlsVisible)
                        Positioned(
                          top: insetTop + RssSpacing.sm,
                          left: insetLeft + RssSpacing.sm,
                          right: insetRight + RssSpacing.sm,
                          child: Listener(
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (_) => _pokeControls(),
                            onPointerMove: (_) => _pokeControls(),
                            child: Row(
                              children: [
                                _barButton(
                                  icon: Icons.close,
                                  label: '关闭',
                                  onTap: widget.onClose,
                                ),
                                Expanded(
                                  child: Center(
                                    child: Text(
                                      widget.ref.label,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 13,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                                _barButton(
                                  icon: Icons.screen_rotation,
                                  label: '退出横屏',
                                  onTap: widget.onClose,
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (_controlsVisible &&
                          c != null &&
                          (c.value.isInitialized || _session.hasError))
                        Positioned(
                          left: insetLeft + RssSpacing.sm,
                          right: insetRight + RssSpacing.sm,
                          bottom: insetBottom + RssSpacing.sm,
                          child: Listener(
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (_) => _pokeControls(),
                            onPointerMove: (_) => _pokeControls(),
                            child: Row(
                              children: [
                                _barButton(
                                  icon: _session.displayPlaying
                                      ? Icons.pause
                                      : _session.showReplay
                                      ? Icons.replay
                                      : Icons.play_arrow,
                                  label: _session.displayPlaying
                                      ? '暂停'
                                      : _session.showReplay
                                      ? '重播'
                                      : '播放',
                                  onTap: () => _session.togglePlay(),
                                ),
                                const SizedBox(width: RssSpacing.sm),
                                Text(
                                  '${_fmtVideoTime(_session.progressPosition)} / '
                                  '${_fmtVideoTime(_session.progressDuration)}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(width: RssSpacing.sm),
                                Expanded(
                                  child: RssVideoProgress(
                                    c,
                                    fallbackPosition: _session.lastPosition,
                                    fallbackDuration: _session.lastDuration,
                                  ),
                                ),
                                if (stream != null &&
                                    stream.qualities.isNotEmpty) ...[
                                  const SizedBox(width: RssSpacing.sm),
                                  Builder(
                                    builder: (anchor) => _barButton(
                                      icon: Icons.hd_outlined,
                                      label: '画质',
                                      onTap: () {
                                        final box =
                                            anchor.findRenderObject()
                                                as RenderBox;
                                        unawaited(
                                          _showQualityMenu(
                                            box.localToGlobal(
                                              Offset(0, box.size.height),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                ],
                                const SizedBox(width: RssSpacing.sm),
                                RssVideoVolume(
                                  session: _session,
                                  buttonSize: 40,
                                  iconSize: 22,
                                  filled: true,
                                  onInteract: _pokeControls,
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showQualityMenu(Offset pos) async {
    final stream = _session.stream;
    if (stream == null || stream.qualities.isEmpty) return;
    final q = await showRowMenu<String>(context, pos, [
      for (final quality in stream.qualities)
        rowMenuItem(
          quality.id.toString(),
          quality.id == stream.quality
              ? '${quality.label} · 当前'
              : quality.label,
        ),
    ]);
    if (!mounted || q == null) return;
    final id = int.parse(q);
    if (id == stream.quality) return;
    await _session.switchQuality(id);
  }
}

class VideoSpeedSurface extends StatefulWidget {
  final VideoSession session;
  final Widget child;
  final bool scrubEnabled;
  final VoidCallback onTap;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onDoubleTapUndo;
  final void Function(Offset globalPosition)? onMenu;
  final VoidCallback? onInteract;
  final double bottomInset;
  final VoidCallback? onBottomTap;
  const VideoSpeedSurface({
    super.key,
    required this.session,
    required this.child,
    required this.onTap,
    this.scrubEnabled = true,
    this.onDoubleTap,
    this.onDoubleTapUndo,
    this.onMenu,
    this.onInteract,
    this.bottomInset = 0,
    this.onBottomTap,
  });

  static const doubleTapWindow = Duration(milliseconds: 300);
  static const doubleTapSlop = 100.0;
  static const centerSingleZone = 112.0;
  static const bottomTapMargin = 40.0;
  static const scrubWindow = Duration(seconds: 90);
  static const scrubSeekGap = Duration(milliseconds: 100);

  @override
  State<VideoSpeedSurface> createState() => _VideoSpeedSurfaceState();
}

class _VideoSpeedSurfaceState extends State<VideoSpeedSurface> {
  DateTime? _lastTapAt;
  Offset? _lastTapPos;
  Duration? _scrubTarget;
  DateTime? _lastScrubSeekAt;

  void _scrubStart(DragStartDetails d) {
    final c = widget.session.controller;
    if (c == null || !c.value.isInitialized) return;
    widget.onInteract?.call();
    setState(() => _scrubTarget = c.value.position);
  }

  void _scrubUpdate(DragUpdateDetails d) {
    final target = _scrubTarget;
    final c = widget.session.controller;
    if (target == null || c == null || !c.value.isInitialized) return;
    final box = context.findRenderObject();
    final width = box is RenderBox && box.hasSize ? box.size.width : 0.0;
    if (width <= 0) return;
    final duration = widget.session.progressDuration;
    final windowMs = math.min(
      VideoSpeedSurface.scrubWindow.inMilliseconds,
      duration.inMilliseconds,
    );
    if (windowMs <= 0) return;
    final deltaMs = (d.delta.dx / width * windowMs).round();
    final next = Duration(
      milliseconds: (target.inMilliseconds + deltaMs).clamp(
        0,
        duration.inMilliseconds,
      ),
    );
    setState(() => _scrubTarget = next);
    final now = clock.now();
    final lastAt = _lastScrubSeekAt;
    if (lastAt == null ||
        now.difference(lastAt) >= VideoSpeedSurface.scrubSeekGap) {
      _lastScrubSeekAt = now;
      widget.session.seekTo(next);
    }
  }

  void _scrubEnd() {
    final target = _scrubTarget;
    if (target == null) return;
    _scrubTarget = null;
    _lastScrubSeekAt = null;
    widget.session.seekTo(target);
    if (mounted) setState(() {});
  }

  void _onTapUp(TapUpDetails d) {
    final box = context.findRenderObject();
    final size = box is RenderBox && box.hasSize ? box.size : Size.zero;
    final bottom = widget.onBottomTap;
    if (bottom != null &&
        widget.bottomInset > 0 &&
        size.height > 0 &&
        d.localPosition.dy >= size.height - widget.bottomInset) {
      _lastTapAt = null;
      _lastTapPos = null;
      bottom();
      return;
    }
    final center = size.center(Offset.zero);
    final off = d.localPosition - center;
    final half = VideoSpeedSurface.centerSingleZone / 2;
    final inCenter = off.dx.abs() <= half && off.dy.abs() <= half;
    final now = clock.now();
    final lastAt = _lastTapAt;
    final lastPos = _lastTapPos;
    final doubleTap =
        !inCenter &&
        widget.onDoubleTap != null &&
        lastAt != null &&
        lastPos != null &&
        now.difference(lastAt) <= VideoSpeedSurface.doubleTapWindow &&
        (d.localPosition - lastPos).distance <= VideoSpeedSurface.doubleTapSlop;
    if (doubleTap) {
      _lastTapAt = null;
      _lastTapPos = null;
      widget.onDoubleTapUndo?.call();
      widget.onDoubleTap!.call();
      return;
    }
    widget.onTap();
    _lastTapAt = inCenter ? null : now;
    _lastTapPos = inCenter ? null : d.localPosition;
  }

  void _longPress(LongPressStartDetails d) {
    widget.onInteract?.call();
    widget.onMenu?.call(d.globalPosition);
  }

  String? get _badge {
    final scrub = _scrubTarget;
    if (scrub == null) return null;
    return '${_fmtVideoTime(scrub)} / '
        '${_fmtVideoTime(widget.session.progressDuration)}';
  }

  @override
  Widget build(BuildContext context) {
    final badge = _badge;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: _onTapUp,
      onSecondaryTapUp: (d) => widget.onMenu?.call(d.globalPosition),
      onLongPressStart: _longPress,
      onHorizontalDragStart: widget.scrubEnabled ? _scrubStart : null,
      onHorizontalDragUpdate: widget.scrubEnabled ? _scrubUpdate : null,
      onHorizontalDragEnd: widget.scrubEnabled ? (_) => _scrubEnd() : null,
      onHorizontalDragCancel: widget.scrubEnabled ? _scrubEnd : null,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(child: widget.child),
          if (badge != null)
            Positioned(
              top: RssSpacing.lg,
              child: IgnorePointer(
                child: Container(
                  key: const Key('video-speed-badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: RssSpacing.md,
                    vertical: RssSpacing.xs,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    badge,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class RssVideoVolume extends StatefulWidget {
  final VideoSession session;
  final double buttonSize;
  final double iconSize;
  final bool filled;
  final VoidCallback? onInteract;
  const RssVideoVolume({
    super.key,
    required this.session,
    this.buttonSize = 32,
    this.iconSize = 20,
    this.filled = false,
    this.onInteract,
  });

  @override
  State<RssVideoVolume> createState() => _RssVideoVolumeState();
}

class _RssVideoVolumeState extends State<RssVideoVolume> {
  static const _sliderLength = 180.0;
  static const _sliderThickness = 56.0;
  static const _panelPad = 12.0;
  static const _panelGap = 8.0;
  static const _labelHeight = 18.0;
  static const _panelWidth = _sliderThickness + _panelPad * 2;
  static const _panelHeight = _panelPad * 2 + _labelHeight + 4 + _sliderLength;

  final _buttonKey = GlobalKey();
  final _panel = OverlayPortalController();
  Offset _panelTopLeft = Offset.zero;
  double? _dragValue;

  @override
  void initState() {
    super.initState();
    videoVolumeNotifier.addListener(_onVolume);
  }

  @override
  void dispose() {
    videoVolumeNotifier.removeListener(_onVolume);
    super.dispose();
  }

  void _onVolume() {
    if (mounted) setState(() {});
  }

  double get _max => videoGainSupported ? videoVolumeMax : 1.0;

  IconData get _icon {
    final v = videoVolumeNotifier.value;
    if (v <= 0) return Icons.volume_off;
    if (v < 0.5) return Icons.volume_down;
    return Icons.volume_up;
  }

  void _togglePanel() {
    widget.onInteract?.call();
    if (_panel.isShowing) {
      _panel.hide();
      return;
    }
    final box = _buttonKey.currentContext?.findRenderObject() as RenderBox?;
    final screen = MediaQuery.of(context).size;
    if (box != null && box.hasSize) {
      final g = box.localToGlobal(Offset.zero);
      final left = (g.dx + box.size.width / 2 - _panelWidth / 2)
          .clamp(0.0, math.max(0.0, screen.width - _panelWidth))
          .toDouble();
      final above = g.dy - _panelGap - _panelHeight;
      final top = above >= 0
          ? above
          : math.min(
              g.dy + box.size.height + _panelGap,
              math.max(0.0, screen.height - _panelHeight),
            );
      _panelTopLeft = Offset(left, top);
    }
    _panel.show();
  }

  void _hidePanel() {
    if (_panel.isShowing) _panel.hide();
  }

  void _dragStart(double v) {
    widget.onInteract?.call();
    setState(() => _dragValue = v);
  }

  void _dragUpdate(double v) {
    widget.onInteract?.call();
    setState(() => _dragValue = v);
    widget.session.setVolume(v);
  }

  void _dragEnd(double v) {
    widget.onInteract?.call();
    widget.session.setVolume(v);
    setState(() => _dragValue = null);
  }

  Widget _buildPanel(BuildContext overlayContext) {
    final value = (_dragValue ?? videoVolumeNotifier.value).clamp(0.0, _max);
    return Positioned(
      left: _panelTopLeft.dx,
      top: _panelTopLeft.dy,
      child: TapRegion(
        groupId: this,
        onTapOutside: (_) => _hidePanel(),
        child: Listener(
          onPointerDown: (_) => widget.onInteract?.call(),
          onPointerMove: (_) => widget.onInteract?.call(),
          child: Container(
            key: const Key('rss-video-volume-panel'),
            padding: const EdgeInsets.all(_panelPad),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.78),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  height: _labelHeight,
                  child: Text(
                    '${(value * 100).round()}%',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: RotatedBox(
                    quarterTurns: 3,
                    child: SizedBox(
                      width: _sliderLength,
                      height: _sliderThickness,
                      child: Material(
                        type: MaterialType.transparency,
                        child: SliderTheme(
                          data: SliderThemeData(
                            trackHeight: 6,
                            activeTrackColor: Colors.white,
                            inactiveTrackColor: Colors.white24,
                            thumbColor: Colors.white,
                            overlayColor: Colors.white12,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 9,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 18,
                            ),
                          ),
                          child: Slider(
                            value: value,
                            max: _max,
                            onChangeStart: _dragStart,
                            onChanged: _dragUpdate,
                            onChangeEnd: _dragEnd,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return TapRegion(
      groupId: this,
      onTapOutside: (_) => _hidePanel(),
      child: OverlayPortal(
        controller: _panel,
        overlayChildBuilder: _buildPanel,
        child: Semantics(
          key: _buttonKey,
          label: '音量',
          button: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: _togglePanel,
              child: widget.filled
                  ? Container(
                      width: widget.buttonSize,
                      height: widget.buttonSize,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        _icon,
                        color: Colors.white,
                        size: widget.iconSize,
                      ),
                    )
                  : SizedBox(
                      width: widget.buttonSize,
                      height: widget.buttonSize,
                      child: Icon(
                        _icon,
                        color: Colors.white,
                        size: widget.iconSize,
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
