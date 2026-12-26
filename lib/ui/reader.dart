import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:clock/clock.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../data/app_db.dart';
import '../data/html_plain.dart';
import '../data/video_source.dart';
import '../data/weibo_post.dart';
import '../state/app_store.dart';
import 'feed_manage_page.dart';
import 'image_fallback.dart';
import 'image_viewer.dart';
import 'reader_boundary.dart';
import 'rss_icons.dart';
import 'rss_image.dart';
import 'rss_widgets.dart';
import 'theme.dart';
import 'video_viewer.dart';

final Expando<bool> _readerPointerConsumed = Expando<bool>();

void markReaderPointerConsumed(PointerEvent event) {
  _readerPointerConsumed[event.original ?? event] = true;
}

bool readerPointerConsumed(PointerEvent event) =>
    _readerPointerConsumed[event.original ?? event] ?? false;

class LinkCursorHolder extends ChangeNotifier {
  bool modifierHeld = false;
  MouseCursor get cursor =>
      modifierHeld ? SystemMouseCursors.click : MouseCursor.defer;

  void set(bool held) {
    if (modifierHeld == held) return;
    modifierHeld = held;
    notifyListeners();
  }
}

bool get isLinkOpenModifier {
  final mac =
      defaultTargetPlatform == TargetPlatform.macOS ||
      (kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);
  return mac
      ? HardwareKeyboard.instance.isMetaPressed
      : HardwareKeyboard.instance.isControlPressed;
}

class RssLinkSpan extends TextSpan implements MouseTrackerAnnotation {
  final String href;
  final LinkCursorHolder holder;
  const RssLinkSpan({
    required this.href,
    required this.holder,
    required super.style,
    required super.text,
  });

  @override
  MouseCursor get cursor => holder.cursor;

  @override
  PointerEnterEventListener? get onEnter => null;

  @override
  PointerExitEventListener? get onExit => null;

  @override
  bool get validForMouseTracker => true;
}

class RssCodeSpan extends TextSpan {
  const RssCodeSpan({super.text, super.style});
}

class _LinkLongPressRecognizer extends LongPressGestureRecognizer {
  _LinkLongPressRecognizer({required this.hitLink});
  final bool Function(Offset globalPosition) hitLink;

  @override
  void addPointer(PointerDownEvent event) {
    if (!hitLink(event.position)) return;
    super.addPointer(event);
  }
}

enum BlockKind {
  paragraph,
  heading,
  listItem,
  quote,
  quoteAuthor,
  pre,
  hr,
  image,
  caption,
  video,
}

class RssBlock {
  final BlockKind kind;
  final List<InlineSpan> spans;
  final int level;
  final int depth;
  final int ordinal;
  final String marker;
  final String imageUrl;
  final String imageFullUrl;
  final String imageThumbUrl;
  final String plainText;
  final RssVideoRef? video;
  RssBlock({
    required this.kind,
    this.spans = const [],
    this.level = 0,
    this.depth = 0,
    this.ordinal = 0,
    this.marker = '',
    this.imageUrl = '',
    String? imageFullUrl,
    String? imageThumbUrl,
    this.plainText = '',
    this.video,
  }) : imageFullUrl = imageFullUrl ?? imageUrl,
       imageThumbUrl = imageThumbUrl ?? imageUrl;
}

class _InlineStyle {
  final bool bold;
  final bool italic;
  final bool underline;
  final bool strike;
  final bool code;
  final String? href;
  const _InlineStyle({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.code = false,
    this.href,
  });
  _InlineStyle merge({
    bool? bold,
    bool? italic,
    bool? underline,
    bool? strike,
    bool? code,
    String? href,
  }) => _InlineStyle(
    bold: bold ?? this.bold,
    italic: italic ?? this.italic,
    underline: underline ?? this.underline,
    strike: strike ?? this.strike,
    code: code ?? this.code,
    href: href ?? this.href,
  );
}

const _skipTags = {'script', 'style', 'noscript', 'template', 'iframe', 'form'};
const _containerTags = {
  'div',
  'section',
  'article',
  'main',
  'header',
  'footer',
  'aside',
  'figure',
  'body',
  'center',
};
const _blockTags = {
  'p',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'figcaption',
  'ul',
  'ol',
  'li',
  'blockquote',
  'pre',
  'hr',
  'img',
  'table',
  'video',
  'iframe',
};

bool _isBlankSpan(InlineSpan span) =>
    span is TextSpan &&
    (span.children == null || span.children!.isEmpty) &&
    (span.text ?? '').trim().isEmpty;

String _absUrl(String raw, Uri? base) {
  if (base == null) return raw;
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.hasScheme) return raw;
  return base.resolveUri(uri).toString();
}

const int imageDisplaySrcsetTarget = 1200;
const int imageThumbSrcsetTarget = 168;

String pickSrcsetUrl(
  String srcset,
  String fallback,
  int targetWidth,
  Uri? base,
) {
  final candidates = <(int, String)>[];
  for (final part in srcset.split(',')) {
    final tokens = part.trim().split(RegExp(r'\s+'));
    if (tokens.length < 2 || !tokens.last.endsWith('w')) continue;
    final width = int.tryParse(
      tokens.last.substring(0, tokens.last.length - 1),
    );
    if (width == null || width <= 0) continue;
    final url = tokens.sublist(0, tokens.length - 1).join(' ');
    if (url.isEmpty) continue;
    candidates.add((width, url));
  }
  if (candidates.isEmpty) return fallback;
  final atLeast = candidates.where((c) => c.$1 >= targetWidth).toList();
  final pool = atLeast.isEmpty ? candidates : atLeast;
  pool.sort((a, b) => a.$1.compareTo(b.$1));
  return _absUrl(atLeast.isEmpty ? pool.last.$2 : pool.first.$2, base);
}

String? _quoteAuthorLabel(String text) {
  if (text.length < 3 ||
      !text.startsWith('\u0000') ||
      !text.endsWith('\u0000')) {
    return null;
  }
  final name = text.substring(1, text.length - 1);
  return name.isEmpty || name.contains('\u0000') ? null : name;
}

String? _weiboChainAuthor(dom.Element node) {
  final kids = node.nodes;
  if (kids.length < 3) return null;
  final lead = kids[0];
  final anchor = kids[1];
  final colon = kids[2];
  if (lead is! dom.Text ||
      !lead.text.contains(weiboQuoteLead) ||
      anchor is! dom.Element ||
      anchor.localName != 'a' ||
      !anchor.text.trimLeft().startsWith('@') ||
      colon is! dom.Text ||
      !colon.text.trimLeft().startsWith(':')) {
    return null;
  }
  final name = anchor.text.trimLeft().substring(1).trim();
  if (name.isEmpty) return null;
  lead.text = lead.text.substring(
    lead.text.indexOf(weiboQuoteLead) + weiboQuoteLead.length,
  );
  anchor.remove();
  colon.text = colon.text.trimLeft().substring(1).trimLeft();
  return name;
}

List<dom.Node> _weiboChainLeads(List<dom.Node> nodes) {
  final out = <dom.Node>[];
  var i = 0;
  while (i < nodes.length) {
    final node = nodes[i];
    final anchor = i + 1 < nodes.length ? nodes[i + 1] : null;
    final colon = i + 2 < nodes.length ? nodes[i + 2] : null;
    if (node is! dom.Text ||
        !node.text.trimRight().endsWith(weiboChainLead) ||
        anchor is! dom.Element ||
        anchor.localName != 'a' ||
        !anchor.text.trimLeft().startsWith('@') ||
        colon is! dom.Text ||
        !colon.text.trimLeft().startsWith(':')) {
      out.add(node);
      i++;
      continue;
    }
    final name = anchor.text.trimLeft().substring(1).trim();
    final lead = node.text.trimRight();
    node.text = lead.substring(0, lead.length - weiboChainLead.length);
    colon.text = colon.text.trimLeft().substring(1).trimLeft();
    if (name.isNotEmpty) out.add(dom.Text('\u0000$name\u0000'));
    i += 2;
  }
  return out;
}

