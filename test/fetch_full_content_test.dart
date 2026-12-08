import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/miniflux_client.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/theme.dart';

import 'fake_miniflux_server.dart';

const truncatedHtml = '<p>TL;DR 摘要</p><p><a href="https://e.com/x">查看全文</a></p>';
const fullHtml = '<p>完整正文第一段</p><p>完整正文第二段</p>';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('取全文写回服务器与镜像，同状态重写抬 changed_at 供增量同步', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f', title: '少数派');
    final eid = server.addEntry(
      feedId: fid,
      title: '本周看什么',
      content: truncatedHtml,
      status: 'read',
      publishedAtMs: now - 500000,
      changedAtMs: now - 100000,
      createdAtMs: now - 400000,
    );
    server.fullContent[eid] = fullHtml;
    await store.refreshAll(manual: true);
    await store.openArticle('mf-$eid');
    expect(store.items.single.article.plainLower, contains('查看全文'));

    await store.fetchFullContent('mf-$eid');

    final row = (await db.articleById('mf-$eid'))!;
    expect(row.contentHtml, fullHtml);
    expect(row.plainLower, contains('完整正文第一段'));
    expect(row.plainLower.contains('查看全文'), false);
    expect(row.isRead, true);
    expect(row.changedAt, greaterThan(now - 100000));
    expect(store.selected!.article.contentHtml, fullHtml);
    expect(store.items.single.article.contentHtml, fullHtml);
    expect(server.entries[eid]!['content'], fullHtml);
    expect(server.entries[eid]!['status'], 'read');
    final fetchReq = server.requests.firstWhere(
      (r) => r.url.path == '/v1/entries/$eid/fetch-content',
    );
    expect(fetchReq.url.queryParameters['update_content'], 'true');
    final statusRewrite = server.requests.where(
      (r) => r.method == 'PUT' && r.url.path == '/v1/entries',
    );
    expect(statusRewrite, isNotEmpty);

    await db.writeSetting('miniflux.cursorMs', '${now - 100000 - 60000}');
    final summary = await store.refreshAll(manual: true);
    expect(summary!.updatedArticles, greaterThanOrEqualTo(1));
    expect((await db.articleById('mf-$eid'))!.contentHtml, fullHtml);

    store.dispose();
    await db.close();
  });

  test('取全文失败抛错且镜像不变', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      title: '文',
      content: truncatedHtml,
    );
    server.fullContent[eid] = fullHtml;
    await store.refreshAll(manual: true);
    server.failStatus = 500;
    server.failPathPrefix = '/v1/entries/';

    await expectLater(
      store.fetchFullContent('mf-$eid'),
      throwsA(isA<MinifluxException>()),
    );
    expect((await db.articleById('mf-$eid'))!.contentHtml, truncatedHtml);
    expect(server.entries[eid]!['content'], truncatedHtml);

    store.dispose();
    await db.close();
  });

  test('取全文保留收藏状态与 starredAt 计时', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      title: '文',
      content: truncatedHtml,
      starred: true,
    );
    server.fullContent[eid] = fullHtml;
    await store.refreshAll(manual: true);
    final before = (await db.articleById('mf-$eid'))!;
    expect(before.starred, true);
    expect(before.starredAt, greaterThan(0));

    await store.fetchFullContent('mf-$eid');

    final after = (await db.articleById('mf-$eid'))!;
    expect(after.contentHtml, fullHtml);
    expect(after.starred, true);
    expect(after.starredAt, before.starredAt);

    store.dispose();
    await db.close();
  });

  test('取全文重写以服务器已读为准，本地未读不覆盖别家已读', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(feedId: fid, content: truncatedHtml);
    server.fullContent[eid] = fullHtml;
    await store.refreshAll(manual: true);
    expect((await db.articleById('mf-$eid'))!.isRead, false);
    server.entries[eid]!['status'] = 'read';

    await store.fetchFullContent('mf-$eid');

    expect(server.entries[eid]!['status'], 'read');
    final row = (await db.articleById('mf-$eid'))!;
    expect(row.contentHtml, fullHtml);
    expect(row.isRead, true);
    final rewrite = server.requests.lastWhere(
      (r) => r.method == 'PUT' && r.url.path == '/v1/entries',
    );
    expect(jsonDecode(rewrite.body), {
      'entry_ids': [eid],
      'status': 'read',
    });

    store.dispose();
    await db.close();
  });

  testWidgets('仅疑似摘要显示取全文按钮，点击后全文替换且按钮消失', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final fid = server.addFeed(url: 'https://e.com/f', title: '少数派');
    final truncatedId = server.addEntry(
      feedId: fid,
      title: '摘要文',
      content: truncatedHtml,
    );
    final fullId = server.addEntry(
      feedId: fid,
      title: '全文文',
      content: fullHtml,
    );
    server.fullContent[truncatedId] = fullHtml;
    server.fetchContentDelay = const Duration(milliseconds: 200);
    await store.refreshAll(manual: true);
    await store.openArticle('mf-$truncatedId');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byIcon(Icons.article_outlined), findsOneWidget);
    await tester.tap(find.byIcon(Icons.article_outlined));
    await tester.pump();
    expect(find.byIcon(Icons.article_outlined), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 200));
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      if (find.textContaining('完整正文第一段').evaluate().isNotEmpty) break;
    }
    expect(find.textContaining('完整正文第一段'), findsOneWidget);
    expect(find.textContaining('查看全文'), findsNothing);
    expect(find.byIcon(Icons.article_outlined), findsNothing);
    expect(find.text('已获取全文'), findsOneWidget);

    await store.openArticle('mf-$fullId');
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byIcon(Icons.article_outlined), findsNothing);
    expect(find.textContaining('完整正文第一段'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}