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

  test('wipeMirror clears feeds, articles, cursor and pending ops', () async {
    await addFeed('f1');
    await addArticle('a1');
    await db.writeSetting('miniflux.cursorMs', '123');
    await db.appendReadOps([const ReadOp.user()]);
    await db.writeSetting('bgTheme', 'keep-me');
    await db.wipeMirror();
    expect(await db.allFeeds(), isEmpty);
    expect(await db.articlesPage(), isEmpty);
    expect(await db.readSetting('miniflux.cursorMs'), '');
    expect(await db.pendingReadOps(), isEmpty);
    expect(await db.readSetting('bgTheme'), 'keep-me');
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
}