List<RssBlock> parseHtmlBlocks(
  String html,
  LinkCursorHolder holder, {
  String articleLink = '',
}) {
  final fragment = html_parser.parseFragment(html);
  final blocks = <RssBlock>[];
  final base = Uri.tryParse(articleLink);
  final weiboChain = isWeiboLink(articleLink);
  var weiboCardAdded = false;
  final videoIdSeen = <String, int>{};

  void addImageBlock(dom.Element node) {
    final src = _absUrl(node.attributes['src'] ?? '', base);
    if (src.isEmpty) return;
    final srcset = node.attributes['srcset'] ?? '';
    blocks.add(
      RssBlock(
        kind: BlockKind.image,
        imageUrl: pickSrcsetUrl(srcset, src, imageDisplaySrcsetTarget, base),
        imageFullUrl: src,
        imageThumbUrl: pickSrcsetUrl(srcset, src, imageThumbSrcsetTarget, base),
        ordinal: blocks.length,
      ),
    );
  }

  void addWeiboCard(dom.Element node) {
    weiboCardAdded = true;
    final anchor = node.querySelector('a[href]');
    final href = _absUrl(anchor?.attributes['href'] ?? '', base);
    final bid = weiboBidFromLink(articleLink) ?? '';
    final pageUrl = isWeiboVideoPageUrl(href)
        ? href
        : (bid.isNotEmpty ? articleLink : '');
    blocks.add(
      RssBlock(
        kind: BlockKind.video,
        ordinal: blocks.length,
        video: RssVideoRef(
          provider: VideoProvider.weibo,
          id: bid,
          pageUrl: pageUrl,
          posterUrl: _absUrl(node.attributes['poster'] ?? '', base),
        ),
      ),
    );
  }

  void addDouyinCard(dom.Element node) {
    final hrefL = [
      for (final s in node.querySelectorAll('source[src]'))
        if ((s.attributes['src'] ?? '').isNotEmpty) s.attributes['src']!,
      if ((node.attributes['src'] ?? '').isNotEmpty) node.attributes['src']!,
    ].map((h) => _absUrl(h, base)).where((h) => h.isNotEmpty).toSet().toList();
    final baseId = douyinAwemeIdFromLink(articleLink) ?? '';
    final seen = videoIdSeen[baseId] ?? 0;
    videoIdSeen[baseId] = seen + 1;
    final id = seen == 0 ? baseId : '$baseId#$seen';
    blocks.add(
      RssBlock(
        kind: BlockKind.video,
        ordinal: blocks.length,
        video: RssVideoRef(
          provider: VideoProvider.douyin,
          id: id,
          pageUrl: articleLink,
          posterUrl: _absUrl(node.attributes['poster'] ?? '', base),
          streamUrl: hrefL.isEmpty ? '' : hrefL.first,
          streamUrlL: hrefL.length > 1 ? hrefL.sublist(1) : const [],
        ),
      ),
    );
  }

  void addVideoCard(dom.Element node) {
    if (douyinAwemeIdFromLink(articleLink) != null) {
      addDouyinCard(node);
    } else {
      addWeiboCard(node);
    }
  }

  void addBilibiliCard(({String bvid, String aid}) ids) {
    blocks.add(
      RssBlock(
        kind: BlockKind.video,
        ordinal: blocks.length,
        video: RssVideoRef(
          provider: VideoProvider.bilibili,
          id: ids.bvid.isNotEmpty ? ids.bvid : ids.aid,
          pageUrl: bilibiliPageUrl(ids.bvid, ids.aid),
        ),
      ),
    );
  }

  void addYoutubeCard(String id) {
    blocks.add(
      RssBlock(
        kind: BlockKind.video,
        ordinal: blocks.length,
        video: RssVideoRef(
          provider: VideoProvider.youtube,
          id: id,
          pageUrl: youtubeWatchUrl(id),
        ),
      ),
    );
  }

  void addInline(
    List<InlineSpan> spans,
    BlockKind kind, {
    int level = 0,
    int depth = 0,
    String marker = '',
  }) {
    final plain = spans
        .map((s) => s.toPlainText())
        .join()
        .replaceAll('\n', ' ')
        .trim();
    if (plain.isEmpty) return;
    blocks.add(
      RssBlock(
        kind: kind,
        spans: spans,
        level: level,
        depth: depth,
        marker: marker,
        ordinal: blocks.length,
        plainText: plain,
      ),
    );
  }

  List<InlineSpan> inline(dom.Node node, _InlineStyle style) {
    if (node is dom.Text) {
      final text = node.text.replaceAll(RegExp(r'\s+'), ' ');
      if (text.isEmpty) return [];
      final base = TextStyle(
        fontWeight: style.bold ? FontWeight.w700 : null,
        fontStyle: style.italic ? FontStyle.italic : null,
        decoration: style.underline || style.href != null
            ? TextDecoration.underline
            : style.strike
            ? TextDecoration.lineThrough
            : null,
      );
      if (style.href != null && style.href!.isNotEmpty) {
        return [
          RssLinkSpan(
            href: style.href!,
            holder: holder,
            style: base,
            text: text,
          ),
        ];
      }
      if (style.code) {
        return [RssCodeSpan(text: text, style: base)];
      }
      return [TextSpan(text: text, style: base)];
    }
    if (node is! dom.Element) return [];
    final tag = node.localName ?? '';
    if (_skipTags.contains(tag)) return [];
    if (tag == 'br') return [const TextSpan(text: '\n')];
    if (tag == 'img') return [];
    if (tag == 'video' || tag == 'source') return [];
    var next = style;
    switch (tag) {
      case 'b':
      case 'strong':
        next = next.merge(bold: true);
      case 'i':
      case 'em':
      case 'cite':
        next = next.merge(italic: true);
      case 'u':
      case 'ins':
        next = next.merge(underline: true);
      case 's':
      case 'del':
      case 'strike':
        next = next.merge(strike: true);
      case 'code':
      case 'kbd':
      case 'samp':
      case 'tt':
        next = next.merge(code: true);
      case 'a':
        final rawHref = node.attributes['href'] ?? '';
        if (rawHref.isNotEmpty && !rawHref.startsWith('#')) {
          next = next.merge(href: _absUrl(rawHref, base));
        }
    }
    return [for (final child in node.nodes) ...inline(child, next)];
  }

  late final void Function(dom.Node node, {int depth, int quoteDepth})
  walkBlock;
  void addQuoteAuthor(String name, int depth) {
    blocks.add(
      RssBlock(
        kind: BlockKind.quoteAuthor,
        plainText: name,
        depth: depth,
        ordinal: blocks.length,
      ),
    );
  }

  void walkNodes(List<dom.Node> raw, {int depth = 0, int quoteDepth = 0}) {
    final nodes = weiboChain ? _weiboChainLeads(raw) : raw;
    var pending = <InlineSpan>[];
    void flush() {
      while (pending.isNotEmpty && _isBlankSpan(pending.first)) {
        pending.removeAt(0);
      }
      while (pending.isNotEmpty && _isBlankSpan(pending.last)) {
        pending.removeLast();
      }
      if (pending.isEmpty) return;
      addInline(pending, BlockKind.paragraph, depth: quoteDepth);
      pending = [];
    }

    for (final node in nodes) {
      if (node is dom.Text) {
        final label = _quoteAuthorLabel(node.text);
        if (label != null) {
          flush();
          addQuoteAuthor(label, quoteDepth);
          continue;
        }
        pending.addAll(inline(node, const _InlineStyle()));
        continue;
      }
      if (node is! dom.Element) continue;
      final tag = node.localName ?? '';
      if (tag == 'br') {
        flush();
        continue;
      }
      final bilibiliIds = tag == 'a'
          ? bilibiliVideoIdFromUrl(node.attributes['href'] ?? '')
          : null;
      if (bilibiliIds != null ||
          _blockTags.contains(tag) ||
          _containerTags.contains(tag)) {
        flush();
        walkBlock(node, depth: depth, quoteDepth: quoteDepth);
        continue;
      }
      if (_skipTags.contains(tag)) continue;
      pending.addAll(inline(node, const _InlineStyle()));
    }
    flush();
  }

  walkBlock = (dom.Node node, {int depth = 0, int quoteDepth = 0}) {
    if (node is dom.Text) {
      if (node.text.trim().isEmpty) return;
      addInline(inline(node, const _InlineStyle()), BlockKind.paragraph);
      return;
    }
    if (node is! dom.Element) return;
    final tag = node.localName ?? '';
    if (tag == 'video') {
      addVideoCard(node);
      return;
    }
    if (tag == 'iframe') {
      final src = node.attributes['src'] ?? '';
      final ids = bilibiliVideoIdFromUrl(src);
      if (ids != null) {
        addBilibiliCard(ids);
      } else {
        final ytId = youtubeVideoIdFromUrl(src);
        if (ytId != null) addYoutubeCard(ytId);
      }
      return;
    }
    if (tag == 'a') {
      final ids = bilibiliVideoIdFromUrl(node.attributes['href'] ?? '');
      if (ids != null) {
        addBilibiliCard(ids);
        return;
      }
    }
    if (tag == 'p' && weiboCardAdded) {
      final href = node.querySelector('a[href]')?.attributes['href'] ?? '';
      if (node.text.trim().startsWith('视频无法显示') && isWeiboVideoPageUrl(href)) {
        return;
      }
    }
    if (_skipTags.contains(tag)) return;
    switch (tag) {
      case 'p':
      case 'h1':
      case 'h2':
      case 'h3':
      case 'h4':
      case 'h5':
      case 'h6':
      case 'figcaption':
        final kind = tag == 'p'
            ? BlockKind.paragraph
            : tag == 'figcaption'
            ? BlockKind.caption
            : BlockKind.heading;
        final level = tag.startsWith('h') && tag.length == 2
            ? int.parse(tag[1])
            : 0;
        final spans = [
          for (final child in node.nodes)
            ...inline(child, const _InlineStyle()),
        ];
        addInline(spans, kind, level: level, depth: quoteDepth);
        for (final child in node.children) {
          if (child.localName == 'img') {
            addImageBlock(child);
          } else if (child.localName == 'video') {
            addVideoCard(child);
          } else if (child.localName == 'iframe') {
            final src = child.attributes['src'] ?? '';
            final ids = bilibiliVideoIdFromUrl(src);
            if (ids != null) {
              addBilibiliCard(ids);
            } else {
              final ytId = youtubeVideoIdFromUrl(src);
              if (ytId != null) addYoutubeCard(ytId);
            }
          }
        }
        return;
      case 'ul':
      case 'ol':
        var index = 1;
        for (final li in node.children) {
          if (li.localName != 'li') continue;
          final marker = tag == 'ol' ? '${index++}.' : '•';
          final inlineChildren = li.nodes
              .where(
                (n) =>
                    n is dom.Text ||
                    (n is dom.Element &&
                        !_containerTags.contains(n.localName) &&
                        n.localName != 'ul' &&
                        n.localName != 'ol' &&
                        n.localName != 'p' &&
                        n.localName != 'blockquote' &&
                        n.localName != 'pre' &&
                        n.localName != 'img'),
              )
              .toList();
          final spans = [
            for (final child in inlineChildren)
              ...inline(child, const _InlineStyle()),
          ];
          addInline(
            spans,
            BlockKind.listItem,
            depth: depth + quoteDepth,
            marker: marker,
          );
          for (final child in li.nodes) {
            if (child is dom.Element &&
                (child.localName == 'ul' ||
                    child.localName == 'ol' ||
                    child.localName == 'p' ||
                    child.localName == 'blockquote' ||
                    child.localName == 'pre' ||
                    _containerTags.contains(child.localName))) {
              walkBlock(child, depth: depth + 1, quoteDepth: quoteDepth);
            } else if (child is dom.Element && child.localName == 'img') {
              addImageBlock(child);
            }
          }
        }
        return;
      case 'blockquote':
        final author = weiboChain ? _weiboChainAuthor(node) : null;
        if (author != null) addQuoteAuthor(author, quoteDepth + 1);
        walkNodes(node.nodes, depth: depth, quoteDepth: quoteDepth + 1);
        return;
      case 'pre':
        final text = node.text;
        if (text.trim().isEmpty) return;
        blocks.add(
          RssBlock(
            kind: BlockKind.pre,
            plainText: text,
            ordinal: blocks.length,
            depth: quoteDepth,
          ),
        );
        return;
      case 'hr':
        blocks.add(RssBlock(kind: BlockKind.hr, ordinal: blocks.length));
        return;
      case 'img':
        addImageBlock(node);
        return;
      case 'table':
        for (final tr in node.querySelectorAll('tr')) {
          final cells = tr.children
              .where((c) => c.localName == 'td' || c.localName == 'th')
              .map((c) => c.text.trim())
              .join('  |  ');
          if (cells.trim().isEmpty) continue;
          blocks.add(
            RssBlock(
              kind: BlockKind.paragraph,
              spans: [TextSpan(text: cells)],
              ordinal: blocks.length,
            ),
          );
        }
        return;
    }
    if (_containerTags.contains(tag)) {
      walkNodes(node.nodes, depth: depth, quoteDepth: quoteDepth);
      return;
    }
    final spans = inline(node, const _InlineStyle());
    addInline(spans, BlockKind.paragraph, depth: quoteDepth);
  };

  walkNodes(fragment.nodes);
  var i = 0;
  while (i < blocks.length) {
    final block = blocks[i];
    final video = block.video;
    if (block.kind != BlockKind.video || video == null) {
      i++;
      continue;
    }
    final isBili = video.provider == VideoProvider.bilibili;
    final isYt = video.provider == VideoProvider.youtube;
    if ((!isBili && !isYt) || video.posterUrl.isNotEmpty) {
      i++;
      continue;
    }
    if (isYt) {
      while (i + 1 < blocks.length) {
        final next = blocks[i + 1];
        final nv = next.video;
        if (next.kind != BlockKind.video ||
            nv == null ||
            nv.provider != VideoProvider.youtube ||
            nv.id != video.id) {
          break;
        }
        blocks.removeAt(i + 1);
      }
    }
    var posterIndex = -1;
    var labelIndex = -1;
    final prev = i > 0 ? blocks[i - 1] : null;
    if (isBili &&
        prev != null &&
        prev.kind == BlockKind.paragraph &&
        prev.plainText == '视频地址：') {
      labelIndex = i - 1;
      final beforeLabel = i > 1 ? blocks[i - 2] : null;
      if (beforeLabel != null && beforeLabel.kind == BlockKind.image) {
        posterIndex = i - 2;
      }
    } else if (prev != null && prev.kind == BlockKind.image) {
      posterIndex = i - 1;
    } else if (i + 1 < blocks.length && blocks[i + 1].kind == BlockKind.image) {
      posterIndex = i + 1;
    }
    if (posterIndex < 0 && labelIndex < 0) {
      i++;
      continue;
    }
    if (posterIndex >= 0) {
      blocks[i] = RssBlock(
        kind: BlockKind.video,
        ordinal: block.ordinal,
        video: video.copyWith(posterUrl: blocks[posterIndex].imageUrl),
      );
    }
    if (posterIndex > i) {
      blocks.removeAt(posterIndex);
    } else {
      if (labelIndex >= 0) {
        blocks.removeAt(labelIndex);
        i--;
      }
      if (posterIndex >= 0) {
        blocks.removeAt(posterIndex);
        i--;
      }
    }
    i++;
  }
  if (_isBbcLink(articleLink)) _stripBbcSkipNav(blocks);
  return blocks;
}

bool _isBbcLink(String link) {
  final host = Uri.tryParse(link)?.host.toLowerCase() ?? '';
  return host == 'bbc.com' ||
      host.endsWith('.bbc.com') ||
      host == 'bbc.co.uk' ||
      host.endsWith('.bbc.co.uk');
}

