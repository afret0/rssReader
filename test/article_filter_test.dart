import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/article_filter.dart';
import 'package:rss_reader/data/miniflux_client.dart';
import 'package:rss_reader/data/miniflux_puller.dart';
import 'package:rss_reader/state/app_store.dart';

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

  test('keyword lines are trimmed, blanks dropped, duplicates merged', () {
    expect(
      parseKeywordLines(' 广告 \n\n推广\r\nAD\nad\n'),
      ['广告', '推广', 'AD'],
    );
    expect(parseKeywordLines('   \n \n'), isEmpty);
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

  test('store setters persist rules that the puller filter reads', () async {
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.setFilterKeywords(' 推广 \n\n广告\nAD\nad');
    await store.setFeedKeywords(7, '恰饭\n\n恰饭');

    expect(store.filterKeywords, ['推广', '广告', 'AD']);
    expect(store.feedKeywords(7), ['恰饭']);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterKeywordsKey))!),
      ['推广', '广告', 'AD'],
    );
    final filter = await ArticleFilter.load(db);
    expect(filter.hit('恰饭视频', 7), '恰饭');
    expect(filter.hit('恰饭视频', 8), isNull);

    await store.setFeedKeywords(7, '  ');
    expect(store.feedKeywords(7), isEmpty);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterFeedKeywordsKey))!),
      isEmpty,
    );
    store.dispose();
  });
}