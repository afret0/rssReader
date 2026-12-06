import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDb db;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
  });

  Future<void> addFeed(String id, {String group = '', String? url}) async {
    await db.insertFeed(FeedsCompanion.insert(
      id: id,
      url: url ?? 'https://example.com/$id.xml',
      groupName: Value(group),
      createAt: 1000,
    ));
  }

  Future<void> addArticle(
    String id, {
    String feedId = 'f1',
    String? guid,
    String title = 'title',
    String plainLower = 'title',
    int publishedAt = 1000,
    int fetchedAt = 1000,
    bool isRead = false,
  }) async {
    await db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: id,
        feedId: feedId,
        guid: guid ?? id,
        title: title,
        plainLower: Value(plainLower),
        publishedAt: publishedAt,
        fetchedAt: fetchedAt,
        isRead: Value(isRead),
      ),
    ]);
  }

  test('keyset pagination 200 per page, strict cursor, no duplicates', () async {
    await addFeed('f1');
    for (var i = 0; i < 450; i++) {
      await addArticle('a$i', publishedAt: 100000 - i);
    }
    final page1 = await db.articlesPage();
    expect(page1.length, articlePageLength);
    expect(page1.first.article.id, 'a0');
    final page2 =
        await db.articlesPage(before: page1.last.article.publishedAt);
    expect(page2.length, articlePageLength);
    expect(page2.first.article.id, 'a200');
    final page3 =
        await db.articlesPage(before: page2.last.article.publishedAt);
    expect(page3.length, 50);
    expect(page3.last.article.id, 'a449');
    final ids = {
      ...page1.map((e) => e.article.id),
      ...page2.map((e) => e.article.id),
      ...page3.map((e) => e.article.id),
    };
    expect(ids.length, 450);
  });

  test('scope filters: feed, group, unread', () async {
    await addFeed('f1', group: 'tech');
    await addFeed('f2', group: 'news');
    await addArticle('a1', feedId: 'f1', publishedAt: 3);
    await addArticle('a2', feedId: 'f2', publishedAt: 2, isRead: true);
    await addArticle('a3', feedId: 'f1', publishedAt: 1);
    final byFeed = await db.articlesPage(feedId: 'f1');
    expect(byFeed.map((e) => e.article.id), ['a1', 'a3']);
    final byGroup = await db.articlesPage(groupName: 'news');
    expect(byGroup.single.article.id, 'a2');
    final unread = await db.articlesPage(unreadOnly: true);
    expect(unread.map((e) => e.article.id), ['a1', 'a3']);
    final unreadInFeed = await db.articlesPage(feedId: 'f1', unreadOnly: true);
    expect(unreadInFeed.length, 2);
  });

  test('search instr: literal percent/underscore, cjk, case-insensitive',
      () async {
    await addFeed('f1');
    await addArticle('a1', plainLower: 'release 100% _x done');
    await addArticle('a2', plainLower: '普通标题 abc');
    await addArticle('a3', plainLower: 'plain text');
    final pct = await db.articlesPage(queryLower: '100%');
    expect(pct.single.article.id, 'a1');
    final underscore = await db.articlesPage(queryLower: '_x');
    expect(underscore.single.article.id, 'a1');
    final cjk = await db.articlesPage(queryLower: '标题');
    expect(cjk.single.article.id, 'a2');
    final latin = await db.articlesPage(queryLower: 'abc');
    expect(latin.single.article.id, 'a2');
    final barePct = await db.articlesPage(queryLower: '%');
    expect(barePct.single.article.id, 'a1');
  });

  test('unique (feedId, guid) ignores duplicates', () async {
    await addFeed('f1');
    await addArticle('a1', guid: 'g1', title: 'first');
    await addArticle('a2', guid: 'g1', title: 'dupe');
    final rows = await db.articlesPage();
    expect(rows.single.article.title, 'first');
  });

  test('markAllRead scoped and global, unread counts stream', () async {
    await addFeed('f1');
    await addFeed('f2');
    await addArticle('a1', feedId: 'f1');
    await addArticle('a2', feedId: 'f2');
    await db.setRead('a2', true);
    var counts = await db.watchUnreadByFeed().first;
    expect(counts, {'f1': 1});
    await db.markAllRead(feedId: 'f1');
    counts = await db.watchUnreadByFeed().first;
    expect(counts, isEmpty);
    await db.setRead('a1', false);
    await db.setRead('a2', false);
    final n = await db.markAllRead();
    expect(n, 2);
  });

  test('cleanup deletes unread older than 90d, keeps boundary', () async {
    await addFeed('f1');
    const now = 10000000000000;
    const dayMs = 24 * 3600 * 1000;
    final cutoff = now - retentionDays * dayMs;
    await addArticle('old', fetchedAt: cutoff - 1);
    await addArticle('edge', fetchedAt: cutoff);
    await addArticle('fresh', fetchedAt: now);
    final deleted = await db.cleanupExpired(now);
    expect(deleted, 1);
    final left = await db.articlesPage();
    expect(left.map((e) => e.article.id).toSet(), {'edge', 'fresh'});
  });

  test('deleteFeed cascades articles; renameGroup moves feeds', () async {
    await addFeed('f1', group: 'old');
    await addFeed('f2', group: 'old');
    await addArticle('a1', feedId: 'f1');
    await db.renameGroup('old', 'new');
    final byGroup = await db.articlesPage(groupName: 'new');
    expect(byGroup.single.article.id, 'a1');
    await db.deleteFeed('f1');
    expect(await db.articlesPage(), isEmpty);
    expect(await db.feedById('f1'), isNull);
  });

  test('settings kv roundtrip and feedByUrl', () async {
    expect(await db.readSetting('missing'), isNull);
    await db.writeSetting('k', 'v1');
    await db.writeSetting('k', 'v2');
    expect(await db.readSetting('k'), 'v2');
    await addFeed('f1', url: 'https://example.com/feed');
    expect((await db.feedByUrl('https://example.com/feed'))?.id, 'f1');
    expect(await db.feedByUrl('https://example.com/none'), isNull);
  });

  test('setRead stamps sync read records with feed url', () async {
    await addFeed('f1', url: 'https://example.com/feed');
    await addArticle('a1', guid: 'g1');
    await db.setRead('a1', true, nowMs: 500);
    var records = await db.allReadRecords();
    expect(records.single.feedUrl, 'https://example.com/feed');
    expect(records.single.guid, 'g1');
    expect(records.single.isRead, true);
    expect(records.single.updateAt, 500);
    await db.setRead('a1', false, nowMs: 600);
    records = await db.allReadRecords();
    expect(records.single.isRead, false);
    expect(records.single.updateAt, 600);
  });

  test('markAllRead stamps records only for changed articles', () async {
    await addFeed('f1');
    await addFeed('f2');
    await addArticle('a1', feedId: 'f1');
    await addArticle('a2', feedId: 'f2', isRead: true);
    final n = await db.markAllRead(nowMs: 700);
    expect(n, 1);
    final records = await db.allReadRecords();
    expect(records.single.guid, 'a1');
    expect(records.single.updateAt, 700);
  });

  test('deleteFeed writes tombstone and clears the feed read records',
      () async {
    await addFeed('f1', url: 'https://example.com/feed');
    await addArticle('a1', guid: 'g1');
    await db.setRead('a1', true, nowMs: 500);
    await db.deleteFeed('f1', nowMs: 800);
    final tombs = await db.allFeedTombstones();
    expect(tombs.single.url, 'https://example.com/feed');
    expect(tombs.single.deletedAt, 800);
    expect(await db.allReadRecords(), isEmpty);
  });

  test('renameGroup stamps updateAt on moved feeds only', () async {
    await addFeed('f1', group: 'old', url: 'https://example.com/1');
    await addFeed('f2', group: 'new', url: 'https://example.com/2');
    await db.renameGroup('old', 'new', nowMs: 900);
    expect((await db.feedById('f1'))!.updateAt, 900);
    expect((await db.feedById('f2'))!.updateAt, 0);
  });

  test('purgeSyncHistory prunes reads at 90d and tombs at 30d, keeps edge',
      () async {
    const now = 10000000000000;
    await db.upsertReadRecord(
      feedUrl: 'u',
      guid: 'old',
      isRead: true,
      updateAt: now - retentionDays * dayMs - 1,
    );
    await db.upsertReadRecord(
      feedUrl: 'u',
      guid: 'edge',
      isRead: true,
      updateAt: now - retentionDays * dayMs,
    );
    await db.upsertFeedTombstone('t-old', now - feedTombstoneDays * dayMs - 1);
    await db.upsertFeedTombstone('t-edge', now - feedTombstoneDays * dayMs);
    final purged = await db.purgeSyncHistory(now);
    expect(purged.reads, 1);
    expect(purged.tombs, 1);
    expect((await db.allReadRecords()).single.guid, 'edge');
    expect((await db.allFeedTombstones()).single.url, 't-edge');
  });

  test('v1 to v2 migration adds sync tables and backfills', () async {
    final old = AppDb(NativeDatabase.memory(setup: (raw) {
      raw.execute('CREATE TABLE feeds (id TEXT NOT NULL PRIMARY KEY, '
          'url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT \'\', '
          'custom_title TEXT, group_name TEXT NOT NULL DEFAULT \'\', '
          'etag TEXT, last_modified TEXT, '
          'last_fetch_at INTEGER NOT NULL DEFAULT 0, last_error TEXT, '
          'create_at INTEGER NOT NULL)');
      raw.execute('CREATE TABLE articles (id TEXT NOT NULL PRIMARY KEY, '
          'feed_id TEXT NOT NULL REFERENCES feeds (id), '
          'guid TEXT NOT NULL, title TEXT NOT NULL, '
          'link TEXT NOT NULL DEFAULT \'\', author TEXT NOT NULL DEFAULT \'\', '
          'content_html TEXT NOT NULL DEFAULT \'\', '
          'plain TEXT NOT NULL DEFAULT \'\', '
          'plain_lower TEXT NOT NULL DEFAULT \'\', '
          'published_at INTEGER NOT NULL, fetched_at INTEGER NOT NULL, '
          'is_read INTEGER NOT NULL DEFAULT 0)');
      raw.execute('CREATE TABLE settings (key TEXT NOT NULL PRIMARY KEY, '
          'value TEXT NOT NULL)');
      raw.execute('PRAGMA user_version = 1');
      raw.execute("INSERT INTO feeds (id, url, create_at) "
          "VALUES ('f1', 'https://e.com/x', 111)");
      raw.execute("INSERT INTO articles (id, feed_id, guid, title, "
          "published_at, fetched_at, is_read) "
          "VALUES ('a1', 'f1', 'g1', 't', 1, 222, 1)");
      raw.execute("INSERT INTO articles (id, feed_id, guid, title, "
          "published_at, fetched_at, is_read) "
          "VALUES ('a2', 'f1', 'g2', 't', 1, 222, 0)");
    }));
    final feeds = await old.allFeeds();
    expect(feeds.single.updateAt, 111);
    final reads = await old.allReadRecords();
    expect(reads.single.feedUrl, 'https://e.com/x');
    expect(reads.single.guid, 'g1');
    expect(reads.single.isRead, true);
    expect(reads.single.updateAt, 222);
    await old.close();
  });
}