void _stripBbcSkipNav(List<RssBlock> blocks) {
  const startMark = 'Skip content and continue reading';
  const endMark = 'End of content';
  var start = -1;
  for (var i = 0; i < blocks.length; i++) {
    final text = blocks[i].plainText.trim();
    if (start < 0) {
      if (text == startMark) start = i;
    } else if (text == endMark) {
      blocks.removeRange(start, i + 1);
      i = start - 1;
      start = -1;
    }
  }
}

class _DampedFlingPhysics extends NeverScrollableScrollPhysics {
  const _DampedFlingPhysics({super.parent});

  static const double flingVelocityScale = 0.5;

  @override
  _DampedFlingPhysics applyTo(ScrollPhysics? ancestor) =>
      _DampedFlingPhysics(parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    return super.createBallisticSimulation(
      position,
      velocity * flingVelocityScale,
    );
  }
}

class ReaderPane extends StatefulWidget {
  static const double endSwipeFraction = 1 / 10;
  static const double endSwipeShortFraction = 1 / 3;
  static const double endSwipeLongFraction = 1 / 20;

  final AppStore store;
  final bool showBack;
  final Widget? leading;
  final ArticleWithFeed? item;
  final ScrollController? scrollController;
  final bool pagerMode;
  final bool endOfList;
  final bool scrollable;
  final void Function(ScrollController controller)? onScrollController;
  final VoidCallback? onReadThreshold;
  final bool readActive;
  final Widget Function(Widget child)? contentGestureWrapper;
  const ReaderPane({
    super.key,
    required this.store,
    this.showBack = false,
    this.leading,
    this.item,
    this.scrollController,
    this.pagerMode = false,
    this.endOfList = false,
    this.scrollable = true,
    this.onScrollController,
    this.onReadThreshold,
    this.readActive = false,
    this.contentGestureWrapper,
  });

  @override
  State<ReaderPane> createState() => _ReaderPaneState();
}

typedef _PaneSnapshot = ({
  bool read,
  bool starred,
  String query,
  String feedTitle,
  String title,
  String author,
  String link,
  int publishedAt,
  String contentHtml,
});

class _ReaderPaneState extends State<ReaderPane> {
  static const double _toolbarIconSize = 24;
  static const double _toolbarHit = 48;

  late final ScrollController _scroll =
      widget.scrollController ?? ScrollController();
  final _holder = LinkCursorHolder();
  late final _LinkLongPressRecognizer _linkLongPress = _LinkLongPressRecognizer(
    hitLink: (pos) => _linkAt(pos) != null,
  );
  final List<GlobalKey> _paragraphKeys = [];
  List<RssBlock> _blocks = [];
  String? _parsedArticleId;
  String? _parsedContentHtml;
  String _anchoredQuery = '';
  bool _needAnchor = false;
  bool _fetchingFull = false;
  _PaneSnapshot? _rendered;
  final GlobalKey _titleKey = GlobalKey();
  final GlobalKey _centerBodyKey = GlobalKey();
  bool _readFired = false;
  double _centerSpacer = 0;
  final ValueNotifier<int> _galleryIndex = ValueNotifier<int>(-1);
  final Map<int, Size> _imageNatural = {};
  List<Widget>? _bodyCache;
  ({String articleId, String query, double cap, RssTokens tokens})?
  _bodyCacheKey;

  AppStore get store => widget.store;

