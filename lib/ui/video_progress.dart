import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

class RssVideoProgress extends StatefulWidget {
  final VideoPlayerController controller;
  final EdgeInsets padding;

  const RssVideoProgress(
    this.controller, {
    super.key,
    this.padding = const EdgeInsets.symmetric(vertical: 8),
  });

  @override
  State<RssVideoProgress> createState() => _RssVideoProgressState();
}

class _RssVideoProgressState extends State<RssVideoProgress> {
  static const _idleHeight = 4.0;
  static const _activeHeight = 8.0;
  static const _thumbSize = 14.0;
  static const _playedColor = Color(0xFF93C6A9);
  static const _bufferedColor = Colors.white30;
  static const _backgroundColor = Colors.white12;

  bool _hover = false;
  bool _dragging = false;
  double _dragFraction = 0;
  Offset? _downLocal;

  VideoPlayerController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _c.addListener(_onValue);
  }

  @override
  void didUpdateWidget(RssVideoProgress old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, widget.controller)) {
      old.controller.removeListener(_onValue);
      _c.addListener(_onValue);
      _dragging = false;
    }
  }

  @override
  void dispose() {
    _c.removeListener(_onValue);
    super.dispose();
  }

  void _onValue() {
    if (mounted) setState(() {});
  }

  double get _fraction {
    if (_dragging) return _dragFraction;
    final v = _c.value;
    if (!v.isInitialized || v.duration.inMilliseconds == 0) return 0;
    return clampDouble(
      v.position.inMilliseconds / v.duration.inMilliseconds,
      0,
      1,
    );
  }

  double get _bufferedFraction {
    final v = _c.value;
    if (!v.isInitialized || v.duration.inMilliseconds == 0) return 0;
    final maxEnd = v.buffered.fold<int>(
      0,
      (m, r) => math.max(m, r.end.inMilliseconds),
    );
    return clampDouble(maxEnd / v.duration.inMilliseconds, 0, 1);
  }

  double _fractionAt(Offset local) {
    final size = context.size;
    if (size == null) return 0;
    final barWidth = size.width - widget.padding.horizontal;
    if (barWidth <= 0) return 0;
    return clampDouble((local.dx - widget.padding.left) / barWidth, 0, 1);
  }

  void _seekTo(double fraction) {
    final v = _c.value;
    if (!v.isInitialized) return;
    unawaited(_c.seekTo(v.duration * fraction));
  }

  void _dragStart(DragStartDetails d) {
    setState(() {
      _dragging = true;
      _dragFraction = _fractionAt(_downLocal ?? d.localPosition);
    });
    _seekTo(_dragFraction);
  }

  void _dragUpdate(DragUpdateDetails d) {
    setState(() => _dragFraction = _fractionAt(d.localPosition));
    _seekTo(_dragFraction);
  }

  void _dragEnd() {
    setState(() => _dragging = false);
  }

  @override
  Widget build(BuildContext context) {
    final active = _hover || _dragging;
    final fraction = _fraction;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Listener(
        onPointerDown: (e) => _downLocal = e.localPosition,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (d) => _seekTo(_fractionAt(d.localPosition)),
          onHorizontalDragStart: _dragStart,
          onHorizontalDragUpdate: _dragUpdate,
          onHorizontalDragEnd: (_) => _dragEnd(),
          onHorizontalDragCancel: _dragEnd,
          child: Padding(
            padding: widget.padding,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth;
                return TweenAnimationBuilder<double>(
                  tween: Tween(end: active ? 1.0 : 0.0),
                  duration: const Duration(milliseconds: 120),
                  curve: Curves.easeOut,
                  builder: (context, t, _) {
                    final barHeight =
                        _idleHeight + (_activeHeight - _idleHeight) * t;
                    final thumb = _thumbSize * t;
                    return SizedBox(
                      height: _activeHeight,
                      child: Stack(
                        clipBehavior: Clip.none,
                        alignment: Alignment.centerLeft,
                        children: [
                          Center(
                            child: SizedBox(
                              key: const Key('rss-video-progress-bar'),
                              width: width,
                              height: barHeight,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(
                                  barHeight / 2,
                                ),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    const ColoredBox(color: _backgroundColor),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: FractionallySizedBox(
                                        widthFactor: _bufferedFraction,
                                        child: const ColoredBox(
                                          color: _bufferedColor,
                                        ),
                                      ),
                                    ),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: FractionallySizedBox(
                                        key: const Key(
                                          'rss-video-progress-played',
                                        ),
                                        widthFactor: fraction,
                                        child: const ColoredBox(
                                          color: _playedColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          if (thumb > 0.5)
                            Positioned(
                              left: clampDouble(
                                width * fraction - thumb / 2,
                                0,
                                math.max(0.0, width - thumb),
                              ),
                              child: Container(
                                key: const Key('rss-video-progress-thumb'),
                                width: thumb,
                                height: thumb,
                                decoration: const BoxDecoration(
                                  color: _playedColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
