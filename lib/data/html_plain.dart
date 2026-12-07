import 'package:html/parser.dart' as html_parser;
import 'package:html/dom.dart' as dom;

const _blockTags = {
  'p', 'div', 'section', 'article', 'header', 'footer', 'main', 'aside',
  'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
  'ul', 'ol', 'li', 'blockquote', 'pre', 'table', 'tr', 'figure',
  'figcaption', 'hr', 'br', 'dl', 'dt', 'dd',
};
const _skipTags = {'script', 'style', 'noscript', 'template', 'iframe'};

String htmlToPlain(String html) {
  if (html.trim().isEmpty) return '';
  final fragment = html_parser.parseFragment(html);
  final buffer = StringBuffer();
  void walk(dom.Node node) {
    if (node is dom.Text) {
      buffer.write(node.text);
      return;
    }
    if (node is dom.Element) {
      if (_skipTags.contains(node.localName)) return;
      final isBlock = _blockTags.contains(node.localName);
      if (isBlock) buffer.write('\n');
      for (final child in node.nodes) {
        walk(child);
      }
      if (isBlock) buffer.write('\n');
    }
  }

  for (final node in fragment.nodes) {
    walk(node);
  }
  return buffer.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
}

String makePlainLower(String title, String contentHtml) {
  final plain = htmlToPlain(contentHtml);
  return '$title\n$plain'.toLowerCase();
}

const truncationMarkers = [
  '查看全文',
  '阅读原文',
  '阅读全文',
  'read more',
  'continue reading',
  '[…]',
];

bool hasTruncationMarker(String plainLower) =>
    truncationMarkers.any(plainLower.contains);