  ArticleWithFeed? get _effectiveItem {
    final fixed = widget.item;
    if (fixed == null) return store.selected;
    final fresh = store.items
        .where((e) => e.article.id == fixed.article.id)
        .firstOrNull;
    if (fresh != null) return fresh;
    final sel = store.selected;
    if (sel != null && sel.article.id == fixed.article.id) return sel;
    return fixed;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    widget.store.addListener(_onStore);
    widget.onScrollController?.call(_scroll);
    _scroll.addListener(_checkReadThreshold);
    _reparseIfNeeded();
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkReadThreshold());
  }

  @override
  void didUpdateWidget(ReaderPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.item != null &&
        widget.item!.article.id != oldWidget.item?.article.id) {
      _reparseIfNeeded();
      _needAnchor = store.query.isNotEmpty;
      _anchoredQuery = store.query;
      _scheduleAnchor();
      if (_scroll.hasClients) _scroll.jumpTo(0);
      _readFired = false;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _checkReadThreshold(),
      );
      setState(() {});
    }
    if (widget.readActive && !oldWidget.readActive) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _checkReadThreshold(),
      );
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    widget.store.removeListener(_onStore);
    _scroll.removeListener(_checkReadThreshold);
    if (widget.scrollController == null) _scroll.dispose();
    _holder.dispose();
    _linkLongPress.dispose();
    _galleryIndex.dispose();
    super.dispose();
  }

  void _checkReadThreshold() {
    if (!mounted || _readFired || widget.onReadThreshold == null) return;
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.maxScrollExtent - _centerSpacer <= 0) {
      if (!widget.readActive) return;
      _readFired = true;
      widget.onReadThreshold!();
      return;
    }
    final box = _titleKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final threshold = clampDouble(box.size.height, 0, position.maxScrollExtent);
    if (position.pixels >= threshold) {
      _readFired = true;
      widget.onReadThreshold!();
    }
  }

  bool _onKey(KeyEvent event) {
    final held = isLinkOpenModifier;
    if (held != _holder.modifierHeld) {
      _holder.set(held);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        RendererBinding.instance.mouseTracker.updateAllDevices();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    return false;
  }

  _PaneSnapshot _snapshotOf(ArticleWithFeed item) => (
    read: item.article.isRead,
    starred: item.article.starred,
    query: store.query,
    feedTitle: store.feedDisplayTitle(item.feed),
    title: item.article.title,
    author: item.article.author,
    link: item.article.link,
    publishedAt: item.article.publishedAt,
    contentHtml: item.article.contentHtml,
  );

  void _onStore() {
    if (widget.item != null) {
      final snapshot = _snapshotOf(_effectiveItem!);
      if (snapshot != _rendered && mounted) {
        _reparseIfNeeded();
        setState(() {});
      }
      return;
    }
    final selected = store.selected;
    final idChanged = selected?.article.id != _parsedArticleId;
    final contentChanged =
        selected != null &&
        !identical(selected.article.contentHtml, _parsedContentHtml);
    if (idChanged || contentChanged) {
      _reparseIfNeeded();
      if (mounted) setState(() {});
      if (idChanged) {
        _needAnchor = store.query.isNotEmpty;
        _anchoredQuery = store.query;
        _scheduleAnchor();
        if (_scroll.hasClients) _scroll.jumpTo(0);
      }
    } else if (store.query != _anchoredQuery && store.query.isNotEmpty) {
      _anchoredQuery = store.query;
      _needAnchor = true;
      _scheduleAnchor();
      if (mounted) setState(() {});
    }
  }

  void _reparseIfNeeded() {
    final selected = _effectiveItem;
    if (selected == null) {
      _blocks = [];
      _parsedArticleId = null;
      _parsedContentHtml = null;
      _bodyCache = null;
      _bodyCacheKey = null;
      _imageNatural.clear();
      return;
    }
    if (selected.article.id == _parsedArticleId &&
        identical(selected.article.contentHtml, _parsedContentHtml)) {
      return;
    }
    _parsedArticleId = selected.article.id;
    _parsedContentHtml = selected.article.contentHtml;
    _bodyCache = null;
    _bodyCacheKey = null;
    _imageNatural.clear();
    _centerSpacer = 0;
    _blocks = parseHtmlBlocks(
      selected.article.contentHtml,
      _holder,
      articleLink: selected.article.link,
    );
    while (_paragraphKeys.length < _blocks.length) {
      _paragraphKeys.add(GlobalKey());
    }
  }

  Future<void> _fetchFull(String id) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _fetchingFull = true);
    try {
      await store.fetchFullContent(id);
      messenger.showSnackBar(const SnackBar(content: Text('已获取全文')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('获取全文失败: $e')));
    } finally {
      if (mounted) setState(() => _fetchingFull = false);
    }
  }

  void _scheduleAnchor() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _anchorToFirstHit());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _scheduleCenterSpacer() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateCenterSpacer());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _updateCenterSpacer() {
    if (!mounted || !_scroll.hasClients || _scroll.positions.length != 1) {
      return;
    }
    final position = _scroll.position;
    final bodyBox =
        _centerBodyKey.currentContext?.findRenderObject() as RenderBox?;
    final base = position.maxScrollExtent > 0
        ? position.maxScrollExtent - _centerSpacer
        : (bodyBox != null && bodyBox.hasSize)
              ? bodyBox.size.height +
                    RssSpacing.xxl -
                    _centerSpacer -
                    position.viewportDimension
              : 0.0;
    var next = 0.0;
    if (widget.pagerMode) {
      next = base > 0
          ? position.viewportDimension * ReaderPane.endSwipeLongFraction
          : position.viewportDimension * ReaderPane.endSwipeShortFraction - base;
    } else if (base > 0) {
      next = position.viewportDimension * ReaderPane.endSwipeFraction;
    }
    if ((next - _centerSpacer).abs() > 0.5) {
      setState(() => _centerSpacer = next);
    }
  }

  void _anchorToFirstHit() {
    if (!_needAnchor || !mounted || !_scroll.hasClients) return;
    final q = store.query;
    if (q.isEmpty) return;
    for (var i = 0; i < _blocks.length; i++) {
      final block = _blocks[i];
      final haystack = block.kind == BlockKind.pre
          ? block.plainText
          : block.plainText;
      if (!haystack.toLowerCase().contains(q)) continue;
      final ctx = _paragraphKeys[i].currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.attached) continue;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) continue;
      final offset = viewport.getOffsetToReveal(box, 0).offset;
      _scroll.animateTo(
        offset.clamp(0, _scroll.position.maxScrollExtent),
        duration: RssMotion.base,
        curve: RssMotion.curve,
      );
      _needAnchor = false;
      return;
    }
  }

  RssLinkSpan? _linkAt(Offset globalPosition) {
    for (var i = 0; i < _blocks.length; i++) {
      final ctx = _paragraphKeys[i].currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.attached) continue;
      final paragraph = _findParagraph(box);
      if (paragraph == null) continue;
      final local = paragraph.globalToLocal(globalPosition);
      if (!paragraph.size.contains(local)) continue;
      final position = paragraph.getPositionForOffset(local);
      final span = _blocks[i].spans.length == 1
          ? _blocks[i].spans.first
          : TextSpan(children: _blocks[i].spans);
      return _findLink(span, position.offset);
    }
    return null;
  }

  RssLinkSpan? _findLink(InlineSpan span, int offset) {
    var cursor = 0;
    RssLinkSpan? found;
    bool visit(InlineSpan s) {
      if (s is TextSpan) {
        final text = s.text;
        if (text != null) {
          final end = cursor + text.length;
          if (s is RssLinkSpan && offset >= cursor && offset < end) {
            found = s;
            return false;
          }
          cursor = end;
        }
        final children = s.children;
        if (children != null) {
          for (final child in children) {
            if (!visit(child)) return false;
          }
        }
      }
      return true;
    }

    visit(span);
    return found;
  }

  Future<void> _openLink(String href) => openRssLink(store, href);

  void _openFeedList(Feed feed) {
    unawaited(store.setScope(ViewScope(ScopeKind.feed, feedId: feed.id)));
    if (widget.pagerMode) Navigator.of(context).maybePop();
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.kind != PointerDeviceKind.mouse) return;
    if (!isLinkOpenModifier) return;
    final link = _linkAt(event.position);
    if (link != null) unawaited(_openLink(link.href));
  }

  RenderParagraph? _findParagraph(RenderBox box) {
    if (box is RenderParagraph) return box;
    RenderParagraph? found;
    void visit(RenderObject child) {
      if (found != null) return;
      if (child is RenderParagraph) {
        found = child;
        return;
      }
      if (child is RenderBox) child.visitChildren(visit);
    }

    box.visitChildren(visit);
    return found;
  }

  Future<void> _onSecondaryTap(TapUpDetails details) async {
    final link = _linkAt(details.globalPosition);
    if (link == null) return;
    await _linkMenu(details.globalPosition, link.href);
  }

  void _onLinkLongPress(LongPressStartDetails details) {
    final link = _linkAt(details.globalPosition);
    if (link == null) return;
    unawaited(_linkMenu(details.globalPosition, link.href));
  }

  Future<void> _linkMenu(Offset pos, String href) async {
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('open', '打开链接'),
      rowMenuItem('copy', '复制链接'),
    ]);
    if (!mounted) return;
    switch (action) {
      case 'open':
        await _openLink(href);
      case 'copy':
        await copyText(context, href);
    }
  }

  Future<void> _articleLinkMenu(Offset pos) async {
    final link = store.selected?.article.link ?? '';
    if (link.isEmpty) return;
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('open', '打开原文'),
      rowMenuItem('copy', '复制原文链接'),
    ]);
    if (!mounted) return;
    switch (action) {
      case 'open':
        await _openLink(link);
      case 'copy':
        await copyText(context, link);
    }
  }

  Widget _titleWidget(String title, String link) {
    final t = inkOf(context);
    final style = TextStyle(
      fontFamily: serifFamily,
      fontFamilyFallback: serifFallback,
      fontSize: t.articleFontSize + 8,
      height: 1.4,
      fontWeight: FontWeight.w700,
      color: t.ink,
    );
    final text = Text.rich(
      link.isEmpty
          ? TextSpan(text: title, style: style)
          : RssLinkSpan(href: link, holder: _holder, text: title, style: style),
    );
    if (link.isEmpty) return text;
    return Listener(
      onPointerUp: (event) {
        if (event.kind != PointerDeviceKind.mouse) return;
        if (!isLinkOpenModifier) return;
        unawaited(_openLink(link));
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () {
          if (isLinkOpenModifier) return;
          unawaited(_openLink(link));
        },
        onLongPressStart: (d) => unawaited(_articleLinkMenu(d.globalPosition)),
        onSecondaryTapUp: (d) => unawaited(_articleLinkMenu(d.globalPosition)),
        child: DefaultSelectionStyle.merge(
          mouseCursor: SystemMouseCursors.click,
          child: text,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    final sidePad = widget.pagerMode
        ? RssSpacing.xl
        : RssLayout.readerDesktopSidePad;
    final selected = _effectiveItem;
    if (selected == null) {
      final empty = Text(
        '选择一篇文章开始阅读',
        style: TextStyle(fontSize: 13, color: t.inkFaint),
      );
      if (widget.leading == null) {
        return Container(
          color: Colors.transparent,
          alignment: Alignment.center,
          child: empty,
        );
      }
      return Container(
        color: Colors.transparent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                sidePad,
                RssSpacing.lg,
                sidePad,
                RssSpacing.sm,
              ),
              child: Row(children: [widget.leading!]),
            ),
            Expanded(child: Center(child: empty)),
          ],
        ),
      );
    }
    final article = selected.article;
    if (widget.item != null) _rendered = _snapshotOf(selected);
    final metaName = article.author.isNotEmpty
        ? article.author
        : store.feedDisplayTitle(selected.feed);
    return Container(
      color: t.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              sidePad,
              RssSpacing.lg,
              sidePad,
              RssSpacing.sm,
            ),
            child: Row(
              children: [
                if (widget.leading != null) ...[
                  widget.leading!,
                  const SizedBox(width: RssSpacing.sm),
                ],
                if (widget.showBack) ...[
                  RssIconButton(
                    icon: Icons.arrow_back,
                    label: '返回',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: RssSpacing.sm),
                ],
                Expanded(
                  child: _FeedChip(
                    feed: selected.feed,
                    title: store.feedDisplayTitle(selected.feed),
                    onTap: () => _openFeedList(selected.feed),
                  ),
                ),
                RssIconButton(
                  key: const Key('reader-copy-link'),
                  iconWidget: const RssGlyphIcon(
                    RssGlyph.link,
                    size: _toolbarIconSize,
                  ),
                  label: '复制文章链接',
                  size: _toolbarIconSize,
                  minHit: _toolbarHit,
                  density: VisualDensity.standard,
                  onPressed: article.link.isEmpty
                      ? null
                      : () => copyText(context, article.link),
                ),
                RssIconButton(
                  key: const Key('reader-toggle-read'),
                  iconWidget: RssGlyphIcon(
                    article.isRead ? RssGlyph.circleDot : RssGlyph.circleCheck,
                    size: _toolbarIconSize,
                  ),
                  label: article.isRead ? '标为未读' : '标为已读',
                  size: _toolbarIconSize,
                  minHit: _toolbarHit,
                  density: VisualDensity.standard,
                  onPressed: () => store.toggleRead(article.id),
                ),
                RssIconButton(
                  key: const Key('reader-toggle-star'),
                  iconWidget: RssGlyphIcon(
                    article.starred ? RssGlyph.starFilled : RssGlyph.star,
                    size: _toolbarIconSize,
                  ),
                  label: article.starred ? '取消收藏' : '收藏',
                  selected: article.starred,
                  size: _toolbarIconSize,
                  minHit: _toolbarHit,
                  density: VisualDensity.standard,
                  onPressed: () => store.toggleStar(article.id),
                ),
                if (hasTruncationMarker(article.plainLower)) ...[
                  if (_fetchingFull)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: RssSpacing.sm),
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else
                    RssIconButton(
                      key: const Key('reader-fetch-full'),
                      icon: Icons.article_outlined,
                      label: '获取全文',
                      size: _toolbarIconSize,
                      minHit: _toolbarHit,
                      density: VisualDensity.standard,
                      onPressed: () => _fetchFull(article.id),
                    ),
                ],
              ],
            ),
          ),
          Expanded(
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) {
                _scheduleCenterSpacer();
                return false;
              },
              child: _maybeScrollbar(
                SingleChildScrollView(
                  controller: _scroll,
                  dragStartBehavior: DragStartBehavior.down,
                  physics: widget.pagerMode
                      ? const _DampedFlingPhysics()
                      : !widget.scrollable
                      ? const NeverScrollableScrollPhysics()
                      : null,
                  padding: EdgeInsets.fromLTRB(
                    sidePad,
                    0,
                    sidePad,
                    RssSpacing.xxl,
                  ),
                  child: SelectionArea(
                    child: _wrapContentGestures(
                      Column(
                        key: _centerBodyKey,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _measure(
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                KeyedSubtree(
                                  key: _titleKey,
                                  child: _titleWidget(
                                    weiboReaderTitle(
                                      article.title,
                                      article.link,
                                    ),
                                    article.link,
                                  ),
                                ),
                                const SizedBox(height: RssSpacing.sm),
                                Row(
                                  children: [
                                    Text(
                                      fullTime(article.publishedAt),
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: t.inkFaint,
                                      ),
                                    ),
                                    if (metaName.isNotEmpty) ...[
                                      Text(
                                        ' · ',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: t.inkFaint,
                                        ),
                                      ),
                                      Flexible(
                                        child: _FeedNameLink(
                                          store: store,
                                          feedId: selected.feed.id,
                                          name: metaName,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: RssSpacing.xl),
                              ],
                            ),
                          ),
                          Listener(
                            onPointerUp: _onPointerUp,
                            child: RawGestureDetector(
                              behavior: HitTestBehavior.translucent,
                              gestures: {
                                TapGestureRecognizer:
                                    GestureRecognizerFactoryWithHandlers<
                                      TapGestureRecognizer
                                    >(
                                      () => TapGestureRecognizer(),
                                      (r) =>
                                          r.onSecondaryTapUp = _onSecondaryTap,
                                    ),
                                _LinkLongPressRecognizer:
                                    GestureRecognizerFactoryWithHandlers<
                                      _LinkLongPressRecognizer
                                    >(
                                      () => _linkLongPress,
                                      (r) =>
                                          r.onLongPressStart = _onLinkLongPress,
                                    ),
                              },
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: _bodyChildrenCached(t, article.id),
                              ),
                            ),
                          ),
                          if (widget.pagerMode)
                            Padding(
                              key: const ValueKey('reader-end-marker'),
                              padding: const EdgeInsets.only(
                                top: RssSpacing.lg,
                              ),
                              child: _measureText(
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: Container(
                                    width: 56,
                                    height: 2,
                                    decoration: BoxDecoration(
                                      color: t.inkFaint,
                                      borderRadius: BorderRadius.circular(1),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (widget.pagerMode && widget.endOfList)
                            Padding(
                              key: const ValueKey('reader-end-of-list'),
                              padding: const EdgeInsets.only(
                                top: RssSpacing.md,
                              ),
                              child: _measureText(
                                Text(
                                  '没有更多文章了',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: t.inkFaint,
                                  ),
                                ),
                              ),
                            ),
                          if (_centerSpacer > 0)
                            SizedBox(
                              key: const ValueKey('reader-center-spacer'),
                              height: _centerSpacer,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _wrapContentGestures(Widget child) =>
      widget.contentGestureWrapper?.call(child) ?? child;

  Widget _maybeScrollbar(Widget child) =>
      widget.pagerMode ? child : Scrollbar(controller: _scroll, child: child);

  List<RssImageRef> _imageRefs(String articleId) {
    final refs = <RssImageRef>[];
    var idx = 0;
    for (final b in _blocks) {
      if (b.kind != BlockKind.image) continue;
      final n = _imageNatural[idx];
      refs.add(
        RssImageRef(
          url: b.imageUrl,
          fullUrl: b.imageFullUrl,
          thumbUrl: b.imageThumbUrl,
          tag: '$articleId:${b.ordinal}',
          aspect: n == null || n.height <= 0 ? null : n.width / n.height,
        ),
      );
      idx++;
    }
    return refs;
  }

  Future<void> _openViewer(String articleId, int index) async {
    final landed = await Navigator.of(context).push<int>(
      MaterialPageRoute(
        builder: (_) => ImageViewerPage(
          images: _imageRefs(articleId),
          initialIndex: index,
          onOpen: (url) => _openLink(url),
          prefetchNext: store.imagePreload || store.imageFullPrefetch,
        ),
      ),
    );
    if (!mounted || landed == null) return;
    _galleryIndex.value = landed;
  }

  List<Widget> _bodyChildrenCached(RssTokens t, String articleId) {
    final cap = MediaQuery.sizeOf(context).height * 0.8;
    final key = (articleId: articleId, query: store.query, cap: cap, tokens: t);
    if (_bodyCache != null && _bodyCacheKey == key) return _bodyCache!;
    _bodyCacheKey = key;
    return _bodyCache = _bodyChildren(t, articleId);
  }

  static bool _isCaptionBlock(RssBlock b) =>
      b.kind == BlockKind.paragraph ||
      b.kind == BlockKind.heading ||
      b.kind == BlockKind.caption;

  bool get _mediaOnlyArticle {
    var media = 0;
    for (final b in _blocks) {
      if (b.kind == BlockKind.image || b.kind == BlockKind.video) {
        media++;
        continue;
      }
      if (b.kind == BlockKind.hr) continue;
      if (b.plainText.trim().isEmpty) continue;
      if (media > 0 || !_isCaptionBlock(b)) return false;
    }
    return media >= 2;
  }

  List<Widget> _mergedMediaChildren(
    RssTokens t,
    String articleId,
    double cap,
    List<RssImageRef> refs,
  ) {
    final images = <int>[];
    final videos = <int>[];
    for (var i = 0; i < _blocks.length; i++) {
      if (_blocks[i].kind == BlockKind.image) images.add(i);
      if (_blocks[i].kind == BlockKind.video) videos.add(i);
    }
    final groups = <({bool image, List<int> at})>[
      if (images.isNotEmpty) (image: true, at: images),
      if (videos.isNotEmpty) (image: false, at: videos),
    ]..sort((a, b) => a.at.first.compareTo(b.at.first));
    final widgets = <Widget>[];
    for (var i = 0; i < _blocks.length; i++) {
      final b = _blocks[i];
      if (b.kind == BlockKind.image || b.kind == BlockKind.video) break;
      if (b.kind == BlockKind.hr || b.plainText.trim().isEmpty) continue;
      widgets.add(_measureText(_blockWidget(t, b, i)));
    }
    for (final g in groups) {
      final first = g.at.first;
      if (g.image) {
        if (g.at.length == 1) {
          widgets.add(
            _measure(
              Padding(
                key: _paragraphKeys[first],
                padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
                child: _ImageBlock(
                  url: _blocks[first].imageUrl,
                  fullUrl: _blocks[first].imageFullUrl,
                  tag: refs[0].tag,
                  capHeight: cap,
                  onLoaded: _onImageLoaded,
                  onOpen: (url) => _openLink(url),
                  onView: () => _openViewer(articleId, 0),
                  onNatural: (s) => _imageNatural[0] = s,
                ),
              ),
            ),
          );
        } else {
          widgets.add(
            _measure(
              Padding(
                key: _paragraphKeys[first],
                padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
                child: _ImageCarousel(
                  key: ValueKey('image-carousel:$articleId:merged'),
                  images: refs,
                  startIndex: 0,
                  galleryIndex: _galleryIndex,
                  capHeight: cap,
                  scrollPaging: !widget.pagerMode,
                  onLoaded: _onImageLoaded,
                  onOpen: (url) => _openLink(url),
                  onView: (g) => _openViewer(articleId, g),
                  onNatural: (i, s) => _imageNatural[i] = s,
                ),
              ),
            ),
          );
        }
        continue;
      }
      if (g.at.length == 1) {
        widgets.add(_measure(_blockWidget(t, _blocks[first], first)));
      } else {
        widgets.add(
          _measure(
            Padding(
              key: _paragraphKeys[first],
              padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
              child: _VideoCarousel(
                key: ValueKey('video-carousel:$articleId:merged'),
                store: store,
                articleId: articleId,
                videos: [for (final k in g.at) _blocks[k].video!],
                capHeight: cap,
                scrollPaging: !widget.pagerMode,
                author: _effectiveItem?.article.author ?? '',
                feedServerId: _effectiveItem?.feed.serverId ?? 0,
              ),
            ),
          ),
        );
      }
    }
    return [for (final w in widgets) RepaintBoundary(child: w)];
  }

  List<Widget> _bodyChildren(RssTokens t, String articleId) {
    final cap = MediaQuery.sizeOf(context).height * 0.8;
    final refs = _imageRefs(articleId);
    if (_mediaOnlyArticle) {
      return _mergedMediaChildren(t, articleId, cap, refs);
    }
    final widgets = <Widget>[];
    var globalImage = 0;
    var i = 0;
    while (i < _blocks.length) {
      final block = _blocks[i];
      if (block.kind == BlockKind.video) {
        var j = i;
        while (j < _blocks.length && _blocks[j].kind == BlockKind.video) {
          j++;
        }
        if (j - i == 1) {
          widgets.add(_measure(_blockWidget(t, block, i)));
        } else {
          widgets.add(
            _measure(
              Padding(
                key: _paragraphKeys[i],
                padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
                child: _VideoCarousel(
                  key: ValueKey('video-carousel:$articleId:${block.ordinal}'),
                  store: store,
                  articleId: articleId,
                  videos: [for (var k = i; k < j; k++) _blocks[k].video!],
                  capHeight: cap,
                  scrollPaging: !widget.pagerMode,
                  author: _effectiveItem?.article.author ?? '',
                  feedServerId: _effectiveItem?.feed.serverId ?? 0,
                ),
              ),
            ),
          );
        }
        i = j;
        continue;
      }
      if (block.kind != BlockKind.image) {
        final w = _blockWidget(t, block, i);
        widgets.add(switch (block.kind) {
          BlockKind.video => _measure(w),
          BlockKind.image => _measure(w),
          _ => _measureText(w),
        });
        i++;
        continue;
      }
      var j = i;
      while (j < _blocks.length && _blocks[j].kind == BlockKind.image) {
        j++;
      }
      final runLen = j - i;
      final startGlobal = globalImage;
      if (runLen == 1) {
        widgets.add(
          _measure(
            Padding(
              key: _paragraphKeys[i],
              padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
              child: _ImageBlock(
                url: block.imageUrl,
                fullUrl: block.imageFullUrl,
                tag: refs[startGlobal].tag,
                capHeight: cap,
                onLoaded: _onImageLoaded,
                onOpen: (url) => _openLink(url),
                onView: () => _openViewer(articleId, startGlobal),
                onNatural: (s) => _imageNatural[startGlobal] = s,
              ),
            ),
          ),
        );
      } else {
        widgets.add(
          _measure(
            Padding(
              key: _paragraphKeys[i],
              padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
              child: _ImageCarousel(
                images: refs.sublist(startGlobal, startGlobal + runLen),
                startIndex: startGlobal,
                galleryIndex: _galleryIndex,
                capHeight: cap,
                scrollPaging: !widget.pagerMode,
                onLoaded: _onImageLoaded,
                onOpen: (url) => _openLink(url),
                onView: (g) => _openViewer(articleId, g),
                onNatural: (i, s) => _imageNatural[startGlobal + i] = s,
              ),
            ),
          ),
        );
      }
      globalImage += runLen;
      i = j;
    }
    return [for (final w in widgets) RepaintBoundary(child: w)];
  }

  static const double _quoteBarWidth = 3;
  static const double _quoteTextIndent =
      RssSpacing.lg + RssSpacing.md + _quoteBarWidth;

  Widget _measure(Widget child) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: double.infinity),
      child: child,
    ),
  );

  Widget _measureText(Widget child) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: double.infinity),
      child: SizedBox(width: double.infinity, child: child),
    ),
  );

  void _onImageLoaded() {
    if (_needAnchor) _scheduleAnchor();
  }

  Widget _blockWidget(RssTokens t, RssBlock block, int index) {
    final key = _paragraphKeys[index];
    final bodySize = t.articleFontSize;
    switch (block.kind) {
      case BlockKind.hr:
        return Padding(
          key: key,
          padding: const EdgeInsets.symmetric(vertical: RssSpacing.lg),
          child: Container(height: 1, color: t.hairline),
        );
      case BlockKind.image:
        return const SizedBox.shrink();
      case BlockKind.video:
        final video = block.video!;
        return Padding(
          key: key,
          padding: const EdgeInsets.symmetric(vertical: RssSpacing.md),
          child: VideoBlock(
            key: ValueKey(
              '${_parsedArticleId ?? ''}/${video.provider.name}/${video.id}',
            ),
            store: store,
            ref: video,
            capHeight: MediaQuery.sizeOf(context).height * 0.8,
            author: _effectiveItem?.article.author ?? '',
            feedServerId: _effectiveItem?.feed.serverId ?? 0,
          ),
        );
      case BlockKind.pre:
        return Padding(
          padding: const EdgeInsets.only(bottom: RssSpacing.lg),
          child: Container(
            key: key,
            padding: const EdgeInsets.all(RssSpacing.md),
            decoration: BoxDecoration(
              color: t.surfaceAlt.withValues(alpha: 0.6),
              borderRadius: RssRadius.field,
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: block.plainText,
                      style: TextStyle(
                        fontFamily: monoFamily,
                        fontFamilyFallback: monoFallback,
                        fontSize: bodySize - 3,
                        height: 1.6,
                        color: t.ink,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      case BlockKind.heading:
        final scales = {1: 1.5, 2: 1.3, 3: 1.15, 4: 1.05, 5: 1.0, 6: 1.0};
        return Padding(
          padding: const EdgeInsets.only(
            top: RssSpacing.md,
            bottom: RssSpacing.md,
          ),
          child: _paragraph(
            t,
            block,
            key,
            TextStyle(
              fontSize: bodySize * (scales[block.level] ?? 1.0),
              height: 1.5,
              fontWeight: FontWeight.w700,
              color: t.ink,
            ),
          ),
        );
      case BlockKind.caption:
        return Padding(
          padding: const EdgeInsets.only(bottom: RssSpacing.md),
          child: _paragraph(
            t,
            block,
            key,
            TextStyle(fontSize: bodySize - 4, height: 1.6, color: t.inkFaint),
          ),
        );
      case BlockKind.listItem:
        return Padding(
          padding: EdgeInsets.only(
            left: block.depth * RssSpacing.xl,
            bottom: RssSpacing.sm,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 28,
                child: Text(
                  block.marker,
                  style: TextStyle(
                    fontSize: bodySize,
                    height: 1.7,
                    color: t.accentText,
                  ),
                ),
              ),
              Expanded(
                child: _paragraph(
                  t,
                  block,
                  key,
                  TextStyle(fontSize: bodySize, height: 1.7, color: t.ink),
                ),
              ),
            ],
          ),
        );
      case BlockKind.quoteAuthor:
        return Padding(
          key: key,
          padding: EdgeInsets.only(
            left: block.depth > 0 ? _quoteTextIndent : 0,
            bottom: RssSpacing.xs,
          ),
          child: Text(
            block.plainText,
            style: TextStyle(
              fontSize: bodySize - 2,
              fontWeight: FontWeight.w600,
              height: 1.6,
              color: t.ink,
            ),
          ),
        );
      case BlockKind.quote:
      case BlockKind.paragraph:
        final quote = block.depth > 0;
        final widget = _paragraph(
          t,
          block,
          key,
          TextStyle(
            fontSize: bodySize,
            height: 1.8,
            color: quote ? t.inkMuted : t.ink,
          ),
        );
        return Padding(
          padding: EdgeInsets.only(
            left: quote ? RssSpacing.lg : 0,
            bottom: RssSpacing.lg,
          ),
          child: quote
              ? Container(
                  padding: const EdgeInsets.only(left: RssSpacing.md),
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(color: t.accent, width: _quoteBarWidth),
                    ),
                  ),
                  child: widget,
                )
              : widget,
        );
    }
  }

  Widget _paragraph(
    RssTokens t,
    RssBlock block,
    GlobalKey key,
    TextStyle base,
  ) {
    final spans = _styledSpans(t, block.spans, base);
    final highlighted = store.query.isEmpty
        ? spans
        : _applyHighlight(spans, store.query, t.searchHit);
    return Text.rich(key: key, TextSpan(children: highlighted));
  }

  List<InlineSpan> _styledSpans(
    RssTokens t,
    List<InlineSpan> spans,
    TextStyle base,
  ) {
    List<InlineSpan> convert(InlineSpan span, TextStyle inherited) {
      if (span is! TextSpan) return [span];
      final merged = inherited.merge(span.style);
      final isLink = span is RssLinkSpan;
      final isCode = span is RssCodeSpan;
      var style = merged;
      if (isLink) {
        style = merged.copyWith(
          color: t.accentText,
          decoration: TextDecoration.underline,
          decorationColor: t.accentText,
        );
      } else if (isCode) {
        style = merged.copyWith(
          fontFamily: monoFamily,
          fontFamilyFallback: monoFallback,
          fontSize: (merged.fontSize ?? base.fontSize ?? 16) - 2,
          backgroundColor: t.surfaceAlt.withValues(alpha: 0.6),
        );
      }
      final children = span.children;
      if (children != null && children.isNotEmpty) {
        return [for (final child in children) ...convert(child, style)];
      }
      if (isLink) {
        return [
          RssLinkSpan(
            href: span.href,
            holder: _holder,
            style: style,
            text: span.text,
          ),
        ];
      }
      if (isCode) {
        return [RssCodeSpan(text: span.text, style: style)];
      }
      return [TextSpan(text: span.text, style: style)];
    }

    final result = <InlineSpan>[];
    for (final span in spans) {
      result.addAll(convert(span, base));
    }
    return result;
  }

  List<InlineSpan> _applyHighlight(
    List<InlineSpan> spans,
    String queryLower,
    Color hitColor,
  ) {
    final result = <InlineSpan>[];
    for (final span in spans) {
      if (span is! TextSpan || span.text == null) {
        result.add(span);
        continue;
      }
      final text = span.text!;
      final lower = text.toLowerCase();
      var start = 0;
      while (true) {
        final idx = lower.indexOf(queryLower, start);
        if (idx < 0) {
          if (start < text.length) {
            result.add(_cloneWithText(span, text.substring(start), null));
          }
          break;
        }
        if (idx > start) {
          result.add(_cloneWithText(span, text.substring(start, idx), null));
        }
        result.add(
          _cloneWithText(
            span,
            text.substring(idx, idx + queryLower.length),
            hitColor,
          ),
        );
        start = idx + queryLower.length;
      }
    }
    return result;
  }

  InlineSpan _cloneWithText(TextSpan span, String text, Color? highlight) {
    final style = highlight == null
        ? span.style
        : (span.style ?? const TextStyle()).copyWith(
            backgroundColor: highlight,
          );
    if (span is RssLinkSpan) {
      return RssLinkSpan(
        href: span.href,
        holder: _holder,
        style: style,
        text: text,
      );
    }
    if (span is RssCodeSpan) {
      return RssCodeSpan(text: text, style: style);
    }
    return TextSpan(text: text, style: style);
  }
}

class _ImageBlock extends StatefulWidget {
  final String url;
  final String fullUrl;
  final String tag;
  final double capHeight;
  final VoidCallback onLoaded;
  final void Function(String url) onOpen;
  final VoidCallback onView;
  final void Function(Size natural)? onNatural;
  const _ImageBlock({
    required this.url,
    required this.fullUrl,
    required this.tag,
    required this.capHeight,
    required this.onLoaded,
    required this.onOpen,
    required this.onView,
    this.onNatural,
  });

  @override
  State<_ImageBlock> createState() => _ImageBlockState();
}

class _ImageBlockState extends State<_ImageBlock> {
  Size? _natural;
  late String _activeUrl = widget.url;

  @override
  void didUpdateWidget(_ImageBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _natural = null;
      _activeUrl = widget.url;
    }
  }

  String _menuUrl() {
    final resolved = resolveImageTierUrl(widget.fullUrl, RssImageTier.full);
    if (_activeUrl == resolveImageTierUrl(widget.url, RssImageTier.display)) {
      return resolved;
    }
    return minifluxProxyOriginUrl(resolved) ?? resolved;
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final natural = _natural;
        var targetW = natural == null
            ? width
            : (natural.width < width ? natural.width : width);
        var boxH = natural == null
            ? 120.0
            : targetW * natural.height / natural.width;
        if (natural != null && boxH > widget.capHeight) {
          targetW = widget.capHeight * natural.width / natural.height;
          boxH = widget.capHeight;
        }
        final image = SizedBox(
          width: targetW,
          height: boxH,
          child: RssFallbackImage(
            url: widget.url,
            tier: RssImageTier.display,
            cacheWidth: (width * MediaQuery.devicePixelRatioOf(context)).ceil(),
            width: targetW,
            height: boxH,
            fit: BoxFit.contain,
            onNatural: (s) {
              if (!mounted) return;
              widget.onNatural?.call(s);
              if (_natural == null ||
                  _natural!.width != s.width ||
                  _natural!.height != s.height) {
                setState(() => _natural = s);
              }
            },
            onUrlChanged: (u) => _activeUrl = u,
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (frame != null) {
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => widget.onLoaded(),
                );
              }
              return child;
            },
            loadingBuilder: (context, child, progress) {
              if (progress == null) return child;
              return Container(
                height: 120,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: t.surfaceAlt,
                  borderRadius: RssRadius.field,
                ),
                child: const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              );
            },
            errorBuilder: (context, error, stack) => imageErrorBadge(context),
          ),
        );
        return MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (isLinkOpenModifier) {
                widget.onOpen(_menuUrl());
                return;
              }
              widget.onView();
            },
            onLongPressStart: (d) => showImageMenu(
              context,
              d.globalPosition,
              _menuUrl(),
              onOpen: widget.onOpen,
            ),
            onSecondaryTapUp: (d) => showImageMenu(
              context,
              d.globalPosition,
              _menuUrl(),
              onOpen: widget.onOpen,
            ),
            child: Center(child: Hero(tag: widget.tag, child: image)),
          ),
        );
      },
    );
  }
}

