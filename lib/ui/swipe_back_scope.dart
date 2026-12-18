import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

class SwipeBackScope extends StatefulWidget {
  const SwipeBackScope({
    super.key,
    required this.onBack,
    required this.child,
    this.canBack,
    this.onForward,
  });

  final VoidCallback onBack;
  final Widget child;
  final bool Function()? canBack;
  final VoidCallback? onForward;

  @override
  State<SwipeBackScope> createState() => _SwipeBackScopeState();
}

class _SwipeBackScopeState extends State<SwipeBackScope> {
  static const double _minBackPan = 80;

  Offset _pan = Offset.zero;
  bool _allow = true;
  bool _pinched = false;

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
    _pinched = false;
    _allow = widget.canBack?.call() ?? true;
  }

  void _update(PointerPanZoomUpdateEvent event) {
    _pan += event.panDelta;
    if ((event.scale - 1).abs() > 0.01) _pinched = true;
  }

  void _end(PointerPanZoomEndEvent event) {
    final pan = _pan;
    _pan = Offset.zero;
    if (!_allow || _pinched || pan.dx.abs() < _minBackPan) return;
    if (pan.dx.abs() <= pan.dy.abs()) return;
    if (pan.dx > 0) {
      widget.onBack();
      return;
    }
    widget.onForward?.call();
  }

  void _down(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse) return;
    if (event.buttons != kBackMouseButton) return;
    widget.onBack();
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled) {
      return widget.child;
    }
    return Listener(
      onPointerDown: _down,
      onPointerPanZoomStart: _start,
      onPointerPanZoomUpdate: _update,
      onPointerPanZoomEnd: _end,
      child: widget.child,
    );
  }
}
