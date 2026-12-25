import 'package:flutter/material.dart';

const sansFallback = [
  'PingFang SC',
  'Hiragino Sans GB',
  'Microsoft YaHei',
  'Noto Sans CJK SC',
  'Source Han Sans SC',
  'sans-serif',
];
const monoFamily = 'JetBrainsMono';
const monoFallback = ['Menlo', 'Consolas', 'Courier New', 'monospace'];
const serifFamily = 'Georgia';
const serifFallback = ['Songti SC', 'SimSun', 'Noto Serif CJK SC', 'serif'];
const builtinSansFamilies = ['MiSans', 'Inter', 'CascadiaCodePL'];

class RssSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}

class RssRadius {
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const BorderRadius card = BorderRadius.all(Radius.circular(md));
  static const BorderRadius field = BorderRadius.all(Radius.circular(sm));
}

class RssMotion {
  static const Duration fast = Duration(milliseconds: 150);
  static const Duration base = Duration(milliseconds: 220);
  static const Curve curve = Curves.easeOutCubic;
}

class RssLayout {
  static const double wideBreakpoint = 960;
  static const double sidebarWidth = 248;
  static const double sidebarMin = 180;
  static const double sidebarMax = 340;
  static const double listWidth = 380;
  static const double listMin = 280;
  static const double listMax = 520;
  static const double readerMin = 420;
  static const double readerMaxMeasure = 760;
  static const double readerDesktopSidePad = 64;
  static const double handleHit = 7;
  static const double rowMinHeight = 44;
  static const double settingsColumnWidth = 456;
}

class RssTokens extends ThemeExtension<RssTokens> {
  final Color paper;
  final Color surface;
  final Color surfaceAlt;
  final Color ink;
  final Color inkMuted;
  final Color inkFaint;
  final Color hairline;
  final Color accent;
  final Color accentText;
  final Color accentSoft;
  final Color onAccent;
  final Color danger;
  final Color searchHit;
  final Color searchCurrent;
  final String sans;
  final double fontScale;
  final double articleFontSize;

  const RssTokens({
    required this.paper,
    required this.surface,
    required this.surfaceAlt,
    required this.ink,
    required this.inkMuted,
    required this.inkFaint,
    required this.hairline,
    required this.accent,
    required this.accentText,
    required this.accentSoft,
    required this.onAccent,
    required this.danger,
    required this.searchHit,
    required this.searchCurrent,
    required this.sans,
    required this.fontScale,
    required this.articleFontSize,
  });

  static const celadon = Color(0xFF6FA287);
  static const _celadonBright = Color(0xFF93C6A9);
  static const _celadonDeep = Color(0xFF3D7A5C);

  static RssTokens dark({
    String sans = 'MiSans',
    double fontScale = 1.0,
    double articleFontSize = 18,
  }) {
    return RssTokens(
      paper: const Color(0xFF131614),
      surface: const Color(0xFF1B201D),
      surfaceAlt: const Color(0xFF242A26),
      ink: const Color(0xFFE9EDEA),
      inkMuted: const Color(0xFFA8B2AB),
      inkFaint: const Color(0xFF717C75),
      hairline: const Color(0xFF2D342F),
      accent: celadon,
      accentText: _celadonBright,
      accentSoft: celadon.withValues(alpha: 0.18),
      onAccent: const Color(0xFF0E1512),
      danger: const Color(0xFFE57373),
      searchHit: celadon.withValues(alpha: 0.35),
      searchCurrent: celadon.withValues(alpha: 0.6),
      sans: sans,
      fontScale: fontScale,
      articleFontSize: articleFontSize,
    );
  }

  static RssTokens light({
    String sans = 'MiSans',
    double fontScale = 1.0,
    double articleFontSize = 18,
  }) {
    return RssTokens(
      paper: const Color(0xFFF6F8F5),
      surface: const Color(0xFFFFFFFF),
      surfaceAlt: const Color(0xFFEDEFEA),
      ink: const Color(0xFF1C211E),
      inkMuted: const Color(0xFF57615B),
      inkFaint: const Color(0xFF97A19A),
      hairline: const Color(0xFFE1E5E0),
      accent: celadon,
      accentText: _celadonDeep,
      accentSoft: celadon.withValues(alpha: 0.16),
      onAccent: const Color(0xFF0E1512),
      danger: const Color(0xFFC62828),
      searchHit: celadon.withValues(alpha: 0.3),
      searchCurrent: celadon.withValues(alpha: 0.55),
      sans: sans,
      fontScale: fontScale,
      articleFontSize: articleFontSize,
    );
  }

  @override
  RssTokens copyWith({
    Color? paper,
    Color? surface,
    Color? surfaceAlt,
    Color? ink,
    Color? inkMuted,
    Color? inkFaint,
    Color? hairline,
    Color? accent,
    Color? accentText,
    Color? accentSoft,
    Color? onAccent,
    Color? danger,
    Color? searchHit,
    Color? searchCurrent,
    String? sans,
    double? fontScale,
    double? articleFontSize,
  }) {
    return RssTokens(
      paper: paper ?? this.paper,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      ink: ink ?? this.ink,
      inkMuted: inkMuted ?? this.inkMuted,
      inkFaint: inkFaint ?? this.inkFaint,
      hairline: hairline ?? this.hairline,
      accent: accent ?? this.accent,
      accentText: accentText ?? this.accentText,
      accentSoft: accentSoft ?? this.accentSoft,
      onAccent: onAccent ?? this.onAccent,
      danger: danger ?? this.danger,
      searchHit: searchHit ?? this.searchHit,
      searchCurrent: searchCurrent ?? this.searchCurrent,
      sans: sans ?? this.sans,
      fontScale: fontScale ?? this.fontScale,
      articleFontSize: articleFontSize ?? this.articleFontSize,
    );
  }