class _MediaHorizontalFlipRecognizer extends ReaderHorizontalFlipRecognizer {
  _MediaHorizontalFlipRecognizer({
    required this.overMedia,
    super.supportedDevices,
  });

  final bool Function(Offset globalPosition) overMedia;
  double _panDx = 0;
  double _panDy = 0;
  PointerPanZoomStartEvent? _panStart;
  int? _panPointer;

  @override
  bool isPointerAllowed(PointerEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      return super.isPointerAllowed(event);
    }
    return overMedia(event.position) && super.isPointerAllowed(event);
  }

  @override
  bool isPointerPanZoomAllowed(PointerPanZoomStartEvent event) {
    return overMedia(event.position) && super.isPointerPanZoomAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _panPointer = null;
    super.addAllowedPointer(event);
  }

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    _panDx = 0;
    _panDy = 0;
    _panStart = event;
    _panPointer = event.pointer;
    super.addAllowedPointerPanZoom(event);
  }

  @override
  void acceptGesture(int pointer) {
    final start = _panStart;
    if (pointer == _panPointer && start != null) {
      markReaderPointerConsumed(start);
    }
    super.acceptGesture(pointer);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerPanZoomUpdateEvent) {
      _panDx += event.panDelta.dx.abs();
      _panDy += event.panDelta.dy.abs();
      if (_panDy >
          _panDx + computeHitSlop(event.kind, gestureSettings)) {
        resolve(GestureDisposition.rejected);
        return;
      }
    }
    super.handleEvent(event);
  }
}

