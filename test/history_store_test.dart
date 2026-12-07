import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/sync_client.dart';
import 'package:rss_reader/state/app_store.dart';

import 'fake_miniflux_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<AppStore> newStore({FakeMinifluxServer? server}) async {
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(AppStore.minifluxBaseUrlKey, 'http://127.0.0.1:1');
    final store = server == null
        ? AppStore(db)
        : AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    if (server != null) {
      store.minifluxBaseUrl = 'http://127.0.0.1:1';
      store.minifluxUsername = 'u';
      store.minifluxPassword = 'p';
    }
    return store;
  }

  Future<String> seedArticle(
    AppStore store, {
    String id = 'mf-11',
    String feedId = 'mf-9',
    String title = '文章标题',
    String link = 'https://e.com/a',
    String feedTitle = '来源A',
    int publishedAt = 1000,
  }) async {
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: feedId,
        serverId: Value(int.parse(feedId.substring(3))),
        url: 'https://f.example/$feedId',
        title: Value(feedTitle),
        createAt: 1,
      ),
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: id,
        feedId: feedId,
        title: title,
        link: Value(link),
        contentHtml: const Value('<p>正文内容</p>'),
        plain: const Value('正文内容'),
        plainLower: const Value('正文内容'),
        publishedAt: publishedAt,
        fetchedAt: publishedAt,
      ),
    ]);
    await store.reloadArticles();
    return id;
  }

  test('openArticle records one history row even without markRead', () async {
    final store = await newStore();
    await seedArticle(store);
    await store.openArticle('mf-11', markRead: false);
    await store.openArticle('mf-11', markRead: false);
    final row = (await store.db.historyById('mf-11'))!;
    expect(row.title, '文章标题');
    expect(row.feedTitle, '来源A');
    expect(row.link, 'https://e.com/a');
    expect(row.plainLower, contains('文章标题'));
    expect(row.plainLower, contains('正文内容'));
    expect((await store.db.articleById('mf-11'))!.isRead, isFalse);
    expect(await store.db.historyPage(), hasLength(1));
    await store.openArticle('mf-11');
    expect((await store.db.articleById('mf-11'))!.isRead, isTrue);
    expect(await store.db.historyPage(), hasLength(1));
    store.dispose();
    await store.db.close();
  });

  test('history scope orders by viewedAt and restores after reopen',
      () async {
    final store = await newStore();
    await seedArticle(store, id: 'mf-11', title: '早看', publishedAt: 9000);
    await seedArticle(
      store,
      id: 'mf-12',
      feedId: 'mf-10',
      title: '晚看',
      link: 'https://e.com/b',
      publishedAt: 1000,
    );
    await store.openArticle('mf-11', markRead: false);
    await store.db.mergeHistory([
      HistoryMerge(
        articleId: 'mf-12',
        feedId: 'mf-10',
        title: '晚看',
        link: 'https://e.com/b',
        feedTitle: '来源A',
        plainLower: '晚看',
        viewedAt: DateTime.now().millisecondsSinceEpoch + 1000,
      ),
    ]);
    await store.setScope(ViewScope.history);
    expect(store.scopeTitle(), '浏览记录');
    expect(store.unreadInScope(ViewScope.history), 0);
    expect(
      store.items.map((e) => e.article.id).toList(),
      ['mf-12', 'mf-11'],
    );
    expect(store.historyViewedAt['mf-12'],
        greaterThan(store.historyViewedAt['mf-11']!));
    expect(store.historyOrphans, isEmpty);
    store.dispose();

    final reopened = AppStore(store.db);
    await reopened.init();
    expect(reopened.scope.kind, ScopeKind.history);
    expect(reopened.items.first.article.id, 'mf-12');
    reopened.dispose();
    await store.db.close();
  });

  test('retention setting persists and rejects out-of-range', () async {
    final store = await newStore();
    expect(store.historyRetentionDays, 30);
    await store.setHistoryRetentionDays(45);
    expect(
      await store.db.readSetting(AppDb.historyRetentionDaysKey),
      '45',
    );
    expect(() => store.setHistoryRetentionDays(0),
        throwsA(isA<SyncFeedException>()));
    expect(() => store.setHistoryRetentionDays(3651),
        throwsA(isA<SyncFeedException>()));
    expect(store.historyRetentionDays, 45);
    store.dispose();
    await store.db.close();
  });

  test('refreshAll cleans expired history locally when sync disabled',
      () async {
    final server = FakeMinifluxServer();
    final fid = server.addFeed(url: 'https://f.example/feed');
    server.addEntry(feedId: fid);
    final store = await newStore(server: server);
    await seedArticle(store);
    await store.db.mergeHistory([
      HistoryMerge(
        articleId: 'mf-77',
        feedId: 'mf-9',
        title: '过期',
        link: 'https://e.com/old',
        feedTitle: '来源A',
        plainLower: '过期',
        viewedAt: DateTime.now().millisecondsSinceEpoch -
            40 * 24 * 3600 * 1000,
      ),
      HistoryMerge(
        articleId: 'mf-11',
        feedId: 'mf-9',
        title: '文章标题',
        link: 'https://e.com/a',
        feedTitle: '来源A',
        plainLower: '文章标题',
        viewedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    ]);
    final summary = await store.refreshAll(manual: true);
    expect(summary, isNotNull);
    expect(await store.db.historyById('mf-77'), isNull);
    expect(await store.db.historyById('mf-11'), isNotNull);
    store.dispose();
    await store.db.close();
  });

  test('deleted feed keeps history snapshot as orphan row', () async {
    final server = FakeMinifluxServer();
    final store = await newStore(server: server);
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'mf-9',
        serverId: const Value(9),
        url: 'https://f.example/9',
        title: const Value('来源A'),
        createAt: 1,
      ),
    );
    server.feeds[9] = {
      'id': 9,
      'feed_url': 'https://f.example/9',
      'site_url': 'https://f.example',
      'title': '来源A',
      'category': {'id': 1, 'title': 'All'},
    };
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-11',
        feedId: 'mf-9',
        title: '文章标题',
        link: const Value('https://e.com/a'),
        contentHtml: const Value('<p>正文内容</p>'),
        publishedAt: 1000,
        fetchedAt: 1000,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-11', markRead: false);
    await store.removeFeed('mf-9');
    await store.setScope(ViewScope.history);
    expect(store.historyOrphans, {'mf-11'});
    final row = store.items.single;
    expect(row.article.title, '文章标题');
    expect(row.article.link, 'https://e.com/a');
    expect(row.feed.title, '来源A');
    expect(row.article.contentHtml, '');
    store.dispose();
    await store.db.close();
  });
}