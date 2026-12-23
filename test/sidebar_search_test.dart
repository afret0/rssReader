import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/article_list.dart';
import 'package:rss_reader/ui/sidebar.dart';

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  return store;
}

Future<void> _seed(AppStore store) async {
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f1',
      serverId: Value(1),
      url: 'https://weibo.com/u/1',
      title: const Value('郭德纲'),
      groupName: const Value('德云社'),
      createAt: 1,
    ),
  );
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f2',
      serverId: Value(2),
      url: 'https://weibo.com/u/2',
      title: const Value('于谦'),
      groupName: const Value('德云社'),
      createAt: 1,
    ),
  );
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f3',
      serverId: Value(3),
      url: 'https://feeds.bbci.co.uk/news/rss.xml',
      title: const Value('BBC News'),
      groupName: const Value('news'),
      createAt: 1,
    ),
  );
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f4',
      serverId: Value(4),
      url: 'https://www.appinn.com/feed/',
      title: const Value('小众软件'),
      createAt: 1,
    ),
  );
}

Finder get _sidebarField => find.byKey(const Key('sidebar-search'));

Finder get _listField => find.descendant(
  of: find.byType(ArticleListPane),
  matching: find.byType(TextField),
);

void main() {
  testWidgets('sidebar search filters feeds by title, url and group', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store);
    await store.collapseGroup('news');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.text('BBC News'), findsNothing);
    expect(find.text('小众软件'), findsOneWidget);

    await tester.enterText(_sidebarField, '德纲');
    await tester.pump();
    expect(find.text('郭德纲'), findsOneWidget);
    expect(find.text('于谦'), findsNothing);
    expect(find.text('小众软件'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SidebarPane),
        matching: find.text('全部文章'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(SidebarPane),
        matching: find.text('德云社'),
      ),
      findsOneWidget,
    );
    expect(find.text('命中 1 / 共 4'), findsOneWidget);

    await tester.enterText(_sidebarField, 'bbc');
    await tester.pump();
    expect(find.text('BBC News'), findsOneWidget);
    expect(find.text('郭德纲'), findsNothing);

    await tester.enterText(_sidebarField, 'appinn');
    await tester.pump();
    expect(find.text('小众软件'), findsOneWidget);
    expect(find.text('未分组'), findsOneWidget);
    expect(find.text('命中 1 / 共 4'), findsOneWidget);

    await tester.enterText(_sidebarField, '德云');
    await tester.pump();
    expect(find.text('郭德纲'), findsOneWidget);
    expect(find.text('于谦'), findsOneWidget);
    expect(find.text('命中 2 / 共 4'), findsOneWidget);

    await tester.enterText(_sidebarField, 'zzz');
    await tester.pump();
    expect(find.byKey(const Key('sidebar-search-empty')), findsOneWidget);
    expect(find.text('郭德纲'), findsNothing);

    await tester.tap(
      find.descendant(
        of: _sidebarField,
        matching: find.byIcon(Icons.close),
      ),
    );
    await tester.pump();
    expect(find.text('于谦'), findsOneWidget);
    expect(find.text('小众软件'), findsOneWidget);
    expect(find.text('BBC News'), findsNothing);
    expect(find.byKey(const Key('sidebar-search-count')), findsNothing);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('sidebar search is independent and Esc clears it first', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    await tester.enterText(_listField, 'hello');
    await tester.pump(const Duration(milliseconds: 300));
    expect(store.query, 'hello');
    await tester.enterText(_sidebarField, '德纲');
    await tester.pump();
    expect(find.text('郭德纲'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(tester.widget<TextField>(_sidebarField).controller!.text, '');
    expect(store.query, 'hello');
    expect(tester.widget<TextField>(_listField).controller!.text, 'hello');
    expect(find.text('于谦'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(store.query, '');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('narrow drawer carries the sidebar search', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(_sidebarField, findsNothing);
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_sidebarField, findsOneWidget);
    await tester.enterText(_sidebarField, '德纲');
    await tester.pump();
    expect(find.text('郭德纲'), findsOneWidget);
    expect(find.text('于谦'), findsNothing);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });
}