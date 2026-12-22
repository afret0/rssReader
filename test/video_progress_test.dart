import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/ui/video_progress.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _FakePlatform extends VideoPlayerPlatform {
  final _streams = <int, StreamController<VideoEvent>>{};
  final seeks = <(int, Duration)>[];
  final positions = <int, Duration>{};
  int _next = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = ++_next;
    final c = StreamController<VideoEvent>();
    _streams[id] = c;
    c.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 100),
        size: const Size(1280, 720),
      ),
    );
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _streams[playerId]!.stream;

  @override
  Widget buildView(int playerId) => const SizedBox.expand();

  @override
  Future<void> dispose(int playerId) async {
    _streams.remove(playerId)?.close().ignore();
  }

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks.add((playerId, position));
  }

  @override
  Future<Duration> getPosition(int playerId) async =>
      positions[playerId] ?? Duration.zero;

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  void fail(int playerId) {
    _streams[playerId]?.addError(
      PlatformException(code: 'VideoError', message: 'cdn 403'),
    );
  }

  Future<void> closeAll() async {
    for (final c in _streams.values) {
      c.close().ignore();
    }
    _streams.clear();
  }
}

const _barKey = Key('rss-video-progress-bar');
const _thumbKey = Key('rss-video-progress-thumb');
const _playedKey = Key('rss-video-progress-played');
const _bubbleKey = Key('rss-video-progress-bubble');

Future<VideoPlayerController> _boot(WidgetTester tester) async {
  final c = VideoPlayerController.networkUrl(
    Uri.parse('https://example.com/v.mp4'),
  );
  await c.initialize();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 400,
            child: RssVideoProgress(c, padding: const EdgeInsets.all(10)),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return c;
}

