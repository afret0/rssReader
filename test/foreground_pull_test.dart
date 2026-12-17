import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';

import 'fake_miniflux_server.dart';

Future<(AppDb, FakeMinifluxServer, AppStore, int)> _configuredStore() async {
  final db = AppDb(NativeDatabase.memory());
  final server = FakeMinifluxServer();
  final store = AppStore(db, httpClient: MockClient(server.handle));
  await store.init();
  store.minifluxBaseUrl = 'http://fake';
  store.minifluxUsername = 'u';
  store.minifluxPassword = 'p';
  final now = DateTime.now().millisecondsSinceEpoch;
  final fid = server.addFeed(url: 'https://e.com/f');
  final eid = server.addEntry(
    feedId: fid,
    publishedAtMs: now - 500000,
    changedAtMs: now - 100000,
    createdAtMs: now - 400000,
  );
  return (db, server, store, eid);
}

int _pullCount(FakeMinifluxServer server) => server.requests
    .where((r) => r.method == 'GET' && r.url.path == '/v1/feeds')
    .length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('回到前台触发拉取，手机已读同步进镜像', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      publishedAtMs: now - 500000,
      changedAtMs: now - 100000,
      createdAtMs: now - 400000,
    );
    await db.upsertFeed(FeedsCompanion.insert(
      id: 'mf-$fid',
      serverId: Value(fid),
      url: 'https://e.com/f',
      createAt: now,
    ));
    await db.upsertArticle(ArticlesCompanion.insert(
      id: 'mf-$eid',
      feedId: 'mf-$fid',
      title: '文',
      publishedAt: now - 500000,
      fetchedAt: now - 400000,
      changedAt: Value(now - 100000),
    ));
    server.entries[eid]!['status'] = 'read';
    server.entries[eid]!['changed_at'] = iso(now - 50000);

    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (var i = 0; i < 200; i++) {
      if ((await db.articleById('mf-$eid'))!.isRead) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect((await db.articleById('mf-$eid'))!.isRead, true);
    store.dispose();
    await db.close();
  });

  test('距上次拉取不足 5 秒时前台拉取被防抖', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    final now = DateTime.now().millisecondsSinceEpoch;
    final fid = server.addFeed(url: 'https://e.com/f');
    final eid = server.addEntry(
      feedId: fid,
      publishedAtMs: now - 500000,
      changedAtMs: now - 100000,
      createdAtMs: now - 400000,
    );
    await store.refreshAll(manual: true);
    expect((await db.articleById('mf-$eid'))!.isRead, false);

    server.entries[eid]!['status'] = 'read';
    server.entries[eid]!['changed_at'] = iso(now);
    await store.onAppForeground();

    expect((await db.articleById('mf-$eid'))!.isRead, false);
    store.dispose();
    await db.close();
  });

  test('未配置服务器时前台拉取不发请求', () async {
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();

    await store.onAppForeground();

    expect(server.requests, isEmpty);
    store.dispose();
    await db.close();
  });

  test('距上次拉取超过 5 秒时回前台立即拉取', () async {
    final (db, server, store, eid) = await _configuredStore();
    await store.refreshAll(manual: true);
    expect((await db.articleById('mf-$eid'))!.isRead, false);

    server.entries[eid]!['status'] = 'read';
    server.entries[eid]!['changed_at'] =
        iso(DateTime.now().millisecondsSinceEpoch);
    await Future<void>.delayed(
      AppStore.foregroundPullMinGap + const Duration(milliseconds: 300),
    );
    await store.onAppForeground();

    expect((await db.articleById('mf-$eid'))!.isRead, true);
    store.dispose();
    await db.close();
  });

  test('拉取进行中回前台时本轮结束后补拉一轮', () async {
    final (db, server, store, eid) = await _configuredStore();
    server.entriesGetDelay = const Duration(milliseconds: 120);
    final first = store.refreshAll(manual: false);
    await store.onAppForeground();
    final firstSummary = await first;
    final afterFirst = _pullCount(server);

    for (var i = 0; i < 300; i++) {
      if (!identical(store.lastRefresh, firstSummary) && !store.refreshing) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(_pullCount(server), greaterThan(afterFirst));
    expect(store.refreshing, false);
    expect((await db.articleById('mf-$eid'))!.isRead, false);
    store.dispose();
    await db.close();
  });

  test('前台轮询计数未变不拉取，别台已读后才拉', () async {
    final (db, server, store, eid) = await _configuredStore();
    await store.refreshAll(manual: true);
    await store.pollServerChange();
    final baseline = _pullCount(server);

    await store.pollServerChange();
    expect(_pullCount(server), baseline);
    expect((await db.articleById('mf-$eid'))!.isRead, false);

    server.entries[eid]!['status'] = 'read';
    server.entries[eid]!['changed_at'] =
        iso(DateTime.now().millisecondsSinceEpoch);
    await store.pollServerChange();

    expect(_pullCount(server), baseline + 1);
    expect((await db.articleById('mf-$eid'))!.isRead, true);
    store.dispose();
    await db.close();
  });

  test('计数未变但有待推已读时轮询仍拉取补推', () async {
    final (db, server, store, eid) = await _configuredStore();
    await store.refreshAll(manual: true);
    await store.pollServerChange();
    await db.appendReadOps([ReadOp.entry(eid, 'read')]);

    await store.pollServerChange();

    expect(server.entries[eid]!['status'], 'read');
    expect(await db.pendingReadOps(), isEmpty);
    store.dispose();
    await db.close();
  });

  test('应用退到后台时轮询不发请求', () async {
    final (db, server, store, eid) = await _configuredStore();
    await store.refreshAll(manual: true);
    server.entries[eid]!['status'] = 'read';
    server.entries[eid]!['changed_at'] =
        iso(DateTime.now().millisecondsSinceEpoch);
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final before = server.requests.length;

    await store.pollServerChange();

    expect(server.requests.length, before);
    expect((await db.articleById('mf-$eid'))!.isRead, false);
    store.dispose();
    await db.close();
  });
}