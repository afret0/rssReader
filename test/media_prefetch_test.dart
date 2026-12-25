import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/image_cache_engine.dart';
import 'package:rss_reader/data/traffic_log.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/media_net.dart';
import 'package:rss_reader/state/media_prefetch.dart';
import 'package:rss_reader/state/playback_activity.dart';

String _douyinLink(String id) => 'https://www.douyin.com/video/$id';

String _videoHtml(String line, String poster) =>
    '<video poster="$poster">'
    '<source src="https://aweme.snssdk.com/aweme/v1/play/?video_id=$line">'
    '</video>';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late AppDb db;
  late AppStore store;
  late VideoCache videos;
  late ImageDiskCache images;
  late MediaPrefetch prefetch;
  late List<String> requests;
  var goneIds = <String>{};
  var failIds = <String>{};
  var biliTimelength = 0;
  var biliBytes = 4;
  late TrafficLog log;

  Future<void> seedArticle(
    String id,
    String link,
    String html, {
    bool read = false,
    int publishedAt = 1,
  }) async {
    await db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: id,
        feedId: 'f1',
        title: 'T$id',
        link: Value(link),
        contentHtml: Value(html),
        publishedAt: publishedAt,
        fetchedAt: 1,
        isRead: Value(read),
      ),
    ]);
  }

  setUp(() async {
    requests = [];
    goneIds = {};
    failIds = {};
    biliTimelength = 0;
    biliBytes = 4;
    playbackActivityOverride = null;
    dir = Directory.systemTemp.createTempSync('rss_prefetch_test');
    log = TrafficLog()..dirOverride = dir.path;
    trafficLogOverride = log;
    videos = VideoCache()..dirOverride = '${dir.path}/v';
    images = ImageDiskCache()
      ..dirOverride = dir.path
      ..startGap = Duration.zero;
    videoCacheOverride = videos;
    imageDiskCacheOverride = images;
    await images.init();
    final client = MockClient((req) async {
      requests.add('${req.method} ${req.url}');
      final url = req.url.toString();
      if (url.contains('/aweme/v1/play')) {
        final line = req.url.queryParameters['video_id'] ?? '';
        if (goneIds.contains(line)) return http.Response('', 404);
        if (failIds.contains(line)) return http.Response('', 403);
        return http.Response.bytes([1, 2, 3, 4], 200);
      }
      if (url.startsWith('https://img.example/')) {
        return http.Response.bytes([9, 9, 9], 200);
      }
      if (req.url.host.endsWith('.sinaimg.cn')) {
        return http.Response.bytes(
          req.url.pathSegments.first == 'mw690' ? [9, 9, 9] : [7, 7, 7, 7],
          200,
        );
      }
      if (url.contains('/x/web-interface/view')) {
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'code': 0,
            'data': {'cid': 999, 'aid': 117},
          })),
          200,
        );
      }
      if (url.contains('/x/player/playurl')) {
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'code': 0,
            'data': {
              'quality': 64,
              'timelength': biliTimelength,
              'durl': [
                {'url': 'https://cdn.example/bili.mp4', 'size': biliBytes},
              ],
            },
          })),
          200,
        );
      }
      if (url.startsWith('https://cdn.example/')) {
        final body = List.filled(biliBytes, 5);
        final range = req.headers['range'];
        if (range != null && range.startsWith('bytes=')) {
          final parts = range.substring(6).split('-');
          final start = int.parse(parts[0]);
          final end = parts.length > 1 && parts[1].isNotEmpty
              ? int.parse(parts[1])
              : body.length - 1;
          return http.Response.bytes(
            body.sublist(start, end + 1),
            206,
            headers: {'content-range': 'bytes $start-$end/${body.length}'},
          );
        }
        return http.Response.bytes(body, 200);
      }
      return http.Response('', 400);
    });
    db = AppDb(NativeDatabase.memory());
    store = AppStore(db, httpClient: client);
    await store.init();
    store.imagePrefetch = true;
    store.videoPrefetch = true;
    await db.insertFeed(
      FeedsCompanion.insert(
        id: 'f1',
        url: 'https://f.example/feed',
        title: const Value('F'),
        createAt: 1,
      ),
    );
    prefetch = MediaPrefetch()
      ..videoGap = Duration.zero
      ..videoJitter = Duration.zero
      ..failCooldown = const Duration(milliseconds: 120);
    mediaPrefetchOverride = prefetch;
  });

  tearDown(() async {
    store.dispose();
    await db.close();
    videoCacheOverride = null;
    imageDiskCacheOverride = null;
    mediaPrefetchOverride = null;
    playbackActivityOverride = null;
    await log.close();
    trafficLogOverride = null;
    dir.deleteSync(recursive: true);
  });

  test('refresh scan caches unread images and posters, never videos', () async {
    await seedArticle(
      'mf-1',
      _douyinLink('111'),
      _videoHtml('v1', 'https://img.example/p1.jpg'),
      publishedAt: 3,
    );
    await seedArticle(
      'mf-2',
      _douyinLink('222'),
      _videoHtml('v2', 'https://img.example/p2.jpg'),
      read: true,
      publishedAt: 2,
    );
    await seedArticle(
      'mf-3',
      'https://example.com/post',
      '<img src="https://img.example/a3.jpg"/>',
      publishedAt: 1,
    );
    await prefetch.run(store);
    await videos.idle();
    await images.idle();
    expect(requests.where((r) => r.contains('/aweme/v1/play')), isEmpty);
    expect(await videos.lookup('douyin:111'), isNull);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
    expect(images.filePathFor('https://img.example/a3.jpg'), isNotNull);
    expect(images.filePathFor('https://img.example/p2.jpg'), isNull);
  });

  test('big videos prefetch only the head', () async {
    biliTimelength = 600000;
    biliBytes = 40;
    await seedArticle(
      'mf-1',
      'https://www.bilibili.com/video/BV1big',
      '<iframe src="//player.bilibili.com/player.html?bvid=BV1big"></iframe>',
    );
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    expect(await videos.lookup('bilibili:BV1big'), isNull);
    final rows = log.snapshot()[TrafficLog.dayKey(DateTime.now())]!;
    expect(rows['video|bilibili|prefetch'], [4, 1, 0, 0, 0, 0]);
  });

  test('video prefetch yields bandwidth while a video is playing', () async {
    await seedArticle(
      'mf-1',
      _douyinLink('111'),
      _videoHtml('v1', 'https://img.example/p1.jpg'),
    );
    playbackActivityOverride = () => true;
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    expect(await videos.lookup('douyin:111'), isNull);
    expect(requests.any((r) => r.contains('/aweme/v1/play')), isFalse);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
    playbackActivityOverride = () => false;
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    expect(await videos.lookup('douyin:111'), isNotNull);
  });

  test('next-article lookahead yields while playing', () async {
    await seedArticle(
      'mf-1',
      _douyinLink('111'),
      _videoHtml('v1', 'https://img.example/p1.jpg'),
      publishedAt: 2,
    );
    await seedArticle(
      'mf-2',
      _douyinLink('222'),
      _videoHtml('v2', 'https://img.example/p2.jpg'),
      publishedAt: 1,
    );
    await store.reloadArticles();
    playbackActivityOverride = () => true;
    await prefetch.runArticle(store, 'mf-2');
    await videos.idle();
    expect(await videos.lookup('douyin:222'), isNull);
    expect(await videos.lookup('douyin:111'), isNull);
    playbackActivityOverride = () => false;
    await prefetch.runArticle(store, 'mf-2');
    await videos.idle();
    expect(await videos.lookup('douyin:222'), isNotNull);
    expect(await videos.lookup('douyin:111'), isNotNull);
  });

  test('traffic log separates refresh prefetch from article preload', () async {
    await seedArticle(
      'mf-1',
      'https://example.com/post',
      '<img src="https://img.example/a1.jpg"/>'
      '<img src="https://img.example/a2.jpg"/>',
    );
    await prefetch.run(store);
    await images.idle();
    await prefetch.runArticle(store, 'mf-1');
    await images.idle();
    final rows = log.snapshot()[TrafficLog.dayKey(DateTime.now())]!;
    expect(rows['image|img.example|prefetch'], [6, 2, 0, 0, 0, 0]);
    expect(rows.containsKey('image|img.example|preload'), isFalse);
  });

  test('lookahead prefetches the next two articles videos, not their images',
      () async {
    await seedArticle(
      'mf-1',
      _douyinLink('111'),
      _videoHtml('v1', 'https://img.example/p1.jpg'),
      publishedAt: 3,
    );
    await seedArticle(
      'mf-2',
      _douyinLink('222'),
      _videoHtml('v2', 'https://img.example/p2.jpg'),
      publishedAt: 2,
    );
    await seedArticle(
      'mf-3',
      _douyinLink('333'),
      _videoHtml('v3', 'https://img.example/p3.jpg'),
      publishedAt: 1,
    );
    await store.reloadArticles();
    await prefetch.runArticle(store, 'mf-3');
    await videos.idle();
    await images.idle();
    expect(await videos.lookup('douyin:333'), isNotNull);
    expect(await videos.lookup('douyin:222'), isNotNull);
    expect(await videos.lookup('douyin:111'), isNotNull);
    expect(images.filePathFor('https://img.example/p3.jpg'), isNotNull);
    expect(images.filePathFor('https://img.example/p2.jpg'), isNull);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNull);
  });

  test('lookahead downloads are tagged next in the traffic log', () async {
    await seedArticle(
      'mf-1',
      _douyinLink('111'),
      _videoHtml('v1', 'https://img.example/p1.jpg'),
      publishedAt: 2,
    );
    await seedArticle(
      'mf-2',
      _douyinLink('222'),
      _videoHtml('v2', 'https://img.example/p2.jpg'),
      publishedAt: 1,
    );
    await store.reloadArticles();
    await prefetch.runArticle(store, 'mf-2');
    await videos.idle();
    final rows = log.snapshot()[TrafficLog.dayKey(DateTime.now())]!;
    expect(rows['video|douyin|prefetch'], isNotNull);
    expect(rows['video|douyin|next'], isNotNull);
  });

  test('opening an article kicks its own video prefetch', () async {
    await seedArticle(
      'mf-1',
      _douyinLink('111'),
      _videoHtml('v1', 'https://img.example/p1.jpg'),
    );
    await store.reloadArticles();
    await store.openArticle('mf-1');
    for (var i = 0; i < 200 && await videos.lookup('douyin:111') == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await videos.idle();
    expect(await videos.lookup('douyin:111'), isNotNull);
  });

  test('second round dedupes attempted videos and cached images', () async {
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    final first = requests.length;
    expect(first, greaterThan(0));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(requests.length, first);
  });

  test('all lines 404 marks the video gone and skips it', () async {
    goneIds = {'v1'};
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    expect(store.isVideoGone('douyin:111'), isTrue);
    expect(await videos.lookup('douyin:111'), isNull);
    final first = requests.length;
    await prefetch.runArticle(store, 'mf-1');
    expect(requests.length, first);
  });

  test('three consecutive resolve failures cool down then continue', () async {
    failIds = {'v1', 'v2', 'v3'};
    for (var i = 1; i <= 4; i++) {
      await seedArticle(
        'mf-$i',
        _douyinLink('10$i'),
        _videoHtml('v$i', 'https://img.example/p$i.jpg'),
        publishedAt: 10 - i,
      );
    }
    final sw = Stopwatch()..start();
    for (var i = 1; i <= 4; i++) {
      await prefetch.runArticle(store, 'mf-$i');
    }
    await videos.idle();
    await images.idle();
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(120));
    expect(await videos.lookup('douyin:101'), isNull);
    expect(await videos.lookup('douyin:104'), isNotNull);
  });

  test('wifi-only skips prefetch on metered network', () async {
    videos.meteredOverride = true;
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.run(store);
    await prefetch.runArticle(store, 'mf-1');
    expect(requests, isEmpty);
    expect(await videos.lookup('douyin:111'), isNull);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNull);
  });

  test('network mode is per function: images on cellular, video wifi-only', () async {
    videos.meteredOverride = true;
    await store.setImagePreloadNet(MediaNet.all);
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
    expect(await videos.lookup('douyin:111'), isNull);
    expect(requests.where((r) => r.contains('video_id=v1')), isEmpty);
  });

  test('unread scan follows its own network mode', () async {
    videos.meteredOverride = true;
    await store.setImagePrefetchNet(MediaNet.all);
    await store.setImagePreloadNet(MediaNet.off);
    await store.setImageFullPrefetchNet(MediaNet.off);
    await store.setVideoPrefetchNet(MediaNet.off);
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.run(store);
    await images.idle();
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    expect(await videos.lookup('douyin:111'), isNull);
  });

  test('cellular allowed caches even on metered network', () async {
    videos.meteredOverride = true;
    await store.setImagePreloadNet(MediaNet.all);
    await store.setImageFullPrefetchNet(MediaNet.all);
    await store.setVideoPrefetchNet(MediaNet.all);
    await store.setVideoPreloadNet(MediaNet.all);
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(await videos.lookup('douyin:111'), isNotNull);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
  });

  test('image prefetch toggle off skips the unread scan', () async {
    await store.setImagePrefetchNet(MediaNet.off);
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.run(store);
    expect(requests, isEmpty);
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
  });

  test('image preload off stops article images but keeps video prefetch', () async {
    await store.setImagePreloadNet(MediaNet.off);
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(await videos.lookup('douyin:111'), isNotNull);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNull);
  });

  test('video prefetch off stops article videos but keeps image preload', () async {
    store.videoPrefetch = false;
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(await videos.lookup('douyin:111'), isNull);
    expect(requests.where((r) => r.contains('video_id=v1')), isEmpty);
    expect(images.filePathFor('https://img.example/p1.jpg'), isNotNull);
  });

  test('all article switches off skip the round entirely', () async {
    await store.setImagePreloadNet(MediaNet.off);
    store.videoPrefetch = false;
    store.imageFullPrefetch = false;
    await seedArticle('mf-1', _douyinLink('111'), _videoHtml('v1', 'https://img.example/p1.jpg'));
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    await images.idle();
    expect(requests, isEmpty);
  });

  test('switch defaults are wifi-only for every download function', () async {
    final fresh = AppStore(AppDb(NativeDatabase.memory()), httpClient: MockClient((_) async => http.Response('', 400)));
    await fresh.init();
    expect(fresh.imagePrefetchNet, MediaNet.wifi);
    expect(fresh.videoPrefetchNet, MediaNet.wifi);
    expect(fresh.imagePreloadNet, MediaNet.wifi);
    expect(fresh.imageFullPrefetchNet, MediaNet.wifi);
    expect(fresh.videoPreloadNet, MediaNet.wifi);
    expect(fresh.imagePrefetchCellular, isFalse);
    expect(fresh.videoPreloadCellular, isFalse);
    fresh.dispose();
    await fresh.db.close();
  });

  test('wifi article round preloads full originals after display tier', () async {
    const a = 'https://wx1.sinaimg.cn/large/fa.jpg';
    const b = 'https://wx2.sinaimg.cn/large/fb.jpg';
    await seedArticle(
      'mf-1',
      'https://weibo.com/1/fa',
      '<img src="$a"/><img src="$b"/>',
    );
    await prefetch.runArticle(store, 'mf-1');
    await images.idle();
    expect(
      images.filePathFor('https://wx1.sinaimg.cn/mw690/fa.jpg'),
      isNotNull,
    );
    expect(
      images.filePathFor('https://wx2.sinaimg.cn/mw690/fb.jpg'),
      isNotNull,
    );
    expect(images.filePathFor(a), isNotNull);
    expect(images.filePathFor(b), isNotNull);
    expect(requests.take(2).every((r) => r.contains('mw690')), isTrue);
    final rows = log.snapshot()[TrafficLog.dayKey(DateTime.now())]!;
    expect(rows['image|wx1.sinaimg.cn|preload'], [3, 1, 0, 0, 0, 0]);
    expect(rows['image|wx1.sinaimg.cn|full'], [4, 1, 0, 0, 0, 0]);
    expect(rows['image|wx2.sinaimg.cn|full'], [4, 1, 0, 0, 0, 0]);
  });

  test('wifi-only originals download nothing on metered', () async {
    videos.meteredOverride = true;
    const a = 'https://wx1.sinaimg.cn/large/ma.jpg';
    const b = 'https://wx2.sinaimg.cn/large/mb.jpg';
    await seedArticle(
      'mf-1',
      'https://weibo.com/1/ma',
      '<img src="$a"/><img src="$b"/>',
    );
    await prefetch.runArticle(store, 'mf-1');
    await images.idle();
    expect(images.filePathFor(a), isNull);
    expect(images.filePathFor(b), isNull);
    expect(requests, isEmpty);
  });

  test('cellular originals download only the first, display preload stays off', () async {
    videos.meteredOverride = true;
    await store.setImageFullPrefetchNet(MediaNet.all);
    const a = 'https://wx1.sinaimg.cn/large/ma.jpg';
    const b = 'https://wx2.sinaimg.cn/large/mb.jpg';
    await seedArticle(
      'mf-1',
      'https://weibo.com/1/ma',
      '<img src="$a"/><img src="$b"/>',
    );
    await prefetch.runArticle(store, 'mf-1');
    await images.idle();
    expect(images.filePathFor(a), isNotNull);
    expect(images.filePathFor(b), isNull);
    expect(requests.where((r) => r.contains('mw690')), isEmpty);
    final rows = log.snapshot()[TrafficLog.dayKey(DateTime.now())]!;
    expect(rows['image|wx1.sinaimg.cn|full'], [4, 1, 0, 0, 0, 4]);
  });

  test('full prefetch off keeps display-only preload', () async {
    await store.setImageFullPrefetchNet(MediaNet.off);
    const a = 'https://wx1.sinaimg.cn/large/oa.jpg';
    await seedArticle(
      'mf-1',
      'https://weibo.com/1/oa',
      '<img src="$a"/>',
    );
    await prefetch.runArticle(store, 'mf-1');
    await images.idle();
    expect(
      images.filePathFor('https://wx1.sinaimg.cn/mw690/oa.jpg'),
      isNotNull,
    );
    expect(requests.where((r) => r.contains('/large/')), isEmpty);
  });

  test('resolve pacing is per source, sources do not queue behind each other', () async {
    prefetch.videoGap = const Duration(milliseconds: 120);
    prefetch.videoJitter = Duration.zero;
    final html =
        '${_videoHtml('v1', 'https://img.example/p1.jpg')}'
        '<iframe src="https://player.bilibili.com/player.html?bvid=BV1"></iframe>'
        '<iframe src="https://player.bilibili.com/player.html?bvid=BV2"></iframe>';
    await seedArticle('mf-1', _douyinLink('111'), html);
    final sw = Stopwatch()..start();
    await prefetch.runArticle(store, 'mf-1');
    await videos.idle();
    final ms = sw.elapsedMilliseconds;
    expect(ms, greaterThanOrEqualTo(110));
    expect(ms, lessThan(300));
    expect(await videos.lookup('douyin:111'), isNotNull);
    expect(await videos.lookup('bilibili:BV1'), isNotNull);
    expect(await videos.lookup('bilibili:BV2'), isNotNull);
  });

  test('image cache lru evicts oldest beyond cap', () async {
    images.client = MockClient(
      (req) async => http.Response.bytes(List.filled(100, 7), 200),
    );
    const a = 'https://img.example/a.jpg';
    const b = 'https://img.example/b.jpg';
    const c = 'https://img.example/c.jpg';
    images.enqueue(a);
    images.enqueue(b);
    images.enqueue(c);
    await images.idle();
    expect(images.filePathFor(a), isNotNull);
    final now = DateTime.now();
    File(images.filePathFor(a)!).setLastModifiedSync(
      now.subtract(const Duration(minutes: 3)),
    );
    File(images.filePathFor(b)!).setLastModifiedSync(
      now.subtract(const Duration(minutes: 2)),
    );
    File(images.filePathFor(c)!).setLastModifiedSync(now);
    images.capBytes = 250;
    await images.enforceCap();
    expect(images.filePathFor(a), isNull);
    expect(images.filePathFor(b), isNotNull);
    expect(images.filePathFor(c), isNotNull);
  });

  test('evict removes the cached file and index entry', () async {
    images.client = MockClient(
      (req) async => http.Response.bytes([1, 2, 3], 200),
    );
    const url = 'https://img.example/e.jpg';
    images.enqueue(url);
    await images.idle();
    final path = images.filePathFor(url);
    expect(path, isNotNull);
    await images.evict(url);
    expect(images.filePathFor(url), isNull);
    expect(File(path!).existsSync(), isFalse);
  });
}
