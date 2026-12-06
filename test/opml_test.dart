import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/opml.dart';
import 'package:xml/xml.dart';

class ImportCase {
  final String name;
  final String xml;
  final int imported;
  final int skipped;
  final String expectedGroup;
  ImportCase(this.name, this.xml, this.imported, this.skipped,
      {this.expectedGroup = ''});
}

class ErrorCase {
  final String name;
  final String xml;
  ErrorCase(this.name, this.xml);
}

String opmlBody(String body) =>
    '<?xml version="1.0" encoding="UTF-8"?><opml version="2.0">'
    '<head><title>subs</title></head><body>$body</body></opml>';

void main() {
  late AppDb db;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
  });

  Future<void> seed(String url,
      {String group = '', String title = '', String? customTitle}) async {
    await db.insertFeed(FeedsCompanion.insert(
      id: 'seed-$url',
      url: url,
      title: Value(title),
      customTitle: Value(customTitle),
      groupName: Value(group),
      createAt: 1000,
    ));
  }

  Future<List<Feed>> feeds() => db.watchFeeds().first;

  group('importOpml', () {
    final cases = [
      ImportCase(
        'basic 2.0, feeds directly under body get empty group',
        opmlBody('<outline type="rss" text="Feed A" title="Feed A Title"'
            ' xmlUrl="https://a.example/feed"/>'
            '<outline text="Feed B" type="rss" xmlUrl="https://b.example/feed"/>'),
        2,
        0,
      ),
      ImportCase(
        'nested outlines flatten to outermost group name',
        opmlBody('<outline text="Tech" title="Tech Group">'
            '<outline text="Inner">'
            '<outline type="rss" text="Deep" xmlUrl="https://a.example/feed"/>'
            '</outline>'
            '<outline type="rss" text="Shallow" xmlUrl="https://b.example/feed"/>'
            '</outline>'),
        2,
        0,
        expectedGroup: 'Tech Group',
      ),
      ImportCase(
        'opml 1.0 outlines without version are tolerated',
        '<?xml version="1.0"?><opml><head><title>subs</title></head><body>'
            '<outline type="rss" text="One" xmlUrl="https://a.example/feed"/>'
            '<outline type="link" text="Two" xmlUrl="https://b.example/feed"/>'
            '</body></opml>',
        2,
        0,
      ),
      ImportCase(
        'duplicate urls in one document count as skipped',
        opmlBody('<outline type="rss" text="A" xmlUrl="https://a.example/feed"/>'
            '<outline text="A again" xmlUrl="https://a.example/feed"/>'),
        1,
        1,
      ),
      ImportCase(
        'outline without xmlUrl is not a subscription',
        opmlBody('<outline text="Just a folder">'
            '<outline type="rss" text="No url"/>'
            '</outline>'),
        0,
        1,
      ),
      ImportCase(
        'empty outline with xmlUrl only still imports',
        opmlBody('<outline xmlUrl="https://a.example/feed"/>'),
        1,
        0,
      ),
      ImportCase(
        'group without name falls back to empty string',
        opmlBody('<outline>'
            '<outline type="rss" text="A" xmlUrl="https://a.example/feed"/>'
            '</outline>'),
        1,
        0,
      ),
      ImportCase(
        'chinese group name',
        opmlBody('<outline text="科技">'
            '<outline type="rss" text="中文源" xmlUrl="https://a.example/feed"/>'
            '</outline>'),
        1,
        0,
        expectedGroup: '科技',
      ),
      ImportCase('empty body imports nothing', opmlBody(''), 0, 0),
      ImportCase('opml without body imports nothing',
          '<opml version="2.0"><head><title>x</title></head></opml>', 0, 0),
    ];

    for (final c in cases) {
      test(c.name, () async {
        final result = await importOpml(db, c.xml);
        expect(result.imported, c.imported);
        expect(result.skipped, c.skipped);
        final rows = await feeds();
        expect(rows.length, c.imported);
        for (final row in rows) {
          expect(row.groupName, c.expectedGroup);
          expect(row.id, isNotEmpty);
          expect(row.createAt, greaterThan(0));
        }
      });
    }

    test('title attribute wins over text for imported title', () async {
      await importOpml(
          db,
          opmlBody('<outline type="rss" text="Text Name" title="Title Name"'
              ' xmlUrl="https://a.example/feed"/>'));
      expect((await feeds()).single.title, 'Title Name');
    });

    test('existing feed is skipped without overwriting group or title',
        () async {
      await seed('https://a.example/feed', group: 'OldGroup', title: 'Old');
      final result = await importOpml(
          db,
          opmlBody('<outline text="New" title="New">'
              '<outline type="rss" text="Changed" xmlUrl="https://a.example/feed"/>'
              '</outline>'
              '<outline type="rss" text="Fresh" xmlUrl="https://b.example/feed"/>'));
      expect(result.imported, 1);
      expect(result.skipped, 1);
      final existing = await db.feedByUrl('https://a.example/feed');
      expect(existing!.groupName, 'OldGroup');
      expect(existing.title, 'Old');
      expect(existing.id, 'seed-https://a.example/feed');
    });

    final errorCases = [
      ErrorCase('invalid xml', '<opml><body>'),
      ErrorCase('not xml at all', 'plain text, not markup'),
      ErrorCase('empty input', ''),
      ErrorCase('rss root is not opml',
          '<?xml version="1.0"?><rss version="2.0"><channel/></rss>'),
      ErrorCase('html root is not opml', '<html><body/></html>'),
    ];

    for (final c in errorCases) {
      test('${c.name} throws OpmlFormatException', () async {
        await expectLater(
            importOpml(db, c.xml),
            throwsA(isA<OpmlFormatException>().having(
                (e) => e.message, 'message', isNotEmpty)));
        expect(await feeds(), isEmpty);
      });
    }
  });

  group('exportOpml', () {
    test('empty db exports valid opml 2.0 skeleton', () async {
      final xml = await exportOpml(db);
      final doc = XmlDocument.parse(xml);
      expect(doc.rootElement.name.local, 'opml');
      expect(doc.rootElement.getAttribute('version'), '2.0');
      expect(
          doc.rootElement.getElement('head')!.getElement('title')!.innerText,
          'rssReader');
      expect(doc.rootElement.getElement('body')!.childElements, isEmpty);
      final result = await importOpml(db, xml);
      expect(result.imported, 0);
      expect(result.skipped, 0);
    });

    test('round-trip keeps urls, group names and titles', () async {
      await seed('https://a.example/feed', group: '科技', title: 'A');
      await seed('https://b.example/feed', group: '科技', title: 'B');
      await seed('https://c.example/feed', title: 'C');
      final exported = await exportOpml(db);
      final fresh = AppDb(NativeDatabase.memory());
      addTearDown(fresh.close);
      final result = await importOpml(fresh, exported);
      expect(result.imported, 3);
      expect(result.skipped, 0);
      final rows = await fresh.watchFeeds().first;
      expect(rows.map((f) => '${f.groupName}|${f.url}|${f.title}').toSet(), {
        '科技|https://a.example/feed|A',
        '科技|https://b.example/feed|B',
        '|https://c.example/feed|C',
      });
      expect(await exportOpml(fresh), exported);
    });

    test('groups nest outlines, empty group hangs directly under body',
        () async {
      await seed('https://a.example/feed', group: 'Tech', title: 'A');
      await seed('https://b.example/feed', title: 'B');
      final doc = XmlDocument.parse(await exportOpml(db));
      final body = doc.rootElement.getElement('body')!;
      expect(body.childElements.length, 2);
      final group = body.childElements
          .firstWhere((e) => e.getAttribute('xmlUrl') == null);
      expect(group.getAttribute('text'), 'Tech');
      expect(group.getAttribute('title'), 'Tech');
      expect(group.childElements.single.getAttribute('xmlUrl'),
          'https://a.example/feed');
      final direct = body.childElements.firstWhere(
          (e) => e.getAttribute('xmlUrl') == 'https://b.example/feed');
      expect(direct.getAttribute('text'), 'B');
      expect(direct.getAttribute('title'), 'B');
      expect(direct.getAttribute('type'), 'rss');
      expect(direct.childElements, isEmpty);
    });

    test('customTitle wins, blank title falls back to url', () async {
      await seed('https://a.example/feed',
          title: 'Original', customTitle: 'Custom');
      await seed('https://b.example/feed', title: '', customTitle: '');
      final doc = XmlDocument.parse(await exportOpml(db));
      final outlines = doc.rootElement.getElement('body')!.childElements;
      final custom = outlines.firstWhere(
          (e) => e.getAttribute('xmlUrl') == 'https://a.example/feed');
      final blank = outlines.firstWhere(
          (e) => e.getAttribute('xmlUrl') == 'https://b.example/feed');
      expect(custom.getAttribute('text'), 'Custom');
      expect(blank.getAttribute('text'), 'https://b.example/feed');
      expect(blank.getAttribute('title'), 'https://b.example/feed');
    });

    test('special characters are escaped and survive round-trip', () async {
      const title = 'A & B <c> "d"';
      const group = 'R&D <News>';
      await seed('https://a.example/feed?x=1&y=2', group: group, title: title);
      final exported = await exportOpml(db);
      expect(exported, contains('&amp;'));
      expect(exported, contains('&lt;c>'));
      expect(exported, contains('&quot;'));
      final fresh = AppDb(NativeDatabase.memory());
      addTearDown(fresh.close);
      final result = await importOpml(fresh, exported);
      expect(result.imported, 1);
      final row = (await fresh.watchFeeds().first).single;
      expect(row.title, title);
      expect(row.groupName, group);
      expect(row.url, 'https://a.example/feed?x=1&y=2');
    });

    test('xml declaration states UTF-8', () async {
      expect(await exportOpml(db), startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    });
  });
}