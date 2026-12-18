import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/bg_theme.dart';
import 'package:rss_reader/data/credential_sync.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/bg_state.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/shell_background.dart';
import 'package:rss_reader/ui/theme.dart';

class _FakeVideoCache extends VideoCache {
  int clears = 0;
  int size = 2 * 1073741824;

  @override
  Future<int> bytes() async => size;

  @override
  Future<void> clear() async {
    clears++;
    size = 0;
  }

  @override
  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async => null;

  @override
  void enqueue(VideoCacheSpec spec) {}
}

void main() {
  testWidgets('app boots into empty home shell', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.text('rssReader'), findsOneWidget);
    expect(find.text('全部文章'), findsWidgets);
    expect(find.text('未读'), findsWidgets);
    await store.setDark(false);
    await tester.pump();
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.light,
    );
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('默认随机背景透出且切不使用后移除', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final bg = BgState(read: db.readSetting, write: db.writeSetting);
    await bg.init();
    await tester.pumpWidget(
      RssApp(
        store: store,
        prefs: DbUpdatePrefs(db),
        checkUpdates: false,
        bg: bg,
      ),
    );
    await tester.pump();
    expect(find.byType(ShellBackground), findsOneWidget);
    expect(await db.readSetting(bgThemeSettingKey), shellBgRandom);
    await bg.setTheme(shellBgNone);
    await tester.pump();
    expect(
        find.descendant(
            of: find.byType(ShellBackground),
            matching: find.byType(CustomPaint)),
        findsNothing);
    bg.dispose();
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('设置页切固定背景主题落库并保留', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final bg = BgState(read: db.readSetting, write: db.writeSetting);
    await bg.init();
    await tester.pumpWidget(
      RssApp(
        store: store,
        prefs: DbUpdatePrefs(db),
        checkUpdates: false,
        bg: bg,
      ),
    );
    await tester.pump();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('背景图案'), findsOneWidget);
    await tester.tap(find.text('随机图案').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('青瓷绿').last);
    await tester.pumpAndSettle();
    expect(bg.themeId, shellBgCeladon);
    expect(await db.readSetting(bgThemeSettingKey), shellBgCeladon);
    bg.dispose();
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('远端丢失保护缺省开, 设置页关闭落库', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    expect(store.lossProtect, isTrue);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();
    final tile = find.widgetWithText(SwitchListTile, '远端丢失保护');
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(tile);
    await tester.pump();
    expect(store.lossProtect, isFalse);
    expect(await db.readSetting(AppStore.lossProtectKey), 'false');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('同步来的 Miniflux 配置回填设置页, 聚焦草稿不被覆盖', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();
    final scrollable = find
        .descendant(
          of: find.byType(SettingsPage),
          matching: find.byType(Scrollable),
        )
        .first;
    final urlField = find.widgetWithText(TextField, 'Miniflux 地址（如 http://121.40.66.234:18080）');
    await tester.scrollUntilVisible(urlField, 200, scrollable: scrollable);
    await tester.enterText(urlField, 'http://draft');
    await store.applySyncedMinifluxConfig(
      CredentialSync.encodeMinifluxConfig(
        baseUrl: 'http://synced:18080',
        username: 'su',
        password: 'sp',
      ),
      DateTime.now().millisecondsSinceEpoch,
    );
    await tester.pump();
    expect(find.widgetWithText(TextField, 'http://draft'), findsOneWidget);
    expect(find.text('http://synced:18080'), findsNothing);
    await tester.scrollUntilVisible(
      find.widgetWithText(TextField, 'su'),
      200,
      scrollable: scrollable,
    );
    expect(find.widgetWithText(TextField, 'su'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'sp'), findsOneWidget);
    expect(store.minifluxBaseUrl, 'http://synced:18080');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('视频预加载缺省开, 设置页开关落库, 清理按钮清空缓存', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final cache = _FakeVideoCache();
    videoCacheOverride = cache;
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    expect(store.videoPreload, isTrue);
    expect(store.videoPreloadLimit, 2);
    expect(store.imagePrefetch, isFalse);
    expect(store.imagePreload, isTrue);
    expect(store.imageFullPrefetch, isTrue);
    expect(store.videoPrefetch, isFalse);
    expect(store.mediaCacheCellular, isFalse);
    expect(videoCache.allowCellular, isFalse);
    expect(videoCache.maxConcurrent, 2);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: ListenableBuilder(
        listenable: store,
        builder: (_, _) => SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
      ),
    ));
    await tester.pump();
    final scrollable = find
        .descendant(
          of: find.byType(SettingsPage),
          matching: find.byType(Scrollable),
        )
        .first;
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);
    final tile = find.widgetWithText(SwitchListTile, '预加载').last;
    await tester.scrollUntilVisible(tile, 200, scrollable: scrollable);
    expect(find.text('同时下载数'), findsOneWidget);
    expect(find.text('每源 2 个'), findsOneWidget);
    await tester.tap(tile);
    await tester.pump();
    await tester.pump();
    expect(store.videoPreload, isFalse);
    expect(await db.readSetting(AppStore.videoPreloadKey), 'false');
    expect(find.text('同时下载数'), findsNothing);
    await tester.tap(tile);
    await tester.pump();
    await tester.pump();
    expect(store.videoPreload, isTrue);
    expect(find.text('同时下载数'), findsOneWidget);
    await store.setVideoPreloadLimit(9);
    expect(store.videoPreloadLimit, 5);
    expect(videoCache.maxConcurrent, 5);
    expect(await db.readSetting(AppStore.videoPreloadLimitKey), '5');
    final imgPrefetch = find.widgetWithText(SwitchListTile, '预下载').first;
    await tester.scrollUntilVisible(imgPrefetch, 200, scrollable: scrollable);
    await tester.tap(imgPrefetch);
    await tester.pump();
    expect(store.imagePrefetch, isTrue);
    expect(await db.readSetting(AppStore.imagePrefetchKey), 'true');
    await tester.tap(imgPrefetch);
    await tester.pump();
    expect(store.imagePrefetch, isFalse);
    final imgPreload = find.widgetWithText(SwitchListTile, '预加载').first;
    await tester.tap(imgPreload);
    await tester.pump();
    expect(store.imagePreload, isFalse);
    expect(await db.readSetting(AppStore.imagePreloadKey), 'false');
    await tester.tap(imgPreload);
    await tester.pump();
    expect(store.imagePreload, isTrue);
    final imgFull = find.widgetWithText(SwitchListTile, '原图预下载');
    await tester.scrollUntilVisible(imgFull, 200, scrollable: scrollable);
    await tester.tap(imgFull);
    await tester.pump();
    expect(store.imageFullPrefetch, isFalse);
    expect(await db.readSetting(AppStore.imageFullPrefetchKey), 'false');
    await tester.tap(imgFull);
    await tester.pump();
    expect(store.imageFullPrefetch, isTrue);
    expect(await db.readSetting(AppStore.imageFullPrefetchKey), 'true');
    final vidPrefetch = find.widgetWithText(SwitchListTile, '预下载').last;
    await tester.scrollUntilVisible(vidPrefetch, 200, scrollable: scrollable);
    await tester.tap(vidPrefetch);
    await tester.pump();
    expect(store.videoPrefetch, isTrue);
    expect(await db.readSetting(AppStore.videoPrefetchKey), 'true');
    expect(find.text('同时下载数'), findsOneWidget);
    await tester.tap(vidPrefetch);
    await tester.pump();
    expect(store.videoPrefetch, isFalse);
    final cellular = find.widgetWithText(SwitchListTile, '手机流量也下载');
    await tester.scrollUntilVisible(cellular, 200, scrollable: scrollable);
    await tester.tap(cellular);
    await tester.pump();
    expect(store.mediaCacheCellular, isTrue);
    expect(videoCache.allowCellular, isTrue);
    expect(await db.readSetting(AppStore.mediaCacheCellularKey), 'true');
    expect(find.text('2.00 GB（上限 50GB，超限删最旧）'), findsOneWidget);
    expect(find.text('0.0 MB（上限 20GB，超限删最旧）'), findsOneWidget);
    final clear = find.widgetWithText(TextButton, '清理').last;
    await tester.scrollUntilVisible(clear, 200, scrollable: scrollable);
    await tester.tap(clear);
    await tester.pump();
    await tester.pump();
    expect(cache.clears, 1);
    expect(find.text('0.0 MB（上限 50GB，超限删最旧）'), findsOneWidget);
    expect(find.text('已清理视频缓存'), findsOneWidget);
    videoCacheOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('登录失效显示已失效, 检测按钮重新验证', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    videoCacheOverride = _FakeVideoCache();
    var biliValid = false;
    var biliChecks = 0;
    final client = MockClient((req) async {
      if (req.url.host == 'api.bilibili.com') {
        biliChecks++;
        return http.Response(
          jsonEncode({'code': 0, 'data': {'isLogin': biliValid}}),
          200,
        );
      }
      if (req.url.host == 'm.weibo.cn') {
        return http.Response(
          jsonEncode({'ok': 1, 'data': {'login': false}}),
          200,
        );
      }
      return http.Response('', 400);
    });
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db, httpClient: client);
    await store.init();
    store.biliSessdata = 'tok';
    store.weiboCookie = 'SUB=x';
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();
    final scrollable = find
        .descendant(
          of: find.byType(SettingsPage),
          matching: find.byType(Scrollable),
        )
        .first;
    final biliTitle = find.text('B站登录');
    await tester.scrollUntilVisible(biliTitle, 200, scrollable: scrollable);
    await tester.pump();
    expect(biliChecks, 1);
    expect(find.text('已失效，请重新扫码'), findsNWidgets(2));
    expect(find.widgetWithText(FilledButton, '扫码登录'), findsNWidgets(2));
    biliValid = true;
    final check = find.widgetWithText(TextButton, '检测').first;
    await tester.scrollUntilVisible(check, 200, scrollable: scrollable);
    await tester.tap(check);
    await tester.pump();
    await tester.pump();
    expect(biliChecks, 2);
    expect(find.text('已登录'), findsOneWidget);
    expect(find.text('已失效，请重新扫码'), findsOneWidget);
    expect(store.biliSessdata, 'tok');
    expect(store.weiboCookie, 'SUB=x');
    videoCacheOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('登录检测网络失败显示验证失败, cookie 保留可重试', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    videoCacheOverride = _FakeVideoCache();
    var attempts = 0;
    final client = MockClient((req) async {
      attempts++;
      throw Exception('offline');
    });
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db, httpClient: client);
    await store.init();
    store.biliSessdata = 'tok';
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();
    final scrollable = find
        .descendant(
          of: find.byType(SettingsPage),
          matching: find.byType(Scrollable),
        )
        .first;
    final check = find.widgetWithText(TextButton, '检测');
    await tester.scrollUntilVisible(check, 200, scrollable: scrollable);
    await tester.pump();
    expect(attempts, 1);
    expect(find.text('验证失败（网络错误）'), findsOneWidget);
    expect(find.text('已失效，请重新扫码'), findsNothing);
    expect(store.biliSessdata, 'tok');
    await tester.tap(check);
    await tester.pump();
    await tester.pump();
    expect(attempts, 2);
    expect(find.text('验证失败（网络错误）'), findsOneWidget);
    videoCacheOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}
