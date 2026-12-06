import 'package:flutter/material.dart';

import 'rss_widgets.dart';
import 'theme.dart';

class FloatingPager extends StatefulWidget {
  final double Function() readX;
  final double Function() readY;
  final void Function(double x, double y) write;
  final Future<void> Function() persist;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final bool stacked;
  const FloatingPager({
    super.key,
    required this.readX,
    required this.readY,
    required this.write,
    required this.persist,
    required this.onPrev,
    required this.onNext,
    this.stacked = false,
  });

  @override
  State<FloatingPager> createState() => FloatingPagerState();
}

class FloatingPagerState extends State<FloatingPager> {
  final _pillKey = GlobalKey();
  bool _dragging = false;

  void _onPanStart(DragStartDetails d) {
    setState(() => _dragging = true);
  }

  void _onPanUpdate(DragUpdateDetails d) {
    final area = context.findRenderObject() as RenderBox?;
    final pill = _pillKey.currentContext?.findRenderObject() as RenderBox?;
    if (area == null || pill == null) return;
    final availX = area.size.width - pill.size.width;
    final availY = area.size.height - pill.size.height;
    final x = availX <= 0
        ? widget.readX()
        : (widget.readX() + d.delta.dx / availX).clamp(0.0, 1.0);
    final y = availY <= 0
        ? widget.readY()
        : (widget.readY() + d.delta.dy / availY).clamp(0.0, 1.0);
    widget.write(x, y);
    setState(() {});
  }

  void _onPanEnd(DragEndDetails d) {
    setState(() => _dragging = false);
    widget.persist();
  }

  void _onPanCancel() {
    setState(() => _dragging = false);
    widget.persist();
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return Align(
      alignment: Alignment(widget.readX() * 2 - 1, widget.readY() * 2 - 1),
      child: GestureDetector(
        onPanStart: _onPanStart,
        onPanUpdate: _onPanUpdate,
        onPanEnd: _onPanEnd,
        onPanCancel: _onPanCancel,
        child: Material(
          key: _pillKey,
          color: t.surface,
          borderRadius: BorderRadius.circular(RssRadius.lg),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(RssRadius.lg),
              border: Border.all(color: t.hairline),
            ),
            padding: EdgeInsets.symmetric(
              horizontal: widget.stacked ? RssSpacing.xs / 2 : RssSpacing.xs,
              vertical: widget.stacked ? RssSpacing.xs : RssSpacing.xs / 2,
            ),
            child: Flex(
              direction: widget.stacked ? Axis.vertical : Axis.horizontal,
              mainAxisSize: MainAxisSize.min,
              children: [
                MouseRegion(
                  cursor: _dragging
                      ? SystemMouseCursors.grabbing
                      : SystemMouseCursors.grab,
                  child: Semantics(
                    label: '拖动翻页控件',
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: widget.stacked
                            ? RssSpacing.sm
                            : RssSpacing.xs,
                        vertical: widget.stacked
                            ? RssSpacing.xs
                            : RssSpacing.sm,
                      ),
                      child: Icon(
                        Icons.drag_indicator,
                        size: 18,
                        color: t.inkFaint,
                      ),
                    ),
                  ),
                ),
                RssIconButton(
                  icon: Icons.keyboard_arrow_up,
                  label: '上一篇',
                  size: 28,
                  minHit: 56,
                  density: VisualDensity.standard,
                  onPressed: widget.onPrev,
                ),
                Container(
                  width: widget.stacked ? 24 : 1,
                  height: widget.stacked ? 1 : 24,
                  color: t.hairline,
                ),
                RssIconButton(
                  icon: Icons.keyboard_arrow_down,
                  label: '下一篇',
                  size: 28,
                  minHit: 56,
                  density: VisualDensity.standard,
                  onPressed: widget.onNext,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}