import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/update/app_version.dart';
import 'package:rss_reader/update/update_checker.dart';
import 'package:rss_reader/update/update_download.dart';

void main() {
  group('staleUpdatePackageNames', () {
    test('旧版本与同版本删, 新版本留作复用', () {
      expect(
        staleUpdatePackageNames([
          'rssReader_1.0.76.apk',
          'rssReader_1.0.77.apk',
          'rssReader_1.0.78.apk',
          'rssReader_1.0.7.apk',
        ], 'v1.0.77'),
        [
          'rssReader_1.0.76.apk',
          'rssReader_1.0.77.apk',
          'rssReader_1.0.7.apk',
        ],
      );
    });
    test('非更新包命名不动', () {
      expect(
        staleUpdatePackageNames([
          'rssReader_1.0.77.dmg',
          'rssReader_1.0.77_windows.zip',
          'rssReader_1.0.77.apk.tmp',
          'rssReader_x.y.z.apk',
          '其它.apk',
        ], 'v1.0.77'),
        isEmpty,
      );
    });
    test('当前版本不可解析时一律不删', () {
      expect(staleUpdatePackageNames(['rssReader_1.0.76.apk'], ''), isEmpty);
      expect(
          staleUpdatePackageNames(['rssReader_1.0.76.apk'], 'vabc'), isEmpty);
    });
  });

  late AppDb db;
  late AppStore store;
  late SilentUpdateDownload oldSilent;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
    store = AppStore(db);
    oldSilent = SilentUpdateDownload.instance;
    updateCurrentVersionOverride = () async => 'v1.0.0';
  });
  tearDown(() {
    updateCurrentVersionOverride = null;
    SilentUpdateDownload.instance = oldSilent;
  });

  Future<void> pumpUntil(WidgetTester tester, bool Function() cond,
      {int max = 400}) async {
    for (var i = 0; i < max && !cond(); i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(cond(), isTrue);
  }

  const release = UpdateRelease(
    version: '99.0.0',
    pageUrl: 'https://x',
    assets: [
      UpdateAsset(name: 'rssReader_99.0.0.dmg', url: 'https://x/dmg', size: 100),
    ],
  );

  SilentUpdateDownload manager({
    Completer<String>? gate,
    Future<String?> Function(String, int)? existingCheck,
    List<String>? downloads,
  }) {
    final m = SilentUpdateDownload(
      installSupported: true,
      existingCheck: existingCheck ?? (name, size) async => null,
      mirrorResolve: (version, asset) async => null,
      deletePackage: (n) async {},
      downloader: (url, name,
          {required void Function(int, int) onProgress,
          required bool Function() isCancelled}) {
        downloads?.add(name);
        return gate != null ? gate.future : Future.value('/p/$name');
      },
    );
    SilentUpdateDownload.instance = m;
    return m;
  }

  testWidgets('下载中不提醒, 就绪弹对话框, 30 分钟复查同版本不重复弹', (tester) async {
    await tester.runAsync(() => store.init());
    final gate = Completer<String>();
    final downloads = <String>[];
    manager(gate: gate, downloads: downloads);
    var fetches = 0;
    Future<UpdateRelease?> fetcher() async {
      fetches++;
      return release;
    }

    await tester.pumpWidget(RssApp(
      store: store,
      prefs: DbUpdatePrefs(db),
      updateFetcher: fetcher,
      updateCheckInterval: const Duration(minutes: 30),
    ));
    await pumpUntil(tester, () => fetches == 1);
    await pumpUntil(tester, () => downloads.isNotEmpty);
    expect(find.text('发现新版本 v99.0.0'), findsNothing);

    await tester.pump(const Duration(minutes: 30));
    await tester.pump(const Duration(minutes: 30));
    expect(fetches, 1);
    expect(downloads.length, 1);
    expect(find.text('发现新版本 v99.0.0'), findsNothing);

    gate.complete('/p/rssReader_99.0.0.dmg');
    await pumpUntil(
        tester, () => find.text('发现新版本 v99.0.0').evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('更新包已下载完成，点击立即更新直接安装'), findsOneWidget);
    String? prompted;
    var done = false;
    unawaited(db.readSetting(updatePromptedVersionKey).then((v) {
      prompted = v;
      done = true;
    }));
    await pumpUntil(tester, () => done);
    expect(prompted, '99.0.0');
    await tester.tap(find.text('以后再说'));
    await tester.pumpAndSettle();

    await tester.pump(const Duration(minutes: 30));
    await pumpUntil(tester, () => fetches == 2);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(find.text('发现新版本 v99.0.0'), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('已提醒过的版本跨重启复用包也不重弹', (tester) async {
    await tester.runAsync(() async {
      await store.init();
      await db.writeSetting(updatePromptedVersionKey, '99.0.0');
    });
    final downloads = <String>[];
    manager(
        existingCheck: (name, size) async => '/p/cached.dmg',
        downloads: downloads);
    var fetches = 0;
    Future<UpdateRelease?> fetcher() async {
      fetches++;
      return release;
    }

    await tester.pumpWidget(RssApp(
      store: store,
      prefs: DbUpdatePrefs(db),
      updateFetcher: fetcher,
      updateCheckInterval: const Duration(minutes: 30),
    ));
    await pumpUntil(tester, () => fetches == 1);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(downloads, isEmpty);
    expect(find.text('发现新版本 v99.0.0'), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}