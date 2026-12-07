import 'package:flutter/material.dart';

import 'theme.dart';

const assetResizeMinWidth = 320.0;

typedef ResizableAssetBuilder = Widget Function(
  BuildContext context,
  double? width,
);

class ResizableAssetBox extends StatefulWidget {
  const ResizableAssetBox({
    super.key,
    required this.assetId,
    required this.builder,
    this.storedWidth,
    this.maxWidth,
    this.onResize,
  });

  final String assetId;
  final ResizableAssetBuilder builder;
  final double? storedWidth;
  final double? maxWidth;
  final void Function(double width)? onResize;

  @override
  State<ResizableAssetBox> createState() => _ResizableAssetBoxState();
}

class _ResizableAssetBoxState extends State<ResizableAssetBox> {
  final GlobalKey _stackKey = GlobalKey();
  double? _dragWidth;
  double _dragLo = assetResizeMinWidth;
  double _dragHi = double.infinity;
  bool _hoverRight = false;
  bool _hoverLeft = false;
  bool _dragging = false;
  bool _dragLeft = false;

  @override
  void didUpdateWidget(ResizableAssetBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetId != widget.assetId) {
      _dragWidth = null;
      _dragging = false;
    } else if (oldWidget.storedWidth != widget.storedWidth) {
      _dragWidth = null;
    }
  }

  void _startDrag(double avail) {
    final base = _stackKey.currentContext?.size?.width ?? avail;
    _dragLo = base < assetResizeMinWidth ? base : assetResizeMinWidth;
    _dragHi = avail < _dragLo ? _dragLo : avail;
    setState(() {
      _dragging = true;
      _dragWidth = base.clamp(_dragLo, _dragHi);
    });
  }

  void _endDrag() {
    final w = _dragWidth;
    setState(() {
      _dragging = false;
      _dragWidth = w;
    });
    if (w != null && widget.onResize != null) {
      widget.onResize!(w);
    }
  }

  Widget _edgeHandle(double avail, {required bool left}) {
    final t = inkOf(context);
    final active = left
        ? (_dragging && _dragLeft) || _hoverLeft
        : (_dragging && !_dragLeft) || _hoverRight;
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      top: 0,
      bottom: 0,
      width: 8,
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        onEnter: (_) => setState(() {
          if (left) {
            _hoverLeft = true;
          } else {
            _hoverRight = true;
          }
        }),
        onExit: (_) => setState(() {
          if (left) {
            _hoverLeft = false;
          } else {
            _hoverRight = false;
          }
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (_) {
            _dragLeft = left;
            _startDrag(avail);
          },
          onHorizontalDragUpdate: (d) => setState(() {
            final delta = left ? -d.delta.dx : d.delta.dx;
            _dragWidth = (_dragWidth! + delta).clamp(_dragLo, _dragHi);
          }),
          onHorizontalDragEnd: (_) => _endDrag(),
          onHorizontalDragCancel: () => setState(() {
            _dragging = false;
            _dragWidth = null;
          }),
          child: Align(
            alignment: left ? Alignment.centerLeft : Alignment.centerRight,
            child: Container(
              width: 3,
              height: double.infinity,
              decoration: BoxDecoration(
                color: t.accent.withValues(alpha: active ? 0.9 : 0),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final onResize = widget.onResize;
    return LayoutBuilder(
      builder: (context, constraints) {
        final avail = widget.maxWidth ?? constraints.maxWidth;
        final fixed = _dragWidth ?? widget.storedWidth;
        final lo = avail < assetResizeMinWidth ? avail : assetResizeMinWidth;
        final width = (fixed ?? avail).clamp(lo, avail);
        final content = widget.builder(context, width);
        final narrow = MediaQuery.sizeOf(context).width < 900;
        if (onResize == null || narrow) {
          return content;
        }
        return Stack(
          key: _stackKey,
          clipBehavior: Clip.none,
          children: [
            content,
            _edgeHandle(avail, left: false),
            _edgeHandle(avail, left: true),
          ],
        );
      },
    );
  }
}
