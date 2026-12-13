import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

class SwipeBackScope extends StatefulWidget {
  const SwipeBackScope({
    super.key,
    required this.onBack,
    required this.child,
    this.canBack,
  });

  final VoidCallback onBack;
  final Widget child;
  final bool Function()? canBack;

  @override
  State<SwipeBackScope> createState() => _SwipeBackScopeState();
}

class _SwipeBackScopeState extends State<SwipeBackScope> {
  static const double _minBackPan = 80;

  Offset _pan = Offset.zero;
  bool _allow = true;

  bool get _enabled {
    if (kIsWeb) {
      return false;
    }
    switch (defaultTargetPlatform) {
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
      case TargetPlatform.linux:
        return true;
      default:
        return false;
    }
  }

  void _start(PointerPanZoomStartEvent event) {
    _pan = Offset.zero;
    _allow = widget.canBack?.call() ?? true;
  }

  void _update(PointerPanZoomUpdateEvent event) {
    _pan += event.panDelta;
  }

  void _end(PointerPanZoomEndEvent event) {
    final pan = _pan;
    _pan = Offset.zero;
    if (_allow && pan.dx >= _minBackPan && pan.dx > pan.dy.abs()) {
      widget.onBack();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled) {
      return widget.child;
    }
    return Listener(
      onPointerPanZoomStart: _start,
      onPointerPanZoomUpdate: _update,
      onPointerPanZoomEnd: _end,
      child: widget.child,
    );
  }
}
