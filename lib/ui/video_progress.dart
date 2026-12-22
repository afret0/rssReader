import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../video_gain.dart';

class RssVideoProgress extends StatefulWidget {
  final VideoPlayerController controller;
  final EdgeInsets padding;
  final Duration fallbackPosition;
  final Duration fallbackDuration;

  const RssVideoProgress(
    this.controller, {
    super.key,
    this.padding = const EdgeInsets.symmetric(vertical: 8),
    this.fallbackPosition = Duration.zero,
    this.fallbackDuration = Duration.zero,
  });

  @override
  State<RssVideoProgress> createState() => _RssVideoProgressState();
}

class _RssVideoProgressState extends State<RssVideoProgress> {
  static const _idleHeight = 4.0;
  static const _activeHeight = 8.0;
  static const _thumbSize = 16.0;
  static const _playedColor = Color(0xFF93C6A9);
  static const _bufferedColor = Colors.white24;
  static const _backgroundColor = Colors.white12;
  static const _bubbleLift = 48.0;
  static const _bubblePadH = 10.0;
  static const _bubblePadV = 5.0;
  static const _bubbleFontSize = 13.0;
  static const dragSeekGap = Duration(milliseconds: 200);

  final _link = LayerLink();
  final _bubble = OverlayPortalController();
  bool _hover = false;
  bool _dragging = false;
  double _dragFraction = 0;
  double _layoutWidth = 0;
  Offset? _downLocal;
  DateTime? _lastDragSeekAt;
  double? _lastSeekFraction;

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
      _lastDragSeekAt = null;
      _lastSeekFraction = null;
      if (_bubble.isShowing) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_dragging && _bubble.isShowing) _bubble.hide();
        });
      }
    }
  }

  @override
  void dispose() {
    _c.removeListener(_onValue);
    super.dispose();
  }

  void _onValue() {
    if (mounted) {
      setState(() {});
      _syncBubble();
    }
  }

  bool get _live =>
      _c.value.isInitialized && _c.value.duration > Duration.zero;

  Duration get _duration =>
      _live ? _c.value.duration : widget.fallbackDuration;

  Duration get _position =>
      _live ? _c.value.position : widget.fallbackPosition;

  double get _fraction {
    if (_dragging) return _dragFraction;
    final total = _duration.inMilliseconds;
    if (total == 0) return 0;
    return clampDouble(_position.inMilliseconds / total, 0, 1);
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
    _lastSeekFraction = fraction;
    unawaited(seekVideoNow(_c, v.duration * fraction));
  }

  void _dragStart(DragStartDetails d) {
    _dragStartAt(_downLocal ?? d.localPosition);
  }

  void _dragStartAt(Offset local) {
    setState(() {
      _dragging = true;
      _dragFraction = _fractionAt(local);
    });
    _lastDragSeekAt = clock.now();
    _seekTo(_dragFraction);
    _syncBubble();
  }

  void _dragUpdate(DragUpdateDetails d) {
    _dragUpdateAt(d.localPosition);
  }

  void _dragUpdateAt(Offset local) {
    if (!_dragging) return;
    setState(() => _dragFraction = _fractionAt(local));
    final now = clock.now();
    if (_lastDragSeekAt == null ||
        now.difference(_lastDragSeekAt!) >= dragSeekGap) {
      _lastDragSeekAt = now;
      _seekTo(_dragFraction);
    }
  }

  void _dragEnd() {
    if (_dragging && _lastSeekFraction != _dragFraction) {
      _seekTo(_dragFraction);
    }
    _lastDragSeekAt = null;
    setState(() => _dragging = false);
    _syncBubble();
  }

  void _syncBubble() {
    final want = _dragging && _duration > Duration.zero;
    if (want && !_bubble.isShowing) {
      _bubble.show();
    } else if (!want && _bubble.isShowing) {
      _bubble.hide();
    }
  }

  String _fmtTime(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Widget _buildBubble(BuildContext overlayContext) {
    final duration = _duration;
    final label =
        '${_fmtTime(duration * _dragFraction)} / ${_fmtTime(duration)}';
    final style = DefaultTextStyle.of(overlayContext).style.merge(
      const TextStyle(
        color: Colors.white,
        fontSize: _bubbleFontSize,
        fontWeight: FontWeight.w600,
      ),
    );
    final painter = TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(overlayContext),
    )..layout();
    final bubbleWidth = painter.width + _bubblePadH * 2;
    final bubbleHeight = painter.height + _bubblePadV * 2;
    painter.dispose();
    final barWidth = _layoutWidth;
    final totalWidth = barWidth + widget.padding.horizontal;
    final thumbX = widget.padding.left + barWidth * _dragFraction;
    final dx = clampDouble(
      thumbX - bubbleWidth / 2,
      0,
      math.max(0.0, totalWidth - bubbleWidth),
    );
    return IgnorePointer(
      child: CompositedTransformFollower(
        link: _link,
        targetAnchor: Alignment.topLeft,
        followerAnchor: Alignment.topLeft,
        offset: Offset(dx, widget.padding.top - _bubbleLift - bubbleHeight),
        child: Align(
          alignment: Alignment.topLeft,
          child: Container(
            key: const Key('rss-video-progress-bubble'),
            padding: const EdgeInsets.symmetric(
              horizontal: _bubblePadH,
              vertical: _bubblePadV,
            ),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.78),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(label, style: style),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final active = _hover || _dragging;
    final fraction = _fraction;
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _bubble,
        overlayChildBuilder: _buildBubble,
        child: MouseRegion(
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
              onLongPressStart: (d) => _dragStartAt(d.localPosition),
              onLongPressMoveUpdate: (d) =>
                  _dragUpdateAt(d.localPosition),
              onLongPressEnd: (_) => _dragEnd(),
              onLongPressCancel: _dragEnd,
              child: Padding(
                padding: widget.padding,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final width = constraints.maxWidth;
                    _layoutWidth = width;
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
                                      children: [
                                        const Positioned.fill(
                                          child: ColoredBox(
                                            color: _backgroundColor,
                                          ),
                                        ),
                                        Positioned(
                                          left: 0,
                                          top: 0,
                                          bottom: 0,
                                          width: width * _bufferedFraction,
                                          child: const ColoredBox(
                                            color: _bufferedColor,
                                          ),
                                        ),
                                        Positioned(
                                          left: 0,
                                          top: 0,
                                          bottom: 0,
                                          width: width * fraction,
                                          child: const ColoredBox(
                                            key: Key(
                                              'rss-video-progress-played',
                                            ),
                                            color: _playedColor,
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
        ),
      ),
    );
  }
}
