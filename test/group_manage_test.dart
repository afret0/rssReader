import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/group_manage_page.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/sidebar.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/main.dart';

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

void config(AppStore store) {
  store.minifluxBaseUrl = 'http://fake';
  store.minifluxUsername = 'u';
  store.minifluxPassword = 'p';
}

Future<void> pumpSteps(WidgetTester tester, [int steps = 30]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> dragOnto(
  WidgetTester tester,
  Finder source,
  Finder target,
) async {
  final gesture = await tester.startGesture(tester.getCenter(source));
  await tester.pump(const Duration(milliseconds: 600));
  await gesture.moveTo(tester.getCenter(target));
  await tester.pump();
  await gesture.up();
  await pumpSteps(tester);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('reorderGroups persists locally and orders unknown groups after',
      () async {
    final (db, server, store) = fresh();
    server.addCategory('b');
    server.addCategory('c');
    server.addCategory('a');

    await store.reorderGroups(['c', 'a', 'b']);
    expect(store.orderGroupTitles(['a', 'b', 'c']), ['c', 'a', 'b']);
    expect(store.orderGroupTitles(['a', 'b', 'c', 'd']), ['c', 'a', 'b', 'd']);
    expect(
      await db.readSetting(AppStore.groupOrderKey),
      '["c","a","b"]',
    );

    await store.renameGroup('c', 'z');
    expect(store.groupOrder, ['z', 'a', 'b']);
    store.dispose();
    await db.close();
  });

  test('createGroup writes server and rejects duplicate before POST',
      () async {
    final (db, server, store) = fresh();
    await store.createGroup('新组');
    expect(server.categories.any((c) => c['title'] == '新组'), isTrue);

    server.requests.clear();
    await expectLater(
      store.createGroup('新组'),
      throwsA(predicate((e) => '$e'.contains('group already exists'))),
    );
    expect(
      server.requests.where((r) => r.method == 'POST'),
      isEmpty,
    );
    store.dispose();
    await db.close();
  });

  test('renameGroup renames empty server category without local feeds',
      () async {
    final (db, server, store) = fresh();
    final cid = server.addCategory('旧名');
    await store.renameGroup('旧名', '新名');
    expect(
      server.categories.firstWhere((c) => c['id'] == cid)['title'],
      '新名',
    );
    store.dispose();
    await db.close();
  });

  test('deleteGroup moves feeds first, deletes category, keeps entries',
      () async {
    final (db, server, store) = fresh();
    final twitter = server.addCategory('Twitter');
    final news = server.addCategory('news');
    final f1 = server.addFeed(url: 'https://e.com/1', categoryId: twitter);
    final f2 = server.addFeed(url: 'https://e.com/2', categoryId: twitter);
    server.addFeed(url: 'https://e.com/3', categoryId: news);
    server.addEntry(feedId: f1, title: '一');
    server.addEntry(feedId: f2, title: '二');
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope(ScopeKind.group, groupName: 'Twitter'));
    await store.reorderGroups(['Twitter', 'news']);
    await store.collapseGroup('Twitter');
    server.requests.clear();

    await store.deleteGroup('Twitter', moveTo: 'news');

    expect(server.categories.any((c) => c['id'] == twitter), isFalse);
    expect((server.feeds[f1]!['category'] as Map)['id'], news);
    expect((server.feeds[f2]!['category'] as Map)['id'], news);
    expect(server.entries.length, 2);
    final firstPut = server.requests
        .indexWhere((r) => r.method == 'PUT' && r.url.path == '/v1/feeds/$f1');
    final deleteAt = server.requests.indexWhere(
      (r) => r.method == 'DELETE' && r.url.path == '/v1/categories/$twitter',
    );
    expect(firstPut, greaterThanOrEqualTo(0));
    expect(deleteAt, greaterThan(firstPut));
    expect((await db.feedById('mf-$f1'))!.groupName, 'news');
    expect(store.scope.kind, ScopeKind.all);
    expect(store.groupOrder, ['news']);
    expect(store.collapsedGroups.contains('Twitter'), isFalse);
    store.dispose();
    await db.close();
  });

  test('deleteGroup empty group skips feed moves; same target rejected',
      () async {
    final (db, server, store) = fresh();
    server.addCategory('空组');
    await expectLater(
      store.deleteGroup('空组', moveTo: '空组'),
      throwsA(predicate((e) => '$e'.contains('same group'))),
    );
    expect(server.categories.any((c) => c['title'] == '空组'), isTrue);

    server.requests.clear();
    await store.deleteGroup('空组', moveTo: '');
    expect(server.categories.any((c) => c['title'] == '空组'), isFalse);
    expect(
      server.requests.where(
        (r) => r.method == 'PUT' && r.url.path.startsWith('/v1/feeds/'),
      ),
      isEmpty,
    );
    store.dispose();
    await db.close();
  });

  testWidgets('drag group handle reorders locally and survives restart',
      (tester) async {
    final (db, server, store) = fresh();
    server.addCategory('Twitter');
    server.addCategory('news');
    server.addCategory('youtube');
    await store.init();
    config(store);
    await store.refreshAll(manual: true);

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: GroupManagePage(store: store),
    ));
    await pumpSteps(tester);

    final handles = find.byIcon(Icons.drag_indicator);
    expect(handles, findsNWidgets(3));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('group-manage-header-Twitter'))).dy,
      lessThan(tester
          .getTopLeft(find.byKey(const ValueKey('group-manage-header-youtube')))
          .dy),
    );

    await dragOnto(
      tester,
      handles.at(2),
      find.byKey(const ValueKey('group-manage-header-Twitter')),
    );

    expect(store.groupOrder, ['youtube', 'Twitter', 'news']);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('group-manage-header-youtube'))).dy,
      lessThan(tester
          .getTopLeft(find.byKey(const ValueKey('group-manage-header-Twitter')))
          .dy),
    );
    expect(
      server.requests.where(
        (r) => r.method != 'GET' && r.url.path.startsWith('/v1/categories'),
      ),
      isEmpty,
    );

    final store2 = AppStore(db, httpClient: MockClient(server.handle));
    await store2.init();
    expect(store2.groupOrder, ['youtube', 'Twitter', 'news']);
    store2.dispose();
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('drag feed row onto other group writes server; self rejected',
      (tester) async {
    final (db, server, store) = fresh();
    final twitter = server.addCategory('Twitter');
    final news = server.addCategory('news');
    final fid = server.addFeed(
      url: 'https://e.com/1',
      title: '源一',
      categoryId: twitter,
    );
    await store.init();
    config(store);
    await store.refreshAll(manual: true);

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: GroupManagePage(store: store),
    ));
    await pumpSteps(tester);

    final rowFinder = find.byKey(ValueKey('group-manage-feed-mf-$fid'));
    expect(rowFinder, findsOneWidget);
    await dragOnto(
      tester,
      rowFinder,
      find.byKey(const ValueKey('group-manage-header-news')),
    );

    expect((server.feeds[fid]!['category'] as Map)['id'], news);
    expect((await db.feedById('mf-$fid'))!.groupName, 'news');
    expect(
      tester.getTopLeft(rowFinder).dy,
      greaterThan(tester
          .getTopLeft(find.byKey(const ValueKey('group-manage-header-news')))
          .dy),
    );

    server.requests.clear();
    await dragOnto(
      tester,
      rowFinder,
      find.byKey(const ValueKey('group-manage-header-news')),
    );
    expect(
      server.requests.where(
        (r) => r.method == 'PUT' && r.url.path == '/v1/feeds/$fid',
      ),
      isEmpty,
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('create dialog adds group; delete dialog moves feeds to 未分组',
      (tester) async {
    final (db, server, store) = fresh();
    final twitter = server.addCategory('Twitter');
    final fid = server.addFeed(
      url: 'https://e.com/1',
      title: '源一',
      categoryId: twitter,
    );
    server.addEntry(feedId: fid, title: '一');
    await store.init();
    config(store);
    await store.refreshAll(manual: true);

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: GroupManagePage(store: store),
    ));
    await pumpSteps(tester);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '新组');
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();
    await pumpSteps(tester);
    expect(
      find.byKey(const ValueKey('group-manage-header-新组')),
      findsOneWidget,
    );
    expect(server.categories.any((c) => c['title'] == '新组'), isTrue);

    await tester.tap(find.descendant(
      of: find.byKey(const ValueKey('group-manage-header-Twitter')),
      matching: find.byIcon(Icons.delete_outline),
    ));
    await tester.pumpAndSettle();
    expect(find.text('组内订阅移入'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await pumpSteps(tester);

    expect(server.categories.any((c) => c['id'] == twitter), isFalse);
    expect(server.feeds.containsKey(fid), isTrue);
    expect((server.feeds[fid]!['category'] as Map)['id'], 1);
    expect((await db.feedById('mf-$fid'))!.groupName, 'All');
    expect(
      find.byKey(const ValueKey('group-manage-header-Twitter')),
      findsNothing,
    );
    expect(
      tester.getTopLeft(find.byKey(ValueKey('group-manage-feed-mf-$fid'))).dy,
      greaterThan(
          tester.getTopLeft(find.byKey(const ValueKey('group-manage-header-'))).dy),
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('settings entry and sidebar group menu open the page',
      (tester) async {
    final (db, server, store) = fresh();
    final twitter = server.addCategory('Twitter');
    server.addFeed(url: 'https://e.com/1', categoryId: twitter);
    await store.init();
    config(store);
    await store.refreshAll(manual: true);

    var opened = false;
    final sidebarQuery = TextEditingController();
    final sidebarFocus = FocusNode();
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Scaffold(
        body: SizedBox(
          width: 260,
          child: SidebarPane(
            store: store,
            queryController: sidebarQuery,
            queryFocus: sidebarFocus,
            onAddFeed: () {},
            onOpenSettings: () {},
            onEditFeed: (_) {},
            onDeleteFeed: (_) {},
            onRenameGroup: (_) {},
            onManageGroups: () => opened = true,
          ),
        ),
      ),
    ));
    await pumpSteps(tester);

    await tester.tap(find.text('Twitter'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('分组管理'));
    await tester.pumpAndSettle();
    expect(opened, isTrue);

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(store.db)),
    ));
    await pumpSteps(tester);
    final entry = find.text('管理分组');
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(Scrollable),
          )
          .last,
    );
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(GroupManagePage), findsOneWidget);

    sidebarQuery.dispose();
    sidebarFocus.dispose();
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}