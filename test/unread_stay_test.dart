import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';

import 'fake_miniflux_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDb db;
  late FakeMinifluxServer server;
  late AppStore store;
  late int fid;
  late int base;

  setUp(() async {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    fid = server.addFeed(url: 'https://e.com/a');
    base = DateTime.now().millisecondsSinceEpoch - 400 * 60000;
  });

  tearDown(() async {
    store.dispose();
    await db.close();
  });

  List<String> ids() => [for (final e in store.items) e.article.id];

  bool has(int eid) => ids().contains('mf-$eid');

  Future<void> until(bool Function() cond) async {
    for (var i = 0; i < 200 && !cond(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(cond(), isTrue);
  }

  test('read articles stay in unread list across refreshes', () async {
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
    expect(ids(), ['mf-$a', 'mf-$b', 'mf-$c']);

    await store.openArticle('mf-$b');
    await store.openArticle('mf-$c', markRead: false);
    await store.markRead('mf-$c');
    await store.refreshAll(manual: true);

    expect(ids(), ['mf-$a', 'mf-$b', 'mf-$c']);
    expect(
      store.items.where((e) => e.article.id == 'mf-$b').first.article.isRead,
      isTrue,
    );
    expect(store.selectedArticleId, 'mf-$c');
    expect(ids().indexOf('mf-$c'), 2);

    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$a', 'mf-$b', 'mf-$c']);
  });

  test('selected article survives refresh when read on another device', () async {
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b', markRead: false);

    server.entries[b]!['status'] = 'read';
    server.entries[b]!['changed_at'] =
        iso(DateTime.now().millisecondsSinceEpoch);
    await store.refreshAll(manual: true);

    expect(store.selectedArticleId, 'mf-$b');
    expect(has(a), isTrue);
    expect(has(b), isTrue);
    expect(
      store.items.where((e) => e.article.id == 'mf-$b').first.article.isRead,
      isTrue,
    );
  });

  test('cold start does not resurrect the read selected article', () async {
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$a', markRead: false);
    await store.openArticle('mf-$b');
    expect(ids(), ['mf-$a', 'mf-$b']);

    store.dispose();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';

    expect(store.scope.kind, ScopeKind.unread);
    expect(store.selectedArticleId, 'mf-$b');
    expect(ids(), ['mf-$a']);

    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$a']);

    await store.openArticle('mf-$b');
    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$a', 'mf-$b']);
  });

  test('restored selection read on another device drops after pull', () async {
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b', markRead: false);

    server.entries[b]!['status'] = 'read';
    server.entries[b]!['changed_at'] =
        iso(DateTime.now().millisecondsSinceEpoch);

    store.dispose();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';

    expect(store.selectedArticleId, 'mf-$b');

    await store.refreshAll(manual: true);
    await until(() => !has(b));
    expect(ids(), ['mf-$a']);
    expect(store.selectedArticleId, 'mf-$b');
  });

  test('re-clicking unread resets stay; leaving and re-entering clears it',
      () async {
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b');
    await store.openArticle('mf-$a');
    expect(ids(), ['mf-$a', 'mf-$b']);

    final backBefore = store.canGoBackScope;
    await store.setScope(ViewScope.unread);
    expect(ids(), ['mf-$a']);
    expect(store.canGoBackScope, backBefore);

    await store.setScope(ViewScope.all);
    await store.setScope(ViewScope.unread);
    expect(has(a), isFalse);
    expect(has(b), isFalse);
  });

  test('explicit toggleRead removes from unread list immediately', () async {
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b');

    await store.toggleRead('mf-$b');
    expect(has(b), isTrue);
    expect(
      store.items.where((e) => e.article.id == 'mf-$b').first.article.isRead,
      isFalse,
    );

    await store.toggleRead('mf-$b');
    expect(ids(), ['mf-$a']);
    expect(store.selectedArticleId, 'mf-$b');
  });

  test('markAllReadInScope empties unread list including selected', () async {
    final a = server.addEntry(feedId: fid, title: 'a', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'b',
      publishedAtMs: base - 60000,
    );
    server.addEntry(feedId: fid, title: 'c', publishedAtMs: base - 120000);
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b');

    final n = await store.markAllReadInScope();
    expect(n, 2);
    expect(store.items, isEmpty);
    expect(has(a), isFalse);
  });

  test('loadMore cursor is not hijacked by older read-stay articles', () async {
    for (var i = 1; i <= 450; i++) {
      server.addEntry(
        feedId: fid,
        title: 't$i',
        publishedAtMs: base - i * 60000,
      );
    }
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    expect(store.items.length, 200);
    await store.loadMore();
    await store.loadMore();
    expect(store.items.length, 450);
    expect(store.hasMore, isFalse);

    final t440 = store.items[439].article;
    expect(t440.title, 't440');
    await store.openArticle(t440.id);

    for (var j = 1; j <= 200; j++) {
      server.addEntry(
        feedId: fid,
        title: 'n$j',
        publishedAtMs: base + j * 60000,
      );
    }
    await store.refreshAll(manual: true);
    expect(store.hasMore, isTrue);
    expect(store.items.last.article.id, t440.id);
    expect(store.items.length, 601);

    await store.loadMore();
    expect(store.hasMore, isFalse);
    final titles = {for (final e in store.items) e.article.title};
    for (var i = 401; i <= 439; i++) {
      expect(titles.contains('t$i'), isTrue, reason: 't$i skipped by cursor');
    }
    for (var i = 441; i <= 450; i++) {
      expect(titles.contains('t$i'), isTrue);
    }
    expect(store.items.length, 650);
    expect(ids().toSet().length, 650);
    final times = [for (final e in store.items) e.article.publishedAt];
    for (var i = 1; i < times.length; i++) {
      expect(times[i - 1] >= times[i], isTrue);
    }
  });

  test('search filters read-stay articles and clearing restores them', () async {
    server.addEntry(feedId: fid, title: 'alpha one', publishedAtMs: base);
    final b = server.addEntry(
      feedId: fid,
      title: 'beta two',
      publishedAtMs: base - 60000,
    );
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    await store.openArticle('mf-$b');

    store.setQuery('alpha');
    await until(() => store.query == 'alpha' && !has(b));
    expect(store.items.single.article.title, 'alpha one');

    store.clearQuery();
    await until(() => has(b));
  });
}