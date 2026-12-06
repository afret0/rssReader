import 'package:xml/xml.dart';

class ParsedFeed {
  final String title;
  final List<ParsedItem> items;
  ParsedFeed({required this.title, required this.items});
}

class ParsedItem {
  final String guid;
  final String title;
  final String link;
  final String author;
  final int? publishedAtMs;
  final String contentHtml;
  ParsedItem({
    required this.guid,
    required this.title,
    required this.link,
    required this.author,
    required this.publishedAtMs,
    required this.contentHtml,
  });
}

class FeedFormatException implements Exception {
  final String message;
  FeedFormatException(this.message);
  @override
  String toString() => 'FeedFormatException: $message';
}

ParsedFeed parseFeed(String source) {
  final XmlDocument doc;
  try {
    doc = XmlDocument.parse(source);
  } on XmlException catch (e) {
    throw FeedFormatException('invalid xml: ${e.message}');
  }
  final root = doc.rootElement;
  final rootName = root.name.local.toLowerCase();
  if (rootName == 'rss') return _parseRss2(root);
  if (rootName == 'feed') return _parseAtom(root);
  if (rootName == 'rdf') return _parseRdf(root);
  final channel = root.descendantElements
      .where((e) => e.name.local == 'channel')
      .firstOrNull;
  if (channel != null) return _parseRss2Channel(channel);
  throw FeedFormatException('unsupported feed root: ${root.name.qualified}');
}

String _childText(XmlElement parent, String localName) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) return child.innerText.trim();
  }
  return '';
}

XmlElement? _childElement(XmlElement parent, String localName) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) return child;
  }
  return null;
}

ParsedFeed _parseRss2(XmlElement root) {
  final channel = _childElement(root, 'channel');
  if (channel == null) throw FeedFormatException('rss missing channel');
  return _parseRss2Channel(channel);
}

ParsedFeed _parseRss2Channel(XmlElement channel) {
  final title = _childText(channel, 'title');
  final items = <ParsedItem>[];
  for (final item in channel.childElements) {
    if (item.name.local != 'item') continue;
    items.add(_parseRssItem(item));
  }
  return ParsedFeed(title: title, items: items);
}

ParsedItem _parseRssItem(XmlElement item) {
  final title = _childText(item, 'title');
  final link = _childText(item, 'link');
  final guid = _childText(item, 'guid');
  final pubDate = _childText(item, 'pubDate');
  final date = _childText(item, 'date');
  final encoded = _childText(item, 'encoded');
  final description = _childText(item, 'description');
  final creator = _childText(item, 'creator');
  final author = creator.isNotEmpty ? creator : _childText(item, 'author');
  final content = encoded.isNotEmpty ? encoded : description;
  final published = parseFeedDate(pubDate.isNotEmpty ? pubDate : date);
  final stableId = guid.isNotEmpty
      ? guid
      : link.isNotEmpty
          ? link
          : '$title|${published ?? ''}';
  return ParsedItem(
    guid: stableId,
    title: title,
    link: link,
    author: author,
    publishedAtMs: published,
    contentHtml: content,
  );
}

ParsedFeed _parseAtom(XmlElement root) {
  final title = _childText(root, 'title');
  final items = <ParsedItem>[];
  for (final entry in root.childElements) {
    if (entry.name.local != 'entry') continue;
    items.add(_parseAtomEntry(entry));
  }
  return ParsedFeed(title: title, items: items);
}

String _atomLink(XmlElement entry) {
  String? fallback;
  for (final link in entry.childElements) {
    if (link.name.local != 'link') continue;
    final rel = link.getAttribute('rel') ?? 'alternate';
    final href = link.getAttribute('href') ?? '';
    if (href.isEmpty) continue;
    if (rel == 'alternate') return href;
    fallback ??= href;
  }
  return fallback ?? '';
}

String _atomContent(XmlElement entry, String localName) {
  final el = _childElement(entry, localName);
  if (el == null) return '';
  final type = el.getAttribute('type') ?? 'text';
  if (type == 'xhtml') {
    final div = _childElement(el, 'div');
    final holder = div ?? el;
    return holder.children.map((n) => n.toXmlString()).join();
  }
  return el.innerText.trim();
}

ParsedItem _parseAtomEntry(XmlElement entry) {
  final title = _childText(entry, 'title');
  final link = _atomLink(entry);
  final id = _childText(entry, 'id');
  final updated = _childText(entry, 'published');
  final fallbackDate = _childText(entry, 'updated');
  final content = _atomContent(entry, 'content');
  final summary = _atomContent(entry, 'summary');
  String author = '';
  final authorEl = _childElement(entry, 'author');
  if (authorEl != null) author = _childText(authorEl, 'name');
  final published = parseFeedDate(
      updated.isNotEmpty ? updated : fallbackDate);
  final stableId = id.isNotEmpty
      ? id
      : link.isNotEmpty
          ? link
          : '$title|${published ?? ''}';
  return ParsedItem(
    guid: stableId,
    title: title,
    link: link,
    author: author,
    publishedAtMs: published,
    contentHtml: content.isNotEmpty ? content : summary,
  );
}

ParsedFeed _parseRdf(XmlElement root) {
  final channel = root.childElements
      .where((e) => e.name.local == 'channel')
      .firstOrNull;
  final title = channel == null ? '' : _childText(channel, 'title');
  final items = <ParsedItem>[];
  for (final item in root.childElements) {
    if (item.name.local != 'item') continue;
    items.add(_parseRssItem(item));
  }
  return ParsedFeed(title: title, items: items);
}

const _months = {
  'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
  'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
};
const _namedZones = {
  'gmt': 0, 'ut': 0, 'utc': 0, 'z': 0,
  'est': -5, 'edt': -4, 'cst': -6, 'cdt': -5,
  'mst': -7, 'mdt': -6, 'pst': -8, 'pdt': -7,
};

final _rfc822 = RegExp(
  r'^(?:[A-Za-z]{3},\s*)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{2,4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([A-Za-z]+|[+-]\d{4})?$',
);

int? parseFeedDate(String? raw) {
  if (raw == null) return null;
  final s = raw.trim();
  if (s.isEmpty) return null;
  final iso = DateTime.tryParse(s);
  if (iso != null) return iso.millisecondsSinceEpoch;
  final m = _rfc822.firstMatch(s);
  if (m == null) return null;
  final day = int.parse(m.group(1)!);
  final month = _months[m.group(2)!.toLowerCase()];
  if (month == null) return null;
  var year = int.parse(m.group(3)!);
  if (year < 100) year += year < 70 ? 2000 : 1900;
  final hour = int.parse(m.group(4)!);
  final minute = int.parse(m.group(5)!);
  final second = int.tryParse(m.group(6) ?? '') ?? 0;
  var offsetMinutes = 0;
  final zone = m.group(7);
  if (zone != null) {
    if (zone.startsWith('+') || zone.startsWith('-')) {
      final sign = zone.startsWith('-') ? -1 : 1;
      offsetMinutes = sign *
          (int.parse(zone.substring(1, 3)) * 60 +
              int.parse(zone.substring(3, 5)));
    } else {
      final named = _namedZones[zone.toLowerCase()];
      if (named != null) offsetMinutes = named * 60;
    }
  }
  final utc = DateTime.utc(year, month, day, hour, minute, second)
      .subtract(Duration(minutes: offsetMinutes));
  return utc.millisecondsSinceEpoch;
}