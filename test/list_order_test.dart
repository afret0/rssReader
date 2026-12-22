import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/article_list.dart';
import 'package:rss_reader/ui/theme.dart';

import 'fake_miniflux_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDb db;
  late FakeMinifluxServer server;
  late AppStore store;
  late int fid;
  late int base;

  Future<void> boot() async {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    fid = server.addFeed(url: 'https://e.com/a');
    base = DateTime.now().millisecondsSinceEpoch - 400 * 60000;
  }

  List<String> ids() => [for (final e in store.items) e.article.id];

  List<int> times() => [for (final e in store.items) e.article.publishedAt];

  test('article list defaults to oldest first and the toggle reverses it', () async {
    await boot();
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    final c = server.addEntry(
      feedId: fid,
      title: 'c',
      publishedAtMs: base - 120000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    expect(store.listAscending, isTrue);
    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);

    await store.setListAscending(false);
    expect(ids(), ['mf-$a', 'mf-$b', 'mf-$c']);
    expect(await db.readSetting(AppStore.listAscendingKey), 'false');

    await store.setListAscending(true);
    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);
    expect(await db.readSetting(AppStore.listAscendingKey), 'true');

    store.dispose();
    await db.close();
  });

  test('direction survives restart', () async {
    await boot();
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.setListAscending(false);
    expect(ids(), ['mf-$a', 'mf-$b']);

    store.dispose();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    expect(store.listAscending, isFalse);
    expect(ids(), ['mf-$a', 'mf-$b']);

    store.dispose();
    await db.close();
  });

  test('paging walks forward in time when ascending', () async {
    await boot();
    final seeded = <int>[];
    for (var i = 0; i < articlePageLength + 5; i++) {
      seeded.add(
        server.addEntry(
          feedId: fid,
          title: 't$i',
          publishedAtMs: base - i * 60000,
        ),
      );
    }
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    expect(store.items.length, articlePageLength);
    expect(store.hasMore, isTrue);
    expect(ids().first, 'mf-${seeded.last}');

    await store.loadMore();
    expect(ids().length, seeded.length);
    expect(ids().last, 'mf-${seeded.first}');
    final ordered = times();
    for (var i = 1; i < ordered.length; i++) {
      expect(ordered[i], greaterThan(ordered[i - 1]));
    }
    expect(store.hasMore, isFalse);

    await store.setListAscending(false);
    expect(ids().first, 'mf-${seeded.first}');
    expect(ids().last, 'mf-${seeded.last}');

    store.dispose();
    await db.close();
  });

  test('read articles staying in the unread list follow the direction', () async {
    await boot();
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    final c = server.addEntry(
      feedId: fid,
      title: 'c',
      publishedAtMs: base - 120000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b');
    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);

    await store.setListAscending(false);
    expect(ids(), ['mf-$a', 'mf-$b', 'mf-$c']);
    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$a', 'mf-$b', 'mf-$c']);

    store.dispose();
    await db.close();
  });

  test('feed scope shares the direction, history stays newest first', () async {
    await boot();
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope(ScopeKind.feed, feedId: 'mf-$fid'));
    expect(ids(), ['mf-$b', 'mf-$a']);
    await store.setListAscending(false);
    expect(ids(), ['mf-$a', 'mf-$b']);

    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$a');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await store.openArticle('mf-$b');
    await store.setScope(ViewScope.history);
    expect(ids(), ['mf-$b', 'mf-$a']);
    await store.setListAscending(true);
    expect(ids(), ['mf-$b', 'mf-$a']);

    store.dispose();
    await db.close();
  });

  testWidgets('sort button flips the list and hides in history', (tester) async {
    db = AppDb(NativeDatabase.memory());
    store = AppStore(db);
    await store.init();
    await db.insertFeed(
      FeedsCompanion.insert(
        id: 'f1',
        url: 'https://f.example/feed',
        title: const Value('F'),
        createAt: 1,
      ),
    );
    await db.insertArticlesBatch([
      for (var i = 0; i < 3; i++)
        ArticlesCompanion.insert(
          id: 'mf-$i',
          feedId: 'f1',
          title: 'T$i',
          contentHtml: const Value('<p>body</p>'),
          publishedAt: 100000 - i,
          fetchedAt: 1,
        ),
    ]);
    await store.setScope(ViewScope.unread);
    final query = TextEditingController();
    final focus = FocusNode();
    final scroll = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: store,
            builder: (_, _) => ArticleListPane(
              store: store,
              queryController: query,
              queryFocus: focus,
              scrollController: scroll,
              onOpen: (id) => unawaited(store.openArticle(id)),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(ids(), ['mf-2', 'mf-1', 'mf-0']);
    expect(find.byKey(const Key('article-list-sort')), findsOneWidget);
    expect(find.byIcon(Icons.arrow_upward), findsOneWidget);

    await tester.tap(find.byKey(const Key('article-list-sort')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(store.listAscending, isFalse);
    expect(ids(), ['mf-0', 'mf-1', 'mf-2']);
    expect(find.byIcon(Icons.arrow_downward), findsOneWidget);

    await store.setScope(ViewScope.history);
    await tester.pump();
    expect(find.byKey(const Key('article-list-sort')), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
    query.dispose();
    focus.dispose();
    scroll.dispose();
  });
}