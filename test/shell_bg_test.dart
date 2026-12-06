import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/bg_theme.dart';
import 'package:rss_reader/ui/shell_background.dart';
import 'package:rss_reader/ui/theme.dart';

class _CountingCanvas implements Canvas {
  var circles = 0;
  var paths = 0;

  @override
  void drawCircle(Offset c, double radius, Paint paint) => circles++;

  @override
  void drawPath(Path path, Paint paint) => paths++;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  test('主题目录收录六套且 id 唯一', () {
    expect(shellBgThemes.length, 6);
    expect(shellBgThemes.map((t) => t.id).toSet().length, 6);
    expect(shellBgThemeOf(shellBgNone), isNull);
    expect(shellBgThemeOf('bogus'), isNull);
    expect(isKnownShellBgTheme(shellBgNone), isTrue);
    expect(isKnownShellBgTheme('bogus'), isFalse);
    for (final theme in shellBgThemes) {
      expect(shellBgThemeOf(theme.id), same(theme));
    }
  });

  test('同主题同明暗构图确定', () {
    for (final theme in shellBgThemes) {
      for (final dark in [true, false]) {
        final a = shellBgScene(theme, dark: dark);
        final b = shellBgScene(theme, dark: dark);
        expect(a.colors, b.colors);
        expect(a.blobs.map((e) => [e.cx, e.cy, e.r]),
            b.blobs.map((e) => [e.cx, e.cy, e.r]));
        expect(a.waves.map((e) => [e.base, e.amp, e.xs, e.ups]),
            b.waves.map((e) => [e.base, e.amp, e.xs, e.ups]));
        expect(
            a.shapes.map((e) => [e.kind, e.cx, e.cy, e.size, e.rot, e.stroke]),
            b.shapes.map((e) => [e.kind, e.cx, e.cy, e.size, e.rot, e.stroke]));
      }
    }
  });

  test('任何主题明暗两版文字对比度均不低于 4.5', () {
    for (final theme in shellBgThemes) {
      for (final dark in [true, false]) {
        final t = dark ? RssTokens.dark() : RssTokens.light();
        final scene = shellBgScene(theme, dark: dark);
        expect(scene.blobs, isNotEmpty);
        expect(scene.rings, isNotEmpty);
        expect(scene.dots, isNotEmpty);
        expect(scene.waves, isNotEmpty);
        expect(scene.shapes.length, greaterThanOrEqualTo(8));
        expect(
            scene.shapes.map((e) => e.kind).toSet(),
            containsAll([
              'tri', 'square', 'plus', 'sparkle', 'arc', 'hex', 'semi',
              'squiggle'
            ]));
        for (final color in scene.colors) {
          expect(contrastRatio(t.ink, color), greaterThanOrEqualTo(4.5),
              reason: '${theme.id} dark=$dark ink vs $color');
          expect(contrastRatio(t.inkMuted, color), greaterThanOrEqualTo(4.5),
              reason: '${theme.id} dark=$dark inkMuted vs $color');
        }
      }
    }
  });

  test('图案对纸色有可见色差', () {
    for (final theme in shellBgThemes) {
      for (final dark in [true, false]) {
        final paper = dark ? RssTokens.dark().paper : RssTokens.light().paper;
        var maxDelta = 0.0;
        for (final color in shellBgScene(theme, dark: dark).colors) {
          maxDelta = [
            maxDelta,
            (color.r * 255 - paper.r * 255).abs(),
            (color.g * 255 - paper.g * 255).abs(),
            (color.b * 255 - paper.b * 255).abs(),
          ].reduce((a, b) => a > b ? a : b);
        }
        expect(maxDelta, greaterThanOrEqualTo(6),
            reason: '${theme.id} dark=$dark 与纸色几乎无差异');
      }
    }
  });

