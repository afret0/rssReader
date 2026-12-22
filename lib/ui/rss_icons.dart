import 'dart:math' as math;

import 'package:flutter/material.dart';

enum RssGlyph { link, circleCheck, circleDot, star, starFilled }

class RssGlyphIcon extends StatelessWidget {
  final RssGlyph glyph;
  final double size;
  const RssGlyphIcon(this.glyph, {super.key, this.size = 24});

  @override
  Widget build(BuildContext context) {
    final color =
        IconTheme.of(context).color ?? Theme.of(context).colorScheme.onSurface;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _RssGlyphPainter(glyph, color)),
    );
  }
}

class _RssGlyphPainter extends CustomPainter {
  final RssGlyph glyph;
  final Color color;
  _RssGlyphPainter(this.glyph, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.shortestSide / 24);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    switch (glyph) {
      case RssGlyph.link:
        _paintLink(canvas, stroke);
      case RssGlyph.circleCheck:
        canvas.drawCircle(const Offset(12, 12), 8.4, stroke);
        final check = Path()
          ..moveTo(8.0, 12.4)
          ..lineTo(10.7, 15.0)
          ..lineTo(16.0, 9.4);
        canvas.drawPath(check, stroke);
      case RssGlyph.circleDot:
        canvas.drawCircle(const Offset(12, 12), 8.4, stroke);
        canvas.drawCircle(const Offset(12, 12), 2.7, fill);
      case RssGlyph.star:
        canvas.drawPath(_starPath(), stroke);
      case RssGlyph.starFilled:
        final path = _starPath();
        canvas.drawPath(path, fill);
        canvas.drawPath(path, stroke);
    }
  }

  void _paintLink(Canvas canvas, Paint stroke) {
    canvas.save();
    canvas.translate(12, 12);
    canvas.rotate(-math.pi / 4);
    canvas.translate(-12, -12);
    final left = Path()
      ..moveTo(10.6, 8.6)
      ..lineTo(7.2, 8.6)
      ..arcToPoint(
        const Offset(7.2, 15.4),
        radius: const Radius.circular(3.4),
        clockwise: false,
      )
      ..lineTo(10.6, 15.4);
    final right = Path()
      ..moveTo(13.4, 8.6)
      ..lineTo(16.8, 8.6)
      ..arcToPoint(
        const Offset(16.8, 15.4),
        radius: const Radius.circular(3.4),
        clockwise: true,
      )
      ..lineTo(13.4, 15.4);
    canvas.drawPath(left, stroke);
    canvas.drawPath(right, stroke);
    canvas.drawLine(const Offset(10.0, 12), const Offset(14.0, 12), stroke);
    canvas.restore();
  }

  Path _starPath() {
    const cx = 12.0, cy = 12.6, outer = 9.0, inner = 4.3;
    final path = Path();
    for (var i = 0; i < 10; i++) {
      final angle = -math.pi / 2 + i * math.pi / 5;
      final r = i.isEven ? outer : inner;
      final x = cx + r * math.cos(angle);
      final y = cy + r * math.sin(angle);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    path.close();
    return path;
  }

  @override
  bool shouldRepaint(_RssGlyphPainter old) =>
      old.glyph != glyph || old.color != color;
}