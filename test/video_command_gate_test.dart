import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/video_command_gate.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _FakePlatform extends VideoPlayerPlatform {
  final _streams = <int, StreamController<VideoEvent>>{};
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
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  void closeAll() {
    for (final c in _streams.values) {
      c.close().ignore();
    }
    _streams.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _FakePlatform();

  setUp(() {
    VideoPlayerPlatform.instance = fake;
  });

  Future<VideoPlayerController> newController() async {
    final c = VideoPlayerController.networkUrl(
      Uri.parse('https://example.com/v.mp4'),
    );
    await c.initialize();
    return c;
  }

  test('stale play trailing re-assert is dropped after a newer pause', () async {
    final c = await newController();
    final nativeCalls = <String>[];
    final playSync = Completer<void>();

    final playFuture = runVideoCommand(
      controller: c,
      action: 'play',
      native: (isCurrent) async {
        nativeCalls.add('play');
      },
      syncController: () => playSync.future,
    );
    await Future<void>.delayed(Duration.zero);
    expect(nativeCalls, ['play']);

    final pauseFuture = runVideoCommand(
      controller: c,
      action: 'pause',
      native: (isCurrent) async {
        nativeCalls.add('pause');
      },
      syncController: () async {},
    );
    await pauseFuture;
    expect(nativeCalls, ['play', 'pause', 'pause']);

    playSync.complete();
    await playFuture;
    expect(nativeCalls, ['play', 'pause', 'pause']);
    fake.closeAll();
  });

  test('current command still re-asserts at the tail', () async {
    final c = await newController();
    final nativeCalls = <String>[];
    await runVideoCommand(
      controller: c,
      action: 'play',
      native: (isCurrent) async {
        nativeCalls.add('play');
      },
      syncController: () async {},
    );
    expect(nativeCalls, ['play', 'play']);
    fake.closeAll();
  });

  test('native immediate callback observes currency after async gap', () async {
    final c = await newController();
    final applied = <String>[];
    final gate = Completer<void>();
    final playFuture = runVideoCommand(
      controller: c,
      action: 'play',
      native: (isCurrent) async {
        await gate.future;
        if (!isCurrent()) return;
        applied.add('play');
      },
      syncController: () async {},
    );
    await runVideoCommand(
      controller: c,
      action: 'pause',
      native: (isCurrent) async {
        await gate.future;
        if (!isCurrent()) return;
        applied.add('pause');
      },
      syncController: () async {},
    );
    gate.complete();
    await playFuture;
    await Future<void>.delayed(Duration.zero);
    expect(applied, ['pause', 'pause']);
    fake.closeAll();
  });

  test('per-controller tokens do not cross-supersede', () async {
    final a = await newController();
    final b = await newController();
    final calls = <String>[];
    final aSync = Completer<void>();
    final aFuture = runVideoCommand(
      controller: a,
      action: 'play',
      native: (isCurrent) async => calls.add('a'),
      syncController: () => aSync.future,
    );
    await runVideoCommand(
      controller: b,
      action: 'pause',
      native: (isCurrent) async => calls.add('b'),
      syncController: () async {},
    );
    aSync.complete();
    await aFuture;
    expect(calls, ['a', 'b', 'b', 'a']);
    fake.closeAll();
  });
}