import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/miniflux_client.dart';
import 'package:rss_reader/data/miniflux_puller.dart';

import 'fake_miniflux_server.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDb db;
  late FakeMinifluxServer server;
  late MinifluxPuller puller;
  late MinifluxClient client;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    puller = MinifluxPuller(db);
    client = MinifluxClient(
      baseUrl: 'http://fake',
      username: 'u',
      password: 'p',
      client: MockClient(server.handle),
    );
  });
  tearDown(() async {
    await db.close();
  });

  test('first pull mirrors feeds and entries, sets cursor with skew',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f', title: '源A');
    server.addEntry(
      feedId: fid,
      title: '一',
      publishedAtMs: now - 500000,
      changedAtMs: now - 100000,
      createdAtMs: now - 400000,
    );
    server.addEntry(
      feedId: fid,
      title: '二',
      status: 'read',
      publishedAtMs: now - 490000,
      changedAtMs: now - 50000,
      createdAtMs: now - 390000,
    );

    final summary = await puller.pull(client);

    expect(summary.serverFeeds, 1);
    expect(summary.newArticles, 2);
    expect(summary.updatedArticles, 0);
    expect(summary.cleanedArticles, 0);
    final feed = (await db.feedById('mf-$fid'))!;
    expect(feed.serverId, fid);
    expect(feed.title, '源A');
    final page = await db.articlesPage();
    expect(page.length, 2);
    final second = page.firstWhere((r) => r.article.title == '二');
    expect(second.article.isRead, true);
    expect(second.article.fetchedAt, now - 390000);
    expect(second.article.plainLower, contains('正文'));
    expect(
      await db.readSetting(MinifluxPuller.cursorKey),
      '${now - 50000 - MinifluxPuller.boundSkewMs}',
    );
  });

  test('second pull is incremental and overwrites changed entries', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final e1 = server.addEntry(
      feedId: fid,
      title: '旧标题',
      changedAtMs: now - 100000,
    );
    server.addEntry(feedId: fid, title: '不动', changedAtMs: now - 500000);
    await puller.pull(client);

    server.requests.clear();
    server.entries[e1]!['title'] = '新标题';
    server.entries[e1]!['status'] = 'read';
    server.entries[e1]!['changed_at'] = iso(now);
    final summary = await puller.pull(client);

    expect(summary.newArticles, 0);
    expect(summary.updatedArticles, 1);
    final entriesReq = server.requests.firstWhere(
      (r) => r.url.path == '/v1/entries',
    );
    expect(
      entriesReq.url.queryParameters['changed_after'],
      '${(now - 100000 - MinifluxPuller.boundSkewMs) ~/ 1000}',
    );
    final rows = await db.articlesPage();
    final changed = rows.firstWhere((r) => r.article.id == 'mf-$e1');
    expect(changed.article.title, '新标题');
    expect(changed.article.isRead, true);
    expect(rows.length, 2);
  });

  test('feeds removed on server are deleted locally with articles', () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    server.addEntry(feedId: fid);
    await puller.pull(client);
    expect(await db.allFeeds(), isNotEmpty);

    await db.writeSetting(MinifluxPuller.lossProtectKey, 'false');
    server.feeds.remove(fid);
    server.entries.clear();
    final summary = await puller.pull(client);

    expect(summary.serverFeeds, 0);
    expect(await db.allFeeds(), isEmpty);
    expect(await db.articlesPage(), isEmpty);

    final readded = server.addFeed(url: 'https://e.com/f');
    server.addEntry(feedId: readded, title: '新');
    await puller.pull(client);
    final mirrored = await db.allFeeds();
    expect(mirrored.single.id, 'mf-$readded');
    expect((await db.articlesPage()).single.article.title, '新');
  });

  test('空订阅列表默认保护: 本地镜像与文章原样保留', () async {
    final fid = server.addFeed(url: 'https://e.com/f', title: '源A');
    server.addEntry(feedId: fid, title: '一文');
    await puller.pull(client);
    expect(await db.allFeeds(), hasLength(1));

    server.feeds.remove(fid);
    server.entries.clear();
    final summary = await puller.pull(client);

    expect(summary.serverFeeds, 0);
    expect(await db.allFeeds(), hasLength(1));
    expect((await db.articlesPage()).single.article.title, '一文');

    final readded = server.addFeed(url: 'https://e.com/f', title: '源A');
    server.addEntry(feedId: readded, title: '恢复');
    await puller.pull(client);
    expect((await db.allFeeds()).single.serverId, readded);
  });

  test('保护开启非空列表部分移除照常镜像删除', () async {
    final keep = server.addFeed(url: 'https://keep.com/f', title: '留');
    final drop = server.addFeed(url: 'https://drop.com/f', title: '删');
    server.addEntry(feedId: keep, title: '留文');
    server.addEntry(feedId: drop, title: '删文');
    await puller.pull(client);
    expect(await db.allFeeds(), hasLength(2));

    server.feeds.remove(drop);
    server.entries.removeWhere((_, e) => e['feed_id'] == drop);
    await puller.pull(client);

    final mirrored = await db.allFeeds();
    expect(mirrored.single.serverId, keep);
    expect((await db.articlesPage()).single.article.title, '留文');
  });

  test('entries of unknown feeds are skipped', () async {
    server.addFeed(url: 'https://e.com/f');
    server.addEntry(feedId: 99999, title: '孤儿');
    final summary = await puller.pull(client);
    expect(summary.newArticles, 0);
    expect(await db.articlesPage(), isEmpty);
  });

  test('failed feeds surface error count in summary and mirror', () async {
    server.addFeed(
      url: 'https://e.com/bad',
      error: 'timeout',
      errorCount: 3,
    );
    final summary = await puller.pull(client);
    expect(summary.failedFeeds, 1);
    final feed = (await db.allFeeds()).single;
    expect(feed.errorCount, 3);
    expect(feed.lastError, 'timeout');
  });

  test('flushReadOps keeps order, batches same-status entries only',
      () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    final e1 = server.addEntry(feedId: fid);
    final e2 = server.addEntry(feedId: fid);
    final e3 = server.addEntry(feedId: fid);
    await db.appendReadOps([
      const ReadOp.feed(7),
      ReadOp.entry(e1, 'unread'),
      ReadOp.entry(e2, 'unread'),
      ReadOp.entry(e3, 'read'),
      const ReadOp.category(1),
      const ReadOp.user(),
    ]);

    await puller.flushReadOps(client);

    final puts = server.requests.where((r) => r.method == 'PUT').toList();
    expect(puts.map((r) => r.url.path).toList(), [
      '/v1/feeds/7/mark-all-as-read',
      '/v1/entries',
      '/v1/entries',
      '/v1/categories/1/mark-all-as-read',
      '/v1/users/42/mark-all-as-read',
    ]);
    expect(jsonDecode(puts[1].body), {
      'entry_ids': [e1, e2],
      'status': 'unread',
    });
    expect(jsonDecode(puts[2].body), {
      'entry_ids': [e3],
      'status': 'read',
    });
    expect(await db.pendingReadOps(), isEmpty);
  });

  test('flush failure keeps the remainder queued in order', () async {
    await db.appendReadOps([
      const ReadOp.feed(7),
      const ReadOp.entry(11, 'read'),
    ]);
    server.failStatus = 500;
    server.failPathPrefix = '/v1/entries';

    await expectLater(
      puller.flushReadOps(client),
      throwsA(isA<MinifluxException>()),
    );

    final left = await db.pendingReadOps();
    expect(left.single.kind, 'entry');
    expect(left.single.id, 11);
  });

  test('pull flushes queued ops before mirroring server state', () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(feedId: fid, status: 'unread');
    await db.appendReadOps([ReadOp.entry(eid, 'read')]);

    await puller.pull(client);

    final putIndex = server.requests.indexWhere(
      (r) => r.method == 'PUT' && r.url.path == '/v1/entries',
    );
    final getIndex = server.requests.indexWhere(
      (r) => r.url.path == '/v1/entries' && r.method == 'GET',
    );
    expect(putIndex, greaterThanOrEqualTo(0));
    expect(putIndex, lessThan(getIndex));
    expect((await db.articleById('mf-$eid'))!.isRead, true);
  });

  test('star sync: first seen stamps starredAt, unstar arrives incrementally',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final e1 = server.addEntry(
      feedId: fid,
      starred: true,
      changedAtMs: now - 100000,
    );
    final e2 = server.addEntry(feedId: fid, changedAtMs: now - 90000);

    await puller.pull(client);
    final first = (await db.articleById('mf-$e1'))!;
    expect(first.starred, true);
    expect(first.starredAt, greaterThan(0));
    expect((await db.articleById('mf-$e2'))!.starred, false);

    server.requests.clear();
    server.entries[e1]!['starred'] = false;
    server.entries[e1]!['changed_at'] = iso(now);
    await puller.pull(client);

    final gets = server.requests
        .where((r) => r.method == 'GET' && r.url.path == '/v1/entries')
        .toList();
    expect(gets, hasLength(1));
    expect(gets.single.url.queryParameters['changed_after'], isNotNull);
    expect(gets.single.url.queryParameters.containsKey('starred'), false);
    final after = (await db.articleById('mf-$e1'))!;
    expect(after.starred, false);
    expect(after.starredAt, 0);

    server.entries[e1]!['starred'] = true;
    server.entries[e1]!['changed_at'] = iso(now + 1000);
    await puller.pull(client);
    final restarred = (await db.articleById('mf-$e1'))!;
    expect(restarred.starred, true);
    expect(restarred.starredAt, greaterThan(0));
  });

  test('star baseline backfills pre-cursor stars exactly once', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      starred: true,
      changedAtMs: now - 2000000,
    );
    await db.writeSetting(
      MinifluxPuller.cursorKey,
      '${now - 1000000}',
    );

    await puller.pull(client);

    final gets = server.requests
        .where((r) => r.method == 'GET' && r.url.path == '/v1/entries')
        .toList();
    expect(gets.where((r) => r.url.queryParameters['starred'] == 'true'),
        hasLength(1));
    expect(gets.first.url.queryParameters['changed_after'], isNotNull);
    final row = (await db.articleById('mf-$eid'))!;
    expect(row.starred, true);
    expect(row.starredAt, greaterThan(0));
    expect(await db.readSetting(MinifluxPuller.starBackfillKey), 'true');

    server.requests.clear();
    await puller.pull(client);
    final secondGets = server.requests
        .where((r) => r.method == 'GET' && r.url.path == '/v1/entries')
        .toList();
    expect(
      secondGets.every((r) => !r.url.queryParameters.containsKey('starred')),
      true,
    );
  });

  test('expiry unstars on server after retention, strict cutoff', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    const dayMs = 24 * 3600 * 1000;
    final fid = server.addFeed(url: 'https://e.com/f');
    final old = server.addEntry(
      feedId: fid,
      starred: true,
      changedAtMs: now - 100000,
    );
    final edge = server.addEntry(
      feedId: fid,
      starred: true,
      changedAtMs: now - 90000,
    );
    await puller.pull(client);
    await db.setStarred(
        'mf-$old', true, now - starRetentionDefaultDays * dayMs - 1000);
    await db.setStarred(
        'mf-$edge', true, now - starRetentionDefaultDays * dayMs + 60000);

    server.requests.clear();
    await puller.pull(client);

    final unstarPuts = server.requests
        .where((r) => r.method == 'PUT' && r.url.path == '/v1/entries')
        .map((r) => jsonDecode(r.body) as Map<String, dynamic>)
        .where((b) => b['starred'] == false)
        .toList();
    expect(unstarPuts, hasLength(1));
    expect(unstarPuts.single['entry_ids'], [old]);
    expect(server.entries[old]!['starred'], false);
    expect((await db.articleById('mf-$old'))!.starred, false);
    expect((await db.articleById('mf-$old'))!.title, '文 $old');
    expect((await db.articleById('mf-$edge'))!.starred, true);
    expect(server.entries[edge]!['starred'], true);
  });

  test('expiry respects retention setting clamp', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    const dayMs = 24 * 3600 * 1000;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(feedId: fid, starred: true);
    await puller.pull(client);
    await db.writeSetting(MinifluxPuller.starRetentionDaysKey, '1');
    await db.setStarred('mf-$eid', true, now - 2 * dayMs);

    await puller.pull(client);

    expect(server.entries[eid]!['starred'], false);
    expect((await db.articleById('mf-$eid'))!.starred, false);
  });

  test('expiry failure queues unstar ops and still removes locally',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(feedId: fid, starred: true);
    await puller.pull(client);
    await db.setStarred(
        'mf-$eid', true, now - (starRetentionDefaultDays + 1) * 24 * 3600 * 1000);
    server.failStatus = 500;
    server.failPathPrefix = '/v1/entries';

    final removed = await puller.expireStarred(client);

    expect(removed, 1);
    expect((await db.articleById('mf-$eid'))!.starred, false);
    final ops = await db.pendingReadOps();
    expect(ops.single.kind, 'star');
    expect(ops.single.id, eid);
    expect(ops.single.status, 'unstar');

    server.failStatus = null;
    server.failPathPrefix = null;
    await puller.flushReadOps(client);
    expect(server.entries[eid]!['starred'], false);
    expect(await db.pendingReadOps(), isEmpty);
  });

  test('flush merges adjacent star ops only, keeps ordering', () async {
    await db.appendReadOps([
      const ReadOp.star(1, 'star'),
      const ReadOp.star(2, 'star'),
      const ReadOp.star(1, 'unstar'),
      const ReadOp.star(3, 'star'),
    ]);

    await puller.flushReadOps(client);

    final puts = server.requests
        .where((r) => r.method == 'PUT' && r.url.path == '/v1/entries')
        .map((r) => jsonDecode(r.body) as Map<String, dynamic>)
        .toList();
    expect(puts, [
      {'entry_ids': [1, 2], 'starred': true},
      {'entry_ids': [1], 'starred': false},
      {'entry_ids': [3], 'starred': true},
    ]);
    expect(await db.pendingReadOps(), isEmpty);
  });

  test('entries paging requests desc order, star baseline requests id asc',
      () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    server.addEntry(feedId: fid, starred: true);

    await puller.pull(client);

    final gets = server.requests
        .where((r) => r.method == 'GET' && r.url.path == '/v1/entries')
        .toList();
    final incremental =
        gets.where((r) => r.url.queryParameters['starred'] != 'true');
    expect(incremental, isNotEmpty);
    for (final r in incremental) {
      expect(r.url.queryParameters['order'], 'changed_at');
      expect(r.url.queryParameters['direction'], 'desc');
    }
    final baseline =
        gets.firstWhere((r) => r.url.queryParameters['starred'] == 'true');
    expect(baseline.url.queryParameters['order'], 'id');
    expect(baseline.url.queryParameters['direction'], 'asc');
  });

  test('shield keeps mid-pull local read/star against stale server snapshot',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      status: 'unread',
      changedAtMs: now - 1000,
    );
    await puller.pull(client);
    expect((await db.articleById('mf-$eid'))!.isRead, false);

    server.entriesGetDelay = const Duration(milliseconds: 300);
    final pulling = puller.pull(client);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await db.setRead('mf-$eid', true);
    await db.setStarred('mf-$eid', true, now);
    await db.appendReadOps([
      ReadOp.entry(eid, 'read'),
      ReadOp.star(eid, 'star'),
    ]);
    await pulling;

    final row = (await db.articleById('mf-$eid'))!;
    expect(row.isRead, true);
    expect(row.starred, true);
    expect(row.starredAt, now);
    expect((await db.pendingReadOps()).length, 2);
    expect(server.entries[eid]!['status'], 'unread');
  });

  test('shield: pending mark-user-read keeps local reads during pull',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      status: 'unread',
      changedAtMs: now - 1000,
    );
    await puller.pull(client);

    server.entriesGetDelay = const Duration(milliseconds: 300);
    final pulling = puller.pull(client);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await db.setRead('mf-$eid', true);
    await db.appendReadOps([const ReadOp.user()]);
    await pulling;

    expect((await db.articleById('mf-$eid'))!.isRead, true);
  });

  test('no shield without queued ops: server snapshot wins on divergence',
      () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      status: 'unread',
      changedAtMs: now - 1000,
    );
    await puller.pull(client);
    await db.setRead('mf-$eid', true);

    await puller.pull(client);

    expect((await db.articleById('mf-$eid'))!.isRead, false);
  });

  test('flush removes only pushed prefix, concurrent append survives',
      () async {
    final fid = server.addFeed(url: 'https://e.com/f');
    final e1 = server.addEntry(feedId: fid);
    final e2 = server.addEntry(feedId: fid);
    await db.appendReadOps([ReadOp.entry(e1, 'read')]);

    server.entriesPutDelay = const Duration(milliseconds: 300);
    final flushing = puller.flushReadOps(client);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await db.appendReadOps([ReadOp.entry(e2, 'read')]);
    await flushing;

    expect(server.entries[e1]!['status'], 'read');
    expect(server.entries[e2]!['status'], 'unread');
    final left = await db.pendingReadOps();
    expect(left.single.id, e2);
  });
}