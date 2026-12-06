import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/feed_parser.dart';

const rss2Sample = '''
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:content="http://purl.org/rss/1.0/modules/content/">
  <channel>
    <title>Example &amp; Blog</title>
    <link>https://example.com</link>
    <item>
      <title>First post</title>
      <link>https://example.com/1</link>
      <guid>guid-1</guid>
      <dc:creator>Alice</dc:creator>
      <pubDate>Sat, 05 Dec 2026 10:30:00 +0800</pubDate>
      <description>short summary</description>
      <content:encoded><![CDATA[<p>full <b>body</b></p>]]></content:encoded>
    </item>
    <item>
      <title>Second post</title>
      <link>https://example.com/2</link>
      <pubDate>Thu, 3 Dec 2026 08:00 GMT</pubDate>
      <description>fallback body</description>
    </item>
  </channel>
</rss>
''';

const atomSample = '''
<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Atom Feed</title>
  <entry>
    <title>Entry One</title>
    <id>urn:uuid:1</id>
    <link rel="self" href="https://example.com/self"/>
    <link rel="alternate" href="https://example.com/entry-1"/>
    <author><name>Bob</name></author>
    <published>2026-12-05T02:30:00Z</published>
    <updated>2026-12-05T03:00:00Z</updated>
    <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>hello <em>world</em></p></div></content>
    <summary>ignored summary</summary>
  </entry>
  <entry>
    <title>Entry Two</title>
    <link href="https://example.com/entry-2"/>
    <updated>2026-12-04T00:00:00+08:00</updated>
    <summary>only summary</summary>
  </entry>
</feed>
''';

const rdfSample = '''
<?xml version="1.0"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel><title>RDF Feed</title></channel>
  <item>
    <title>RDF Item</title>
    <link>https://example.com/rdf-1</link>
    <dc:date>2026-12-01T12:00:00Z</dc:date>
    <description>rdf body</description>
  </item>
</rdf:RDF>
''';

void main() {
  group('rss2', () {
    final feed = parseFeed(rss2Sample);
    test('channel title decodes entities', () {
      expect(feed.title, 'Example & Blog');
    });
    test('item fields', () {
      final first = feed.items[0];
      expect(first.guid, 'guid-1');
      expect(first.title, 'First post');
      expect(first.link, 'https://example.com/1');
      expect(first.author, 'Alice');
      expect(first.contentHtml, '<p>full <b>body</b></p>');
      expect(first.publishedAtMs,
          DateTime.utc(2026, 12, 5, 2, 30).millisecondsSinceEpoch);
    });
    test('guid falls back to link, description used when no encoded', () {
      final second = feed.items[1];
      expect(second.guid, 'https://example.com/2');
      expect(second.contentHtml, 'fallback body');
      expect(second.publishedAtMs,
          DateTime.utc(2026, 12, 3, 8, 0).millisecondsSinceEpoch);
    });
  });

  group('atom', () {
    final feed = parseFeed(atomSample);
    test('title and count', () {
      expect(feed.title, 'Atom Feed');
      expect(feed.items.length, 2);
    });
    test('alternate link preferred, xhtml content serialized', () {
      final first = feed.items[0];
      expect(first.guid, 'urn:uuid:1');
      expect(first.link, 'https://example.com/entry-1');
      expect(first.author, 'Bob');
      expect(first.contentHtml, contains('<em>world</em>'));
      expect(first.publishedAtMs,
          DateTime.utc(2026, 12, 5, 2, 30).millisecondsSinceEpoch);
    });
    test('summary fallback and updated date', () {
      final second = feed.items[1];
      expect(second.link, 'https://example.com/entry-2');
      expect(second.contentHtml, 'only summary');
      expect(second.publishedAtMs,
          DateTime.utc(2026, 12, 3, 16, 0).millisecondsSinceEpoch);
    });
  });

  group('rdf', () {
    test('parses channel and items', () {
      final feed = parseFeed(rdfSample);
      expect(feed.title, 'RDF Feed');
      expect(feed.items.single.title, 'RDF Item');
      expect(feed.items.single.guid, 'https://example.com/rdf-1');
      expect(feed.items.single.publishedAtMs,
          DateTime.utc(2026, 12, 1, 12).millisecondsSinceEpoch);
    });
  });

  group('parseFeedDate', () {
    test('rfc822 variants', () {
      final base = DateTime.utc(2026, 12, 5, 10, 30).millisecondsSinceEpoch;
      expect(parseFeedDate('Sat, 05 Dec 2026 10:30:00 GMT'), base);
      expect(parseFeedDate('5 Dec 2026 10:30 UT'), base);
      expect(parseFeedDate('Sat, 5 Dec 26 10:30:00 Z'), base);
      expect(parseFeedDate('Sat, 05 Dec 2026 05:30:00 EST'), base);
    });
    test('iso and invalid', () {
      expect(parseFeedDate('2026-12-05T10:30:00Z'),
          DateTime.utc(2026, 12, 5, 10, 30).millisecondsSinceEpoch);
      expect(parseFeedDate('not a date'), isNull);
      expect(parseFeedDate(''), isNull);
      expect(parseFeedDate(null), isNull);
    });
  });

  group('errors', () {
    test('invalid xml throws FeedFormatException', () {
      expect(() => parseFeed('<rss><channel>'),
          throwsA(isA<FeedFormatException>()));
    });
    test('unsupported root throws', () {
      expect(() => parseFeed('<html><body/></html>'),
          throwsA(isA<FeedFormatException>()));
    });
    test('rss without channel throws', () {
      expect(() => parseFeed('<rss version="2.0"/>'),
          throwsA(isA<FeedFormatException>()));
    });
  });
}