import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../data/video_source.dart';
import '../state/app_store.dart';
import 'asset_resize.dart';
import 'rss_image.dart';
import 'rss_widgets.dart';
import 'theme.dart';

VideoPlayerController? _activeInlineController;

String _fmtVideoTime(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

class VideoBlock extends StatefulWidget {
  final AppStore store;
  final RssVideoRef ref;
  final double capHeight;
  const VideoBlock({
    super.key,
    required this.store,
    required this.ref,
    required this.capHeight,
  });

  @override
  State<VideoBlock> createState() => _VideoBlockState();
}

class _VideoBlockState extends State<VideoBlock>
    with SingleTickerProviderStateMixin {
  VideoPlayerController? _controller;
  bool _starting = false;
  bool _controlsVisible = true;
  Ticker? _visibilityTicker;
  int _bootGen = 0;
  final FocusNode _focus = FocusNode();
  Timer? _hideTimer;
  bool _lent = false;

  AppStore get store => widget.store;
  RssVideoRef get ref => widget.ref;
  bool get _playableHere => !kIsWeb && ref.playable;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_lent) return;
    if (!TickerMode.valuesOf(context).enabled) {
      final c = _controller;
      if (c != null && c.value.isPlaying) unawaited(c.pause());
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _focus.dispose();
    final c = _controller;
    if (c != null) {
      if (identical(_activeInlineController, c)) _activeInlineController = null;
      c.removeListener(_onTick);
      unawaited(c.dispose());
    }
    _visibilityTicker?.dispose();
    super.dispose();
  }

  void _onCardTap() {
    if (!_playableHere) {
      unawaited(openRssLink(store, ref.pageUrl));
      return;
    }
    if (_starting) return;
    setState(() => _starting = true);
    unawaited(_boot());
  }

  Future<void> _boot({Duration startAt = Duration.zero}) async {
    final gen = ++_bootGen;
    VideoPlayerController? controller;
    try {
      final stream = await VideoResolver(store.httpClient).resolve(ref);
      if (!mounted || gen != _bootGen) return;
      controller = VideoPlayerController.networkUrl(
        Uri.parse(stream.url),
        httpHeaders: stream.headers,
      );
      await controller.initialize();
      if (!mounted || gen != _bootGen) {
        await controller.dispose();
        return;
      }
      _controller = controller;
      controller.addListener(_onTick);
      if (startAt > Duration.zero) {
        await controller.seekTo(_clampPosition(controller, startAt));
        if (!mounted || gen != _bootGen) return;
      }
      _claimPlayback(controller);
      setState(() {
        _starting = false;
        _controlsVisible = true;
      });
      _focus.requestFocus();
      _restartHideTimer();
      await controller.play();
    } catch (e) {
      await controller?.dispose();
      if (!mounted || gen != _bootGen) return;
      developer.log(
        'fail, 视频起播失败, provider: ${ref.provider.name}, id: ${ref.id}, err: $e',
      );
      setState(() {
        _controller = null;
        _starting = false;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('视频加载失败，已转浏览器打开')));
      unawaited(openRssLink(store, ref.pageUrl));
    }
  }

  Duration _clampPosition(VideoPlayerController c, Duration at) =>
      at > c.value.duration ? c.value.duration : at;

  void _claimPlayback(VideoPlayerController c) {
    final prev = _activeInlineController;
    if (prev != null && !identical(prev, c)) unawaited(prev.pause());
    _activeInlineController = c;
  }

  void _onTick() {
    if (!mounted) return;
    final playing = _controller?.value.isPlaying ?? false;
    if (playing) {
      final ticker = _visibilityTicker ??= createTicker((_) => _checkVisible());
      if (!ticker.isActive) ticker.start();
      if (!_lent && _controlsVisible && _hideTimer == null) {
        _restartHideTimer();
      }
    } else {
      _visibilityTicker?.stop();
      _hideTimer?.cancel();
      _hideTimer = null;
      _controlsVisible = true;
    }
    setState(() {});
  }

  void _restartHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      _hideTimer = null;
      if (mounted && (_controller?.value.isPlaying ?? false)) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _pokeControls() {
    if (!mounted) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    if (_controller?.value.isPlaying ?? false) _restartHideTimer();
  }

  void _onSurfaceTap() {
    _focus.requestFocus();
    _pokeControls();
    _togglePlay();
  }

  void _seekBy(Duration delta) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    final target = c.value.position + delta;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (target > c.value.duration ? c.value.duration : target);
    unawaited(c.seekTo(clamped));
    _pokeControls();
  }

  void _checkVisible() {
    final c = _controller;
    if (_lent) return;
    if (!mounted || c == null || !c.value.isPlaying) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    var visible = Offset.zero & MediaQuery.sizeOf(context);
    final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (viewport is RenderBox && viewport.hasSize) {
      visible = visible.intersect(
        MatrixUtils.transformRect(
          viewport.getTransformTo(null),
          Offset.zero & viewport.size,
        ),
      );
    }
    final rect = MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
    if (!rect.overlaps(visible)) unawaited(c.pause());
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    _pokeControls();
    if (c.value.isPlaying) {
      unawaited(c.pause());
    } else {
      _claimPlayback(c);
      unawaited(c.play());
    }
  }

  Future<void> _openFullscreen() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() => _lent = true);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => VideoViewerPage(store: store, ref: ref, controller: c),
      ),
    );
    if (!mounted) return;
    setState(() => _lent = false);
    _claimPlayback(c);
    _pokeControls();
  }

  Future<void> _showMenu(Offset pos) async {
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('open', '打开原网页'),
      rowMenuItem('copy', '复制视频链接'),
    ]);
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        unawaited(openRssLink(store, ref.pageUrl));
      case 'copy':
        final url = _controller?.dataSource ?? ref.pageUrl;
        if (url.isNotEmpty) await copyText(context, url);
    }
  }

  @override
  Widget build(BuildContext context) {
    final videoKey = '${ref.provider.name}:${ref.id}';
    return ResizableAssetBox(
      assetId: videoKey,
      storedWidth: store.videoWidths[videoKey],
      onResize: (w) => unawaited(store.setVideoWidth(videoKey, w)),
      builder: (context, width) => _card(width),
    );
  }

  Widget _card(double? width) {
    final c = _controller;
    final initialized = c != null && c.value.isInitialized;
    final Widget body = initialized
        ? SelectionContainer.disabled(child: _player(c, width))
        : _poster(width);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): _onSurfaceTap,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _seekBy(const Duration(seconds: -5)),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _seekBy(const Duration(seconds: 5)),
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

  Widget _poster(double? stored) {
    final t = inkOf(context);
    final poster = ref.posterUrl;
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
                if (_starting)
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
                  '播放视频 · ${ref.label}',
                  style: TextStyle(fontSize: 13, color: t.ink),
                ),
              ],
            ),
          )
        : LayoutBuilder(
            builder: (context, constraints) {
              final width = stored ?? constraints.maxWidth;
              return ClipRRect(
                borderRadius: RssRadius.field,
                child: SizedBox(
                  width: width,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: widget.capHeight,
                        ),
                        child: RssFallbackImage(
                          url: poster,
                          width: width,
                          fit: BoxFit.cover,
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
                      ),
                      if (_starting)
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
                      Positioned(
                        top: RssSpacing.sm,
                        right: RssSpacing.sm,
                        child: _VideoBadge(label: ref.label),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
    return body;
  }

  Widget _player(VideoPlayerController c, double? stored) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final aspect = c.value.aspectRatio <= 0 ? 16 / 9 : c.value.aspectRatio;
        final width = stored ?? constraints.maxWidth;
        final height = width / aspect;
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
                    Positioned.fill(child: VideoPlayer(c)),
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _onSurfaceTap,
                        onSecondaryTapUp: (d) =>
                            unawaited(_showMenu(d.globalPosition)),
                        onLongPressStart: (d) =>
                            unawaited(_showMenu(d.globalPosition)),
                      ),
                    ),
                    if (c.value.isBuffering)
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
                    if (!c.value.isPlaying && !c.value.isBuffering)
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: _togglePlay,
                          child: const _PlayGlyph(size: 56),
                        ),
                      ),
                    Positioned(
                      top: RssSpacing.sm,
                      right: RssSpacing.sm,
                      child: IgnorePointer(
                        child: _VideoBadge(label: ref.label),
                      ),
                    ),
                    if (_controlsVisible)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: Listener(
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
                                  icon: c.value.isPlaying
                                      ? Icons.pause
                                      : Icons.play_arrow,
                                  label: c.value.isPlaying ? '暂停' : '播放',
                                  onTap: _togglePlay,
                                ),
                                const SizedBox(width: RssSpacing.xs),
                                Text(
                                  '${_fmtVideoTime(c.value.position)} / '
                                  '${_fmtVideoTime(c.value.duration)}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                  ),
                                ),
                                const SizedBox(width: RssSpacing.sm),
                                Expanded(
                                  child: VideoProgressIndicator(
                                    c,
                                    allowScrubbing: true,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: RssSpacing.sm,
                                    ),
                                    colors: const VideoProgressColors(
                                      playedColor: Color(0xFF93C6A9),
                                      bufferedColor: Colors.white30,
                                      backgroundColor: Colors.white12,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: RssSpacing.xs),
                                _ctrlButton(
                                  icon: Icons.fullscreen,
                                  label: '全屏播放',
                                  onTap: () => unawaited(_openFullscreen()),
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
  }) {
    return Semantics(
      label: label,
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: SizedBox(
            width: 32,
            height: 32,
            child: Icon(icon, color: Colors.white, size: 20),
          ),
        ),
      ),
    );
  }
}

