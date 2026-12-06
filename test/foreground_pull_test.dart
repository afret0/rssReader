import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';

import 'fake_miniflux_server.dart';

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

  test('距上次拉取不足 30 秒时前台拉取被防抖', () async {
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
}