import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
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

  HistoryMerge hist(
    String id,
    int viewedAt, {
    String title = 't',
    String link = 'l',
    String feedId = 'mf-9',
    String feedTitle = 's',
    int syncedAt = 0,
  }) =>
      HistoryMerge(
        articleId: id,
        feedId: feedId,
        title: title,
        link: link,
        feedTitle: feedTitle,
        plainLower: title.toLowerCase(),
        viewedAt: viewedAt,
        syncedAt: syncedAt,
      );

  var nextServerId = 1;

  Future<void> addFeed(String id, {String group = '', String? url}) async {
    await db.insertFeed(FeedsCompanion.insert(
      id: id,
      serverId: Value(nextServerId++),
      url: url ?? 'https://example.com/$id.xml',
      groupName: Value(group),
      createAt: 1000,
    ));
  }

  Future<void> addArticle(
    String id, {
    String feedId = 'f1',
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

  test('batch insert ignores id duplicates, upsert overwrites', () async {
    await addFeed('f1');
    await addArticle('a1', title: 'first');
    await addArticle('a1', title: 'dupe');
    var rows = await db.articlesPage();
    expect(rows.single.article.title, 'first');
    await db.upsertArticle(ArticlesCompanion.insert(
      id: 'a1',
      feedId: 'f1',
      title: 'updated',
      publishedAt: 1000,
      fetchedAt: 1000,
      changedAt: const Value(555),
    ));
    rows = await db.articlesPage();
    expect(rows.single.article.title, 'updated');
    expect(await db.maxArticleChangedAt(), 555);
  });

  test('markAllRead scoped and global, unread counts stream', () async {
    await addFeed('f1');
    await addFeed('f2');
    await addArticle('a1', feedId: 'f1');
    await addArticle('a2', feedId: 'f2');
    await db.setRead('a2', true);
    var counts = await db.watchUnreadByFeed().first;
    expect(counts, {'f1': 1});
    expect(await db.markAllRead(feedId: 'f1'), ['a1']);
    counts = await db.watchUnreadByFeed().first;
    expect(counts, isEmpty);
    await db.setRead('a1', false);
    await db.setRead('a2', false);
    final changed = await db.markAllRead();
    expect(changed.toSet(), {'a1', 'a2'});
    expect(await db.markAllRead(), isEmpty);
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

  test('read op queue: ordered append, roundtrip, replace, corrupt reset',
      () async {
    expect(await db.pendingReadOps(), isEmpty);
    await db.appendReadOps([
      const ReadOp.feed(7),
      const ReadOp.entry(11, 'unread'),
      const ReadOp.category(3),
      const ReadOp.user(),
    ]);
    await db.appendReadOps([const ReadOp.entry(12, 'read')]);
    final ops = await db.pendingReadOps();
    expect(ops.map((o) => o.kind).toList(),
        ['feed', 'entry', 'category', 'user', 'entry']);
    expect(ops[1].id, 11);
    expect(ops[1].status, 'unread');
    expect(ops[4].id, 12);
    await db.setReadOps([const ReadOp.entry(13, 'read')]);
    expect((await db.pendingReadOps()).single.id, 13);
    await db.setReadOps([]);
    expect(await db.pendingReadOps(), isEmpty);
    await db.writeSetting(AppDb.pendingReadsKey, '{corrupt');
    expect(await db.pendingReadOps(), isEmpty);
    await db.writeSetting(
      AppDb.pendingReadsKey,
      jsonEncode([
        {'t': 'entry', 'id': 1, 's': 'bogus'},
        {'t': 'entry', 'id': 2, 's': 'read'},
        {'t': 'wat'},
      ]),
    );
    final salvaged = await db.pendingReadOps();
    expect(salvaged.single.id, 2);
  });

  test('star op queue roundtrip keeps order, rejects invalid status',
      () async {
    await db.appendReadOps([
      const ReadOp.star(11, 'star'),
      const ReadOp.entry(12, 'read'),
      const ReadOp.star(11, 'unstar'),
    ]);
    final ops = await db.pendingReadOps();
    expect(ops.map((o) => '${o.kind}:${o.status}').toList(),
        ['star:star', 'entry:read', 'star:unstar']);
    await db.writeSetting(
      AppDb.pendingReadsKey,
      jsonEncode([
        {'t': 'star', 'id': 1, 's': 'read'},
        {'t': 'star', 'id': 2, 's': 'unstar'},
      ]),
    );
    final salvaged = await db.pendingReadOps();
    expect(salvaged.single.id, 2);
    expect(salvaged.single.status, 'unstar');
  });

  test('queue removal: prefix count, by-value one occurrence, misses ignored',
      () async {
    await db.appendReadOps([
      const ReadOp.entry(11, 'read'),
      const ReadOp.entry(12, 'read'),
      const ReadOp.star(11, 'star'),
      const ReadOp.entry(13, 'read'),
      const ReadOp.entry(13, 'read'),
    ]);
    await db.removeFirstReadOps(2);
    expect(
      (await db.pendingReadOps()).map((o) => '${o.kind}:${o.id}').toList(),
      ['star:11', 'entry:13', 'entry:13'],
    );
    await db.removeReadOps([const ReadOp.entry(13, 'read')]);
    expect(
      (await db.pendingReadOps()).map((o) => '${o.kind}:${o.id}').toList(),
      ['star:11', 'entry:13'],
    );
    await db.removeReadOps([
      const ReadOp.entry(99, 'read'),
      const ReadOp.star(11, 'unstar'),
    ]);
    expect((await db.pendingReadOps()).length, 2);
    await db.removeReadOps([
      const ReadOp.star(11, 'star'),
      const ReadOp.entry(13, 'read'),
    ]);
    expect(await db.pendingReadOps(), isEmpty);
  });

  test('setStarred roundtrip, starredOnly pages and count stream', () async {
    await addFeed('f1');
    await addArticle('a1', publishedAt: 3);
    await addArticle('a2', publishedAt: 2);
    await addArticle('a3', publishedAt: 1);
    await db.setStarred('a2', true, 5000);
    expect(await db.watchStarredCount().first, 1);
    final page = await db.articlesPage(starredOnly: true);
    expect(page.single.article.id, 'a2');
    expect(page.single.article.starredAt, 5000);
    await db.setStarred('a2', false, 9000);
    final row = (await db.articleById('a2'))!;
    expect(row.starred, false);
    expect(row.starredAt, 0);
    expect(await db.watchStarredCount().first, 0);
    expect(await db.articlesPage(starredOnly: true), isEmpty);
  });

  test('expiredStarred strict cutoff, cleanup exempts starred', () async {
    await addFeed('f1');
    const now = 10000000000000;
    const dayMs = 24 * 3600 * 1000;
    final cutoff = now - 7 * dayMs;
    await addArticle('old', fetchedAt: 1);
    await db.setStarred('old', true, cutoff - 1);
    await addArticle('edge', fetchedAt: 1);
    await db.setStarred('edge', true, cutoff);
    await addArticle('unstamped', fetchedAt: 1);
    await db.setStarred('unstamped', true, 0);
    final expired = await db.expiredStarred(cutoff);
    expect(expired.map((a) => a.id), ['old']);
    final cacheCutoff = now - retentionDays * dayMs;
    await addArticle('ancient-star', fetchedAt: cacheCutoff - 1);
    await db.setStarred('ancient-star', true, now);
    await addArticle('ancient-plain', fetchedAt: cacheCutoff - 1);
    final deleted = await db.cleanupExpired(now);
    expect(deleted, 1);
    expect((await db.articleById('ancient-star')), isNotNull);
    expect((await db.articleById('ancient-plain')), isNull);
  });

  test('markAllRead starredOnly touches starred rows only', () async {
    await addFeed('f1');
    await addArticle('a1');
    await addArticle('a2');
    await db.setStarred('a2', true, 1);
    final changed = await db.markAllRead(starredOnly: true);
    expect(changed, ['a2']);
    expect((await db.articleById('a1'))!.isRead, false);
    expect((await db.articleById('a2'))!.isRead, true);
  });

  test('wipeMirror clears feeds, articles, cursor and pending ops', () async {
    await addFeed('f1');
    await addArticle('a1');
    await db.writeSetting('miniflux.cursorMs', '123');
    await db.appendReadOps([const ReadOp.user()]);
    await db.writeSetting('bgTheme', 'keep-me');
    await db.writeSetting('miniflux.starBackfilled', 'true');
    await db.wipeMirror();
    expect(await db.allFeeds(), isEmpty);
    expect(await db.articlesPage(), isEmpty);
    expect(await db.readSetting('miniflux.cursorMs'), '');
    expect(await db.readSetting('miniflux.starBackfilled'), '');
    expect(await db.pendingReadOps(), isEmpty);
    expect(await db.readSetting('bgTheme'), 'keep-me');
  });

  test('v3 to v4 migration adds star columns, keeps mirror rows', () async {
    final old = AppDb(NativeDatabase.memory(setup: (raw) {
      raw.execute('CREATE TABLE feeds (id TEXT NOT NULL PRIMARY KEY, '
          'server_id INTEGER NOT NULL DEFAULT 0, '
          'url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT \'\', '
          'group_name TEXT NOT NULL DEFAULT \'\', '
          'category_id INTEGER NOT NULL DEFAULT 0, '
          'last_fetch_at INTEGER NOT NULL DEFAULT 0, last_error TEXT, '
          'error_count INTEGER NOT NULL DEFAULT 0, '
          'create_at INTEGER NOT NULL)');
      raw.execute('CREATE UNIQUE INDEX feeds_server_id ON feeds (server_id)');
      raw.execute('CREATE TABLE articles (id TEXT NOT NULL PRIMARY KEY, '
          'feed_id TEXT NOT NULL REFERENCES feeds (id), '
          'title TEXT NOT NULL, '
          'link TEXT NOT NULL DEFAULT \'\', author TEXT NOT NULL DEFAULT \'\', '
          'content_html TEXT NOT NULL DEFAULT \'\', '
          'plain TEXT NOT NULL DEFAULT \'\', '
          'plain_lower TEXT NOT NULL DEFAULT \'\', '
          'published_at INTEGER NOT NULL, fetched_at INTEGER NOT NULL, '
          'changed_at INTEGER NOT NULL DEFAULT 0, '
          'is_read INTEGER NOT NULL DEFAULT 0)');
      raw.execute('CREATE TABLE settings (key TEXT NOT NULL PRIMARY KEY, '
          'value TEXT NOT NULL)');
      raw.execute('PRAGMA user_version = 3');
      raw.execute("INSERT INTO feeds (id, server_id, url, create_at) "
          "VALUES ('mf-1', 1, 'https://e.com/x', 111)");
      raw.execute("INSERT INTO articles (id, feed_id, title, "
          "published_at, fetched_at, is_read) "
          "VALUES ('mf-11', 'mf-1', 't', 1, 222, 1)");
    }));
    final rows = await old.articlesPage();
    expect(rows.single.article.id, 'mf-11');
    expect(rows.single.article.isRead, true);
    expect(rows.single.article.starred, false);
    expect(rows.single.article.starredAt, 0);
    await old.setStarred('mf-11', true, 42);
    expect(await old.watchStarredCount().first, 1);
    expect(await old.allFeeds(), hasLength(1));
    await old.close();
  });

  test('v1 to v3 migration wipes article mirror, keeps settings', () async {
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
      raw.execute('CREATE UNIQUE INDEX articles_feed_guid '
          'ON articles (feed_id, guid)');
      raw.execute('CREATE TABLE settings (key TEXT NOT NULL PRIMARY KEY, '
          'value TEXT NOT NULL)');
      raw.execute('PRAGMA user_version = 1');
      raw.execute("INSERT INTO feeds (id, url, create_at) "
          "VALUES ('f1', 'https://e.com/x', 111)");
      raw.execute("INSERT INTO articles (id, feed_id, guid, title, "
          "published_at, fetched_at, is_read) "
          "VALUES ('a1', 'f1', 'g1', 't', 1, 222, 1)");
      raw.execute("INSERT INTO settings (key, value) VALUES ('bgTheme', 'x')");
    }));
    expect(await old.allFeeds(), isEmpty);
    expect(await old.articlesPage(), isEmpty);
    expect(await old.readSetting('bgTheme'), 'x');
    await old.insertFeed(FeedsCompanion.insert(
      id: 'mf-9',
      serverId: const Value(9),
      url: 'https://e.com/new',
      createAt: 1,
    ));
    expect((await old.feedById('mf-9'))!.serverId, 9);
    await old.close();
  });

  test('v2 to v3 migration drops sync tables and wipes mirror', () async {
    final old = AppDb(NativeDatabase.memory(setup: (raw) {
      raw.execute('CREATE TABLE feeds (id TEXT NOT NULL PRIMARY KEY, '
          'url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT \'\', '
          'custom_title TEXT, group_name TEXT NOT NULL DEFAULT \'\', '
          'etag TEXT, last_modified TEXT, '
          'last_fetch_at INTEGER NOT NULL DEFAULT 0, last_error TEXT, '
          'error_count INTEGER NOT NULL DEFAULT 0, '
          'update_at INTEGER NOT NULL DEFAULT 0, '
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
      raw.execute('CREATE TABLE article_reads (feed_url TEXT NOT NULL, '
          'guid TEXT NOT NULL, is_read INTEGER NOT NULL, '
          'update_at INTEGER NOT NULL, PRIMARY KEY (feed_url, guid))');
      raw.execute('CREATE TABLE feed_tombstones (url TEXT NOT NULL PRIMARY KEY, '
          'update_at INTEGER NOT NULL, deleted_at INTEGER NOT NULL)');
      raw.execute('PRAGMA user_version = 2');
      raw.execute("INSERT INTO feeds (id, url, create_at, update_at) "
          "VALUES ('f1', 'https://e.com/x', 111, 111)");
      raw.execute("INSERT INTO articles (id, feed_id, guid, title, "
          "published_at, fetched_at) VALUES ('a1', 'f1', 'g1', 't', 1, 222)");
      raw.execute("INSERT INTO article_reads VALUES ('https://e.com/x', 'g1', 1, 5)");
      raw.execute("INSERT INTO feed_tombstones VALUES ('t', 1, 1)");
    }));
    expect(await old.allFeeds(), isEmpty);
    expect(await old.articlesPage(), isEmpty);
    final tables = await old
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'table' "
          "AND name IN ('article_reads', 'feed_tombstones')",
        )
        .get();
    expect(tables, isEmpty);
    await old.close();
  });

  test('history merge: one row per article, newer wins, tie lexicographic',
      () async {
    expect(await db.mergeHistory([hist('mf-1', 100, title: 't1')]), 1);
    expect(await db.mergeHistory([hist('mf-1', 90, title: 'older')]), 0);
    expect((await db.historyById('mf-1'))!.title, 't1');
    await db.mergeHistory([hist('mf-1', 200, title: 't2', link: 'l2')]);
    final row = (await db.historyById('mf-1'))!;
    expect(row.title, 't2');
    expect(row.link, 'l2');
    expect(row.viewedAt, 200);
    await db.mergeHistory([hist('mf-2', 300, title: 'aaa')]);
    await db.mergeHistory([hist('mf-2', 300, title: 'zzz')]);
    expect((await db.historyById('mf-2'))!.title, 'zzz');
    await db.mergeHistory([hist('mf-2', 300, title: 'aaa')]);
    expect((await db.historyById('mf-2'))!.title, 'zzz');
  });

  test('history pending watermark: viewedAt > syncedAt, guarded mark, reset',
      () async {
    await db.mergeHistory([hist('mf-1', 100), hist('mf-2', 200)]);
    expect(
      (await db.pendingHistory()).map((r) => r.articleId).toList(),
      ['mf-1', 'mf-2'],
    );
    await db.markHistorySynced(['mf-1', 'mf-2'], 500);
    expect(await db.pendingHistory(), isEmpty);
    await db.mergeHistory([hist('mf-1', 600)]);
    expect((await db.pendingHistory()).single.articleId, 'mf-1');
    await db.markHistorySynced(['mf-1'], 550);
    expect((await db.pendingHistory()).single.articleId, 'mf-1');
    await db.resetHistorySynced();
    expect((await db.pendingHistory()).length, 2);
    expect(await db.mergeHistory([hist('mf-3', 700, syncedAt: 700)]), 1);
    expect(
      (await db.pendingHistory()).map((r) => r.articleId).toSet(),
      {'mf-1', 'mf-2'},
    );
  });

  test('history keyset page 200 desc, search, cleanup boundary, tombstones',
      () async {
    await db.mergeHistory([
      for (var i = 0; i < 205; i++) hist('mf-$i', 100000 - i),
    ]);
    final page1 = await db.historyPage();
    expect(page1.length, articlePageLength);
    expect(page1.first.articleId, 'mf-0');
    final page2 = await db.historyPage(before: page1.last.viewedAt);
    expect(page2.length, 5);
    expect(page2.last.articleId, 'mf-204');
    await db.mergeHistory([hist('mf-900', 200000, title: '普通标题')]);
    expect((await db.historyPage(queryLower: '标题')).single.articleId,
        'mf-900');
    expect(await db.cleanupHistory(99801), 5);
    expect((await db.historyPage()).length, articlePageLength);
    expect(await db.historyById('mf-199'), isNotNull);
    expect(await db.historyById('mf-200'), isNull);
    expect(
      await db.applyHistoryTombstones([(id: 'mf-0', at: 99999)]),
      0,
    );
    expect(
      await db.applyHistoryTombstones([(id: 'mf-0', at: 100000)]),
      1,
    );
    expect(await db.historyById('mf-0'), isNull);
    final taken = await db.takeExpiredHistory(100000);
    expect(taken.length, 199);
    expect(await db.historyById('mf-1'), isNull);
    expect(await db.historyById('mf-199'), isNull);
    expect(await db.historyById('mf-900'), isNotNull);
  });

  test('history retention days setting: default 30, bounded 1..3650',
      () async {
    expect(await db.historyRetentionDays(), 30);
    await db.writeSetting(AppDb.historyRetentionDaysKey, '45');
    expect(await db.historyRetentionDays(), 45);
    await db.writeSetting(AppDb.historyRetentionDaysKey, '0');
    expect(await db.historyRetentionDays(), 30);
    await db.writeSetting(AppDb.historyRetentionDaysKey, '3651');
    expect(await db.historyRetentionDays(), 30);
    await db.writeSetting(AppDb.historyRetentionDaysKey, 'oops');
    expect(await db.historyRetentionDays(), 30);
  });

  test('v3 to v5 migration keeps mirror and settings, adds history', () async {
    final old = AppDb(NativeDatabase.memory(setup: (raw) {
      raw.execute('CREATE TABLE feeds (id TEXT NOT NULL PRIMARY KEY, '
          'server_id INTEGER NOT NULL DEFAULT 0, '
          'url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT \'\', '
          'group_name TEXT NOT NULL DEFAULT \'\', '
          'category_id INTEGER NOT NULL DEFAULT 0, '
          'last_fetch_at INTEGER NOT NULL DEFAULT 0, last_error TEXT, '
          'error_count INTEGER NOT NULL DEFAULT 0, '
          'create_at INTEGER NOT NULL)');
      raw.execute('CREATE UNIQUE INDEX feeds_server_id ON feeds (server_id)');
      raw.execute('CREATE TABLE articles (id TEXT NOT NULL PRIMARY KEY, '
          'feed_id TEXT NOT NULL REFERENCES feeds (id), '
          'title TEXT NOT NULL, '
          'link TEXT NOT NULL DEFAULT \'\', author TEXT NOT NULL DEFAULT \'\', '
          'content_html TEXT NOT NULL DEFAULT \'\', '
          'plain TEXT NOT NULL DEFAULT \'\', '
          'plain_lower TEXT NOT NULL DEFAULT \'\', '
          'published_at INTEGER NOT NULL, fetched_at INTEGER NOT NULL, '
          'changed_at INTEGER NOT NULL DEFAULT 0, '
          'is_read INTEGER NOT NULL DEFAULT 0)');
      raw.execute('CREATE TABLE settings (key TEXT NOT NULL PRIMARY KEY, '
          'value TEXT NOT NULL)');
      raw.execute('PRAGMA user_version = 3');
      raw.execute("INSERT INTO feeds (id, server_id, url, create_at) "
          "VALUES ('mf-9', 9, 'https://e.com/x', 111)");
      raw.execute("INSERT INTO articles (id, feed_id, title, "
          "published_at, fetched_at, is_read) "
          "VALUES ('mf-1', 'mf-9', 'kept', 1, 222, 1)");
      raw.execute("INSERT INTO settings (key, value) VALUES ('bgTheme', 'x')");
    }));
    expect((await old.articleById('mf-1'))!.title, 'kept');
    expect(await old.feedById('mf-9'), isNotNull);
    expect(await old.readSetting('bgTheme'), 'x');
    await old.mergeHistory([hist('mf-1', 555)]);
    expect((await old.historyById('mf-1'))!.viewedAt, 555);
    await old.close();
  });

  test('v4 to v5 migration keeps starred data, adds history', () async {
    final old = AppDb(NativeDatabase.memory(setup: (raw) {
      raw.execute('CREATE TABLE feeds (id TEXT NOT NULL PRIMARY KEY, '
          'server_id INTEGER NOT NULL DEFAULT 0, '
          'url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT \'\', '
          'group_name TEXT NOT NULL DEFAULT \'\', '
          'category_id INTEGER NOT NULL DEFAULT 0, '
          'last_fetch_at INTEGER NOT NULL DEFAULT 0, last_error TEXT, '
          'error_count INTEGER NOT NULL DEFAULT 0, '
          'create_at INTEGER NOT NULL)');
      raw.execute('CREATE UNIQUE INDEX feeds_server_id ON feeds (server_id)');
      raw.execute('CREATE TABLE articles (id TEXT NOT NULL PRIMARY KEY, '
          'feed_id TEXT NOT NULL REFERENCES feeds (id), '
          'title TEXT NOT NULL, '
          'link TEXT NOT NULL DEFAULT \'\', author TEXT NOT NULL DEFAULT \'\', '
          'content_html TEXT NOT NULL DEFAULT \'\', '
          'plain TEXT NOT NULL DEFAULT \'\', '
          'plain_lower TEXT NOT NULL DEFAULT \'\', '
          'published_at INTEGER NOT NULL, fetched_at INTEGER NOT NULL, '
          'changed_at INTEGER NOT NULL DEFAULT 0, '
          'is_read INTEGER NOT NULL DEFAULT 0, '
          'starred INTEGER NOT NULL DEFAULT 0, '
          'starred_at INTEGER NOT NULL DEFAULT 0)');
      raw.execute('CREATE TABLE settings (key TEXT NOT NULL PRIMARY KEY, '
          'value TEXT NOT NULL)');
      raw.execute('PRAGMA user_version = 4');
      raw.execute("INSERT INTO feeds (id, server_id, url, create_at) "
          "VALUES ('mf-9', 9, 'https://e.com/x', 111)");
      raw.execute("INSERT INTO articles (id, feed_id, title, "
          "published_at, fetched_at, is_read, starred, starred_at) "
          "VALUES ('mf-1', 'mf-9', 'kept', 1, 222, 1, 1, 42)");
    }));
    final row = (await old.articleById('mf-1'))!;
    expect(row.title, 'kept');
    expect(row.starred, true);
    expect(row.starredAt, 42);
    await old.mergeHistory([hist('mf-1', 555)]);
    expect((await old.historyById('mf-1'))!.viewedAt, 555);
    await old.close();
  });
}
