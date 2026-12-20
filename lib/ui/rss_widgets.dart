import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/app_db.dart';
import '../data/video_source.dart';
import '../state/app_store.dart';
import 'theme.dart';

bool get _isAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

bool _isHttp(Uri uri) => uri.scheme == 'http' || uri.scheme == 'https';

String? appSchemeUrl(Uri uri) {
  final host = uri.host.toLowerCase();
  if (host == 'bilibili.com' || host.endsWith('.bilibili.com')) {
    final video = bilibiliVideoIdFromUrl(uri.toString());
    if (video != null) {
      final id = video.bvid.isNotEmpty ? video.bvid : 'av${video.aid}';
      return 'bilibili://video/$id';
    }
    final seg = uri.pathSegments;
    if (host == 'space.bilibili.com' &&
        seg.isNotEmpty &&
        RegExp(r'^\d+$').hasMatch(seg[0])) {
      return 'bilibili://space/${seg[0]}';
    }
    if (seg.length >= 2 &&
        seg[0] == 'space' &&
        RegExp(r'^\d+$').hasMatch(seg[1])) {
      return 'bilibili://space/${seg[1]}';
    }
    return null;
  }
  if (host == 'douyin.com' ||
      host.endsWith('.douyin.com') ||
      host == 'iesdouyin.com' ||
      host.endsWith('.iesdouyin.com')) {
    final aweme = douyinAwemeIdFromLink(uri.toString());
    if (aweme != null) return 'snssdk1128://aweme/detail/$aweme';
    final seg = uri.pathSegments;
    if (seg.length >= 2 && seg[0] == 'user' && seg[1].isNotEmpty) {
      return 'snssdk1128://user/profile/${seg[1]}';
    }
    return null;
  }
  return null;
}

Future<void> openRssLink(AppStore store, String href) async {
  final uri = Uri.tryParse(href);
  if (uri == null) return;
  if (kIsWeb || !_isHttp(uri)) {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
    return;
  }
  switch (store.linkOpenMode) {
    case LinkOpenMode.app:
      if (_isAndroid) {
        final scheme = appSchemeUrl(uri);
        if (scheme != null) {
          var opened = false;
          try {
            opened = await launchUrl(
              Uri.parse(scheme),
              mode: LaunchMode.externalApplication,
            );
          } on PlatformException {
            opened = false;
          }
          if (opened) return;
        }
        var opened = false;
        try {
          opened = await launchUrl(
            uri,
            mode: LaunchMode.externalNonBrowserApplication,
          );
        } on PlatformException {
          opened = false;
        }
        if (opened) return;
      }
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    case LinkOpenMode.browser:
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    case LinkOpenMode.inApp:
      await launchUrl(
        uri,
        mode: _isAndroid
            ? LaunchMode.inAppBrowserView
            : LaunchMode.externalApplication,
      );
  }
}

Future<void> copyText(BuildContext context, String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已复制')));
  }
}

class RssIconButton extends StatelessWidget {
  final IconData? icon;
  final Widget? iconWidget;
  final String label;
  final VoidCallback? onPressed;
  final bool selected;
  final double size;
  final double minHit;
  final VisualDensity density;
  const RssIconButton({
    super.key,
    this.icon,
    this.iconWidget,
    required this.label,
    required this.onPressed,
    this.selected = false,
    this.size = 18,
    this.minHit = 32,
    this.density = VisualDensity.compact,
  }) : assert(icon != null || iconWidget != null);

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Semantics(
        button: true,
        label: label,
        child: IconButton(
          icon: iconWidget ?? Icon(icon, size: size),
          onPressed: onPressed,
          isSelected: selected,
          visualDensity: density,
          constraints: BoxConstraints(minWidth: minHit, minHeight: minHit),
          padding: const EdgeInsets.all(RssSpacing.xs),
          color: selected ? t.accentText : null,
        ),
      ),
    );
  }
}

