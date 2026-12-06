import 'dart:developer' as developer;
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../data/bg_theme.dart';

typedef BgSettingRead = Future<String?> Function(String key);
typedef BgSettingWrite = Future<void> Function(String key, String value);

class BgState extends ChangeNotifier {
  BgState({required this.read, required this.write});

  final BgSettingRead read;
  final BgSettingWrite write;

  String themeId = shellBgRandom;
  ShellBgTheme? randomTheme;

  Future<void> init() async {
    final saved = await read(bgThemeSettingKey);
    if (saved != null &&
        (isKnownShellBgTheme(saved) || saved == shellBgRandom)) {
      themeId = saved;
    } else if (saved != null) {
      developer.log('skip, 背景主题设置非法回退默认, raw: $saved, fallback: $themeId');
    }
    if (themeId == shellBgRandom) {
      developer.log('hit, 启动重随随机背景, savedTheme: ${saved ?? '(未设置)'}');
      await randomize();
    }
    developer.log('done, 背景主题已加载, theme: $themeId');
  }

  ShellBgTheme? get theme =>
      themeId == shellBgRandom ? randomTheme : shellBgThemeOf(themeId);

  bool get active => theme != null;

  Future<void> randomize({Random? rng}) async {
    final next = randomShellBgTheme(rng ?? Random());
    developer.log(
        'done, 随机背景已生成, hue: ${next.hue}, sat: ${next.sat}, light: ${next.light}, seed: ${next.seed}');
    randomTheme = next;
    themeId = shellBgRandom;
    await write(bgRandomSettingKey, encodeShellBgTheme(next));
    await write(bgThemeSettingKey, shellBgRandom);
    notifyListeners();
  }

  Future<void> setTheme(String value) async {
    if (!isKnownShellBgTheme(value) &&
        !(value == shellBgRandom && randomTheme != null)) {
      developer.log('skip, 未知背景主题标识不写入, bgTheme: $value');
      return;
    }
    if (value == themeId) {
      return;
    }
    developer.log('done, 背景主题已切换, $themeId -> $value');
    themeId = value;
    await write(bgThemeSettingKey, value);
    notifyListeners();
  }
}