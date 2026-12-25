import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';

VideoCacheSpec _media(
  String key, {
  int quality = 720,
  List<String> urls = const ['https://cdn.example/a.mp4'],
}) => VideoCacheSpec(
  videoKey: key,
  quality: quality,
  parts: [VideoCachePart(role: videoCacheRoleMedia, urls: urls)],
  headers: const {
    'User-Agent': 'test-agent',
    'Referer': 'https://weibo.com/',
  },
  qualities: [const VideoCacheQuality(id: 720, label: '720p')],
);

VideoCacheSpec _dash(String key) => VideoCacheSpec(
  videoKey: key,
  quality: 80,
  parts: const [
    VideoCachePart(
      role: videoCacheRoleVideo,
      urls: ['https://upos.example/v.m4s', 'https://backup.example/v.m4s'],
    ),
    VideoCachePart(
      role: videoCacheRoleAudio,
      urls: ['https://upos.example/a.m4s'],
    ),
  ],
  headers: const {'Referer': 'https://www.bilibili.com'},
  manifestTemplate:
      '<MPD><BaseURL>$videoCacheVideoToken</BaseURL>'
      '<BaseURL>$videoCacheAudioToken</BaseURL></MPD>',
  qualities: const [VideoCacheQuality(id: 80, label: '1080P')],
);

