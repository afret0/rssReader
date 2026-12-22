import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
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
  late int fa;
  late int fb;
  late int now;

  setUp(() async {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    fa = server.addFeed(url: 'https://e.com/a');
    fb = server.addFeed(url: 'https://e.com/b');
    now = DateTime.now().millisecondsSinceEpoch;
  });

  tearDown(() async {
    store.dispose();
    await db.close();
  });

  test('same title keeps earliest fetched copy, duplicate auto-marked read',
      () async {
    final early = server.addEntry(
      feedId: fa,
      title: ' 相同文章 ',
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final dup = server.addEntry(
      feedId: fb,
      title: '相同文章',
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );
    final other = server.addEntry(
      feedId: fb,
      title: '别的文章',
      createdAtMs: now - 500,
      changedAtMs: now - 500,
    );

    await store.refreshAll(manual: true);

    expect(store.dedupEnabled, isTrue);
    expect(
      store.items.map((e) => e.article.id).toSet(),
      {'mf-$early', 'mf-$other'},
    );
    expect((await db.articleById('mf-$dup'))!.isRead, isTrue);
    expect((await db.articleById('mf-$early'))!.isRead, isFalse);
    await _until(() async => server.entries[dup]!['status'] == 'read');
    expect(server.entries[early]!['status'], 'unread');
    await _until(() async => (await db.pendingReadOps()).isEmpty);

    await store.setScope(ViewScope.unread);
    expect(
      store.items.map((e) => e.article.id).toSet(),
      {'mf-$early', 'mf-$other'},
    );
  });

  test('starred copy wins over earlier fetched copy', () async {
    final early = server.addEntry(
      feedId: fa,
      title: '相同文章',
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final starred = server.addEntry(
      feedId: fb,
      title: '相同文章',
      starred: true,
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );

    await store.refreshAll(manual: true);

    expect(store.items.single.article.id, 'mf-$starred');
    expect((await db.articleById('mf-$early'))!.isRead, isTrue);
    await _until(() async => server.entries[early]!['status'] == 'read');
    await store.setScope(ViewScope.starred);
    expect(store.items.single.article.id, 'mf-$starred');
    await _until(() async => store.starredCount == 1);
  });

  test('starred duplicate is hidden but exempt from auto-read', () async {
    final early = server.addEntry(
      feedId: fa,
      title: '相同文章',
      starred: true,
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final dup = server.addEntry(
      feedId: fb,
      title: '相同文章',
      starred: true,
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );

    await store.refreshAll(manual: true);

    expect(store.items.single.article.id, 'mf-$early');
    expect((await db.articleById('mf-$dup'))!.isRead, isFalse);
    expect(server.entries[dup]!['status'], 'unread');
    expect((await db.articleById('mf-$dup'))!.starred, isTrue);
  });

  test('read and unread ops propagate to same-title copies', () async {
    final early = server.addEntry(
      feedId: fa,
      title: '相同文章',
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final dup = server.addEntry(
      feedId: fb,
      title: '相同文章',
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );
    await store.refreshAll(manual: true);
    await _until(() async => server.entries[dup]!['status'] == 'read');

    await store.toggleRead('mf-$early');
    expect((await db.articleById('mf-$early'))!.isRead, isTrue);
    await _until(() async => server.entries[early]!['status'] == 'read');

    await store.toggleRead('mf-$early');
    expect((await db.articleById('mf-$early'))!.isRead, isFalse);
    expect((await db.articleById('mf-$dup'))!.isRead, isFalse);
    await _until(() async => server.entries[early]!['status'] == 'unread');
    await _until(() async => server.entries[dup]!['status'] == 'unread');
    await _until(() async => (await db.pendingReadOps()).isEmpty);
  });

  test('star ops propagate to same-title copies', () async {
    final early = server.addEntry(
      feedId: fa,
      title: '相同文章',
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final dup = server.addEntry(
      feedId: fb,
      title: '相同文章',
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );
    await store.refreshAll(manual: true);

    await store.toggleStar('mf-$early');
    expect((await db.articleById('mf-$dup'))!.starred, isTrue);
    await _until(() async => server.entries[dup]!['starred'] == true);
    await _until(() async => store.starredCount == 1);

    await store.toggleStar('mf-$early');
    expect((await db.articleById('mf-$dup'))!.starred, isFalse);
    await _until(() async => server.entries[dup]!['starred'] == false);
    await _until(() async => store.starredCount == 0);
    await _until(() async => (await db.pendingReadOps()).isEmpty);
  });

  test('toggle off restores copies and stops propagation, on sweeps again',
      () async {
    final early = server.addEntry(
      feedId: fa,
      title: '相同文章',
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final dup = server.addEntry(
      feedId: fb,
      title: '相同文章',
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );
    await store.refreshAll(manual: true);
    await _until(() async => server.entries[dup]!['status'] == 'read');

    await store.setDedupEnabled(false);
    expect(await db.readSetting(AppStore.dedupEnabledKey), 'false');
    expect(store.items.length, 2);

    await store.toggleRead('mf-$dup');
    expect((await db.articleById('mf-$dup'))!.isRead, isFalse);
    await store.openArticle('mf-$early');
    expect((await db.articleById('mf-$dup'))!.isRead, isFalse);
    await _until(() async => (await db.pendingReadOps()).isEmpty);

    await store.setDedupEnabled(true);
    expect(await db.readSetting(AppStore.dedupEnabledKey), 'true');
    expect(store.items.single.article.id, 'mf-$early');
    expect((await db.articleById('mf-$dup'))!.isRead, isTrue);
    await _until(() async => server.entries[dup]!['status'] == 'read');
  });

  test('empty titles never dedup, disabled flag survives restart', () async {
    final a = server.addEntry(
      feedId: fa,
      title: '',
      createdAtMs: now - 200000,
      changedAtMs: now - 200000,
    );
    final b = server.addEntry(
      feedId: fb,
      title: '  ',
      createdAtMs: now - 1000,
      changedAtMs: now - 1000,
    );
    await store.refreshAll(manual: true);
    expect(store.items.length, 2);
    expect((await db.articleById('mf-$a'))!.isRead, isFalse);
    expect((await db.articleById('mf-$b'))!.isRead, isFalse);

    await store.setDedupEnabled(false);
    final reopened = AppStore(db, httpClient: MockClient(server.handle));
    await reopened.init();
    expect(reopened.dedupEnabled, isFalse);
    reopened.dispose();
  });
}