import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

abstract class ReaderBoundaryHost {
  void boundaryStart(DragStartDetails details);
  void boundaryUpdate(DragUpdateDetails details);
  void boundaryEnd(DragEndDetails details);
  void boundaryCancel();
  void boundaryWheelFlip(int delta);
}

class ReaderBoundaryScope extends InheritedWidget {
  const ReaderBoundaryScope({
    super.key,
    required this.host,
    required super.child,
  });

  final ReaderBoundaryHost host;

  static ReaderBoundaryHost? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ReaderBoundaryScope>()?.host;

  @override
  bool updateShouldNotify(ReaderBoundaryScope oldWidget) =>
      host != oldWidget.host;
}

class ReaderHorizontalFlipRecognizer extends HorizontalDragGestureRecognizer {
  ReaderHorizontalFlipRecognizer({super.supportedDevices});

  static const double dominance = 2;
  double _verticalDistance = 0;
  double _horizontalDistance = 0;

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerDownEvent) {
      _verticalDistance = 0;
      _horizontalDistance = 0;
    }
    if (event is PointerMoveEvent) {
      _verticalDistance += event.delta.dy.abs();
      _horizontalDistance += event.delta.dx.abs();
      if (_verticalDistance >
          _horizontalDistance + computeHitSlop(event.kind, gestureSettings)) {
        resolve(GestureDisposition.rejected);
        return;
      }
    }
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    final horizontal = globalDistanceMoved.abs();
    return horizontal > computeHitSlop(pointerDeviceKind, gestureSettings) &&
        horizontal >= dominance * _verticalDistance;
  }
}
