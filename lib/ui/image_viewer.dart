import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/image_cache_engine.dart';
import 'image_fallback.dart';
import 'rss_image.dart';
import 'swipe_back_scope.dart';
import 'theme.dart';

class ImageViewerPage extends StatefulWidget {
  final List<RssImageRef> images;
  final int initialIndex;
  final void Function(String url) onOpen;
  final bool prefetchNext;
  const ImageViewerPage({
    super.key,
    required this.images,
    required this.initialIndex,
    required this.onOpen,
    this.prefetchNext = true,
  });

  @override
  State<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<ImageViewerPage> {
  late final PageController _page = PageController(
    initialPage: widget.initialIndex,
  );
  late int _index = widget.initialIndex;
  final Map<int, TransformationController> _transforms = {};
  final Map<int, double> _scales = {};
  final Map<int, GlobalKey> _imageKeys = {};
  final GlobalKey _stripKey = GlobalKey();
  final FocusNode _focus = FocusNode();
  int _contacts = 0;
  double _dragDx = 0;
  int _dragStartIndex = 0;
  bool _dragZoomed = false;

  static const double _minEdgeSwipe = 80;

  bool _onScroll(ScrollNotification n) {
    if (n is ScrollStartNotification) {
      _dragDx = 0;
      _dragStartIndex = _index;
      _dragZoomed = (_scales[_index] ?? 1) > 1.01;
      return false;
    }
    if (n is ScrollUpdateNotification) {
      _dragDx += n.dragDetails?.delta.dx ?? 0;
      return false;
    }
    if (n is OverscrollNotification) {
      _dragDx += n.dragDetails?.delta.dx ?? 0;
      return false;
    }
    if (n is ScrollEndNotification) {
      final dx = _dragDx;
      _dragDx = 0;
      if (_dragZoomed || dx.abs() < _minEdgeSwipe) return false;
      if (dx > 0 && _dragStartIndex == 0) _close();
      if (dx < 0 && _dragStartIndex == widget.images.length - 1) _close();
    }
    return false;
  }

  void _contactDown(PointerDownEvent event) {
    _contacts++;
    if (_contacts == 2) setState(() {});
  }

  void _contactEnd(PointerEvent event) {
    if (_contacts > 0) _contacts--;
    if (_contacts == 1) setState(() {});
  }

  @override
  void dispose() {
    _focus.dispose();
    _page.dispose();
    for (final c in _transforms.values) {
      c.dispose();
    }
    super.dispose();
  }

  TransformationController _transformFor(int index) =>
      _transforms.putIfAbsent(index, () {
        final c = TransformationController();
        c.addListener(() {
          final s = c.value.getMaxScaleOnAxis();
          if ((_scales[index] ?? 1) != s) {
            setState(() => _scales[index] = s);
          }
        });
        return c;
      });

  void _go(int delta) {
    final target = _index + delta;
    if (target < 0 || target >= widget.images.length) return;
    _page.animateToPage(
      target,
      duration: RssMotion.base,
      curve: RssMotion.curve,
    );
  }

  void _toggleZoom(int index) {
    final c = _transformFor(index);
    final zoomed = (_scales[index] ?? 1) > 1.01;
    if (zoomed) {
      c.value = Matrix4.identity();
      return;
    }
    const scale = 2.5;
    final page = context.findRenderObject() as RenderBox;
    final image =
        _imageKeys[index]!.currentContext!.findRenderObject() as RenderBox;
    final focal = page.globalToLocal(
      image.localToGlobal(image.size.center(Offset.zero)),
    );
    c.value = Matrix4.identity()
      ..translateByDouble(focal.dx, focal.dy, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1)
      ..translateByDouble(-focal.dx, -focal.dy, 0, 1);
  }

  void _close() {
    Navigator.of(context).maybePop(_index);
  }

  bool _tapHitsImage(int index, Offset globalPosition) {
    final box = _imageKeys[index]?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    return (Offset.zero & box.size).contains(box.globalToLocal(globalPosition));
  }

  void _prefetchNext(int index) {
    if (!widget.prefetchNext) return;
    final next = index + 1;
    if (next >= widget.images.length) return;
    final url = resolveImageTierUrl(
      widget.images[next].fullUrl,
      RssImageTier.full,
    );
    imageDiskCache.enqueue(
      url,
      headers: imageRequestHeaders(url),
      trigger: 'gallery',
      allowMetered: true,
    );
  }

  void _onPage(int i) {
    setState(() => _index = i);
    _prefetchNext(i);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _prefetchNext(_index);
    });
  }

  bool _tapHitsStrip(Offset globalPosition) {
    final box = _stripKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    return (Offset.zero & box.size).contains(box.globalToLocal(globalPosition));
  }

  @override
  Widget build(BuildContext context) {
    final safe = MediaQuery.paddingOf(context);
    final pageZoomed = (_scales[_index] ?? 1) > 1.01;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _go(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _go(1),
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              Positioned.fill(
                child: SwipeBackScope(
                  canBack: () => (_scales[_index] ?? 1) <= 1.01,
                  onBack: () {
                    if (_index == 0) {
                      _close();
                      return;
                    }
                    _go(-1);
                  },
                  onForward: () {
                    if (_index == widget.images.length - 1) {
                      _close();
                      return;
                    }
                    _go(1);
                  },
                  child: Listener(
                    onPointerDown: _contactDown,
                    onPointerUp: _contactEnd,
                    onPointerCancel: _contactEnd,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: _onScroll,
                      child: PageView.builder(
                        controller: _page,
                        // 双指落屏或已放大时关掉 PageView 拖拽 recognizer：
                        // 否则主指横移 18px 就抢走竞技场，捏合缩小变成翻页。
                        physics: pageZoomed || _contacts >= 2
                            ? const NeverScrollableScrollPhysics()
                            : widget.images.length == 1
                            ? const AlwaysScrollableScrollPhysics()
                            : null,
                        itemCount: widget.images.length,
                        onPageChanged: _onPage,
                        itemBuilder: (context, i) {
                          final ref = widget.images[i];
                          final zoomed = (_scales[i] ?? 1) > 1.01;
                          return GestureDetector(
                            onTapUp: (d) {
                              if (_tapHitsImage(i, d.globalPosition) ||
                                  _tapHitsStrip(d.globalPosition)) {
                                return;
                              }
                              _close();
                            },
                            onDoubleTap: () => _toggleZoom(i),
                            onSecondaryTapUp: (d) => showImageMenu(
                              context,
                              d.globalPosition,
                              resolveImageTierUrl(
                                ref.fullUrl,
                                RssImageTier.full,
                              ),
                              onOpen: widget.onOpen,
                            ),
                            onLongPressStart: (d) => showImageMenu(
                              context,
                              d.globalPosition,
                              resolveImageTierUrl(
                                ref.fullUrl,
                                RssImageTier.full,
                              ),
                              onOpen: widget.onOpen,
                            ),
                            child: InteractiveViewer(
                              transformationController: _transformFor(i),
                              panEnabled: zoomed,
                              scaleEnabled: true,
                              minScale: 1,
                              maxScale: 6,
                              child: Center(
                                child: Hero(
                                  key: _imageKeys.putIfAbsent(i, GlobalKey.new),
                                  tag: ref.tag,
                                  child: RssFallbackImage(
                                    url: ref.fullUrl,
                                    fit: BoxFit.contain,
                                    fitToWindow: true,
                                    previewUrl: ref.url,
                                    windowAspect: ref.aspect,
                                    loadingBuilder: (context, child, progress) {
                                      if (progress == null) return child;
                                      return Stack(
                                        alignment: Alignment.center,
                                        children: [
                                          child,
                                          const SizedBox(
                                            width: 28,
                                            height: 28,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                              color: Colors.white54,
                                            ),
                                          ),
                                        ],
                                      );
                                    },
                                    errorBuilder: (context, error, stack) =>
                                        const Icon(
                                          Icons.broken_image_outlined,
                                          color: Colors.white38,
                                          size: 40,
                                        ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: safe.top + RssSpacing.sm,
                left: RssSpacing.sm,
                right: RssSpacing.sm,
                child: Row(
                  children: [
                    _barButton(icon: Icons.close, label: '关闭', onTap: _close),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: RssSpacing.md,
                        vertical: RssSpacing.xs,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '${_index + 1}/${widget.images.length}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontFeatures: [ui.FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const Spacer(),
                    Builder(
                      builder: (context) => _barButton(
                        icon: Icons.more_horiz,
                        label: '更多',
                        onTap: () {
                          final box = context.findRenderObject() as RenderBox;
                          final pos = box.localToGlobal(
                            Offset(0, box.size.height),
                          );
                          showImageMenu(
                            context,
                            pos,
                            resolveImageTierUrl(
                              widget.images[_index].fullUrl,
                              RssImageTier.full,
                            ),
                            onOpen: widget.onOpen,
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.images.length > 1) ...[
                Positioned(
                  left: RssSpacing.sm,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _carouselArrow(
                      icon: Icons.chevron_left,
                      enabled: _index > 0,
                      onTap: () => _go(-1),
                    ),
                  ),
                ),
                Positioned(
                  right: RssSpacing.sm,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _carouselArrow(
                      icon: Icons.chevron_right,
                      enabled: _index < widget.images.length - 1,
                      onTap: () => _go(1),
                    ),
                  ),
                ),
              ],
              if (widget.images.length > 1)
                Positioned(
                  left: RssSpacing.sm,
                  right: RssSpacing.sm,
                  bottom: safe.bottom + RssSpacing.sm,
                  child: RssImageThumbStrip(
                    key: _stripKey,
                    images: widget.images,
                    activeIndex: _index,
                    onTap: (i) => _page.animateToPage(
                      i,
                      duration: RssMotion.base,
                      curve: RssMotion.curve,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _carouselArrow({
    required IconData icon,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: SizedBox(
          width: 56,
          height: 56,
          child: Center(
            child: Opacity(
              opacity: enabled ? 1 : 0.35,
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: Colors.white, size: 28),
              ),
            ),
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