class _MediaVerticalDragRecognizer extends VerticalDragGestureRecognizer {
  _MediaVerticalDragRecognizer({
    required this.overMedia,
    required this.index,
    required this.count,
    super.supportedDevices,
  });

  final bool Function(Offset globalPosition) overMedia;
  final int Function() index;
  final int Function() count;
  int _startIndex = 0;
  double _dy = 0;
  PointerPanZoomStartEvent? _panStart;
  int? _panPointer;

  @override
  bool isPointerAllowed(PointerEvent event) {
    return overMedia(event.position) && super.isPointerAllowed(event);
  }

  @override
  bool isPointerPanZoomAllowed(PointerPanZoomStartEvent event) {
    return overMedia(event.position) && super.isPointerPanZoomAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _panPointer = null;
    _beginGesture();
    super.addAllowedPointer(event);
  }

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    _beginGesture();
    _panStart = event;
    _panPointer = event.pointer;
    super.addAllowedPointerPanZoom(event);
  }

  @override
  void acceptGesture(int pointer) {
    final start = _panStart;
    if (pointer == _panPointer && start != null) {
      markReaderPointerConsumed(start);
    }
    super.acceptGesture(pointer);
  }

  void _beginGesture() {
    _dy = 0;
    _startIndex = index();
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) _dy += event.delta.dy;
    if (event is PointerPanZoomUpdateEvent) _dy += event.panDelta.dy;
    final outward =
        (_dy < 0 && _startIndex >= count() - 1) ||
        (_dy > 0 && _startIndex <= 0);
    if (outward) {
      resolve(GestureDisposition.rejected);
      return;
    }
    super.handleEvent(event);
  }
}

class _ImageCarousel extends StatefulWidget {
  final List<RssImageRef> images;
  final int startIndex;
  final ValueNotifier<int> galleryIndex;
  final double capHeight;
  final VoidCallback onLoaded;
  final void Function(String url) onOpen;
  final void Function(int globalIndex) onView;
  final void Function(int localIndex, Size natural)? onNatural;
  final bool scrollPaging;
  const _ImageCarousel({
    super.key,
    required this.images,
    required this.startIndex,
    required this.galleryIndex,
    required this.capHeight,
    required this.onLoaded,
    required this.onOpen,
    required this.onView,
    this.onNatural,
    this.scrollPaging = false,
  });

  @override
  State<_ImageCarousel> createState() => _ImageCarouselState();
}

class _CarouselPhysics extends PageScrollPhysics {
  const _CarouselPhysics({super.parent});

  @override
  _CarouselPhysics applyTo(ScrollPhysics? ancestor) =>
      _CarouselPhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => false;
}

class _ImageCarouselState extends State<_ImageCarousel> {
  static const int _wheelBurstGapMs = 150;
  static const double _panPagePx = 120;

  final GlobalKey _bandKey = GlobalKey();
  final PageController _page = PageController();
  final Map<int, Size> _natural = {};
  int _index = 0;
  bool _hover = false;
  DateTime? _lastWheelTs;
  bool _wheelFlipped = false;
  double _panAccum = 0;
  int _panSign = 0;
  ReaderBoundaryHost? _boundaryHost;
  DragStartDetails? _hStart;
  Drag? _hDrag;
  int _hStartIndex = 0;
  bool _hDecided = false;
  bool _hHandoff = false;

  @override
  void initState() {
    super.initState();
    widget.galleryIndex.addListener(_onGalleryIndex);
  }

