import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/traffic_log.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/data/video_partial.dart';

const _total = 200000;
const _durationMs = 200000;
const _head = 60000;

VideoCacheSpec _big(String key, {String trigger = 'play'}) => VideoCacheSpec(
  videoKey: key,
  quality: 80,
  parts: const [
    VideoCachePart(role: videoCacheRoleMedia, urls: ['https://upos.example/v.mp4']),
  ],
  headers: const {'Referer': 'https://www.bilibili.com'},
  durationMs: _durationMs,
  sizeBytes: _total,
  trigger: trigger,
);

Future<void> _waitBytes(String hash, int atLeast) async {
  var got = 0;
  for (var i = 0; i < 400; i++) {
    got = await videoPartial.cachedBytes(hash);
    if (got >= atLeast) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<String> _waitSidecar(File f, String marker) async {
  var raw = '';
  for (var i = 0; i < 400; i++) {
    raw = f.existsSync() ? f.readAsStringSync() : '';
    if (raw.contains(marker)) return raw;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return raw;
}

void main() {
  late Directory tmp;
  late TrafficLog log;
  late List<int> body;
  late List<String> ranges;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('rss_video_partial_test');
    log = TrafficLog()..dirOverride = tmp.path;
    await log.init();
    trafficLogOverride = log;
    body = List<int>.generate(_total, (i) => i % 251);
    ranges = [];
    HttpOverrides.global = null;
  });

  tearDown(() async {
    await videoPartial.close();
    await log.close();
    trafficLogOverride = null;
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  VideoCache cache() => VideoCache()
    ..dirOverride = tmp.path
    ..client = MockClient((req) async {
      final range = req.headers['range'] ?? '';
      ranges.add(range);
      final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
      if (m == null) return http.Response.bytes(List.filled(2048, 7), 200);
      final start = int.parse(m[1]!);
      final end = int.parse(m[2]!);
      return http.Response.bytes(
        body.sublist(start, end + 1),
        206,
        headers: {'content-range': 'bytes $start-$end/$_total'},
      );
    });

  File dataFile(String key, int quality) => File(
    '${tmp.path}/video_cache/${VideoPartialCache.dataName(VideoCache.hashOf(key, quality))}',
  );

  Future<({int status, List<int> bytes, String? contentRange})> get(
    String url,
    String range,
  ) async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, range);
      final resp = await req.close();
      final out = <int>[];
      await for (final chunk in resp) {
        out.addAll(chunk);
      }
      return (
        status: resp.statusCode,
        bytes: out,
        contentRange: resp.headers.value(HttpHeaders.contentRangeHeader),
      );
    } finally {
      client.close();
    }
  }

  Map<String, List<int>> today() =>
      log.snapshot()[TrafficLog.dayKey(DateTime.now())] ?? {};

  Future<void> waitRow(String key, List<int> want) async {
    for (var i = 0; i < 400; i++) {
      final got = today()[key];
      if (got != null && '$got' == '$want') return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test('big video preload caches only the head, never the whole file', () async {
    final cache0 = cache();
    cache0.enqueue(_big('bilibili:BV1', trigger: 'preload'));
    await cache0.idle();

    expect(ranges, ['bytes=0-${_head - 1}']);
    expect(dataFile('bilibili:BV1', 80).lengthSync(), _head);
    expect(await cache0.lookup('bilibili:BV1', quality: 80), isNull);
    expect(today()['video|bilibili|preload'], [_head, 1, 0, 0, 0, 0]);
  });

  test('relay small spec caches the file head before the first serve', () async {
    final cache0 = cache();
    final spec = VideoCacheSpec(
      videoKey: 'douyin:small',
      quality: 0,
      parts: const [
        VideoCachePart(role: videoCacheRoleMedia, urls: ['https://v.douyinvod.com/a.mp4']),
      ],
      sizeBytes: _total,
      relay: true,
    );
    final url = await cache0.streamUrl(spec);
    expect(url, isNotNull);
    expect(ranges, ['bytes=0-${_total - 1}']);
    expect(
      await videoPartial.cachedBytes(VideoCache.hashOf('douyin:small', 0)),
      _total,
    );
    expect(await cache0.lookup('douyin:small', quality: 0), isNotNull);
    expect(today()['video|douyin|play'], [_total, 1, 1, 0, 0, 0]);
  });

  test('relay completion marks the sidecar whole and enforces the cap',
      () async {
    final cache0 = cache()..capBytes = 201000;
    cache0.enqueue(
      const VideoCacheSpec(
        videoKey: 'weibo:old',
        quality: 720,
        parts: [
          VideoCachePart(
            role: videoCacheRoleMedia,
            urls: ['https://cdn.example/old.mp4'],
          ),
        ],
      ),
    );
    await cache0.idle();
    expect(await cache0.lookup('weibo:old', quality: 720), isNotNull);

    final spec = VideoCacheSpec(
      videoKey: 'douyin:whole',
      quality: 0,
      parts: const [
        VideoCachePart(
          role: videoCacheRoleMedia,
          urls: ['https://v.douyinvod.com/w.mp4'],
        ),
      ],
      sizeBytes: _total,
      relay: true,
    );
    final url = await cache0.streamUrl(spec);
    expect(url, isNotNull);
    final hash = VideoCache.hashOf('douyin:whole', 0);
    final sidecar = File('${tmp.path}/video_cache/${VideoPartialCache.indexName(hash)}');
    final raw = sidecar.readAsStringSync();
    expect(raw, contains('"partial":false'));
    expect(await cache0.lookup('douyin:whole', quality: 0), isNotNull);
    for (var i = 0; i < 200; i++) {
      if (await cache0.lookup('weibo:old', quality: 720) == null) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      await cache0.lookup('weibo:old', quality: 720),
      isNull,
      reason: 'relay writes must enforce the shared cap',
    );
    expect(await cache0.lookup('douyin:whole', quality: 0), isNotNull);
  });

  test('remembered qualities survive range merges, reload and completion',
      () async {
    final cache0 = cache();
    final spec = VideoCacheSpec(
      videoKey: 'douyin:tiers',
      quality: 6,
      parts: const [
        VideoCachePart(
          role: videoCacheRoleMedia,
          urls: ['https://v.douyinvod.com/t.mp4'],
        ),
      ],
      durationMs: _durationMs,
      sizeBytes: _total,
      relay: true,
    );
    final url = await cache0.streamUrl(spec);
    expect(url, isNotNull);
    final hash = VideoCache.hashOf('douyin:tiers', 6);
    final sidecar = File(
      '${tmp.path}/video_cache/${VideoPartialCache.indexName(hash)}',
    );
    final first = await get(url!, 'bytes=0-999');
    expect(first.status, 206);
    expect(await _waitSidecar(sidecar, '"partial":true'), contains('"partial":true'));
    await cache0.rememberQualities('douyin:tiers', 6, const [
      VideoCacheQuality(id: 1, label: '1080P'),
      VideoCacheQuality(id: 6, label: '576P'),
    ]);
    expect(sidecar.readAsStringSync(), contains('1080P'));
    final mid = await get(url, 'bytes=100000-100099');
    expect(mid.status, 206);
    expect(
      await _waitSidecar(sidecar, '100000'),
      contains('1080P'),
      reason: 'range-merge persist must not wipe remembered tiers',
    );
    await videoPartial.close();
    final url2 = await cache0.streamUrl(spec);
    expect(url2, isNotNull);
    final after = await get(url2!, 'bytes=170000-170099');
    expect(after.status, 206);
    expect(
      await _waitSidecar(sidecar, '170000'),
      contains('1080P'),
      reason: 'reload must restore tiers from the sidecar',
    );
    final rest = await get(url2, 'bytes=0-${_total - 1}');
    expect(rest.status, 206);
    final raw = await _waitSidecar(sidecar, '"partial":false');
    expect(raw, contains('"partial":false'));
    expect(raw, contains('1080P'));
    final hit = await cache0.lookup('douyin:tiers', quality: 6);
    expect(hit, isNotNull);
    expect(hit!.qualities.map((q) => q.label), contains('1080P'));
  });

  test('small spec without relay flag gets no relay url', () async {
    final cache0 = cache();
    final spec = VideoCacheSpec(
      videoKey: 'weibo:small',
      quality: 0,
      parts: const [
        VideoCachePart(role: videoCacheRoleMedia, urls: ['https://f.video.weibocdn.com/a.mp4']),
      ],
      sizeBytes: _total,
    );
    expect(await cache0.streamUrl(spec), isNull);
    expect(ranges, isEmpty);
  });

  test('relay serves what is asked, reads ahead and logs watched bytes', () async {
    final cache0 = cache();
    final key = 'bilibili:BV2';
    final hash = VideoCache.hashOf(key, 80);
    cache0.enqueue(_big(key, trigger: 'preload'));
    await cache0.idle();
    ranges.clear();

    final url = await cache0.streamUrl(_big(key));
    expect(url, isNotNull);
    final first = await get(url!, 'bytes=0-1023');
    expect(first.status, 206);
    expect(first.contentRange, 'bytes 0-1023/$_total');
    expect(first.bytes, body.sublist(0, 1024));
    expect(ranges.where((r) => r.startsWith('bytes=0-')), isEmpty);
    await waitRow('video|bilibili|play', [0, 0, 1, 0, 1024, 0]);
    expect(today()['video|bilibili|play'], [0, 0, 1, 0, 1024, 0]);

    await _waitBytes(hash, _head + 1024);
    await waitRow('video|bilibili|readahead', [1024, 1, 0, 0, 0, 0]);
    expect(ranges, ['bytes=$_head-${_head + 1023}']);
    expect(today()['video|bilibili|readahead'], [1024, 1, 0, 0, 0, 0]);

    final seek = await get(url, 'bytes=100000-100099');
    expect(seek.status, 206);
    expect(seek.bytes, body.sublist(100000, 100100));
    expect(ranges, contains('bytes=100000-100099'));
    await waitRow('video|bilibili|play', [100, 1, 1, 0, 1124, 0]);
    final play = today()['video|bilibili|play']!;
    expect(play[0], 100);
    expect(play[4], 1124);
  });

  test('relay retries a forbidden range then fails over to the backup url',
      () async {
    final hits = <String>[];
    final cache0 = VideoCache()
      ..dirOverride = tmp.path
      ..client = MockClient((req) async {
        final range = req.headers['range'] ?? '';
        hits.add('${req.url.host}$range');
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        if (m == null) return http.Response.bytes(List.filled(2048, 7), 200);
        final start = int.parse(m[1]!);
        final end = int.parse(m[2]!);
        final nth = hits.where((h) => h == '${req.url.host}$range').length;
        if (req.url.host == 'a.example' || nth < 2) {
          return http.Response('forbidden', 403);
        }
        return http.Response.bytes(
          body.sublist(start, end + 1),
          206,
          headers: {'content-range': 'bytes $start-$end/$_total'},
        );
      });
    final spec = VideoCacheSpec(
      videoKey: 'douyin:retry',
      quality: 0,
      parts: const [
        VideoCachePart(
          role: videoCacheRoleMedia,
          urls: ['https://a.example/v.mp4', 'https://b.example/v.mp4'],
        ),
      ],
      durationMs: _durationMs,
      sizeBytes: _total,
      trigger: 'play',
    );
    final url = await cache0.streamUrl(spec);
    expect(url, isNotNull);
    final got = await get(url!, 'bytes=0-1023');
    expect(got.status, 206);
    expect(got.bytes, body.sublist(0, 1024));
    expect(hits.where((h) => h == 'a.examplebytes=0-1023').length, 3);
    expect(hits.where((h) => h == 'b.examplebytes=0-1023').length, 2);
  });

  test('partial cache shares the LRU pool and unwatched bytes count as waste', () async {
    final cache0 = cache()..capBytes = 4096;
    cache0.enqueue(_big('bilibili:BV3', trigger: 'preload'));
    await cache0.idle();
    expect(dataFile('bilibili:BV3', 80).existsSync(), isTrue);

    cache0.enqueue(
      const VideoCacheSpec(
        videoKey: 'weibo:small',
        quality: 720,
        parts: [
          VideoCachePart(
            role: videoCacheRoleMedia,
            urls: ['https://cdn.example/s.mp4'],
          ),
        ],
      ),
    );
    await cache0.idle();

    expect(dataFile('bilibili:BV3', 80).existsSync(), isFalse);
    await waitRow('video|bilibili|evict', [0, 0, 0, _head, 0, 0]);
    expect(today()['video|bilibili|evict']![3], greaterThanOrEqualTo(_head));
  });

  test('relay streams the first slice before the whole window is cached', () async {
    const bigTotal = 2000000;
    final bigBody = List<int>.generate(bigTotal, (i) => i % 251);
    final gate = Completer<void>();
    final cache0 = VideoCache()
      ..dirOverride = tmp.path
      ..client = MockClient((req) async {
        final range = req.headers['range'] ?? '';
        ranges.add(range);
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        if (m == null) return http.Response.bytes(List.filled(2048, 7), 200);
        final start = int.parse(m[1]!);
        final end = int.parse(m[2]!);
        if (start <= 262144 && end >= 524287) await gate.future;
        return http.Response.bytes(
          bigBody.sublist(start, end + 1),
          206,
          headers: {'content-range': 'bytes $start-$end/$bigTotal'},
        );
      });
    final spec = VideoCacheSpec(
      videoKey: 'bilibili:BVttfb',
      quality: 80,
      parts: const [
        VideoCachePart(role: videoCacheRoleMedia, urls: ['https://upos.example/v.mp4']),
      ],
      durationMs: _durationMs,
      sizeBytes: bigTotal,
      trigger: 'play',
    );
    final url = await cache0.streamUrl(spec);
    expect(url, isNotNull);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url!));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1048575');
      HttpClientResponse? early;
      final pending = req.close().then((r) => early = r);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(early, isNotNull, reason: '响应头必须先于整窗下载到达');
      expect(early!.statusCode, 206);
      expect(
        early!.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 0-1048575/$bigTotal',
      );
      final it = StreamIterator(early!);
      expect(
        await it.moveNext().timeout(const Duration(seconds: 2)),
        isTrue,
      );
      final firstChunk = it.current;
      expect(firstChunk, isNotEmpty);
      gate.complete();
      final rest = <int>[];
      while (await it.moveNext()) {
        rest.addAll(it.current);
      }
      await it.cancel();
      await pending;
      expect(firstChunk.length + rest.length, 1048576);
      expect(
        [...firstChunk, ...rest],
        bigBody.sublist(0, 1048576),
      );
      await _waitBytes(VideoCache.hashOf('bilibili:BVttfb', 80), 1648576);
    } finally {
      client.close(force: true);
      if (!gate.isCompleted) gate.complete();
    }
  });

  test('read ahead yields the lane to a waiting playback request', () async {
    const bigTotal = 2000000;
    final bigBody = List<int>.generate(bigTotal, (i) => i % 251);
    final gate = Completer<void>();
    final cache0 = VideoCache()
      ..dirOverride = tmp.path
      ..client = MockClient((req) async {
        final range = req.headers['range'] ?? '';
        ranges.add(range);
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        if (m == null) return http.Response.bytes(List.filled(2048, 7), 200);
        final start = int.parse(m[1]!);
        final end = int.parse(m[2]!);
        if (start >= 1024 && start <= 263168 && end >= 525311) {
          await gate.future;
        }
        return http.Response.bytes(
          bigBody.sublist(start, end + 1),
          206,
          headers: {'content-range': 'bytes $start-$end/$bigTotal'},
        );
      });
    final spec = VideoCacheSpec(
      videoKey: 'bilibili:BVyield',
      quality: 80,
      parts: const [
        VideoCachePart(role: videoCacheRoleMedia, urls: ['https://upos.example/v.mp4']),
      ],
      durationMs: _durationMs,
      sizeBytes: bigTotal,
      trigger: 'play',
    );
    final url = await cache0.streamUrl(spec);
    expect(url, isNotNull);

    final head = await get(url!, 'bytes=0-1023');
    expect(head.status, 206);
    for (var i = 0; i < 100; i++) {
      if (ranges.contains('bytes=263168-525311')) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ranges, contains('bytes=263168-525311'));

    HttpClientResponse? seekResp;
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=1500000-1500099');
      unawaited(req.close().then((r) => seekResp = r));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(seekResp, isNull);
      gate.complete();
      for (var i = 0; i < 200; i++) {
        if (seekResp != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(seekResp, isNotNull, reason: '播放请求不必等整段提前缓存下完');
      final out = <int>[];
      await for (final chunk in seekResp!) {
        out.addAll(chunk);
      }
      expect(out, bigBody.sublist(1500000, 1500100));
      expect(ranges, contains('bytes=1500000-1500099'));
      expect(ranges, isNot(contains('bytes=1024-601023')));
      expect(ranges, isNot(contains('bytes=525312-601023')));
      await _waitBytes(VideoCache.hashOf('bilibili:BVyield', 80), 1025312);
    } finally {
      client.close(force: true);
      if (!gate.isCompleted) gate.complete();
    }
  });

  test('watched partial video is not counted as wasted traffic', () async {
    final cache0 = cache()..capBytes = 4096;
    final key = 'bilibili:BV4';
    cache0.enqueue(_big(key, trigger: 'preload'));
    await cache0.idle();
    final url = await cache0.streamUrl(_big(key));
    await get(url!, 'bytes=0-1023');
    await _waitBytes(VideoCache.hashOf(key, 80), _head + 1024);

    cache0.enqueue(
      const VideoCacheSpec(
        videoKey: 'weibo:small',
        quality: 720,
        parts: [
          VideoCachePart(
            role: videoCacheRoleMedia,
            urls: ['https://cdn.example/s.mp4'],
          ),
        ],
      ),
    );
    await cache0.idle();

    expect(dataFile(key, 80).existsSync(), isFalse);
    expect(today()['video|bilibili|evict'], isNull);
  });
}