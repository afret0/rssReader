import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/feed_manage_page.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_widgets.dart';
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

Future<void> ready(AppStore store) async {
  await store.init();
  store.minifluxBaseUrl = 'http://fake';
  store.minifluxUsername = 'u';
  store.minifluxPassword = 'p';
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

  testWidgets(
      'reader author name opens manage page focused; delete syncs server',
      (tester) async {
    final (db, server, store) = fresh();
    await ready(store);
    for (var i = 0; i < 40; i++) {
      server.addFeed(url: 'https://e.com/f$i', title: '源$i');
    }
    final fid = server.addFeed(url: 'https://e.com/target', title: '目标源');
    final eid = server.addEntry(feedId: fid, title: '文', author: '作者甲');
    await store.refreshAll(manual: true);
    await store.openArticle('mf-$eid');

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Scaffold(body: ReaderPane(store: store)),
    ));
    await tester.pump();

    final name = find.byKey(const ValueKey('reader-feed-name'));
    expect(name, findsOneWidget);
    await tester.tap(name);
    await tester.pumpAndSettle();

    expect(find.byType(FeedManagePage), findsOneWidget);
    final rowFinder = find.byKey(ValueKey('feed-manage-mf-$fid'));
    expect(rowFinder, findsOneWidget);
    final rowRect = tester.getRect(rowFinder);
    expect(rowRect.top, greaterThanOrEqualTo(0));
    expect(rowRect.bottom, lessThanOrEqualTo(600));
    final scrollable = tester.state<ScrollableState>(find
        .descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        )
        .first);
    expect(scrollable.position.pixels, greaterThan(0));
    BoxDecoration rowBox(Finder row) => tester.widget<Container>(find
        .descendant(
          of: row,
          matching: find.byType(Container, skipOffstage: false),
          skipOffstage: false,
        )
        .first).decoration! as BoxDecoration;
    expect(rowBox(rowFinder).border, isNotNull);
    expect(
        rowBox(find.byKey(const ValueKey('feed-manage-mf-100'),
            skipOffstage: false)).border,
        isNull);

    await tester.tap(find.descendant(
      of: rowFinder,
      matching: find.byIcon(Icons.delete_outline),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(server.feeds.containsKey(fid), isFalse);
    expect(await db.feedById('mf-$fid'), isNull);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('reader meta name hand cursor, hover tint and center alignment',
      (tester) async {
    final (db, server, store) = fresh();
    await ready(store);
    final fid = server.addFeed(url: 'https://e.com/feed', title: '源');
    final published = DateTime(2026, 12, 6, 18).millisecondsSinceEpoch;
    final eid = server.addEntry(
      feedId: fid,
      title: '文',
      author: '作者甲',
      publishedAtMs: published,
    );
    await store.refreshAll(manual: true);
    await store.openArticle('mf-$eid');

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Scaffold(body: ReaderPane(store: store)),
    ));
    await tester.pump();

    final name = find.byKey(const ValueKey('reader-feed-name'));
    expect(tester.widget<MouseRegion>(name).cursor, SystemMouseCursors.click);

    final dateCenter = tester.getCenter(find.text(fullTime(published))).dy;
    final nameCenter = tester.getCenter(find.text('作者甲')).dy;
    expect((dateCenter - nameCenter).abs(), lessThan(1.0));

    final t = RssTokens.dark();
    TextStyle nameStyle() => tester.widget<Text>(find.text('作者甲')).style!;
    expect(nameStyle().color, t.inkFaint);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await mouse.moveTo(tester.getCenter(name));
    await tester.pump();
    expect(nameStyle().color, t.accentText);
    await mouse.moveTo(const Offset(5, 5));
    await tester.pump();
    expect(nameStyle().color, t.inkFaint);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('reader meta without author falls back to feed title',
      (tester) async {
    final (db, server, store) = fresh();
    await ready(store);
    final fid = server.addFeed(url: 'https://e.com/feed', title: '无作者源');
    final eid = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);
    await store.openArticle('mf-$eid');

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Scaffold(body: ReaderPane(store: store)),
    ));
    await tester.pump();

    final name = find.byKey(const ValueKey('reader-feed-name'));
    expect(name, findsOneWidget);
    expect(find.text(' · '), findsOneWidget);
    expect(
      tester.widget<Text>(find.descendant(of: name, matching: find.byType(Text)))
          .data,
      '无作者源',
    );

    await tester.tap(name);
    await tester.pumpAndSettle();
    expect(find.byType(FeedManagePage), findsOneWidget);
    expect(
      tester.widget<FeedManagePage>(find.byType(FeedManagePage)).focusFeedId,
      'mf-$fid',
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('reader meta fallback uses feed url when title empty',
      (tester) async {
    final (db, server, store) = fresh();
    await ready(store);
    final fid = server.addFeed(url: 'https://e.com/feed', title: '');
    final eid = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);
    await store.openArticle('mf-$eid');

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Scaffold(body: ReaderPane(store: store)),
    ));
    await tester.pump();

    final name = find.byKey(const ValueKey('reader-feed-name'));
    expect(name, findsOneWidget);
    expect(
      tester.widget<Text>(find.descendant(of: name, matching: find.byType(Text)))
          .data,
      'https://e.com/feed',
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('manage page search filters by title and url; esc clears first',
      (tester) async {
    final (db, server, store) = fresh();
    await ready(store);
    final bilibili = server.addFeed(
      url: 'https://e.com/bilibili/299732210',
      title: 'TS镜圆- 的空间',
    );
    final twitter = server.addFeed(
      url: 'https://e.com/twitter/qiushuiyibing',
      title: 'Twitter @秋水逸冰',
    );
    final other = server.addFeed(url: 'https://e.com/misc', title: '其他源');
    await store.refreshAll(manual: true);

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => FeedManagePage(store: store),
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('共 3 个'), findsOneWidget);

    final searchField = find.descendant(
      of: find.byType(FeedManagePage),
      matching: find.byType(TextField),
    );
    await tester.enterText(searchField, 'bilibili');
    await tester.pump();

    expect(find.text('命中 1 / 共 3 个'), findsOneWidget);
    expect(find.byKey(ValueKey('feed-manage-mf-$bilibili')), findsOneWidget);
    expect(find.byKey(ValueKey('feed-manage-mf-$twitter')), findsNothing);
    expect(find.byKey(ValueKey('feed-manage-mf-$other')), findsNothing);

    await tester.enterText(searchField, 'TWITTER');
    await tester.pump();
    expect(find.byKey(ValueKey('feed-manage-mf-$twitter')), findsOneWidget);
    expect(find.byKey(ValueKey('feed-manage-mf-$bilibili')), findsNothing);

    await tester.enterText(searchField, '无匹配');
    await tester.pump();
    expect(find.text('没有匹配的订阅'), findsOneWidget);
    expect(find.text('命中 0 / 共 3 个'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    expect(find.text('共 3 个'), findsOneWidget);
    expect(find.byKey(ValueKey('feed-manage-mf-$other')), findsOneWidget);

    await tester.enterText(searchField, '其他');
    await tester.pump();
    expect(find.byKey(ValueKey('feed-manage-mf-$other')), findsOneWidget);
    expect(find.byKey(ValueKey('feed-manage-mf-$twitter')), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text('共 3 个'), findsOneWidget);
    expect(tester.widget<TextField>(searchField).controller!.text, isEmpty);
    expect(find.byType(FeedManagePage), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(FeedManagePage), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('feed edit dialog saves a local blacklist blocking new articles',
      (tester) async {
    final (db, server, store) = fresh();
    await ready(store);
    final fid = server.addFeed(url: 'https://e.com/feed', title: '源');
    await store.refreshAll(manual: true);

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: FeedManagePage(store: store),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, '标题关键字黑名单（一行一个，仅本机）'),
      '广告\n推广',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(store.feedKeywords(fid), ['广告', '推广']);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterFeedKeywordsKey))!),
      {'$fid': ['广告', '推广']},
    );

    final blockedId = server.addEntry(feedId: fid, title: '广告投放说明');
    final keptId = server.addEntry(feedId: fid, title: '正常更新');
    await store.refreshAll(manual: true);
    await tester.pump();

    expect(await db.articleById('mf-$blockedId'), isNull);
    expect(await db.articleById('mf-$keptId'), isNotNull);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}