void main() {
  setUp(() {
    VideoPlayerPlatform.instance = _FakePlatform();
  });

  testWidgets('hover thickens bar, shows thumb and hand cursor, click seeks', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    double barHeight() => tester.getSize(find.byKey(_barKey)).height;
    expect(barHeight(), 4);
    expect(find.byKey(_thumbKey), findsNothing);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await mouse.moveTo(tester.getCenter(find.byType(RssVideoProgress)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(barHeight(), 8);
    expect(find.byKey(_thumbKey), findsOneWidget);
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    await tester.tapAt(tl + const Offset(200, 14));
    await tester.pump();
    expect(fake.seeks.last.$2, const Duration(seconds: 50));

    await mouse.moveTo(const Offset(1, 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(barHeight(), 4);
    expect(find.byKey(_thumbKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('drag scrubs with finger, clamps at edges, shrinks on release', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    final gesture = await tester.startGesture(tl + const Offset(48, 14));
    await tester.pump();
    expect(fake.seeks, isEmpty);

    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(fake.seeks.last.$2, const Duration(seconds: 10));
    expect(tester.getSize(find.byKey(_playedKey)).width, 38);
    expect(tester.getSize(find.byKey(_barKey)).height, 8);
    expect(find.byKey(_thumbKey), findsOneWidget);

    await gesture.moveBy(const Offset(132, 0));
    await tester.pump();
    expect(fake.seeks.last.$2, const Duration(seconds: 50));
    expect(tester.getSize(find.byKey(_playedKey)).width, 190);

    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveBy(const Offset(400, 0));
    await tester.pump();
    expect(fake.seeks.last.$2, const Duration(seconds: 100));
    expect(tester.getSize(find.byKey(_playedKey)).width, 380);

    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.getSize(find.byKey(_barKey)).height, 4);
    expect(find.byKey(_thumbKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('drag throttles seeks and commits the final position on release', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    final gesture = await tester.startGesture(tl + const Offset(48, 14));
    await tester.pump();
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(fake.seeks.length, 1);
    expect(fake.seeks.last.$2, const Duration(seconds: 10));

    for (var i = 0; i < 8; i++) {
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(fake.seeks.length, 1);
    expect(tester.getSize(find.byKey(_playedKey)).width, closeTo(218, 1));

    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(fake.seeks.length, 2);

    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(fake.seeks.length, 2);
    await gesture.up();
    await tester.pump();
    expect(fake.seeks.length, 3);
    expect(
      fake.seeks.last.$2.inMilliseconds,
      closeTo(278 / 380 * 100000, 2),
    );

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('drag shows a time bubble above the bar following the finger', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    expect(find.byKey(_bubbleKey), findsNothing);

    final gesture = await tester.startGesture(tl + const Offset(200, 14));
    await tester.pump();
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(find.byKey(_bubbleKey), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(_bubbleKey),
        matching: find.text('0:50 / 1:40'),
      ),
      findsOneWidget,
    );
    expect(
      tester.getBottomLeft(find.byKey(_bubbleKey)).dy,
      closeTo(tl.dy + 10 - 48, 0.5),
    );
    final firstCx = tester.getCenter(find.byKey(_bubbleKey)).dx;
    expect(firstCx, closeTo(tl.dx + 200, 0.5));

    await gesture.moveBy(const Offset(75, 0));
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(_bubbleKey),
        matching: find.text('1:15 / 1:40'),
      ),
      findsOneWidget,
    );
    expect(
      tester.getCenter(find.byKey(_bubbleKey)).dx,
      closeTo(tl.dx + 295, 0.5),
    );

    await gesture.up();
    await tester.pump();
    expect(find.byKey(_bubbleKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('drag bubble clamps inside the bar at the right edge', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    final gesture = await tester.startGesture(tl + const Offset(390, 14));
    await tester.pump();
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(_bubbleKey),
        matching: find.text('1:40 / 1:40'),
      ),
      findsOneWidget,
    );
    expect(
      tester.getTopRight(find.byKey(_bubbleKey)).dx,
      closeTo(tl.dx + 400, 0.5),
    );

    await gesture.up();
    await tester.pump();
    expect(find.byKey(_bubbleKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('mouse hover alone hides bubble, mouse drag shows it', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await mouse.moveTo(tl + const Offset(200, 14));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byKey(_thumbKey), findsOneWidget);
    expect(find.byKey(_bubbleKey), findsNothing);

    await mouse.down(tl + const Offset(200, 14));
    await tester.pump();
    await mouse.moveBy(const Offset(20, 0));
    await tester.pump();
    await mouse.moveBy(const Offset(1, 0));
    await tester.pump();
    expect(find.byKey(_bubbleKey), findsOneWidget);

    await mouse.up();
    await tester.pump();
    expect(find.byKey(_bubbleKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('long press scrubs proportionally without hitting the thumb', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    final gesture = await tester.startGesture(tl + const Offset(200, 14));
    await tester.pump(const Duration(milliseconds: 600));
    expect(fake.seeks.last.$2, const Duration(seconds: 50));
    expect(tester.getSize(find.byKey(_playedKey)).width, 190);
    expect(find.byKey(_bubbleKey), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveBy(const Offset(95, 0));
    await tester.pump();
    expect(fake.seeks.last.$2, const Duration(seconds: 75));
    expect(tester.getSize(find.byKey(_playedKey)).width, 285);

    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveBy(const Offset(400, 0));
    await tester.pump();
    expect(fake.seeks.last.$2, const Duration(seconds: 100));
    expect(tester.getSize(find.byKey(_playedKey)).width, 380);

    await gesture.up();
    await tester.pump();
    expect(find.byKey(_bubbleKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('touch tap seeks without hover growth', (tester) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    await _boot(tester);

    final tl = tester.getTopLeft(find.byType(RssVideoProgress));
    await tester.tapAt(tl + const Offset(105, 14));
    await tester.pump();
    expect(fake.seeks.last.$2, const Duration(seconds: 25));
    expect(tester.getSize(find.byKey(_barKey)).height, 4);
    expect(find.byKey(_thumbKey), findsNothing);

    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('played portion paints green and survives a playback error', (
    tester,
  ) async {
    final fake = _FakePlatform();
    VideoPlayerPlatform.instance = fake;
    final c = VideoPlayerController.networkUrl(
      Uri.parse('https://example.com/v.mp4'),
    );
    await c.initialize();
    const boundary = Key('progress-probe');

    Future<void> pump({
      Duration fallbackPosition = Duration.zero,
      Duration fallbackDuration = Duration.zero,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: boundary,
                child: SizedBox(
                  width: 400,
                  child: RssVideoProgress(
                    c,
                    padding: const EdgeInsets.all(10),
                    fallbackPosition: fallbackPosition,
                    fallbackDuration: fallbackDuration,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<List<int>> pixelAt(double barX) async {
      final box =
          tester.renderObject(find.byKey(boundary)) as RenderRepaintBoundary;
      final bar = tester.getRect(find.byKey(_barKey));
      final origin = tester.getTopLeft(find.byKey(boundary));
      late List<int> rgba;
      await tester.runAsync(() async {
        final img = await box.toImage();
        final data = await img.toByteData();
        final x = (bar.left - origin.dx + barX).round();
        final y = (bar.center.dy - origin.dy).round();
        final off = (y * img.width + x) * 4;
        rgba = data!.buffer.asUint8List().sublist(off, off + 4);
        img.dispose();
      });
      return rgba;
    }

    await pump();
    await c.play();
    fake.positions[1] = const Duration(seconds: 50);
    await tester.pump(const Duration(milliseconds: 150));
    expect(await pixelAt(100), [147, 198, 169, 255]);
    expect(await pixelAt(300), isNot([147, 198, 169, 255]));

    fake.fail(1);
    await tester.pump();
    await pump(
      fallbackPosition: const Duration(seconds: 50),
      fallbackDuration: const Duration(seconds: 100),
    );
    expect(await pixelAt(100), [147, 198, 169, 255]);

    await c.pause();
    await fake.closeAll();
    await tester.pump(const Duration(milliseconds: 20));
  });
}
