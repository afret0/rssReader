import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';

import 'fake_miniflux_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDb db;
  late FakeMinifluxServer server;
  late AppStore store;
  late int fidA;
  late int fidB;

  setUp(() async {
    db = AppDb(NativeDatabase.memory());
    server = FakeMinifluxServer();
    store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    fidA = server.addFeed(url: 'https://e.com/a');
    fidB = server.addFeed(url: 'https://e.com/b');
    await store.refreshAll(manual: true);
  });

  tearDown(() async {
    store.dispose();
    await db.close();
  });

  ViewScope feedScope(int fid) => ViewScope(ScopeKind.feed, feedId: 'mf-$fid');

  test('scope switches record history and back walks it then stops', () async {
    expect(store.canGoBackScope, isFalse);
    await store.setScope(feedScope(fidA));
    await store.setScope(feedScope(fidB));
    expect(store.canGoBackScope, isTrue);

    await store.backScope();
    expect(store.scope, feedScope(fidA));
    await store.backScope();
    expect(store.scope, ViewScope.all);
    expect(store.canGoBackScope, isFalse);

    await store.backScope();
    expect(store.scope, ViewScope.all);
  });

  test('same-scope setScope does not grow history', () async {
    await store.setScope(feedScope(fidA));
    await store.setScope(feedScope(fidA));
    await store.backScope();
    expect(store.scope, ViewScope.all);
    expect(store.canGoBackScope, isFalse);
  });

  test('deleteFeed prunes its back entries', () async {
    await store.setScope(feedScope(fidA));
    await store.setScope(feedScope(fidB));
    await store.removeFeed('mf-$fidA');
    await store.backScope();
    expect(store.scope, ViewScope.all);
    expect(store.canGoBackScope, isFalse);
  });

  test('deleting current feed falls back without recording', () async {
    await store.setScope(feedScope(fidA));
    await store.removeFeed('mf-$fidA');
    expect(store.scope, ViewScope.all);
    expect(store.canGoBackScope, isFalse);
  });

  test('renameGroup migrates back entries', () async {
    final cid = server.addCategory('G');
    final fid = server.addFeed(url: 'https://e.com/g', categoryId: cid);
    await store.refreshAll(manual: true);
    await store.setScope(const ViewScope(ScopeKind.group, groupName: 'G'));
    await store.setScope(feedScope(fid));
    await store.renameGroup('G', 'H');
    await store.backScope();
    expect(store.scope, const ViewScope(ScopeKind.group, groupName: 'H'));
  });

  test('server switch clears back history', () async {
    await store.setScope(feedScope(fidA));
    expect(store.canGoBackScope, isTrue);
    await store.saveMinifluxConfig(
      baseUrl: 'http://other',
      username: 'u',
      password: 'p',
      httpClient: MockClient(server.handle),
    );
    expect(store.scope, ViewScope.all);
    expect(store.canGoBackScope, isFalse);
    for (var i = 0; i < 200 && store.refreshing; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
}