  @override
  void didUpdateWidget(_ImageCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.galleryIndex != widget.galleryIndex) {
      oldWidget.galleryIndex.removeListener(_onGalleryIndex);
      widget.galleryIndex.addListener(_onGalleryIndex);
    }
  }

  void _onGalleryIndex() {
    final local = widget.galleryIndex.value - widget.startIndex;
    if (local < 0 || local >= widget.images.length) return;
    if (local == _index || !_page.hasClients) return;
    _page.jumpToPage(local);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _boundaryHost = ReaderBoundaryScope.of(context);
  }

  @override
  void dispose() {
    widget.galleryIndex.removeListener(_onGalleryIndex);
    _hDrag?.cancel();
    _page.dispose();
    super.dispose();
  }

  void _onHorizontalStart(DragStartDetails details) {
    _hStart = details;
    _hDecided = false;
    _hHandoff = false;
    _hStartIndex = _index;
  }

  void _onHorizontalUpdate(DragUpdateDetails details) {
    final dx = details.delta.dx;
    if (dx == 0 || !_page.hasClients) return;
    if (!_hDecided) {
      _hDecided = true;
      final position = _page.position;
      final atLeft = _hStartIndex == 0;
      final atRight = _hStartIndex == widget.images.length - 1;
      final outward = (dx > 0 && atLeft) || (dx < 0 && atRight);
      final host = _boundaryHost;
      _hHandoff = outward && host != null;
      if (host != null && _hHandoff) {
        host.boundaryStart(_hStart!);
      } else {
        _hDrag = position.drag(_hStart!, () => _hDrag = null);
      }
    }
    if (_hHandoff) {
      _boundaryHost?.boundaryUpdate(details);
      return;
    }
    _hDrag?.update(
      DragUpdateDetails(
        delta: Offset(dx, 0),
        primaryDelta: dx,
        globalPosition: details.globalPosition,
        localPosition: details.localPosition,
        sourceTimeStamp: details.sourceTimeStamp,
      ),
    );
  }

  void _onHorizontalEnd(DragEndDetails details) {
    if (_hHandoff) {
      _boundaryHost?.boundaryEnd(details);
    } else {
      _hDrag?.end(details);
      _hDrag = null;
    }
    _hDecided = false;
    _hHandoff = false;
  }

  void _onHorizontalCancel() {
    if (_hHandoff) {
      _boundaryHost?.boundaryCancel();
    } else {
      _hDrag?.cancel();
      _hDrag = null;
    }
    _hDecided = false;
    _hHandoff = false;
  }

  void _go(int delta) {
    final target = _index + delta;
    if (target < 0 || target >= widget.images.length) return;
    _page.animateToPage(
      target,
      duration: RssMotion.base,
      curve: RssMotion.curve,
    );
  }

  Rect? _mediaRect() {
    final box = _bandKey.currentContext?.findRenderObject() as RenderBox?;
    final n = _natural[_index];
    if (box == null || !box.hasSize || n == null) return null;
    final size = box.size;
    final aspect = n.width / n.height;
    var w = math.min(n.width.toDouble(), size.width);
    if (w / aspect > widget.capHeight) w = widget.capHeight * aspect;
    final h = w / aspect;
    return Rect.fromLTWH(
        (size.width - w) / 2, (size.height - h) / 2, w, h);
  }

  bool _overMedia(Offset local) {
    final rect = _mediaRect();
    return rect == null || rect.contains(local);
  }

  bool _overMediaGlobal(Offset global) {
    final box = _bandKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return true;
    return _overMedia(box.globalToLocal(global));
  }

  void _onWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (!_overMedia(event.localPosition)) return;
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    final double delta;
    if (widget.scrollPaging) {
      delta = dy.abs() >= dx.abs() ? dy : dx;
    } else {
      if (dx == 0 || dx.abs() <= dy.abs()) return;
      delta = dx;
    }
    if (delta == 0) return;
    final next = delta > 0;
    final target = _index + (next ? 1 : -1);
    final outward = target < 0 || target >= widget.images.length;
    if (outward) return;
    markReaderPointerConsumed(event);
    final now = clock.now();
    final newBurst =
        _lastWheelTs == null ||
        now.difference(_lastWheelTs!) >
            const Duration(milliseconds: _wheelBurstGapMs);
    _lastWheelTs = now;
    if (newBurst) {
      _wheelFlipped = false;
    }
    if (_wheelFlipped) {
      GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
      return;
    }
    _wheelFlipped = true;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => _go(next ? 1 : -1),
    );
  }

  void _onPanStart(DragStartDetails details) {
    _panAccum = 0;
    _panSign = 0;
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final dy = details.primaryDelta ?? details.delta.dy;
    if (dy == 0) return;
    final sign = dy < 0 ? 1 : -1;
    if (sign != _panSign) {
      _panSign = sign;
      _panAccum = 0;
    }
    _panAccum += dy.abs();
    while (_panAccum >= _panPagePx) {
      final target = _index + sign;
      if (target < 0 || target >= widget.images.length) {
        _panAccum = 0;
        return;
      }
      _panAccum -= _panPagePx;
      _go(sign);
    }
  }

  void _onPanEnd(DragEndDetails details) {
    _panAccum = 0;
    _panSign = 0;
  }

  void _onPanCancel() {
    _panAccum = 0;
    _panSign = 0;
  }

  double _displayHeight(int i, double width) {
    final n = _natural[i];
    if (n == null) return 120;
    final targetW = n.width < width ? n.width : width;
    final h = targetW * n.height / n.width;
    return h > widget.capHeight ? widget.capHeight : h;
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final bandH = widget.capHeight;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MouseRegion(
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: SizedBox(
                key: _bandKey,
                height: bandH,
                child: Listener(
                  onPointerSignal: _onWheel,
                  child: RawGestureDetector(
                    gestures: {
                      _MediaHorizontalFlipRecognizer:
                          GestureRecognizerFactoryWithHandlers<
                            _MediaHorizontalFlipRecognizer
                          >(
                            () => _MediaHorizontalFlipRecognizer(
                              overMedia: _overMediaGlobal,
                              supportedDevices: const {
                                PointerDeviceKind.touch,
                                PointerDeviceKind.trackpad,
                              },
                            ),
                            (r) => r
                              ..dragStartBehavior = DragStartBehavior.down
                              ..onStart = _onHorizontalStart
                              ..onUpdate = _onHorizontalUpdate
                              ..onEnd = _onHorizontalEnd
                              ..onCancel = _onHorizontalCancel,
                          ),
                      if (widget.scrollPaging)
                        _MediaVerticalDragRecognizer:
                            GestureRecognizerFactoryWithHandlers<
                              _MediaVerticalDragRecognizer
                            >(
                              () => _MediaVerticalDragRecognizer(
                                overMedia: _overMediaGlobal,
                                index: () => _index,
                                count: () => widget.images.length,
                                supportedDevices: const {
                                  PointerDeviceKind.trackpad,
                                },
                              ),
                              (r) => r
                                ..dragStartBehavior = DragStartBehavior.down
                                ..onStart = _onPanStart
                                ..onUpdate = _onPanUpdate
                                ..onEnd = _onPanEnd
                                ..onCancel = _onPanCancel,
                            ),
                    },
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: PageView.builder(
                            controller: _page,
                            physics: const _CarouselPhysics(),
                            allowImplicitScrolling: true,
                            scrollCacheExtent: const ScrollCacheExtent.pixels(
                              1000000,
                            ),
                            itemCount: widget.images.length,
                            onPageChanged: (i) {
                              setState(() => _index = i);
                            },
                            itemBuilder: (context, i) {
                              final ref = widget.images[i];
                              final n = _natural[i];
                              var targetW = n == null
                                  ? width
                                  : (n.width < width ? n.width : width);
                              final h = _displayHeight(i, width);
                              if (n != null &&
                                  targetW * n.height / n.width >
                                      widget.capHeight) {
                                targetW =
                                    widget.capHeight * n.width / n.height;
                              }
                              return MouseRegion(
                                cursor: SystemMouseCursors.click,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () {
                                    if (isLinkOpenModifier) {
                                      widget.onOpen(
                                        resolveImageTierUrl(
                                          ref.fullUrl,
                                          RssImageTier.full,
                                        ),
                                      );
                                      return;
                                    }
                                    widget.onView(widget.startIndex + i);
                                  },
                                  onLongPressStart: (d) => showImageMenu(
                                    context,
                                    d.globalPosition,
                                    resolveImageTierUrl(
                                      ref.fullUrl,
                                      RssImageTier.full,
                                    ),
                                    onOpen: widget.onOpen,
                                  ),
                                  onSecondaryTapUp: (d) => showImageMenu(
                                    context,
                                    d.globalPosition,
                                    resolveImageTierUrl(
                                      ref.fullUrl,
                                      RssImageTier.full,
                                    ),
                                    onOpen: widget.onOpen,
                                  ),
                                  child: Center(
                                    child: Hero(
                                      tag: ref.tag,
                                      child: SizedBox(
                                        width: targetW,
                                        height: h,
                                        child: RssFallbackImage(
                                          url: ref.url,
                                          tier: RssImageTier.display,
                                          cacheWidth:
                                              (width *
                                                      MediaQuery.devicePixelRatioOf(
                                                        context,
                                                      ))
                                                  .ceil(),
                                          width: targetW,
                                          height: h,
                                          fit: BoxFit.contain,
                                          onNatural: (s) {
                                            if (!mounted) return;
                                            widget.onNatural?.call(i, s);
                                            final old = _natural[i];
                                            if (old == null ||
                                                old.width != s.width ||
                                                old.height != s.height) {
                                              setState(() => _natural[i] = s);
                                            }
                                          },
                                          frameBuilder:
                                              (context, child, frame, sync) {
                                                if (frame != null) {
                                                  WidgetsBinding.instance
                                                      .addPostFrameCallback(
                                                        (_) => widget.onLoaded(),
                                                      );
                                                }
                                                return child;
                                              },
                                          loadingBuilder:
                                              (context, child, progress) {
                                                if (progress == null) {
                                                  return child;
                                                }
                                                return Container(
                                                  height: 120,
                                                  alignment: Alignment.center,
                                                  decoration: BoxDecoration(
                                                    color: t.surfaceAlt,
                                                    borderRadius: RssRadius.field,
                                                  ),
                                                  child: const SizedBox(
                                                    width: 20,
                                                    height: 20,
                                                    child:
                                                        CircularProgressIndicator(
                                                          strokeWidth: 2,
                                                        ),
                                                  ),
                                                );
                                              },
                                          errorBuilder: (context, error, stack) =>
                                              imageErrorBadge(context),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                        Positioned(
                          top: RssSpacing.sm,
                          right: RssSpacing.sm,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: RssSpacing.sm,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.55),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '${_index + 1}/${widget.images.length}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ),
                        if (_hover && widget.images.length > 1) ...[
                          Positioned(
                            left: RssSpacing.sm,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: _carouselArrow(
                                icon: Icons.chevron_left,
                                enabled: _index > 0,
                                onTap: () => _go(-1),
                              ),
                            ),
                          ),
                          Positioned(
                            right: RssSpacing.sm,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: _carouselArrow(
                                icon: Icons.chevron_right,
                                enabled: _index < widget.images.length - 1,
                                onTap: () => _go(1),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: RssSpacing.sm),
            RssImageThumbStrip(
              images: widget.images,
              activeIndex: _index,
              onTap: (i) => _page.animateToPage(
                i,
                duration: RssMotion.base,
                curve: RssMotion.curve,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _carouselArrow({
    required IconData icon,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: SizedBox(
          width: 60,
          height: 60,
          child: Center(
            child: Opacity(
              opacity: enabled ? 1 : 0.35,
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: Colors.white, size: 30),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _VideoCarousel extends StatefulWidget {
  final AppStore store;
  final String articleId;
  final List<RssVideoRef> videos;
  final double capHeight;
  final String author;
  final int feedServerId;
  final bool scrollPaging;
  const _VideoCarousel({
    super.key,
    required this.store,
    required this.articleId,
    required this.videos,
    required this.capHeight,
    this.author = '',
    this.feedServerId = 0,
    this.scrollPaging = false,
  });

  @override
  State<_VideoCarousel> createState() => _VideoCarouselState();
}

class _VideoCarouselState extends State<_VideoCarousel> {
  static const int _wheelBurstGapMs = 150;
  static const double _panPagePx = 120;

  final GlobalKey _bandKey = GlobalKey();
  final PageController _page = PageController();
  final Map<int, Size> _natural = {};
  final List<ValueNotifier<int>> _playSignals = [];
  int? _pendingPlay;
  int _index = 0;
  bool _hover = false;
  DateTime? _lastWheelTs;
  bool _wheelFlipped = false;
  double _panAccum = 0;
  int _panSign = 0;
  ReaderBoundaryHost? _boundaryHost;
  DragStartDetails? _hStart;
  Drag? _hDrag;
  int _hStartIndex = 0;
  bool _hDecided = false;
  bool _hHandoff = false;

  @override
  void initState() {
    super.initState();
    _syncPlaySignals();
  }

  @override
  void didUpdateWidget(_VideoCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPlaySignals();
  }

  void _syncPlaySignals() {
    while (_playSignals.length < widget.videos.length) {
      _playSignals.add(ValueNotifier(0));
    }
    while (_playSignals.length > widget.videos.length) {
      _playSignals.removeLast().dispose();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _boundaryHost = ReaderBoundaryScope.of(context);
  }

  @override
  void dispose() {
    _hDrag?.cancel();
    _page.dispose();
    for (final s in _playSignals) {
      s.dispose();
    }
    super.dispose();
  }

  void _onVideoEnded(int i) {
    if (!mounted || i != _index) return;
    if (i >= widget.videos.length - 1) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    if (!_page.hasClients) return;
    _pendingPlay = i + 1;
    _go(1);
  }

  void _onPageChanged(int i) {
    setState(() => _index = i);
    final pending = _pendingPlay;
    if (pending == null) return;
    _pendingPlay = null;
    if (pending != i) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && i == _index && i < _playSignals.length) {
        _playSignals[i].value++;
      }
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _onHorizontalStart(DragStartDetails details) {
    _hStart = details;
    _hDecided = false;
    _hHandoff = false;
    _hStartIndex = _index;
  }

  void _onHorizontalUpdate(DragUpdateDetails details) {
    final dx = details.delta.dx;
    if (dx == 0 || !_page.hasClients) return;
    if (!_hDecided) {
      _hDecided = true;
      final position = _page.position;
      final atLeft = _hStartIndex == 0;
      final atRight = _hStartIndex == widget.videos.length - 1;
      final outward = (dx > 0 && atLeft) || (dx < 0 && atRight);
      final host = _boundaryHost;
      _hHandoff = outward && host != null;
      if (host != null && _hHandoff) {
        host.boundaryStart(_hStart!);
      } else {
        _hDrag = position.drag(_hStart!, () => _hDrag = null);
      }
    }
    if (_hHandoff) {
      _boundaryHost?.boundaryUpdate(details);
      return;
    }
    _hDrag?.update(
      DragUpdateDetails(
        delta: Offset(dx, 0),
        primaryDelta: dx,
        globalPosition: details.globalPosition,
        localPosition: details.localPosition,
        sourceTimeStamp: details.sourceTimeStamp,
      ),
    );
  }

  void _onHorizontalEnd(DragEndDetails details) {
    if (_hHandoff) {
      _boundaryHost?.boundaryEnd(details);
    } else {
      _hDrag?.end(details);
      _hDrag = null;
    }
    _hDecided = false;
    _hHandoff = false;
  }

  void _onHorizontalCancel() {
    if (_hHandoff) {
      _boundaryHost?.boundaryCancel();
    } else {
      _hDrag?.cancel();
      _hDrag = null;
    }
    _hDecided = false;
    _hHandoff = false;
  }

  void _go(int delta) {
    final target = _index + delta;
    if (target < 0 || target >= widget.videos.length) return;
    _page.animateToPage(
      target,
      duration: RssMotion.base,
      curve: RssMotion.curve,
    );
  }

  Rect? _mediaRect() {
    final box = _bandKey.currentContext?.findRenderObject() as RenderBox?;
    final n = _natural[_index];
    if (box == null || !box.hasSize || n == null) return null;
    if (n.width <= 0 || n.height <= 0) return null;
    final aspect = n.width / n.height;
    final size = box.size;
    final w = math.min(widget.capHeight * aspect, size.width);
    final h = w / aspect;
    return Rect.fromLTWH(
        (size.width - w) / 2, (size.height - h) / 2, w, h);
  }

  bool _overMedia(Offset local) {
    final rect = _mediaRect();
    return rect == null || rect.contains(local);
  }

  bool _overMediaGlobal(Offset global) {
    final box = _bandKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return true;
    return _overMedia(box.globalToLocal(global));
  }

  void _onWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (!_overMedia(event.localPosition)) return;
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    final double delta;
    if (widget.scrollPaging) {
      delta = dy.abs() >= dx.abs() ? dy : dx;
    } else {
      if (dx == 0 || dx.abs() <= dy.abs()) return;
      delta = dx;
    }
    if (delta == 0) return;
    final next = delta > 0;
    final target = _index + (next ? 1 : -1);
    final outward = target < 0 || target >= widget.videos.length;
    if (outward) return;
    markReaderPointerConsumed(event);
    final now = clock.now();
    final newBurst =
        _lastWheelTs == null ||
        now.difference(_lastWheelTs!) >
            const Duration(milliseconds: _wheelBurstGapMs);
    _lastWheelTs = now;
    if (newBurst) {
      _wheelFlipped = false;
    }
    if (_wheelFlipped) {
      GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
      return;
    }
    _wheelFlipped = true;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => _go(next ? 1 : -1),
    );
  }

  void _onPanStart(DragStartDetails details) {
    _panAccum = 0;
    _panSign = 0;
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final dy = details.primaryDelta ?? details.delta.dy;
    if (dy == 0) return;
    final sign = dy < 0 ? 1 : -1;
    if (sign != _panSign) {
      _panSign = sign;
      _panAccum = 0;
    }
    _panAccum += dy.abs();
    while (_panAccum >= _panPagePx) {
      final target = _index + sign;
      if (target < 0 || target >= widget.videos.length) {
        _panAccum = 0;
        return;
      }
      _panAccum -= _panPagePx;
      _go(sign);
    }
  }

  void _onPanEnd(DragEndDetails details) {
    _panAccum = 0;
    _panSign = 0;
  }

  void _onPanCancel() {
    _panAccum = 0;
    _panSign = 0;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MouseRegion(
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: SizedBox(
                key: const ValueKey('video-carousel-band'),
                height: widget.capHeight,
                child: Listener(
                  key: _bandKey,
                  onPointerSignal: _onWheel,
                  child: RawGestureDetector(
                    gestures: {
                      _MediaHorizontalFlipRecognizer:
                          GestureRecognizerFactoryWithHandlers<
                            _MediaHorizontalFlipRecognizer
                          >(
                            () => _MediaHorizontalFlipRecognizer(
                              overMedia: _overMediaGlobal,
                              supportedDevices: const {
                                PointerDeviceKind.touch,
                                PointerDeviceKind.trackpad,
                              },
                            ),
                            (r) => r
                              ..dragStartBehavior = DragStartBehavior.down
                              ..onStart = _onHorizontalStart
                              ..onUpdate = _onHorizontalUpdate
                              ..onEnd = _onHorizontalEnd
                              ..onCancel = _onHorizontalCancel,
                          ),
                      if (widget.scrollPaging)
                        _MediaVerticalDragRecognizer:
                            GestureRecognizerFactoryWithHandlers<
                              _MediaVerticalDragRecognizer
                            >(
                              () => _MediaVerticalDragRecognizer(
                                overMedia: _overMediaGlobal,
                                index: () => _index,
                                count: () => widget.videos.length,
                                supportedDevices: const {
                                  PointerDeviceKind.trackpad,
                                },
                              ),
                              (r) => r
                                ..dragStartBehavior = DragStartBehavior.down
                                ..onStart = _onPanStart
                                ..onUpdate = _onPanUpdate
                                ..onEnd = _onPanEnd
                                ..onCancel = _onPanCancel,
                            ),
                    },
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: PageView.builder(
                            controller: _page,
                            physics: const _CarouselPhysics(),
                            allowImplicitScrolling: true,
                            scrollCacheExtent: const ScrollCacheExtent.pixels(
                              1000000,
                            ),
                            itemCount: widget.videos.length,
                            onPageChanged: _onPageChanged,
                            itemBuilder: (context, i) {
                              final video = widget.videos[i];
                              return Center(
                                child: VideoBlock(
                                  key: ValueKey(
                                    '${widget.articleId}/${video.provider.name}'
                                    '/${video.id}/${video.streamUrl}',
                                  ),
                                  store: widget.store,
                                  ref: video,
                                  capHeight: widget.capHeight,
                                  active: i == _index,
                                  resizable: false,
                                  author: widget.author,
                                  feedServerId: widget.feedServerId,
                                  carouselLinked: true,
                                  preloadHint:
                                      i == _index - 1 || i == _index + 1,
                                  onEnded: () => _onVideoEnded(i),
                                  playSignal: _playSignals[i],
                                  onNatural: (s) {
                                    final old = _natural[i];
                                    if (old == null ||
                                        old.width != s.width ||
                                        old.height != s.height) {
                                      setState(() => _natural[i] = s);
                                    }
                                  },
                                ),
                              );
                            },
                          ),
                        ),
                        Positioned(
                          top: RssSpacing.sm,
                          left: RssSpacing.sm,
                          child: IgnorePointer(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: RssSpacing.sm,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.55),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${_index + 1}/${widget.videos.length}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_hover && widget.videos.length > 1) ...[
                          Positioned(
                            left: RssSpacing.sm,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: _carouselArrow(
                                icon: Icons.chevron_left,
                                enabled: _index > 0,
                                onTap: () => _go(-1),
                              ),
                            ),
                          ),
                          Positioned(
                            right: RssSpacing.sm,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: _carouselArrow(
                                icon: Icons.chevron_right,
                                enabled: _index < widget.videos.length - 1,
                                onTap: () => _go(1),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: RssSpacing.sm),
            _VideoThumbStrip(
              videos: widget.videos,
              activeIndex: _index,
              onTap: (i) => _page.animateToPage(
                i,
                duration: RssMotion.base,
                curve: RssMotion.curve,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _carouselArrow({
    required IconData icon,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: SizedBox(
          width: 60,
          height: 60,
          child: Center(
            child: Opacity(
              opacity: enabled ? 1 : 0.35,
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: Colors.white, size: 30),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _VideoThumbStrip extends StatefulWidget {
  final List<RssVideoRef> videos;
  final int activeIndex;
  final void Function(int index) onTap;
  const _VideoThumbStrip({
    required this.videos,
    required this.activeIndex,
    required this.onTap,
  });

  @override
  State<_VideoThumbStrip> createState() => _VideoThumbStripState();
}

class _VideoThumbStripState extends State<_VideoThumbStrip> {
  static const double _thumb = 56;
  static const double _step = _thumb + RssSpacing.sm;
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _follow(false));
  }

  @override
  void didUpdateWidget(_VideoThumbStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeIndex != widget.activeIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _follow(true));
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _follow(bool animate) {
    if (!mounted || !_scroll.hasClients) return;
    final pos = _scroll.position;
    final center = widget.activeIndex * _step + _thumb / 2;
    final target = (center - pos.viewportDimension / 2).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (target == pos.pixels) return;
    if (animate) {
      _scroll.animateTo(
        target,
        duration: RssMotion.base,
        curve: RssMotion.curve,
      );
    } else {
      _scroll.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return SizedBox(
      height: _thumb,
      child: ListView.separated(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        itemCount: widget.videos.length,
        separatorBuilder: (_, _) => const SizedBox(width: RssSpacing.sm),
        itemBuilder: (context, i) {
          final active = i == widget.activeIndex;
          final poster = widget.videos[i].posterUrl;
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.onTap(i),
              child: Container(
                width: _thumb,
                height: _thumb,
                decoration: BoxDecoration(
                  borderRadius: RssRadius.field,
                  border: Border.all(
                    color: active ? t.accent : t.hairline,
                    width: active ? 2 : 1,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(RssRadius.sm - 2),
                  child: poster.isEmpty
                      ? ColoredBox(
                          color: t.surfaceAlt,
                          child: Icon(
                            Icons.play_arrow,
                            size: 24,
                            color: t.inkFaint,
                          ),
                        )
                      : RssFallbackImage(
                          url: poster,
                          tier: RssImageTier.thumb,
                          width: _thumb,
                          height: _thumb,
                          fit: BoxFit.cover,
                        ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _FeedChip extends StatefulWidget {
  final Feed feed;
  final String title;
  final VoidCallback onTap;
  const _FeedChip({
    required this.feed,
    required this.title,
    required this.onTap,
  });

  @override
  State<_FeedChip> createState() => _FeedChipState();
}

class _FeedChipState extends State<_FeedChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return MouseRegion(
      key: const ValueKey('reader-feed-chip'),
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Row(
          children: [
            FeedAvatar(feed: widget.feed, title: widget.title, size: 22),
            const SizedBox(width: RssSpacing.sm),
            Expanded(
              child: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: _hover ? t.accentText : t.inkMuted,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FeedNameLink extends StatefulWidget {
  final AppStore store;
  final String feedId;
  final String name;
  const _FeedNameLink({
    required this.store,
    required this.feedId,
    required this.name,
  });

  @override
  State<_FeedNameLink> createState() => _FeedNameLinkState();
}

class _FeedNameLinkState extends State<_FeedNameLink> {
  bool _hover = false;

  Future<void> _open() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            FeedManagePage(store: widget.store, focusFeedId: widget.feedId),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return MouseRegion(
      key: const ValueKey('reader-feed-name'),
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _open,
        child: Text(
          widget.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            color: _hover ? t.accentText : t.inkFaint,
          ),
        ),
      ),
    );
  }
}
