import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/traffic_log.dart';

void main() {
  late Directory tmp;
  late TrafficLog log;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('rss_traffic_log_test');
    log = TrafficLog()
      ..dirOverride = tmp.path
      ..flushEvery = Duration.zero;
    await log.init();
  });

  tearDown(() async {
    await log.close();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Map<String, List<int>> today() =>
      log.snapshot()[TrafficLog.dayKey(DateTime.now())] ?? {};

  test('aggregates bytes and counts per day, source, kind and trigger', () async {
    log.add(source: 'bilibili', kind: 'video', trigger: 'prefetch', bytes: 100);
    log.add(source: 'bilibili', kind: 'video', trigger: 'prefetch', bytes: 50);
    log.add(source: 'bilibili', kind: 'video', trigger: 'preload', bytes: 7);
    log.add(source: 'sinaimg.cn', kind: 'image', trigger: 'view', bytes: 9);
    log.hit(source: 'bilibili', kind: 'video');
    log.waste(source: 'bilibili', kind: 'video', bytes: 40);
    log.played(source: 'bilibili', bytes: 12);

    final rows = today();
    expect(rows['video|bilibili|prefetch'], [150, 2, 0, 0, 0, 0]);
    expect(rows['video|bilibili|preload'], [7, 1, 0, 0, 0, 0]);
    expect(rows['image|sinaimg.cn|view'], [9, 1, 0, 0, 0, 0]);
    expect(rows['video|bilibili|play'], [0, 0, 1, 0, 12, 0]);
    expect(rows['video|bilibili|evict'], [0, 0, 0, 40, 0, 0]);
  });

  test('cellular downloads are counted separately from wifi', () async {
    log.add(source: 'weibo', kind: 'video', trigger: 'preload', bytes: 100);
    log.add(
      source: 'weibo',
      kind: 'video',
      trigger: 'preload',
      bytes: 30,
      metered: true,
    );
    expect(today()['video|weibo|preload'], [130, 2, 0, 0, 0, 30]);
  });

  test('survives a restart and keeps only the newest 30 days', () async {
    log.add(source: 'weibo', kind: 'video', trigger: 'play', bytes: 5);
    await log.flush();
    final file = File('${tmp.path}/traffic/traffic.json');
    expect(file.existsSync(), isTrue);

    final raw = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    final days = raw['days'] as Map<String, dynamic>;
    for (var i = 1; i <= 40; i++) {
      final day = DateTime.now().subtract(Duration(days: i));
      days[TrafficLog.dayKey(day)] = {
        'video|weibo|play': [i, 1, 0, 0, 0, 0],
      };
    }
    await file.writeAsString(jsonEncode(raw));

    final reloaded = TrafficLog()..dirOverride = tmp.path;
    await reloaded.init();
    final snap = reloaded.snapshot();
    expect(snap.length, TrafficLog.keepDays);
    expect(
      snap[TrafficLog.dayKey(DateTime.now())]!['video|weibo|play'],
      [5, 1, 0, 0, 0, 0],
    );
    expect(
      snap.containsKey(
        TrafficLog.dayKey(DateTime.now().subtract(const Duration(days: 40))),
      ),
      isFalse,
    );
    await reloaded.close();
  });

  test('caps the keys per day so unknown hosts cannot grow the file', () async {
    for (var i = 0; i < TrafficLog.maxKeysPerDay + 20; i++) {
      log.add(source: 'host$i', kind: 'image', trigger: 'view', bytes: 1);
    }
    final rows = today();
    expect(rows.length, TrafficLog.maxKeysPerDay + 1);
    expect(rows['image|other|view']![0], 20);
  });
}