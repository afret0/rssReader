import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/update/app_version.dart';
import 'package:rss_reader/update/update_checker.dart';
import 'package:rss_reader/update/update_download.dart';
import 'package:rss_reader/update/update_flow.dart';

const release = UpdateRelease(
  version: '9.9.9',
  pageUrl: 'https://example.com/release',
  assets: [
    UpdateAsset(name: 'rssReader_9.9.9.dmg', url: 'https://x/dmg', size: 100),
  ],
);

const noAsset = UpdateRelease(
    version: '9.9.9', pageUrl: 'https://example.com/release', assets: []);

void main() {
  late AppDb db;
  late DbUpdatePrefs prefs;
  late SilentUpdateDownload oldSilent;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
    prefs = DbUpdatePrefs(db);
    oldSilent = SilentUpdateDownload.instance;
    updateCurrentVersionOverride = () async => 'v1.0.0';
  });
  tearDown(() async {
    updateCurrentVersionOverride = null;
    SilentUpdateDownload.instance = oldSilent;
    await db.close();
  });

  Future<void> pumpUntil(WidgetTester tester, bool Function() cond,
      {int max = 200}) async {
    for (var i = 0; i < max && !cond(); i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(cond(), isTrue);
  }

  Future<BuildContext> pumpHost(WidgetTester tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Builder(builder: (c) {
        ctx = c;
        return const Scaffold(body: SizedBox());
      }),
    ));
    return ctx;
  }

  Future<String?> setting(WidgetTester tester, String key) async {
    String? v;
    var done = false;
    unawaited(db.readSetting(key).then((x) {
      v = x;
      done = true;
    }));
    await pumpUntil(tester, () => done);
    return v;
  }

  Future<void> writeSetting(WidgetTester tester, String key, String value) async {
    var done = false;
    unawaited(db.writeSetting(key, value).then((_) => done = true));
    await pumpUntil(tester, () => done);
  }

  Future<void> drain(WidgetTester tester, Future<void> f) async {
    var done = false;
    unawaited(f.then((_) => done = true));
    await pumpUntil(tester, () => done);
  }

  Future<void> showDialogReady(WidgetTester tester) async {
    await pumpUntil(
        tester, () => find.text('发现新版本 v9.9.9').evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> closeDialog(WidgetTester tester) async {
    await tester.tap(find.text('以后再说'));
    await tester.pumpAndSettle();
  }

  SilentUpdateDownload manager({
    Completer<String>? gate,
    bool installSupported = true,
    Future<String?> Function(String, int)? existingCheck,
    List<String>? deleted,
    List<String>? downloads,
  }) {
    final m = SilentUpdateDownload(
      installSupported: installSupported,
      existingCheck: existingCheck ?? (n, s) async => null,
      mirrorResolve: (version, asset) async => null,
      deletePackage: (n) async => deleted?.add(n),
      downloader: (url, name,
          {required onProgress, required isCancelled}) {
        downloads?.add(name);
        return gate != null ? gate.future : Future.value('/p/$name');
      },
    );
    SilentUpdateDownload.instance = m;
    return m;
  }

  testWidgets('下载完成前不提醒, 完成后弹升级对话框并记已提醒版本', (tester) async {
    final ctx = await pumpHost(tester);
    final gate = Completer<String>();
    final downloads = <String>[];
    manager(gate: gate, downloads: downloads);
    final f = checkUpdateSilently(prefs, ctx, fetcher: () async => release);
    await pumpUntil(tester, () => downloads.isNotEmpty);
    expect(find.text('发现新版本 v9.9.9'), findsNothing);
    expect(await setting(tester, updatePromptedVersionKey), isNull);
    gate.complete('/p/rssReader_9.9.9.dmg');
    await showDialogReady(tester);
    expect(find.text('更新包已下载完成，点击立即更新直接安装'), findsOneWidget);
    expect(await setting(tester, updatePromptedVersionKey), '9.9.9');
    await closeDialog(tester);
    await drain(tester, f);
  });

  testWidgets('下载失败不提醒也不记版本', (tester) async {
    final ctx = await pumpHost(tester);
    SilentUpdateDownload.instance = SilentUpdateDownload(
      installSupported: true,
      existingCheck: (n, s) async => null,
      mirrorResolve: (version, asset) async => null,
      deletePackage: (n) async {},
      downloader: (url, name,
              {required onProgress, required isCancelled}) =>
          Future.error(const FormatException('net down')),
    );
    await drain(
        tester, checkUpdateSilently(prefs, ctx, fetcher: () async => release));
    expect(find.text('发现新版本 v9.9.9'), findsNothing);
    expect(await setting(tester, updatePromptedVersionKey), isNull);
  });

  testWidgets('同版本只弹一次, 二轮检查不重复提醒', (tester) async {
    final ctx = await pumpHost(tester);
    manager();
    final f = checkUpdateSilently(prefs, ctx, fetcher: () async => release);
    await showDialogReady(tester);
    await closeDialog(tester);
    await drain(tester, f);
    await drain(
        tester, checkUpdateSilently(prefs, ctx, fetcher: () async => release));
    expect(find.text('发现新版本 v9.9.9'), findsNothing);
  });

  testWidgets('跳过版本不下载不提醒', (tester) async {
    final ctx = await pumpHost(tester);
    final downloads = <String>[];
    final m = manager(downloads: downloads);
    await writeSetting(tester, updateSkippedVersionKey, '9.9.9');
    await drain(
        tester, checkUpdateSilently(prefs, ctx, fetcher: () async => release));
    expect(downloads, isEmpty);
    expect(m.version, isNull);
    expect(find.text('发现新版本 v9.9.9'), findsNothing);
  });

  testWidgets('下载期间跳过版本取消任务且不提醒', (tester) async {
    final ctx = await pumpHost(tester);
    final gate = Completer<String>();
    final deleted = <String>[];
    final m = manager(gate: gate, deleted: deleted);
    final f = checkUpdateSilently(prefs, ctx, fetcher: () async => release);
    await pumpUntil(tester, () => m.downloading);
    await writeSetting(tester, updateSkippedVersionKey, '9.9.9');
    m.cancel();
    expect(deleted, ['rssReader_9.9.9.dmg']);
    expect(m.version, isNull);
    gate.complete('/p/rssReader_9.9.9.dmg');
    await drain(tester, f);
    expect(find.text('发现新版本 v9.9.9'), findsNothing);
    expect(await setting(tester, updatePromptedVersionKey), isNull);
  });

  testWidgets('检查在途时重叠调用直接跳过', (tester) async {
    final ctx = await pumpHost(tester);
    final gate = Completer<String>();
    final downloads = <String>[];
    manager(gate: gate, downloads: downloads);
    var fetches = 0;
    Future<UpdateRelease?> fetcher() async {
      fetches++;
      return release;
    }

    final f1 = checkUpdateSilently(prefs, ctx, fetcher: fetcher);
    await pumpUntil(tester, () => downloads.isNotEmpty);
    await drain(tester, checkUpdateSilently(prefs, ctx, fetcher: fetcher));
    expect(fetches, 1);
    expect(downloads.length, 1);
    gate.complete('/p/rssReader_9.9.9.dmg');
    await showDialogReady(tester);
    await closeDialog(tester);
    await drain(tester, f1);
  });

  testWidgets('跨重启复用已完整包按就绪提醒', (tester) async {
    final ctx = await pumpHost(tester);
    final downloads = <String>[];
    manager(
        existingCheck: (n, s) async => '/p/cached.dmg', downloads: downloads);
    final f = checkUpdateSilently(prefs, ctx, fetcher: () async => release);
    await showDialogReady(tester);
    expect(downloads, isEmpty);
    expect(await setting(tester, updatePromptedVersionKey), '9.9.9');
    await closeDialog(tester);
    await drain(tester, f);
  });

  testWidgets('不支持应用内安装的平台直接提醒打开下载页', (tester) async {
    final ctx = await pumpHost(tester);
    manager(installSupported: false);
    final f = checkUpdateSilently(prefs, ctx, fetcher: () async => noAsset);
    await showDialogReady(tester);
    expect(find.text('打开下载页'), findsOneWidget);
    expect(await setting(tester, updatePromptedVersionKey), '9.9.9');
    await closeDialog(tester);
    await drain(tester, f);
  });

  testWidgets('无当前平台产物直接提醒且只弹一次', (tester) async {
    final ctx = await pumpHost(tester);
    final downloads = <String>[];
    manager(downloads: downloads);
    final f = checkUpdateSilently(prefs, ctx, fetcher: () async => noAsset);
    await showDialogReady(tester);
    expect(find.text('打开下载页'), findsOneWidget);
    expect(downloads, isEmpty);
    expect(await setting(tester, updatePromptedVersionKey), '9.9.9');
    await closeDialog(tester);
    await drain(tester, f);
    await drain(
        tester, checkUpdateSilently(prefs, ctx, fetcher: () async => noAsset));
    expect(find.text('发现新版本 v9.9.9'), findsNothing);
  });
}