  @override
  RssTokens lerp(ThemeExtension<RssTokens>? other, double t) {
    if (other is! RssTokens) return this;
    return RssTokens(
      paper: Color.lerp(paper, other.paper, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceAlt: Color.lerp(surfaceAlt, other.surfaceAlt, t)!,
      ink: Color.lerp(ink, other.ink, t)!,
      inkMuted: Color.lerp(inkMuted, other.inkMuted, t)!,
      inkFaint: Color.lerp(inkFaint, other.inkFaint, t)!,
      hairline: Color.lerp(hairline, other.hairline, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentText: Color.lerp(accentText, other.accentText, t)!,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      searchHit: Color.lerp(searchHit, other.searchHit, t)!,
      searchCurrent: Color.lerp(searchCurrent, other.searchCurrent, t)!,
      sans: t < 0.5 ? sans : other.sans,
      fontScale: fontScale + (other.fontScale - fontScale) * t,
      articleFontSize:
          articleFontSize + (other.articleFontSize - articleFontSize) * t,
    );
  }
}

RssTokens inkOf(BuildContext context) =>
    Theme.of(context).extension<RssTokens>()!;

Color readableOn(Color background, {required Color light, required Color dark}) {
  return background.computeLuminance() > 0.45 ? dark : light;
}

double contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = la > lb ? la : lb;
  final darker = la > lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

ThemeData buildRssTheme(
  Brightness brightness, {
  String sans = 'MiSans',
  double fontScale = 1.0,
  double articleFontSize = 18,
}) {
  final t = brightness == Brightness.dark
      ? RssTokens.dark(
          sans: sans, fontScale: fontScale, articleFontSize: articleFontSize)
      : RssTokens.light(
          sans: sans, fontScale: fontScale, articleFontSize: articleFontSize);
  final scheme = ColorScheme(
    brightness: brightness,
    primary: t.accent,
    onPrimary: t.onAccent,
    secondary: t.accentText,
    onSecondary: t.onAccent,
    error: t.danger,
    onError: t.onAccent,
    surface: t.surface,
    onSurface: t.ink,
  );
  final baseText = ThemeData(brightness: brightness).textTheme.apply(
        fontFamily: t.sans,
        fontFamilyFallback: sansFallback,
        bodyColor: t.ink,
        displayColor: t.ink,
        fontSizeFactor: t.fontScale,
      );
  final text = baseText.copyWith(
    bodyLarge: baseText.bodyLarge?.copyWith(height: 1.7),
    bodyMedium: baseText.bodyMedium?.copyWith(height: 1.7),
  );
  const clickable = WidgetStateMouseCursor.clickable;
  return ThemeData(
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: t.paper,
    canvasColor: t.paper,
    extensions: [t],
    textTheme: text,
    splashFactory: InkRipple.splashFactory,
    highlightColor: t.accentSoft,
    dividerTheme: DividerThemeData(color: t.hairline, thickness: 1, space: 1),
    textSelectionTheme: TextSelectionThemeData(
      selectionColor: t.accent.withValues(alpha: 0.4),
      cursorColor: t.accentText,
      selectionHandleColor: t.accent,
    ),
    iconTheme: IconThemeData(color: t.inkMuted, size: 20),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        mouseCursor: clickable,
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? t.inkFaint
              : states.contains(WidgetState.selected)
                  ? t.accentText
                  : t.inkMuted,
        ),
        overlayColor: WidgetStatePropertyAll(t.accentSoft),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        mouseCursor: clickable,
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? t.surfaceAlt
              : t.accent,
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? t.inkFaint
              : t.onAccent,
        ),
        shape: const WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: RssRadius.field),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        mouseCursor: clickable,
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? t.inkFaint
              : t.accentText,
        ),
        overlayColor: WidgetStatePropertyAll(t.accentSoft),
        shape: const WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: RssRadius.field),
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: t.surfaceAlt,
      hintStyle: TextStyle(color: t.inkFaint),
      contentPadding:
          const EdgeInsets.symmetric(horizontal: RssSpacing.md, vertical: 10),
      border: const OutlineInputBorder(
        borderRadius: RssRadius.field,
        borderSide: BorderSide.none,
      ),
      enabledBorder: const OutlineInputBorder(
        borderRadius: RssRadius.field,
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: RssRadius.field,
        borderSide: BorderSide(color: t.accent, width: 1.4),
      ),
      isDense: true,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: t.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(RssRadius.lg)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: t.surface,
      mouseCursor: clickable,
      shape: const RoundedRectangleBorder(
        borderRadius: RssRadius.field,
        side: BorderSide.none,
      ),
      textStyle: text.bodyMedium,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: t.surfaceAlt,
      contentTextStyle: TextStyle(color: t.ink),
      behavior: SnackBarBehavior.floating,
      shape: const RoundedRectangleBorder(borderRadius: RssRadius.field),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? t.onAccent : t.inkMuted,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? t.accent : t.surfaceAlt,
      ),
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: t.accent,
      thumbColor: t.accent,
      inactiveTrackColor: t.surfaceAlt,
      overlayColor: t.accentSoft,
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStatePropertyAll(t.inkFaint.withValues(alpha: 0.5)),
      thickness: const WidgetStatePropertyAll(6),
      radius: const Radius.circular(3),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: t.accent,
      linearTrackColor: t.surfaceAlt,
    ),
    listTileTheme: ListTileThemeData(
      textColor: t.ink,
      iconColor: t.inkMuted,
      shape: const RoundedRectangleBorder(borderRadius: RssRadius.card),
    ),
  );
}