import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';
import 'package:xml/xml.dart';

import 'app_db.dart';

class OpmlImportResult {
  final int imported;
  final int skipped;
  OpmlImportResult({required this.imported, required this.skipped});
}

class OpmlFormatException implements Exception {
  final String message;
  OpmlFormatException(this.message);
  @override
  String toString() => 'OpmlFormatException: $message';
}

Future<OpmlImportResult> importOpml(AppDb db, String xml) async {
  final XmlDocument doc;
  try {
    doc = XmlDocument.parse(xml);
  } on XmlException catch (e) {
    throw OpmlFormatException('invalid xml: ${e.message}');
  }
  final root = doc.childElements.firstOrNull;
  if (root == null || root.name.local.toLowerCase() != 'opml') {
    throw OpmlFormatException(
        'not an OPML document: ${root?.name.qualified ?? 'empty document'}');
  }
  final body =
      root.childElements.where((e) => e.name.local == 'body').firstOrNull;
  var imported = 0;
  var skipped = 0;
  final seen = <String>{};
  final createAt = DateTime.now().millisecondsSinceEpoch;

  Future<void> walk(XmlElement parent, String? group) async {
    for (final outline
        in parent.childElements.where((e) => e.name.local == 'outline')) {
      final url = outline.getAttribute('xmlUrl')?.trim() ?? '';
      final isFeed =
          outline.getAttribute('type')?.toLowerCase() == 'rss' || url.isNotEmpty;
      if (!isFeed) {
        await walk(outline, group ?? _outlineName(outline));
        continue;
      }
      if (url.isEmpty || !seen.add(url) || await db.feedByUrl(url) != null) {
        skipped++;
        continue;
      }
      await db.insertFeed(FeedsCompanion.insert(
        id: const Uuid().v4(),
        url: url,
        title: Value(_outlineName(outline)),
        groupName: Value(group ?? ''),
        createAt: createAt,
      ));
      imported++;
      await walk(outline, group);
    }
  }

  if (body != null) await walk(body, null);
  return OpmlImportResult(imported: imported, skipped: skipped);
}

Future<String> exportOpml(AppDb db) async {
  final feeds = await db.watchFeeds().first;
  final grouped = <String, List<Feed>>{};
  for (final feed in feeds) {
    grouped.putIfAbsent(feed.groupName, () => []).add(feed);
  }
  final builder = XmlBuilder();
  builder.processing('xml', 'version="1.0" encoding="UTF-8"');
  builder.element('opml', attributes: {'version': '2.0'}, nest: () {
    builder.element('head', nest: () {
      builder.element('title', nest: 'rssReader');
    });
    builder.element('body', nest: () {
      for (final entry in grouped.entries) {
        if (entry.key.isEmpty) {
          for (final feed in entry.value) {
            _buildFeedOutline(builder, feed);
          }
        } else {
          builder.element('outline',
              attributes: {'text': entry.key, 'title': entry.key}, nest: () {
            for (final feed in entry.value) {
              _buildFeedOutline(builder, feed);
            }
          });
        }
      }
    });
  });
  return builder.buildDocument().toXmlString(pretty: true);
}

String _outlineName(XmlElement outline) =>
    outline.getAttribute('title') ?? outline.getAttribute('text') ?? '';

void _buildFeedOutline(XmlBuilder builder, Feed feed) {
  final name = feed.customTitle ?? feed.title;
  final label = name.isEmpty ? feed.url : name;
  builder.element('outline', attributes: {
    'text': label,
    'title': label,
    'type': 'rss',
    'xmlUrl': feed.url,
  });
}