import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';

void main() {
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
}