  test('随机主题编解码可逆且非法串拒收', () {
    for (final seed in [1, 7, 99]) {
      final theme = randomShellBgTheme(Random(seed));
      final decoded = decodeShellBgTheme(encodeShellBgTheme(theme))!;
      expect(decoded.hue, theme.hue);
      expect(decoded.sat, theme.sat);
      expect(decoded.light, theme.light);
      expect(decoded.seed, theme.seed);
      expect(decoded.id, shellBgRandom);
    }
    expect(decodeShellBgTheme('bogus'), isNull);
    expect(decodeShellBgTheme('1,2,3'), isNull);
    expect(decodeShellBgTheme('1,2,3,4,5'), isNull);
    expect(decodeShellBgTheme('360,0.45,0.64,11'), isNull);
    expect(decodeShellBgTheme('-1,0.45,0.64,11'), isNull);
    expect(decodeShellBgTheme('200,0.9,0.64,11'), isNull);
    expect(decodeShellBgTheme('200,0.45,0.9,11'), isNull);
    expect(decodeShellBgTheme('200,0.45,0.64,-1'), isNull);
    expect(decodeShellBgTheme('200,0.45,0.64,2147483648'), isNull);
  });

  test('随机窄带任意色相明暗两版对比度均不低于 4.5', () {
    for (var hue = 0.0; hue < 360; hue += 5) {
      for (final sat in [bgRandomSatMin, bgRandomSatMax]) {
        for (final light in [bgRandomLightMin, bgRandomLightMax]) {
          final theme = ShellBgTheme(
              id: shellBgRandom,
              name: '随机图案',
              hue: hue,
              sat: sat,
              light: light,
              seed: 42);
          for (final dark in [true, false]) {
            final t = dark ? RssTokens.dark() : RssTokens.light();
            for (final color in shellBgScene(theme, dark: dark).colors) {
              expect(contrastRatio(t.ink, color), greaterThanOrEqualTo(4.5),
                  reason: 'hue=$hue sat=$sat light=$light dark=$dark');
              expect(contrastRatio(t.inkMuted, color),
                  greaterThanOrEqualTo(4.5),
                  reason: 'hue=$hue sat=$sat light=$light dark=$dark');
            }
          }
        }
      }
    }
  });

  test('随机换种子或色相触发重绘而同参数不重绘', () {
    final a = randomShellBgTheme(Random(7));
    final same = decodeShellBgTheme(encodeShellBgTheme(a))!;
    final base = ShellBgPainter(theme: a, dark: true);
    expect(base.shouldRepaint(ShellBgPainter(theme: same, dark: true)),
        isFalse);
    expect(
        base.shouldRepaint(
            ShellBgPainter(theme: randomShellBgTheme(Random(8)), dark: true)),
        isTrue);
    expect(base.shouldRepaint(ShellBgPainter(theme: a, dark: false)), isTrue);
    final shifted = ShellBgTheme(
        id: a.id,
        name: a.name,
        hue: (a.hue + 30) % 360,
        sat: a.sat,
        light: a.light,
        seed: a.seed);
    expect(base.shouldRepaint(ShellBgPainter(theme: shifted, dark: true)),
        isTrue);
  });

  test('画家绘制全部构图元素', () {
    final theme = shellBgThemeOf(shellBgLavender)!;
    final scene = shellBgScene(theme, dark: true);
    final canvas = _CountingCanvas();
    ShellBgPainter(theme: theme, dark: true)
        .paint(canvas, const Size(1000, 800));
    expect(canvas.circles,
        scene.blobs.length + scene.rings.length + scene.dots.length);
    expect(canvas.paths, greaterThan(scene.waves.length));
  });

  testWidgets('背景层点击穿透且空主题不绘制', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: const ShellBackground(theme: null),
    ));
    expect(
        find.descendant(
            of: find.byType(ShellBackground),
            matching: find.byType(CustomPaint)),
        findsNothing);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: ShellBackground(theme: shellBgThemeOf(shellBgCeladon)),
    ));
    expect(
        find.descendant(
            of: find.byType(ShellBackground),
            matching: find.byType(IgnorePointer)),
        findsOneWidget);
  });
}