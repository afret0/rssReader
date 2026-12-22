import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';

class _FakeVideoCache extends VideoCache {
  @override
  Future<int> bytes() async => 0;

  @override
  Future<void> clear() async {}

  @override
  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async => null;

  @override
  void enqueue(VideoCacheSpec spec) {}
}

void main() {
  late AppDb db;
  late AppStore store;

  setUp(() {
    videoCacheOverride = _FakeVideoCache();
  });

  Future<void> seed(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    db = AppDb(NativeDatabase.memory());
    store = AppStore(db);
    await store.init();
  }

  Future<void> cleanup(WidgetTester tester) async {
    videoCacheOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  }

  Finder searchField() => find.widgetWithText(TextField, '搜索设置…');

  testWidgets('说明文字命中按行过滤, 其它卡片与同卡未命中行隐藏', (tester) async {
    await seed(tester);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();
    expect(find.text('共 13 项'), findsOneWidget);

    await tester.enterText(searchField(), '流量');
    await tester.pump();
    expect(find.text('命中 2 / 共 13 项'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);
    expect(find.text('正文图预加载'), findsOneWidget);
    expect(find.text('未读预下载'), findsOneWidget);
    expect(find.text('画廊原图'), findsOneWidget);
    expect(find.text('可见预加载'), findsOneWidget);
    expect(find.text('整片预下载'), findsOneWidget);
    expect(find.text('加载方式'), findsNothing);
    expect(find.text('缓存上限'), findsNothing);
    expect(find.text('自动播放'), findsNothing);
    expect(find.text('外观'), findsNothing);
    expect(find.text('深色模式'), findsNothing);
    expect(find.text('远端丢失保护'), findsNothing);

    await cleanup(tester);
  });

  testWidgets('卡片标题命中显示整卡, 说明命中只留该行', (tester) async {
    await seed(tester);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();

    await tester.enterText(searchField(), 'B站');
    await tester.pump();
    expect(find.text('命中 2 / 共 13 项'), findsOneWidget);
    expect(find.text('B站登录'), findsOneWidget);
    expect(find.text('状态'), findsOneWidget);
    expect(find.text('扫码登录'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);
    expect(find.text('自动播放'), findsOneWidget);
    expect(find.text('可见预加载'), findsNothing);
    expect(find.text('缓存上限'), findsNothing);
    expect(find.text('微博登录'), findsNothing);
    expect(find.text('深色模式'), findsNothing);

    await cleanup(tester);
  });

  testWidgets('设置项标题命中保留整组含竞速滑条', (tester) async {
    await seed(tester);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();

    await tester.enterText(searchField(), '加载方式');
    await tester.pump();
    expect(find.text('命中 1 / 共 13 项'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.widgetWithText(Row, '加载方式').first, findsOneWidget);
    expect(find.text('直连优先，缓存竞速'), findsOneWidget);
    expect(find.text('竞速等待'), findsOneWidget);
    expect(find.text('正文图预加载'), findsNothing);
    expect(find.text('缓存上限'), findsNothing);
    expect(find.text('视频'), findsNothing);

    await cleanup(tester);
  });

  testWidgets('无命中显示空态, 清除按钮恢复全量', (tester) async {
    await seed(tester);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
    ));
    await tester.pump();

    await tester.enterText(searchField(), 'zzzz');
    await tester.pump();
    expect(find.text('命中 0 / 共 13 项'), findsOneWidget);
    expect(find.text('没有匹配的设置项'), findsOneWidget);
    expect(find.text('外观'), findsNothing);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    expect(find.text('共 13 项'), findsOneWidget);
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('没有匹配的设置项'), findsNothing);

    await cleanup(tester);
  });

  testWidgets('Esc 先清搜索再退页', (tester) async {
    await seed(tester);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    await tester.enterText(searchField(), '流量');
    await tester.pump();
    expect(find.text('深色模式'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(find.text('共 13 项'), findsOneWidget);
    expect(find.text('深色模式'), findsOneWidget);
    expect(
      tester.widget<TextField>(searchField()).controller!.text,
      isEmpty,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);

    await cleanup(tester);
  });
}