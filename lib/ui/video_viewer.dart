import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../data/video_source.dart';
import '../state/app_store.dart';
import 'rss_image.dart';
import 'rss_widgets.dart';
import 'theme.dart';

void openVideoRef(
  BuildContext context,
  AppStore store,
  RssVideoRef ref,
) {
  if (kIsWeb || !ref.playable) {
    unawaited(openRssLink(store, ref.pageUrl));
    return;
  }
  Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => VideoViewerPage(store: store, ref: ref),
    ),
  );
}

class VideoBlock extends StatelessWidget {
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
  Widget build(BuildContext context) {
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
              final width = constraints.maxWidth;
              return ClipRRect(
                borderRadius: RssRadius.field,
                child: SizedBox(
                  width: width,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: capHeight),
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
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => openVideoRef(context, store, ref),
        child: body,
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
  const VideoViewerPage({
    super.key,
    required this.store,
    required this.ref,
    this.resolver,
  });

  @override
  State<VideoViewerPage> createState() => _VideoViewerPageState();
}

class _VideoViewerPageState extends State<VideoViewerPage> {
  VideoPlayerController? _controller;
  Object? _error;
  bool _controlsVisible = true;
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  Future<void> _boot() async {
    VideoPlayerController? controller;
    try {
      final resolver = widget.resolver ?? VideoResolver(widget.store.httpClient);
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
      await controller.play();
    } catch (e) {
      await controller?.dispose();
      if (!mounted) return;
      setState(() => _error = e);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('视频加载失败，已转浏览器打开')),
      );
      unawaited(openRssLink(widget.store, widget.ref.pageUrl));
      Navigator.of(context).maybePop();
    }
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _focus.dispose();
    _controller?.removeListener(_onTick);
    _controller?.dispose();
    super.dispose();
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null) return;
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

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final safe = MediaQuery.paddingOf(context);
    final c = _controller;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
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
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () =>
                      setState(() => _controlsVisible = !_controlsVisible),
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
                      _barButton(
                        icon: Icons.close,
                        label: '关闭',
                        onTap: () => Navigator.of(context).maybePop(),
                      ),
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