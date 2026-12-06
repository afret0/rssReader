import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/feed_fetcher.dart';
import 'package:rss_reader/data/feed_parser.dart';

const feedBody = '''
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>中文源</title>
<item><title>文章一</title><link>https://e.com/1</link><guid>g1</guid>
<pubDate>Sat, 05 Dec 2026 10:00:00 +0800</pubDate><description>正文</description></item>
</channel></rss>
''';

const noDateBody = '''
<rss version="2.0"><channel><title>t</title>
<item><title>n</title><guid>nd</guid></item></channel></rss>
''';

void main() {
  late AppDb db;

  setUp(() async {
    db = AppDb(NativeDatabase.memory());
    await db.insertFeed(FeedsCompanion.insert(
      id: 'f1',
      url: 'https://e.com/feed.xml',
      createAt: 1,
    ));
  });
  tearDown(() async => db.close());

  FeedFetcher fetcherWith(
      Future<http.Response> Function(http.Request) handler) {
    return FeedFetcher(db, client: MockClient(handler));
  }

  test('refresh inserts items, decodes utf8 without charset, saves etag',
      () async {
    final fetcher = fetcherWith((req) async => http.Response.bytes(
          utf8.encode(feedBody),
          200,
          headers: {'content-type': 'application/xml', 'etag': 'W/"abc"'},
        ));
    final feed = (await db.feedById('f1'))!;
    final outcome = await fetcher.refreshFeed(feed);
    expect(outcome.newCount, 1);
    expect(outcome.error, isNull);
    final updated = (await db.feedById('f1'))!;
    expect(updated.title, '中文源');
    expect(updated.etag, 'W/"abc"');
    final page = await db.articlesPage();
    expect(page.single.article.title, '文章一');
    expect(page.single.article.plainLower, contains('正文'));
  });

  test('second refresh adds nothing and keeps read state', () async {
    final fetcher = fetcherWith(
        (req) async => http.Response.bytes(utf8.encode(feedBody), 200));
    await fetcher.refreshFeed((await db.feedById('f1'))!);
    final id = (await db.articlesPage()).single.article.id;
    await db.setRead(id, true);
    final outcome = await fetcher.refreshFeed((await db.feedById('f1'))!);
    expect(outcome.newCount, 0);
    final page = await db.articlesPage();
    expect(page.single.article.id, id);
    expect(page.single.article.isRead, isTrue);
  });

  test('304 skips parse and clears error', () async {
    await db.patchFeed(
        'f1',
        const FeedsCompanion(
            etag: Value('e1'), lastError: Value('HTTP 500')));
    final fetcher = fetcherWith((req) async {
      expect(req.headers['If-None-Match'], 'e1');
      return http.Response('', 304);
    });
    final outcome = await fetcher.refreshFeed((await db.feedById('f1'))!);
    expect(outcome.newCount, 0);
    expect(outcome.error, isNull);
    expect((await db.feedById('f1'))!.lastError, isNull);
  });

  test('http error and invalid body produce english errors', () async {
    final failing = fetcherWith((req) async => http.Response('nope', 500));
    final o1 = await failing.refreshFeed((await db.feedById('f1'))!);
    expect(o1.error, 'HTTP 500');
    expect((await db.feedById('f1'))!.lastError, 'HTTP 500');
    final garbage =
        fetcherWith((req) async => http.Response('<html></html>', 200));
    final o2 = await garbage.refreshFeed((await db.feedById('f1'))!);
    expect(o2.error, 'not a valid RSS/Atom feed');
  });

  test('missing pubDate falls back to fetchedAt', () async {
    final fetcher = fetcherWith(
        (req) async => http.Response.bytes(utf8.encode(noDateBody), 200));
    await fetcher.refreshFeed((await db.feedById('f1'))!);
    final a = (await db.articlesPage()).single.article;
    expect(a.publishedAt, a.fetchedAt);
  });

  test('refreshAll cleans expired unread articles', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'old',
        feedId: 'f1',
        guid: 'old-guid',
        title: 'old',
        publishedAt: 1,
        fetchedAt: now - 91 * 24 * 3600 * 1000,
      ),
    ]);
    final fetcher = fetcherWith(
        (req) async => http.Response.bytes(utf8.encode(feedBody), 200));
    final summary = await fetcher.refreshAll();
    expect(summary.totalNew, 1);
    expect(summary.failedFeeds, 0);
    expect(summary.cleanedArticles, 1);
    final ids = (await db.articlesPage()).map((e) => e.article.id).toSet();
    expect(ids.contains('old'), isFalse);
  });

  test('normalizeFeedUrl adds scheme and rejects bad input', () {
    expect(FeedFetcher.normalizeFeedUrl('e.com/feed'), 'https://e.com/feed');
    expect(FeedFetcher.normalizeFeedUrl(' http://e.com/x '),
        'http://e.com/x');
    expect(() => FeedFetcher.normalizeFeedUrl(''),
        throwsA(isA<FeedFormatException>()));
    expect(() => FeedFetcher.normalizeFeedUrl('ftp://e.com/x'),
        throwsA(isA<FeedFormatException>()));
  });
}