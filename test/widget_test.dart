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
import 'package:rss_reader/data/image_cache_engine.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/media_net.dart';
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
          .last,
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
        .last;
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

  testWidgets('媒体设置分图片/视频两卡, 网络三档与缓存上限落库', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final cache = _FakeVideoCache();
    videoCacheOverride = cache;
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    expect(store.videoPreloadNet, MediaNet.wifi);
    expect(store.videoPrefetchNet, MediaNet.wifi);
    expect(store.imagePreloadNet, MediaNet.wifi);
    expect(store.imagePrefetchNet, MediaNet.wifi);
    expect(store.imageFullPrefetchNet, MediaNet.wifi);
    expect(store.videoPreloadCellular, isFalse);
    expect(store.imagePrefetchCellular, isFalse);
    expect(store.videoPreloadLimit, 2);
    expect(store.videoCacheCapGB, 50);
    expect(store.imageCacheCapGB, 20);
    expect(videoCache.capBytes, 50 * 1024 * 1024 * 1024);
    expect(imageDiskCache.capBytes, 20 * 1024 * 1024 * 1024);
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
        .last;
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);
    expect(find.text('手机流量也下载'), findsNothing);

    Future<void> pickNet(String label, String option) async {
      final row = find
          .ancestor(of: find.text(label), matching: find.byType(Row))
          .first;
      final dd = find.descendant(
        of: row,
        matching: find.byType(DropdownButton<MediaNet>),
      );
      await tester.scrollUntilVisible(dd, 200, scrollable: scrollable);
      await tester.tap(dd);
      await tester.pumpAndSettle();
      await tester.tap(find.text(option).last);
      await tester.pumpAndSettle();
    }

    await pickNet('正文图预加载', '关闭');
    expect(store.imagePreload, isFalse);
    expect(await db.readSetting(AppStore.imagePreloadKey), 'off');
    await pickNet('正文图预加载', 'Wi-Fi 和流量');
    expect(store.imagePreloadCellular, isTrue);
    expect(await db.readSetting(AppStore.imagePreloadKey), 'all');
    await pickNet('未读预下载', '关闭');
    expect(store.imagePrefetch, isFalse);
    expect(await db.readSetting(AppStore.imagePrefetchKey), 'off');
    await pickNet('画廊原图', '关闭');
    expect(await db.readSetting(AppStore.imageFullPrefetchKey), 'off');
    await pickNet('画廊原图', '仅 Wi-Fi');
    expect(await db.readSetting(AppStore.imageFullPrefetchKey), 'wifi');
    await pickNet('整片预下载', 'Wi-Fi 和流量');
    expect(store.videoPrefetchCellular, isTrue);
    expect(await db.readSetting(AppStore.videoPrefetchKey), 'all');
    expect(find.text('同时下载数'), findsOneWidget);
    expect(find.text('每源 2 个'), findsOneWidget);
    await store.setVideoPreloadLimit(9);
    expect(store.videoPreloadLimit, 5);
    expect(videoCache.maxConcurrent, 5);
    await pickNet('可见预加载', '关闭');
    expect(store.videoPreload, isFalse);
    expect(await db.readSetting(AppStore.videoPreloadKey), 'off');
    await pickNet('可见预加载', '仅 Wi-Fi');
    expect(store.videoPreload, isTrue);

    expect(find.text('缓存上限'), findsNWidgets(2));
    expect(find.text('2.00 GB（超限删最旧）'), findsOneWidget);
    expect(find.text('0.0 MB（超限删最旧）'), findsOneWidget);
    final capSlider = find.byType(Slider).last;
    await tester.scrollUntilVisible(capSlider, 200, scrollable: scrollable);
    await tester.drag(capSlider, const Offset(2000, 0));
    await tester.pumpAndSettle();
    expect(store.videoCacheCapGB, 200);
    expect(videoCache.capBytes, 200 * 1024 * 1024 * 1024);
    expect(await db.readSetting(AppStore.videoCacheCapKey), '200');
    await store.setImageCacheCapGB(99);
    expect(store.imageCacheCapGB, 50);
    expect(imageDiskCache.capBytes, 50 * 1024 * 1024 * 1024);
    expect(await db.readSetting(AppStore.imageCacheCapKey), '50');

    final clear = find.widgetWithText(TextButton, '清理').last;
    await tester.scrollUntilVisible(clear, 200, scrollable: scrollable);
    await tester.tap(clear);
    await tester.pump();
    await tester.pump();
    expect(cache.clears, 1);
    expect(find.text('0.0 MB（超限删最旧）'), findsNWidgets(2));
    expect(find.text('已清理视频缓存'), findsOneWidget);
    videoCacheOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('短视频循环开关默认开, 关掉落库且重启保留', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    videoCacheOverride = _FakeVideoCache();
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    expect(store.videoShortLoop, isTrue);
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
        .last;
    final tile = find.widgetWithText(SwitchListTile, '短视频循环');
    await tester.scrollUntilVisible(tile, 200, scrollable: scrollable);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    await tester.tap(tile);
    await tester.pump();
    expect(store.videoShortLoop, isFalse);
    expect(await db.readSetting(AppStore.videoShortLoopKey), 'false');
    videoCacheOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    final reopened = AppStore(db);
    await reopened.init();
    expect(reopened.videoShortLoop, isFalse);
    reopened.dispose();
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
        .last;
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
        .last;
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

  testWidgets('settings content filter card autosaves the global title blacklist',
      (tester) async {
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
        .last;
    final field = find.widgetWithText(TextField, '标题关键字黑名单（逗号分隔）');
    await tester.scrollUntilVisible(field, 200, scrollable: scrollable);
    expect(find.byKey(const ValueKey('filter-keywords-save')), findsNothing);
    await tester.enterText(field, ' 广告 ，推广, ad，AD,');
    await tester.pump(const Duration(milliseconds: 300));
    expect(store.filterKeywords, isEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(store.filterKeywords, ['广告', '推广', 'ad']);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterKeywordsKey))!),
      ['广告', '推广', 'ad'],
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('pending filter keywords edit is flushed when settings closes',
      (tester) async {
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
        .last;
    final field = find.widgetWithText(TextField, '标题关键字黑名单（逗号分隔）');
    await tester.scrollUntilVisible(field, 200, scrollable: scrollable);
    await tester.enterText(field, '促销');
    await tester.pump(const Duration(milliseconds: 100));
    expect(store.filterKeywords, isEmpty);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(store.filterKeywords, ['促销']);
    expect(
      jsonDecode((await db.readSetting(AppStore.filterKeywordsKey))!),
      ['促销'],
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}