class _PlayGlyph extends StatelessWidget {
  final double size;
  const _PlayGlyph({required this.size});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        shape: BoxShape.circle,
      ),
      child: Icon(Icons.play_arrow, color: Colors.white, size: size * 0.62),
    );
  }
}

class _VideoBadge extends StatelessWidget {
  final String label;
  const _VideoBadge({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: RssSpacing.sm,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: const TextStyle(color: Colors.white, fontSize: 11),
      ),
    );
  }
}

class VideoViewerPage extends StatefulWidget {
  final AppStore store;
  final RssVideoRef ref;
  final VideoResolver? resolver;
  final Duration initialPosition;
  final VideoPlayerController? controller;
  const VideoViewerPage({
    super.key,
    required this.store,
    required this.ref,
    this.resolver,
    this.initialPosition = Duration.zero,
    this.controller,
  });

  @override
  State<VideoViewerPage> createState() => _VideoViewerPageState();
}

class _VideoViewerPageState extends State<VideoViewerPage> {
  VideoPlayerController? _controller;
  Object? _error;
  bool _controlsVisible = true;
  bool _borrowed = false;
  Timer? _hideTimer;
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    final borrowed = widget.controller;
    if (borrowed != null && borrowed.value.isInitialized) {
      _borrowed = true;
      _controller = borrowed;
      borrowed.addListener(_onTick);
      _restartHideTimer();
    } else {
      unawaited(_boot());
    }
  }

  Future<void> _boot() async {
    VideoPlayerController? controller;
    try {
      final resolver =
          widget.resolver ?? VideoResolver(widget.store.httpClient);
      final stream = await resolver.resolve(widget.ref);
      if (!mounted) return;
      controller = VideoPlayerController.networkUrl(
        Uri.parse(stream.url),
        httpHeaders: stream.headers,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() => _controller = controller);
      controller.addListener(_onTick);
      if (widget.initialPosition > Duration.zero) {
        final duration = controller.value.duration;
        final target = widget.initialPosition > duration
            ? duration
            : widget.initialPosition;
        await controller.seekTo(target);
        if (!mounted) return;
      }
      _restartHideTimer();
      await controller.play();
    } catch (e) {
      await controller?.dispose();
      if (!mounted) return;
      developer.log(
        'fail, 视频起播失败, provider: ${widget.ref.provider.name}, id: ${widget.ref.id}, err: $e',
      );
      setState(() => _error = e);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('视频加载失败，已转浏览器打开')));
      unawaited(openRssLink(widget.store, widget.ref.pageUrl));
      Navigator.of(context).maybePop();
    }
  }

  void _onTick() {
    if (!mounted) return;
    final playing = _controller?.value.isPlaying ?? false;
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
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      _hideTimer = null;
      if (mounted && (_controller?.value.isPlaying ?? false)) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _pokeControls() {
    if (!mounted) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    if (_controller?.value.isPlaying ?? false) _restartHideTimer();
  }

  void _onSurfaceTap() {
    _pokeControls();
    _togglePlay();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _focus.dispose();
    _controller?.removeListener(_onTick);
    if (!_borrowed) _controller?.dispose();
    super.dispose();
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null) return;
    _pokeControls();
    if (c.value.isPlaying) {
      c.pause();
    } else {
      c.play();
    }
  }

  void _seekBy(Duration delta) {
    final c = _controller;
    if (c == null) return;
    final target = c.value.position + delta;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (target > c.value.duration ? c.value.duration : target);
    c.seekTo(clamped);
  }

  Future<void> _showMenu(BuildContext anchor) async {
    final box = anchor.findRenderObject() as RenderBox;
    final pos = box.localToGlobal(Offset(0, box.size.height));
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('open', '打开原网页'),
      rowMenuItem('copy', '复制视频链接'),
    ]);
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        unawaited(openRssLink(widget.store, widget.ref.pageUrl));
      case 'copy':
        final url = _controller?.dataSource;
        if (url != null && url.isNotEmpty && mounted) {
          await copyText(context, url);
        }
    }
  }

  void _close() {
    Navigator.of(context).pop(_controller?.value.position);
  }

  String _fmt(Duration d) => _fmtVideoTime(d);

  @override
  Widget build(BuildContext context) {
    final safe = MediaQuery.paddingOf(context);
    final c = _controller;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
        const SingleActivator(LogicalKeyboardKey.space): _togglePlay,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _seekBy(const Duration(seconds: -5)),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _seekBy(const Duration(seconds: 5)),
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
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _onSurfaceTap,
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
              if (c != null && c.value.isBuffering)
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
              if (_controlsVisible)
                Positioned(
                  top: safe.top + RssSpacing.sm,
                  left: RssSpacing.sm,
                  right: RssSpacing.sm,
                  child: Row(
                    children: [
                      _barButton(icon: Icons.close, label: '关闭', onTap: _close),
                      const Spacer(),
                      Flexible(
                        child: Text(
                          widget.ref.label,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Spacer(),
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
              if (_controlsVisible && c != null && c.value.isInitialized)
                Positioned(
                  left: RssSpacing.sm,
                  right: RssSpacing.sm,
                  bottom: safe.bottom + RssSpacing.sm,
                  child: Listener(
                    onPointerDown: (_) => _pokeControls(),
                    onPointerMove: (_) => _pokeControls(),
                    child: Row(
                      children: [
                        _barButton(
                          icon: c.value.isPlaying
                              ? Icons.pause
                              : Icons.play_arrow,
                          label: c.value.isPlaying ? '暂停' : '播放',
                          onTap: _togglePlay,
                        ),
                        const SizedBox(width: RssSpacing.sm),
                        Text(
                          '${_fmt(c.value.position)} / ${_fmt(c.value.duration)}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(width: RssSpacing.sm),
                        Expanded(
                          child: VideoProgressIndicator(
                            c,
                            allowScrubbing: true,
                            padding: const EdgeInsets.symmetric(
                              vertical: RssSpacing.sm,
                            ),
                            colors: const VideoProgressColors(
                              playedColor: Color(0xFF93C6A9),
                              bufferedColor: Colors.white30,
                              backgroundColor: Colors.white12,
                            ),
                          ),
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