Future<void> _waitUntil(bool Function() ok) async {
  for (var i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('rss_video_cache_test');
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  VideoCache cacheWith(Future<http.Response> Function(http.Request) handler) =>
      VideoCache()
        ..dirOverride = tmp.path
        ..client = MockClient(handler);

  test('downloads the whole file and plays it back from disk', () async {
    final seen = <http.Request>[];
    final cache = cacheWith((req) async {
      seen.add(req);
      return http.Response.bytes(List.filled(2048, 7), 200);
    });
    cache.enqueue(_media('weibo:abc'));
    await cache.idle();
    final hit = await cache.lookup('weibo:abc', quality: 720);
    expect(hit, isNotNull);
    expect(Uri.parse(hit!.url).scheme, 'file');
    expect(File(Uri.parse(hit.url).toFilePath()).lengthSync(), 2048);
    expect(hit.quality, 720);
    expect(hit.qualities.single.label, '720p');
    expect(seen, hasLength(1));
    expect(seen.single.headers['Referer'], 'https://weibo.com/');
    expect(seen.single.headers['User-Agent'], 'test-agent');
    expect(await cache.bytes(), greaterThanOrEqualTo(2048));
    cache.enqueue(_media('weibo:abc'));
    await cache.idle();
    expect(seen, hasLength(1));
  });

  test('dash caches both segments and points the manifest at local files', () async {
    final cache = cacheWith(
      (req) async => http.Response.bytes(
        List.filled(req.url.path.endsWith('v.m4s') ? 4096 : 1024, 3),
        200,
      ),
    );
    cache.enqueue(_dash('bilibili:BV1'));
    await cache.idle();
    final hit = await cache.lookup('bilibili:BV1', quality: 80);
    expect(hit, isNotNull);
    final manifest = File(Uri.parse(hit!.url).toFilePath());
    expect(manifest.path.endsWith('.mp4'), isTrue);
    final mpd = manifest.readAsStringSync();
    final hash = VideoCache.hashOf('bilibili:BV1', 80);
    expect(mpd, contains('<BaseURL>vc_${hash}_v.m4s</BaseURL>'));
    expect(mpd, contains('<BaseURL>vc_${hash}_a.m4s</BaseURL>'));
    expect(mpd, isNot(contains('file://')));
    expect(mpd, isNot(contains('upos.example')));
    expect(mpd, isNot(contains(videoCacheVideoToken)));
    expect(hit.qualities.single.id, 80);
    final dir = manifest.parent;
    expect(
      dir.listSync().whereType<File>().map((f) => f.path).toList(),
      containsAll([
        manifest.path.replaceAll('.mp4', '_v.m4s'),
        manifest.path.replaceAll('.mp4', '_a.m4s'),
      ]),
    );
  });

  test('legacy percent-encoded manifest self-heals to relative on lookup', () async {
    final spaced = Directory('${tmp.path}/app support')..createSync();
    final cache = VideoCache()
      ..dirOverride = spaced.path
      ..client = MockClient(
        (req) async => http.Response.bytes(List.filled(16, 1), 200),
      );
    const key = 'bilibili:BVlegacy';
    final hash = VideoCache.hashOf(key, 80);
    final dir = Directory('${spaced.path}/video_cache')
      ..createSync(recursive: true);
    File('${dir.path}/vc_${hash}_v.m4s').writeAsBytesSync(List.filled(64, 1));
    File('${dir.path}/vc_${hash}_a.m4s').writeAsBytesSync(List.filled(32, 2));
    File('${dir.path}/vc_$hash.json').writeAsStringSync(
      '{"v":1,"key":"$key","quality":80,"dash":true,'
      '"roles":["video","audio"],'
      '"qualities":[{"id":80,"label":"1080P"}]}',
    );
    final legacyBase = Uri.file('${dir.path}/vc_${hash}_v.m4s')
        .toString()
        .replaceAll('vc_${hash}_v.m4s', '');
    expect(legacyBase, contains('%20'));
    File('${dir.path}/vc_$hash.mp4').writeAsStringSync(
      '<MPD><BaseURL>${legacyBase}vc_${hash}_v.m4s</BaseURL>'
      '<BaseURL>${legacyBase}vc_${hash}_a.m4s</BaseURL></MPD>',
    );
    final hit = await cache.lookup(key, quality: 80);
    expect(hit, isNotNull);
    final mpd = File('${dir.path}/vc_$hash.mp4').readAsStringSync();
    expect(mpd, contains('<BaseURL>vc_${hash}_v.m4s</BaseURL>'));
    expect(mpd, contains('<BaseURL>vc_${hash}_a.m4s</BaseURL>'));
    expect(mpd, isNot(contains('file://')));
    expect(mpd, isNot(contains('%20')));
  });

  test('evicts the oldest entry once the cap is exceeded', () async {
    final cache = cacheWith(
      (req) async => http.Response.bytes(List.filled(2048, 1), 200),
    )..capBytes = 5000;
    void age(String key, int hours) {
      final hash = VideoCache.hashOf(key, 720);
      File('${tmp.path}/video_cache/vc_$hash.json').setLastModifiedSync(
        DateTime.now().subtract(Duration(hours: hours)),
      );
    }

    cache.enqueue(_media('weibo:old'));
    await cache.idle();
    age('weibo:old', 3);
    cache.enqueue(_media('weibo:mid'));
    await cache.idle();
    age('weibo:mid', 2);
    cache.enqueue(_media('weibo:new'));
    await cache.idle();
    expect(await cache.lookup('weibo:old', quality: 720), isNull);
    expect(await cache.lookup('weibo:new', quality: 720), isNotNull);
    expect(await cache.bytes(), lessThanOrEqualTo(5000));
  });

  test('never runs more downloads than the concurrency limit', () async {
    var active = 0;
    var peak = 0;
    final gates = <Completer<void>>[];
    final cache = cacheWith((req) async {
      active++;
      peak = math.max(peak, active);
      final gate = Completer<void>();
      gates.add(gate);
      await gate.future;
      active--;
      return http.Response.bytes(List.filled(64, 1), 200);
    })..maxConcurrent = 1;
    cache.enqueue(_media('weibo:one'));
    cache.enqueue(_media('weibo:two'));
    await _waitUntil(() => gates.isNotEmpty);
    expect(gates, hasLength(1));
    gates.first.complete();
    await _waitUntil(() => gates.length >= 2);
    expect(gates, hasLength(2));
    gates.last.complete();
    await cache.idle();
    expect(peak, 1);
    expect(cache.pending, 0);
  });

  test('concurrency limit is per source, not global', () async {
    final bySource = <String, int>{};
    final peakBySource = <String, int>{};
    final gates = <String, Completer<void>>{};
    final started = <String>[];
    final cache = cacheWith((req) async {
      final source = req.url.host.split('.').first;
      started.add(source);
      final now = (bySource[source] ?? 0) + 1;
      bySource[source] = now;
      peakBySource[source] = math.max(peakBySource[source] ?? 0, now);
      final gate = Completer<void>();
      gates[source] = gate;
      await gate.future;
      bySource[source] = now - 1;
      return http.Response.bytes(List.filled(64, 1), 200);
    })..maxConcurrent = 1;
    cache.enqueue(
      _media('weibo:one', urls: ['https://weibo.example/a.mp4']),
    );
    cache.enqueue(
      _media('weibo:two', urls: ['https://weibo.example/b.mp4']),
    );
    cache.enqueue(
      _media('douyin:one', urls: ['https://douyin.example/a.mp4']),
    );
    await _waitUntil(() => started.length >= 2);
    expect(started.toSet(), {'weibo', 'douyin'});
    expect(cache.pending, 3);
    gates['weibo']!.complete();
    gates['douyin']!.complete();
    await _waitUntil(() => started.length >= 3);
    expect(started.take(2).toSet(), {'weibo', 'douyin'});
    expect(started.last, 'weibo');
    gates['weibo']!.complete();
    await cache.idle();
    expect(peakBySource, {'weibo': 1, 'douyin': 1});
    expect(cache.pending, 0);
  });

  test('skips whole-file caching on metered network when disallowed', () async {
    var requests = 0;
    final cache = cacheWith((req) async {
      requests++;
      return http.Response.bytes(List.filled(128, 1), 200);
    })
      ..allowCellular = false
      ..meteredOverride = true;
    cache.enqueue(_media('weibo:cell'));
    await cache.idle();
    expect(requests, 0);
    expect(await cache.lookup('weibo:cell', quality: 720), isNull);
    cache.meteredOverride = false;
    cache.enqueue(_media('weibo:cell'));
    await cache.idle();
    expect(requests, 1);
    expect(await cache.lookup('weibo:cell', quality: 720), isNotNull);
  });

  test('fails over to the backup url and keeps no partial files on failure', () async {
    final seen = <String>[];
    final cache = cacheWith((req) async {
      seen.add(req.url.toString());
      return seen.length == 1
          ? http.Response('', 403)
          : http.Response.bytes(List.filled(512, 9), 200);
    });
    cache.enqueue(
      _media(
        'weibo:failover',
        urls: ['https://bad.example/a.mp4', 'https://good.example/a.mp4'],
      ),
    );
    await cache.idle();
    expect(seen, ['https://bad.example/a.mp4', 'https://good.example/a.mp4']);
    expect(await cache.lookup('weibo:failover', quality: 720), isNotNull);

    final dead = cacheWith((req) async => http.Response('', 500));
    dead.enqueue(
      _media('weibo:dead', urls: ['https://x.example/1', 'https://x.example/2']),
    );
    await dead.idle();
    expect(await dead.lookup('weibo:dead', quality: 720), isNull);
    expect(
      Directory('${tmp.path}/video_cache')
          .listSync()
          .where((f) => f.path.contains('.part')),
      isEmpty,
    );
  });

  test('lookup falls back to the highest cached quality and clear empties', () async {
    final cache = cacheWith(
      (req) async => http.Response.bytes(List.filled(256, 1), 200),
    );
    cache.enqueue(_media('weibo:multi', quality: 480));
    await cache.idle();
    cache.enqueue(_media('weibo:multi', quality: 1080));
    await cache.idle();
    final hit = await cache.lookup('weibo:multi');
    expect(hit, isNotNull);
    expect(hit!.quality, 1080);
    expect(await cache.lookup('weibo:absent'), isNull);
    await cache.clear();
    expect(await cache.bytes(), 0);
    expect(await cache.lookup('weibo:multi'), isNull);
  });

  test('douyin lookup prefers the lowest line index (best tier)', () async {
    final cache = cacheWith(
      (req) async => http.Response.bytes(List.filled(256, 1), 200),
    );
    cache.enqueue(_media('douyin:multi', quality: 6));
    await cache.idle();
    cache.enqueue(_media('douyin:multi', quality: 1));
    await cache.idle();
    final hit = await cache.lookup('douyin:multi');
    expect(hit, isNotNull);
    expect(hit!.quality, 1);
  });

  test('legacy douyin cache is swept and fresh downloads mark v2', () async {
    final dir = Directory('${tmp.path}/video_cache')..createSync();
    void seed(String key, int quality, int v, {bool partial = false}) {
      final hash = VideoCache.hashOf(key, quality);
      File('${dir.path}/vc_$hash.mp4').writeAsBytesSync(List.filled(64, 9));
      File('${dir.path}/vc_$hash.json').writeAsStringSync(
        jsonEncode({
          'v': v,
          'key': key,
          'quality': quality,
          'dash': false,
          'roles': [videoCacheRoleMedia],
          if (partial) ...{
            'partial': true,
            'total': 64,
            'ranges': [
              [0, 63],
            ],
          },
          'qualities': [],
        }),
      );
    }

    seed('douyin:legacy', 0, 1);
    seed('douyin:partial', 0, 1, partial: true);
    seed('douyin:fresh', 0, 2);
    seed('weibo:old', 720, 1);
    final cache = cacheWith(
      (req) async => http.Response.bytes(List.filled(128, 5), 200),
    );
    expect(await cache.lookup('douyin:legacy', quality: 0), isNull);
    final legacy = VideoCache.hashOf('douyin:legacy', 0);
    expect(File('${dir.path}/vc_$legacy.mp4').existsSync(), isFalse);
    expect(File('${dir.path}/vc_$legacy.json').existsSync(), isFalse);
    final partial = VideoCache.hashOf('douyin:partial', 0);
    expect(File('${dir.path}/vc_$partial.mp4').existsSync(), isFalse);
    expect(File('${dir.path}/vc_$partial.json').existsSync(), isFalse);
    expect(await cache.lookup('douyin:fresh', quality: 0), isNotNull);
    expect(await cache.lookup('weibo:old', quality: 720), isNotNull);
    cache.enqueue(_media('douyin:legacy', quality: 0));
    await cache.idle();
    expect(await cache.lookup('douyin:legacy', quality: 0), isNotNull);
    final raw =
        jsonDecode(File('${dir.path}/vc_$legacy.json').readAsStringSync())
            as Map;
    expect(raw['v'], 2);
    expect(File('${dir.path}/vc_$legacy.mp4').lengthSync(), 128);
  });
}