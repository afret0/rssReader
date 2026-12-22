import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart' hide Column;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/article_filter.dart';
import 'package:rss_reader/data/miniflux_client.dart';
import 'package:rss_reader/data/miniflux_puller.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/vertical_reader.dart';

import 'fake_miniflux_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDb db;
  late FakeMinifluxServer server;
  late MinifluxPuller puller;
  late MinifluxClient client;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    puller = MinifluxPuller(db);
    client = MinifluxClient(
      baseUrl: 'http://fake',
      username: 'u',
      password: 'p',
      client: MockClient(server.handle),
    );
  });
  tearDown(() async {
    await db.close();
  });

  test('keywords split on commas, full-width normalized, blanks dropped', () {
    expect(
      parseKeywords(' 广告 , 推广，AD,ad, ,'),
      ['广告', '推广', 'AD'],
    );
    expect(parseKeywords('广告\n推广'), ['广告', '推广']);
    expect(parseKeywords(' , ， '), isEmpty);
    expect(formatKeywords(['广告', '推广']), '广告, 推广');
  });

  test('filter hits global and per-feed keywords, case-insensitive', () {
    final filter = ArticleFilter(
      global: ['推广'],
      byFeed: {7: ['Sponsored']},
    );
    expect(filter.hit('这是推广文', 1), '推广');
    expect(filter.hit('SPONSORED post', 7), 'Sponsored');
    expect(filter.hit('Sponsored post', 8), isNull);
    expect(filter.hit('普通标题', 7), isNull);
    expect(ArticleFilter().isEmpty, isTrue);
  });

  test('malformed keyword settings decode to empty rules', () {
    expect(decodeKeywords('{bad'), isEmpty);
    expect(decodeKeywords('{"a":1}'), isEmpty);
    expect(decodeFeedKeywords('[]'), isEmpty);
    expect(decodeFeedKeywords('{bad'), isEmpty);
  });

  test('global keyword blocks new articles but still advances cursor',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final blockedId = server.addEntry(
      feedId: fid,
      title: '限时推广福利',
      changedAtMs: now - 1000,
    );
    server.addEntry(
      feedId: fid,
      title: '正常文章',
      changedAtMs: now - 100000,
    );
    await db.writeSetting(AppStore.filterKeywordsKey, jsonEncode(['推广']));

    final summary = await puller.pull(client);

    expect(summary.newArticles, 1);
    expect(await db.articleById('mf-$blockedId'), isNull);
    final rows = await db.articlesPage();
    expect(rows.single.article.title, '正常文章');
    expect(
      await db.readSetting(MinifluxPuller.cursorKey),
      '${now - 1000 - MinifluxPuller.boundSkewMs}',
    );

    final again = await puller.pull(client);
    expect(again.newArticles, 0);
    expect(await db.articleById('mf-$blockedId'), isNull);
  });

  test('per-feed keyword only blocks that feed', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = server.addFeed(url: 'https://e.com/a');
    final b = server.addFeed(url: 'https://e.com/b');
    final blockedId = server.addEntry(
      feedId: a,
      title: '广告合集',
      changedAtMs: now - 2000,
    );
    final keptId = server.addEntry(
      feedId: b,
      title: '广告合集',
      changedAtMs: now - 1000,
    );
    await db.writeSetting(
      AppStore.filterFeedKeywordsKey,
      jsonEncode({'$a': ['广告']}),
    );

    await puller.pull(client);

    expect(await db.articleById('mf-$blockedId'), isNull);
    expect((await db.articleById('mf-$keptId'))!.title, '广告合集');
  });

  test('mirrored article keeps updating when its title later matches',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      title: '正常标题',
      changedAtMs: now - 200000,
    );
    await puller.pull(client);
    await db.writeSetting(AppStore.filterKeywordsKey, jsonEncode(['推广']));
    server.entries[eid]!['title'] = '推广改版标题';
    server.entries[eid]!['changed_at'] = iso(now);

    final summary = await puller.pull(client);

    expect(summary.updatedArticles, 1);
    expect((await db.articleById('mf-$eid'))!.title, '推广改版标题');
  });

  test('starred new article is never blocked', () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      title: '推广但我收藏了',
      starred: true,
    );
    await db.writeSetting(AppStore.filterKeywordsKey, jsonEncode(['推广']));

    await puller.pull(client);

    final row = await db.articleById('mf-$eid');
    expect(row, isNotNull);
    expect(row!.starred, isTrue);
  });

  test('store setters persist rules and stamps that sync reads', () async {
    final store = AppStore(db, httpClient: MockClient(server.handle));
    final before = DateTime.now().millisecondsSinceEpoch;
    await store.setFilterKeywords(' 推广 , 广告，AD,ad');
    await store.setFeedKeywords(7, '恰饭, 恰饭');

    expect(store.filterKeywords, ['推广', '广告', 'AD']);
    expect(store.feedKeywords(7), ['恰饭']);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterKeywordsKey))!),
      ['推广', '广告', 'AD'],
    );
    expect(store.filterKeywordsAt, greaterThanOrEqualTo(before));
    expect(store.feedFilterKeywordsAt['7'], greaterThanOrEqualTo(before));
    final filter = await ArticleFilter.load(db);
    expect(filter.hit('恰饭视频', 7), '恰饭');
    expect(filter.hit('恰饭视频', 8), isNull);

    await store.setFeedKeywords(7, ' , ');
    expect(store.feedKeywords(7), isEmpty);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterFeedKeywordsKey))!),
      {'7': []},
    );
    expect((await ArticleFilter.load(db)).byFeed, isEmpty);
    store.dispose();
  });

  test('sweep deletes matching articles, starred ones are exempt', () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    final ad = server.addEntry(feedId: fid, title: '广告投放说明');
    final read = server.addEntry(
      feedId: fid,
      title: '推广软文',
      status: 'read',
    );
    final starred = server.addEntry(
      feedId: fid,
      title: '广告但我收藏了',
      starred: true,
    );
    final kept = server.addEntry(feedId: fid, title: '正常文章');
    await puller.pull(client);
    await db.writeSetting(AppStore.filterKeywordsKey, jsonEncode(['广告', '推广']));
    final store = AppStore(db, httpClient: MockClient(server.handle));
    store.selectedArticleId = 'mf-$ad';

    final removed = await store.sweepFilteredArticles();

    expect(removed, 2);
    expect(await db.articleById('mf-$ad'), isNull);
    expect(await db.articleById('mf-$read'), isNull);
    expect(await db.articleById('mf-$starred'), isNotNull);
    expect(await db.articleById('mf-$kept'), isNotNull);
    expect(store.selectedArticleId, isNull);
    expect(store.sweptArticleIds, {'mf-$ad', 'mf-$read'});
    store.dispose();
  });

  test('sweep honors per-feed rules and skips other feeds', () async {
    final a = server.addFeed(url: 'https://e.com/a');
    final b = server.addFeed(url: 'https://e.com/b');
    final blocked = server.addEntry(feedId: a, title: '恰饭视频');
    final kept = server.addEntry(feedId: b, title: '恰饭视频');
    await puller.pull(client);
    await db.writeSetting(
      AppStore.filterFeedKeywordsKey,
      jsonEncode({'$a': ['恰饭']}),
    );
    final store = AppStore(db, httpClient: MockClient(server.handle));

    expect(await store.sweepFilteredArticles(), 1);
    expect(await db.articleById('mf-$blocked'), isNull);
    expect(await db.articleById('mf-$kept'), isNotNull);
    store.dispose();
  });

  test('editing the list sweeps the mirror asynchronously', () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    final ad = server.addEntry(feedId: fid, title: '广告投放说明');
    server.addEntry(feedId: fid, title: '正常文章');
    await puller.pull(client);
    final store = AppStore(db, httpClient: MockClient(server.handle));

    await store.setFilterKeywords('广告');

    for (var i = 0; i < 200 && await db.articleById('mf-$ad') != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(await db.articleById('mf-$ad'), isNull);
    expect((await db.articlesPage()).single.article.title, '正常文章');
    store.dispose();
  });

  testWidgets('sweeping drops the filtered page from the open vertical reader', (
    tester,
  ) async {
    final pagerDb = AppDb(NativeDatabase.memory());
    final fid = server.addFeed(url: 'https://e.com/f');
    final ad = server.addEntry(
      feedId: fid,
      title: '广告投放说明',
      publishedAtMs: 3000,
    );
    final kept = server.addEntry(
      feedId: fid,
      title: '正常文章',
      publishedAtMs: 2000,
    );
    await MinifluxPuller(pagerDb).pull(client);
    final store = AppStore(pagerDb, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    await store.reloadArticles();

    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(pagerDb), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('正常文章', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);
    expect(store.selectedArticleId, 'mf-$kept');

    await store.setFilterKeywords('广告');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    final pages = find.byType(PageView);
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$ad')),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$kept')),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    expect(store.selectedArticleId, 'mf-$kept');
    expect(find.byType(VerticalReaderPage), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await pagerDb.close();
  });
}
