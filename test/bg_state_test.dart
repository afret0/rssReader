import 'dart:math';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/bg_theme.dart';
import 'package:rss_reader/state/bg_state.dart';

void main() {
  late AppDb db;
  late BgState bg;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
    bg = BgState(read: db.readSetting, write: db.writeSetting);
  });

  tearDown(() async {
    bg.dispose();
    await db.close();
  });

  Future<BgState> fresh() async {
    final next = BgState(read: db.readSetting, write: db.writeSetting);
    addTearDown(next.dispose);
    await next.init();
    return next;
  }

  test('缺省随机且落库', () async {
    await bg.init();
    expect(bg.themeId, shellBgRandom);
    expect(bg.theme, isNotNull);
    expect(bg.active, isTrue);
    expect(await db.readSetting(bgThemeSettingKey), shellBgRandom);
    expect(
        await db.readSetting(bgRandomSettingKey), encodeShellBgTheme(bg.theme!));
  });

  test('缺省随机每次启动重随', () async {
    await bg.init();
    final first = encodeShellBgTheme(bg.theme!);
    final next = await fresh();
    expect(next.themeId, shellBgRandom);
    expect(encodeShellBgTheme(next.theme!), isNot(first));
    expect(
        await db.readSetting(bgRandomSettingKey), encodeShellBgTheme(next.theme!));
  });

  test('切换主题落库且重启保留并通知', () async {
    await bg.init();
    var notified = 0;
    bg.addListener(() => notified++);
    await bg.setTheme(shellBgIndigo);
    expect(bg.themeId, shellBgIndigo);
    expect(notified, 1);
    expect(await db.readSetting(bgThemeSettingKey), shellBgIndigo);
    final next = await fresh();
    expect(next.themeId, shellBgIndigo);
    expect(next.randomTheme, isNull);
  });

  test('不使用是合法值且重启保留并停用透出', () async {
    await bg.init();
    await bg.setTheme(shellBgNone);
    expect(bg.active, isFalse);
    final next = await fresh();
    expect(next.themeId, shellBgNone);
    expect(next.active, isFalse);
    expect(next.randomTheme, isNull);
    expect(await db.readSetting(bgThemeSettingKey), shellBgNone);
  });

  test('未知主题不写入且非法存量回退默认随机', () async {
    await bg.init();
    await bg.setTheme('bogus');
    expect(bg.themeId, shellBgRandom);
    expect(await db.readSetting(bgThemeSettingKey), shellBgRandom);
    await db.writeSetting(bgThemeSettingKey, 'bogus');
    final next = await fresh();
    expect(next.themeId, shellBgRandom);
    expect(next.theme, isNotNull);
    expect(await db.readSetting(bgThemeSettingKey), shellBgRandom);
  });

  test('随机生成落库且重启重随并通知', () async {
    await bg.init();
    var notified = 0;
    bg.addListener(() => notified++);
    await bg.randomize(rng: Random(7));
    expect(bg.themeId, shellBgRandom);
    expect(bg.active, isTrue);
    expect(notified, 1);
    expect(
        await db.readSetting(bgRandomSettingKey), encodeShellBgTheme(bg.theme!));
    expect(await db.readSetting(bgThemeSettingKey), shellBgRandom);
    final next = await fresh();
    expect(next.themeId, shellBgRandom);
    expect(encodeShellBgTheme(next.theme!),
        isNot(encodeShellBgTheme(bg.theme!)));
    expect(
        await db.readSetting(bgRandomSettingKey), encodeShellBgTheme(next.theme!));
  });

  test('随机连刷替换旧结果且切走固定主题后可切回', () async {
    await bg.init();
    await bg.randomize(rng: Random(7));
    final first = encodeShellBgTheme(bg.theme!);
    await bg.randomize(rng: Random(8));
    final second = encodeShellBgTheme(bg.theme!);
    expect(second, isNot(first));
    expect(await db.readSetting(bgRandomSettingKey), second);
    await bg.setTheme(shellBgIndigo);
    expect(bg.theme!.id, shellBgIndigo);
    await bg.setTheme(shellBgRandom);
    expect(encodeShellBgTheme(bg.theme!), second);
  });

  test('随机存量非法被忽略且启动重随覆写', () async {
    await bg.init();
    await db.writeSetting(bgThemeSettingKey, shellBgRandom);
    await db.writeSetting(bgRandomSettingKey, 'bogus');
    final next = await fresh();
    expect(next.themeId, shellBgRandom);
    expect(next.randomTheme, isNotNull);
    expect(await db.readSetting(bgRandomSettingKey),
        encodeShellBgTheme(next.theme!));
  });
}