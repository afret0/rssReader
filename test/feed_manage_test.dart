import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/feed_fetcher.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/feed_manage_page.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';

const twoItemBody = '''
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>源</title>
<item><title>一</title><guid>g1</guid><description>a</description></item>
<item><title>二</title><guid>g2</guid><description>b</description></item>
</channel></rss>
''';

http.Response okFeed() => http.Response.bytes(
  utf8.encode(twoItemBody),
  200,
  headers: {'content-type': 'application/xml'},
);

void main() {
  test('editFeed url change keeps articles, resets etag, fetches incrementally',
      () async {
    final db = AppDb(NativeDatabase.memory());
    final requests = <http.Request>[];
    final store = AppStore(
      db,
      fetcher: FeedFetcher(db, client: MockClient((req) async {
        requests.add(req);
        return okFeed();
      })),
    );
    await db.insertFeed(FeedsCompanion.insert(
      id: 'f1',
      url: 'https://e.com/feed',
      createAt: 1,
      etag: const Value('W/"old"'),
      lastModified: const Value('old-date'),
    ));
    await db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'a1',
        feedId: 'f1',
        guid: 'g1',
        title: '一',
        publishedAt: 1,
        fetchedAt: 1,
        isRead: const Value(true),
      ),
    ]);

    await store.editFeed('f1', url: 'https://e.com/feed?limit=50');

    final row = (await db.feedById('f1'))!;
    expect(row.url, 'https://e.com/feed?limit=50');
    expect(requests.length, 2);
    expect(
      requests.every(
        (r) => r.url.toString() == 'https://e.com/feed?limit=50',
      ),
      isTrue,
    );
    expect(
      requests.every((r) => !r.headers.containsKey('If-None-Match')),
      isTrue,
    );
    final page = await db.articlesPage();
    expect(page.length, 2);
    expect(
      page.firstWhere((r) => r.article.id == 'a1').article.isRead,
      isTrue,
    );
    store.dispose();
    await db.close();
  });

  test('editFeed to an already subscribed url is rejected', () async {
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(
      db,
      fetcher: FeedFetcher(db, client: MockClient((req) async {
        throw StateError('no fetch expected');
      })),
    );
    await db.insertFeed(FeedsCompanion.insert(
      id: 'f1',
      url: 'https://e.com/feed',
      createAt: 1,
    ));
    await db.insertFeed(FeedsCompanion.insert(
      id: 'f2',
      url: 'https://e.com/other',
      createAt: 1,
    ));

    await expectLater(
      store.editFeed('f1', url: 'https://e.com/other'),
      throwsA(predicate((e) => '$e'.contains('feed already subscribed'))),
    );
    expect((await db.feedById('f1'))!.url, 'https://e.com/feed');
    store.dispose();
    await db.close();
  });

  test('editFeed with unchanged url patches title/group without fetching',
      () async {
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(
      db,
      fetcher: FeedFetcher(db, client: MockClient((req) async {
        throw StateError('no fetch expected');
      })),
    );
    await db.insertFeed(FeedsCompanion.insert(
      id: 'f1',
      url: 'https://e.com/feed',
      createAt: 1,
      etag: const Value('W/"old"'),
    ));

    await store.editFeed(
      'f1',
      url: 'https://e.com/feed',
      customTitle: '名',
      groupName: '组',
    );

    final row = (await db.feedById('f1'))!;
    expect(row.url, 'https://e.com/feed');
    expect(row.customTitle, '名');
    expect(row.groupName, '组');
    expect(row.etag, 'W/"old"');
    store.dispose();
    await db.close();
  });

  testWidgets('settings entry opens manage page and url is editable',
      (tester) async {
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(
      db,
      fetcher: FeedFetcher(db, client: MockClient((req) async => okFeed())),
    );
    await db.insertFeed(FeedsCompanion.insert(
      id: 'f1',
      url: 'https://e.com/feed',
      title: const Value('源'),
      createAt: 1,
    ));
    await store.init();

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: SettingsPage(store: store, prefs: DbUpdatePrefs(store.db)),
    ));
    await tester.pump();

    final manageButton = find.text('打开管理页').first;
    await tester.scrollUntilVisible(
      manageButton,
      200,
      scrollable: find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(manageButton);
    await tester.pumpAndSettle();

    expect(find.byType(FeedManagePage), findsOneWidget);
    expect(find.text('https://e.com/feed'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();

    final urlField = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    ).first;
    expect(tester.widget<TextField>(urlField).enabled, isNot(false));
    expect(tester.widget<TextField>(urlField).controller!.text,
        'https://e.com/feed');

    await tester.enterText(urlField, 'https://e.com/feed?limit=50');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect((await db.feedById('f1'))!.url, 'https://e.com/feed?limit=50');
    expect(find.text('https://e.com/feed?limit=50'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}