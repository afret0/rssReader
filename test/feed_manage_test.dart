import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/feed_manage_page.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';

import 'fake_miniflux_server.dart';

typedef Fixture = (AppDb, FakeMinifluxServer, AppStore);

Fixture fresh() {
  final db = AppDb(NativeDatabase.memory());
  final server = FakeMinifluxServer();
  final store = AppStore(db, httpClient: MockClient(server.handle));
  store.minifluxBaseUrl = 'http://fake';
  store.minifluxUsername = 'u';
  store.minifluxPassword = 'p';
  return (db, server, store);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('editFeed url change writes server and keeps mirrored articles',
      () async {
    final (db, server, store) = fresh();
    final fid = server.addFeed(url: 'https://e.com/feed', title: '源');
    server.addEntry(feedId: fid, title: '一', status: 'read');
    await store.refreshAll(manual: true);

    await store.editFeed('mf-$fid', url: 'https://e.com/feed?limit=50');

    expect(
      server.feeds[fid]!['feed_url'],
      'https://e.com/feed?limit=50',
    );
    final put = server.requests.lastWhere(
      (r) => r.method == 'PUT' && r.url.path == '/v1/feeds/$fid',
    );
    final body = jsonDecode(put.body) as Map<String, dynamic>;
    expect(body['feed_url'], 'https://e.com/feed?limit=50');
    expect(body.containsKey('title'), isFalse);
    final row = (await db.feedById('mf-$fid'))!;
    expect(row.url, 'https://e.com/feed?limit=50');
    final page = await db.articlesPage();
    expect(page.single.article.isRead, isTrue);
    store.dispose();
    await db.close();
  });

  test('editFeed to an already subscribed url is rejected before server',
      () async {
    final (db, server, store) = fresh();
    final f1 = server.addFeed(url: 'https://e.com/feed');
    server.addFeed(url: 'https://e.com/other');
    await store.refreshAll(manual: true);
    server.requests.clear();

    await expectLater(
      store.editFeed('mf-$f1', url: 'https://e.com/other'),
      throwsA(predicate((e) => '$e'.contains('feed already subscribed'))),
    );
    expect(server.requests, isEmpty);
    expect((await db.feedById('mf-$f1'))!.url, 'https://e.com/feed');
    store.dispose();
    await db.close();
  });

  test('editFeed title and group write server feed and category', () async {
    final (db, server, store) = fresh();
    final fid = server.addFeed(url: 'https://e.com/feed', title: '旧名');
    await store.refreshAll(manual: true);

    await store.editFeed('mf-$fid', title: '新名', groupName: '新组');

    expect(server.feeds[fid]!['title'], '新名');
    expect((server.feeds[fid]!['category'] as Map)['title'], '新组');
    final row = (await db.feedById('mf-$fid'))!;
    expect(row.title, '新名');
    expect(row.groupName, '新组');
    store.dispose();
    await db.close();
  });

  test('addFeed creates missing category and mirrors the new feed', () async {
    final (db, server, store) = fresh();
    final feed = await store.addFeed('https://e.com/new', groupName: '新组');

    expect(feed.url, 'https://e.com/new');
    expect(feed.groupName, '新组');
    final categoryPost = server.requests.firstWhere(
      (r) => r.method == 'POST' && r.url.path == '/v1/categories',
    );
    expect(jsonDecode(categoryPost.body)['title'], '新组');
    expect(server.feeds.values.any((f) => f['feed_url'] == 'https://e.com/new'),
        isTrue);
    store.dispose();
    await db.close();
  });

  test('addFeed duplicate url is rejected before server', () async {
    final (db, server, store) = fresh();
    server.addFeed(url: 'https://e.com/feed');
    await store.refreshAll(manual: true);
    server.requests.clear();

    await expectLater(
      store.addFeed('https://e.com/feed'),
      throwsA(predicate((e) => '$e'.contains('feed already subscribed'))),
    );
    expect(server.requests, isEmpty);
    store.dispose();
    await db.close();
  });

  test('removeFeed deletes on server; 404 falls back to local-only',
      () async {
    final (db, server, store) = fresh();
    final fid = server.addFeed(url: 'https://e.com/feed');
    server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);

    await store.removeFeed('mf-$fid');
    expect(server.feeds, isEmpty);
    expect(await db.feedById('mf-$fid'), isNull);
    expect(await db.articlesPage(), isEmpty);

    final gone = server.addFeed(url: 'https://e.com/gone');
    await store.refreshAll(manual: true);
    server.feeds.remove(gone);
    await store.removeFeed('mf-$gone');
    expect(await db.feedById('mf-$gone'), isNull);
    store.dispose();
    await db.close();
  });

  testWidgets('settings entry opens manage page and url save writes server',
      (tester) async {
    final (db, server, store) = fresh();
    final fid = server.addFeed(url: 'https://e.com/feed', title: '源');
    await db.insertFeed(FeedsCompanion.insert(
      id: 'mf-$fid',
      serverId: Value(fid),
      url: 'https://e.com/feed',
      title: const Value('源'),
      categoryId: const Value(1),
      createAt: 1,
    ));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(store.db)),
    ));
    await tester.pump();

    final manageButton = find.text('打开管理页');
    await tester.scrollUntilVisible(
      manageButton,
      200,
      scrollable: find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(manageButton);
    await tester.pumpAndSettle();

    expect(find.byType(FeedManagePage), findsOneWidget);
    expect(find.text('https://e.com/feed'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();

    final urlField = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    ).first;
    expect(tester.widget<TextField>(urlField).enabled, isNot(false));
    expect(tester.widget<TextField>(urlField).controller!.text,
        'https://e.com/feed');

    await tester.enterText(urlField, 'https://e.com/feed?limit=50');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(server.feeds[fid]!['feed_url'], 'https://e.com/feed?limit=50');
    expect((await db.feedById('mf-$fid'))!.url, 'https://e.com/feed?limit=50');
    expect(find.text('https://e.com/feed?limit=50'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('sidebar edit dialog keeps url read-only', (tester) async {
    final (db, server, store) = fresh();
    final fid = server.addFeed(url: 'https://e.com/feed', title: '源');
    await db.insertFeed(FeedsCompanion.insert(
      id: 'mf-$fid',
      serverId: Value(fid),
      url: 'https://e.com/feed',
      title: const Value('源'),
      createAt: 1,
    ));
    final feed = (await db.feedById('mf-$fid'))!;

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showFeedEditDialog(
                context,
                store: store,
                feed: feed,
                urlEditable: false,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    final urlField = tester.widget<TextField>(fields.first);
    expect(urlField.enabled, isFalse);
    expect(urlField.controller!.text, 'https://e.com/feed');
    final titleField = tester.widget<TextField>(fields.at(1));
    expect(titleField.enabled, isNot(false));
    expect(titleField.controller!.text, '源');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}
