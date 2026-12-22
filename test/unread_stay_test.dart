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
    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);

    await store.openArticle('mf-$b');
    await store.openArticle('mf-$c', markRead: false);
    await store.markRead('mf-$c');
    await store.refreshAll(manual: true);

    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);
    expect(
      store.items.where((e) => e.article.id == 'mf-$b').first.article.isRead,
      isTrue,
    );
    expect(store.selectedArticleId, 'mf-$c');
    expect(ids().indexOf('mf-$c'), 0);

    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);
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
    expect(ids(), ['mf-$b', 'mf-$a']);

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
    expect(ids(), ['mf-$b', 'mf-$a']);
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
    expect(ids(), ['mf-$b', 'mf-$a']);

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

  test('loadMore cursor is not hijacked by newer read-stay articles', () async {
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
    expect(store.items.first.article.title, 't450');
    await store.loadMore();
    await store.loadMore();
    expect(store.items.length, 450);
    expect(store.hasMore, isFalse);

    final newer = <int>[];
    for (var j = 1; j <= 200; j++) {
      newer.add(
        server.addEntry(
          feedId: fid,
          title: 'n$j',
          publishedAtMs: base + j * 60000,
        ),
      );
    }
    await store.refreshAll(manual: true);
    expect(store.hasMore, isTrue);
    expect(store.items.length, 600);
    expect(store.items.last.article.title, 'n150');

    final n200 = 'mf-${newer.last}';
    await store.openArticle(n200);
    await store.refreshAll(manual: true);
    expect(store.items.last.article.id, n200);
    expect(store.items.length, 601);

    await store.loadMore();
    expect(store.hasMore, isFalse);
    final titles = {for (final e in store.items) e.article.title};
    for (var j = 151; j <= 199; j++) {
      expect(titles.contains('n$j'), isTrue, reason: 'n$j skipped by cursor');
    }
    for (var i = 1; i <= 450; i++) {
      expect(titles.contains('t$i'), isTrue);
    }
    expect(store.items.length, 650);
    expect(ids().toSet().length, 650);
    final times = [for (final e in store.items) e.article.publishedAt];
    for (var i = 1; i < times.length; i++) {
      expect(times[i - 1] <= times[i], isTrue);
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

  test('read stay is capped and evicts the oldest read article', () async {
    final eids = [
      for (var i = 0; i < 6; i++)
        server.addEntry(
          feedId: fid,
          title: 't$i',
          publishedAtMs: base - i * 60000,
        ),
    ];
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    expect(store.unreadStayLimit, unreadStayDefaultLimit);

    for (var i = 0; i < 4; i++) {
      await store.openArticle('mf-${eids[i]}');
    }
    expect(has(eids[0]), isFalse);
    for (var i = 1; i < 6; i++) {
      expect(has(eids[i]), isTrue, reason: 't$i dropped');
    }
    expect(store.items.length, 5);

    await store.refreshAll(manual: true);
    expect(has(eids[0]), isFalse);
    expect(store.items.length, 5);
  });

  test('re-opening a kept article counts as the newest read', () async {
    final eids = [
      for (var i = 0; i < 5; i++)
        server.addEntry(
          feedId: fid,
          title: 't$i',
          publishedAtMs: base - i * 60000,
        ),
    ];
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    for (var i = 0; i < 3; i++) {
      await store.openArticle('mf-${eids[i]}');
    }
    await store.openArticle('mf-${eids[0]}');
    await store.openArticle('mf-${eids[3]}');

    expect(has(eids[1]), isFalse);
    for (final i in [0, 2, 3, 4]) {
      expect(has(eids[i]), isTrue, reason: 't$i dropped');
    }
  });

  test('zero limit keeps only the article being read', () async {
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
    await store.setUnreadStayLimit(0);

    await store.openArticle('mf-$a');
    expect(ids(), ['mf-$c', 'mf-$b', 'mf-$a']);

    await store.openArticle('mf-$b');
    expect(ids(), ['mf-$c', 'mf-$b']);

    await store.refreshAll(manual: true);
    expect(ids(), ['mf-$c', 'mf-$b']);
  });

  test('the article being read is never evicted', () async {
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
    await store.setUnreadStayLimit(1);

    await store.openArticle('mf-$a');
    await store.markRead('mf-$b');

    expect(store.selectedArticleId, 'mf-$a');
    expect(ids(), ['mf-$c', 'mf-$a']);
  });

  test('setUnreadStayLimit clamps, persists and trims immediately', () async {
    final eids = [
      for (var i = 0; i < 5; i++)
        server.addEntry(
          feedId: fid,
          title: 't$i',
          publishedAtMs: base - i * 60000,
        ),
    ];
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.unread);
    for (var i = 0; i < 4; i++) {
      await store.openArticle('mf-${eids[i]}');
    }
    expect(store.items.length, 4);

    await store.setUnreadStayLimit(1);
    expect(ids(), ['mf-${eids[4]}', 'mf-${eids[3]}']);
    expect(await db.readSetting(AppStore.unreadStayLimitKey), '1');

    await store.setUnreadStayLimit(99);
    expect(store.unreadStayLimit, unreadStayMaxLimit);
    await store.setUnreadStayLimit(-5);
    expect(store.unreadStayLimit, unreadStayMinLimit);

    await db.writeSetting(AppStore.unreadStayLimitKey, 'abc');
    store.dispose();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    expect(store.unreadStayLimit, unreadStayDefaultLimit);
  });
}