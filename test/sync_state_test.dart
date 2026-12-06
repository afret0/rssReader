import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/sync_model.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/sync_state.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('SyncState', () {
    late AppDb db;
    late SyncState sync;

    setUp(() async {
      db = AppDb(NativeDatabase.memory());
      sync = SyncState(read: db.readSetting, write: db.writeSetting, db: db);
      await sync.init();
    });
    tearDown(() async => db.close());

    Future<void> enableWebdav() async {
      await sync.saveConfig(
        provider: 'webdav',
        webdavUrl: 'https://dav.test/rss',
        webdavUser: 'u',
        webdavPass: 'p',
        httpClient: MockClient((req) async => http.Response('', 207)),
      );
    }

    test('init generates persistent device id', () async {
      expect(sync.device, isNotEmpty);
      expect(await db.readSetting(SyncState.deviceKey), sync.device);
    });

    test('saveConfig verifies then persists config', () async {
      await sync.saveConfig(
        provider: 's3',
        endpoint: 'http://127.0.0.1:9000',
        region: 'us-east-1',
        bucket: 'b',
        accessKey: 'a',
        secretKey: 's',
        httpClient: MockClient((req) async => http.Response('', 200)),
      );
      expect(sync.enabled, true);
      expect(await db.readSetting(SyncState.providerKey), 's3');
      expect(await db.readSetting(SyncState.s3BucketKey), 'b');
    });

    test('failed verify keeps previous provider and stored config',
        () async {
      await enableWebdav();
      await expectLater(
        sync.saveConfig(
          provider: 's3',
          endpoint: 'http://127.0.0.1:9000',
          region: 'us-east-1',
          bucket: 'b',
          accessKey: 'a',
          secretKey: 's',
          httpClient: MockClient((req) async => http.Response('', 403)),
        ),
        throwsA(isA<SyncFeedException>()),
      );
      expect(sync.provider, 'webdav');
      expect(await db.readSetting(SyncState.providerKey), 'webdav');
    });

    test('empty provider disables sync without network', () async {
      await enableWebdav();
      await sync.saveConfig(provider: '');
      expect(sync.enabled, false);
      expect(await db.readSetting(SyncState.providerKey), '');
    });

    test('syncNow records failure then success in settings', () async {
      await enableWebdav();
      final failed = await sync.syncNow(
        httpClient: MockClient((req) async => http.Response('', 500)),
      );
      expect(failed, isNull);
      expect(sync.lastError, contains('HTTP 500'));
      expect(await db.readSetting(SyncState.lastErrorKey), sync.lastError);

      final ok = await sync.syncNow(
        httpClient: MockClient((req) async {
          if (req.method == 'GET') return http.Response('', 404);
          return http.Response('', 201);
        }),
      );
      expect(ok, isNotNull);
      expect(sync.lastError, '');
      expect(sync.lastOkAt, greaterThan(0));
      expect(await db.readSetting(SyncState.lastErrorKey), '');
      expect(
        int.parse((await db.readSetting(SyncState.lastOkAtKey))!),
        sync.lastOkAt,
      );
    });

    test('syncNow skips when disabled or already running', () async {
      expect(await sync.syncNow(), isNull);
      await enableWebdav();
      final gate = Completer<void>();
      final slow = MockClient((req) async {
        await gate.future;
        if (req.method == 'GET') return http.Response('', 404);
        return http.Response('', 201);
      });
      final first = sync.syncNow(httpClient: slow);
      expect(sync.syncing, true);
      expect(await sync.syncNow(), isNull);
      gate.complete();
      expect(await first, isNotNull);
      expect(sync.syncing, false);
    });
  });

  testWidgets('settings sync card switches provider fields', (tester) async {
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    final sync = SyncState(read: db.readSetting, write: db.writeSetting, db: db);
    await sync.init();
    store.sync = sync;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
      ),
    );
    await tester.pump();
    await tester.ensureVisible(find.text('云同步'));
    await tester.pump();
    expect(find.text('尚未同步'), findsOneWidget);
    final syncBtn = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '立即同步'),
    );
    expect(syncBtn.onPressed, isNull);

    await tester.tap(find.text('不启用').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('WebDAV').last);
    await tester.pumpAndSettle();
    expect(
      find.text('服务器目录（如 https://dav.jianguoyun.com/dav/rssReader）'),
      findsOneWidget,
    );
    expect(find.text('AccessKey ID'), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}
