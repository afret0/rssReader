import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/bg_theme.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/bg_state.dart';
import 'package:rss_reader/ui/shell_background.dart';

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
}