Future<T?> showRowMenu<T>(
  BuildContext context,
  Offset globalPosition,
  List<PopupMenuEntry<T>> items,
) {
  final overlay =
      Navigator.of(context).overlay!.context.findRenderObject() as RenderBox;
  final local = overlay.globalToLocal(globalPosition);
  return showMenu<T>(
    context: context,
    position: RelativeRect.fromLTRB(local.dx, local.dy, local.dx, local.dy),
    items: items,
  );
}

PopupMenuItem<String> rowMenuItem(
  String value,
  String label, {
  bool danger = false,
}) {
  return PopupMenuItem<String>(
    value: value,
    height: 36,
    child: Builder(
      builder: (context) {
        final t = inkOf(context);
        return Text(
          label,
          style: TextStyle(fontSize: 13, color: danger ? t.danger : t.ink),
        );
      },
    ),
  );
}

const _avatarPalette = [
  Color(0xFF6FA287),
  Color(0xFF7B8FB0),
  Color(0xFFB08F7B),
  Color(0xFF8F7BB0),
  Color(0xFFB07B8F),
  Color(0xFF7BB0A8),
  Color(0xFFA8B07B),
  Color(0xFFB0A47B),
];

class FeedAvatar extends StatelessWidget {
  final Feed feed;
  final String title;
  final double size;
  const FeedAvatar({
    super.key,
    required this.feed,
    required this.title,
    this.size = 24,
  });

  @override
  Widget build(BuildContext context) {
    final hash = feed.id.codeUnits.fold(0, (a, b) => a + b);
    final color = _avatarPalette[hash % _avatarPalette.length];
    final letter = title.isEmpty ? '?' : title.characters.first.toUpperCase();
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(RssRadius.sm - 2),
      ),
      child: Text(
        letter,
        style: TextStyle(
          fontSize: size * 0.5,
          fontWeight: FontWeight.w600,
          color: readableOn(
            Color.alphaBlend(
              color.withValues(alpha: 0.25),
              inkOf(context).surface,
            ),
            light: color.withValues(alpha: 1),
            dark: Color.lerp(color, Colors.white, 0.45)!,
          ),
        ),
      ),
    );
  }
}

String relativeTime(int ms, int nowMs) {
  final diff = nowMs - ms;
  if (diff >= 0) {
    if (diff < 60 * 1000) return '刚刚';
    if (diff < 3600 * 1000) return '${diff ~/ (60 * 1000)} 分钟前';
    if (diff < 24 * 3600 * 1000) return '${diff ~/ (3600 * 1000)} 小时前';
    if (diff < 7 * 24 * 3600 * 1000) return '${diff ~/ (24 * 3600 * 1000)} 天前';
  }
  final dt = DateTime.fromMillisecondsSinceEpoch(ms);
  final y = dt.year.toString();
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

String fullTime(int ms) {
  final dt = DateTime.fromMillisecondsSinceEpoch(ms);
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final h = dt.hour.toString().padLeft(2, '0');
  final min = dt.minute.toString().padLeft(2, '0');
  return '${dt.year}-$m-$d $h:$min';
}

List<InlineSpan> highlightSpans(
  String text,
  String queryLower,
  TextStyle style,
  Color hitColor,
) {
  if (queryLower.isEmpty) return [TextSpan(text: text, style: style)];
  final lower = text.toLowerCase();
  final spans = <InlineSpan>[];
  var start = 0;
  while (true) {
    final idx = lower.indexOf(queryLower, start);
    if (idx < 0) {
      spans.add(TextSpan(text: text.substring(start), style: style));
      break;
    }
    if (idx > start) {
      spans.add(TextSpan(text: text.substring(start, idx), style: style));
    }
    spans.add(
      TextSpan(
        text: text.substring(idx, idx + queryLower.length),
        style: style.copyWith(backgroundColor: hitColor),
      ),
    );
    start = idx + queryLower.length;
  }
  return spans;
}

