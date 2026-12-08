import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/miniflux_puller.dart';
import 'package:rss_reader/state/app_store.dart';

import 'fake_miniflux_server.dart';

Future<void> _until(Future<bool> Function() cond) async {
  for (var i = 0; i < 200; i++) {
    if (await cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDb db;
  late FakeMinifluxServer server;
  late AppStore store;
  late int fid;

  setUp(() async {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    fid = server.addFeed(url: 'https://e.com/f');
  });

  tearDown(() async {
    store.dispose();
    await db.close();
  });

  test('toggleStar optimistic local write then server push', () async {
    final eid = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);

    await store.toggleStar('mf-$eid');

    expect((await db.articleById('mf-$eid'))!.starred, true);
    expect(store.items.single.article.starred, true);
    await _until(() async => server.entries[eid]!['starred'] == true);
    await _until(() async => store.starredCount == 1);
    await _until(() async => (await db.pendingReadOps()).isEmpty);

    await store.toggleStar('mf-$eid');

    expect((await db.articleById('mf-$eid'))!.starred, false);
    expect((await db.articleById('mf-$eid'))!.starredAt, 0);
    await _until(() async => server.entries[eid]!['starred'] == false);
    await _until(() async => store.starredCount == 0);
    await _until(() async => (await db.pendingReadOps()).isEmpty);
  });

  test('toggleStar push failure queues star op, local stays optimistic',
      () async {
    final eid = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);
    server.failStatus = 500;
    server.failPathPrefix = '/v1/entries';

    await store.toggleStar('mf-$eid');
    await _until(() async => (await db.pendingReadOps()).isNotEmpty);

    expect((await db.articleById('mf-$eid'))!.starred, true);
    expect(server.entries[eid]!['starred'], false);
    final op = (await db.pendingReadOps()).single;
    expect(op.kind, 'star');
    expect(op.id, eid);
    expect(op.status, 'star');
  });

  test('starred scope lists only starred, unstar removes from scope',
      () async {
    final e1 = server.addEntry(feedId: fid, starred: true);
    final e2 = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);

    await store.setScope(ViewScope.starred);

    expect(store.scopeTitle(), '收藏');
    expect(store.items.map((e) => e.article.id), ['mf-$e1']);
    expect(store.scope.kind, ScopeKind.starred);

    await store.toggleStar('mf-$e1');

    expect(store.items, isEmpty);
    expect((await db.articleById('mf-$e2'))!.starred, false);
  });

  test('starred scope survives restart via scope settings', () async {
    server.addEntry(feedId: fid, starred: true);
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.starred);

    final store2 = AppStore(db, httpClient: MockClient(server.handle));
    await store2.init();
    expect(store2.scope.kind, ScopeKind.starred);
    store2.dispose();
  });

  test('markAllReadInScope in starred scope sends entry batches only',
      () async {
    final e1 = server.addEntry(feedId: fid, starred: true);
    final e2 = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope.starred);
    server.requests.clear();

    final n = await store.markAllReadInScope();
    await _until(() async => server.entries[e1]!['status'] == 'read');

    expect(n, 1);
    expect(server.entries[e2]!['status'], 'unread');
    final paths = server.requests.map((r) => r.url.path).toSet();
    expect(paths.contains('/v1/users/42/mark-all-as-read'), false);
    expect(paths.contains('/v1/entries'), true);
    final put = server.requests.firstWhere(
      (r) => r.method == 'PUT' && r.url.path == '/v1/entries',
    );
    expect(jsonDecode(put.body), {
      'entry_ids': [e1],
      'status': 'read',
    });
  });

  test('setStarRetentionDays clamps and persists', () async {
    await store.setStarRetentionDays(0);
    expect(store.starRetentionDays, starRetentionMinDays);
    expect(
      await db.readSetting(MinifluxPuller.starRetentionDaysKey),
      '$starRetentionMinDays',
    );
    await store.setStarRetentionDays(999);
    expect(store.starRetentionDays, starRetentionMaxDays);
    await store.setStarRetentionDays(30);
    expect(store.starRetentionDays, 30);
    expect(
      await db.readSetting(MinifluxPuller.starRetentionDaysKey),
      '30',
    );
  });

  test('init restores retention days with clamp', () async {
    await db.writeSetting(MinifluxPuller.starRetentionDaysKey, 'abc');
    final store2 = AppStore(db, httpClient: MockClient(server.handle));
    await store2.init();
    expect(store2.starRetentionDays, starRetentionDefaultDays);
    store2.dispose();
  });

  test('openArticle read op durable before push, pull cannot revert it',
      () async {
    final eid = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);

    server.entriesGetDelay = const Duration(milliseconds: 300);
    final pulling = store.refreshAll(manual: true);
    await store.openArticle('mf-$eid');

    final queued = await db.pendingReadOps();
    expect(queued.single.kind, 'entry');
    expect(queued.single.id, eid);
    expect(queued.single.status, 'read');

    await pulling;
    expect((await db.articleById('mf-$eid'))!.isRead, true);
    await _until(() async => server.entries[eid]!['status'] == 'read');
    await _until(() async => (await db.pendingReadOps()).isEmpty);
  });

  test('markAllReadInScope feed scope durable entry ops, cleared after',
      () async {
    final eid = server.addEntry(feedId: fid);
    await store.refreshAll(manual: true);
    await store.setScope(ViewScope(ScopeKind.feed, feedId: 'mf-$fid'));

    server.entriesGetDelay = const Duration(milliseconds: 300);
    final pulling = store.refreshAll(manual: true);
    final n = await store.markAllReadInScope();

    expect(n, 1);
    final queued = await db.pendingReadOps();
    expect(queued.single.kind, 'entry');
    expect(queued.single.id, eid);
    expect(queued.single.status, 'read');

    await pulling;
    await _until(() async => (await db.pendingReadOps()).isEmpty);
    final put = server.requests.firstWhere(
      (r) => r.method == 'PUT' && r.url.path == '/v1/entries',
    );
    expect(jsonDecode(put.body), {
      'entry_ids': [eid],
      'status': 'read',
    });
    expect(
      server.requests
          .where((r) => r.url.path.endsWith('/mark-all-as-read')),
      isEmpty,
    );
    await _until(() async => server.entries[eid]!['status'] == 'read');
  });

  test('markAllReadInScope covers future-dated entries in feed and group',
      () async {
    final future = DateTime.now().millisecondsSinceEpoch + 86400000;
    final eid = server.addEntry(feedId: fid, publishedAtMs: future);
    final gid = server.addCategory('图');
    final gfid = server.addFeed(url: 'https://e.com/g', categoryId: gid);
    final geid = server.addEntry(feedId: gfid, publishedAtMs: future);
    await store.refreshAll(manual: true);

    await store.setScope(ViewScope(ScopeKind.feed, feedId: 'mf-$fid'));
    expect(await store.markAllReadInScope(), 1);
    await _until(() async => server.entries[eid]!['status'] == 'read');

    await store.setScope(ViewScope(ScopeKind.group, groupName: '图'));
    expect(await store.markAllReadInScope(), 1);
    await _until(() async => server.entries[geid]!['status'] == 'read');

    expect(
      server.requests
          .where((r) => r.url.path.endsWith('/mark-all-as-read')),
      isEmpty,
    );
    await _until(() async => (await db.pendingReadOps()).isEmpty);
    await store.refreshAll(manual: true);
    expect((await db.articleById('mf-$eid'))!.isRead, true);
    expect((await db.articleById('mf-$geid'))!.isRead, true);
  });
}