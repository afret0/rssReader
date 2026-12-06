import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/miniflux_client.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/miniflux_page.dart';
import 'package:rss_reader/ui/theme.dart';

void main() {
  testWidgets('lists server feeds, marks App-unsubscribed, deletes with confirm',
      (tester) async {
    final db = AppDb(NativeDatabase.memory());
    await db.insertFeed(FeedsCompanion.insert(
      id: 'local-1',
      url: 'http://121.40.66.234:11200/readhub/topic',
      createAt: 1,
    ));
    final store = AppStore(db);
    store.minifluxBaseUrl = 'http://mf.test:18080';
    store.minifluxUsername = 'admin';
    store.minifluxPassword = 'pw';
    store.feeds = [(await db.feedById('local-1'))!];

    var deleted = false;
    final client = MinifluxClient(
      baseUrl: 'http://mf.test:18080',
      username: 'admin',
      password: 'pw',
      client: MockClient((req) async {
        if (req.method == 'DELETE') {
          expect(req.url.path, '/v1/feeds/2');
          deleted = true;
          return http.Response('', 204);
        }
        return http.Response(
          jsonEncode([
            {
              'id': 1,
              'title': '已订源',
              'feed_url': 'http://127.0.0.1:1200/readhub/topic',
              'category': {'title': '新闻'},
              'checked_at': '2026-12-06T03:00:00Z',
            },
            {
              'id': 2,
              'title': '未订源',
              'feed_url': 'http://127.0.0.1:1200/weibo/user/9',
              'parsing_error_message': 'server returned 500',
              'parsing_error_count': 3,
            },
          ]),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );

    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: MinifluxPage(store: store, client: client),
    ));
    await tester.pumpAndSettle();

    expect(find.text('已订源'), findsOneWidget);
    expect(find.text('未订源'), findsOneWidget);
    expect(find.text('共 2 个 · App 未订阅 1 个'), findsOneWidget);
    expect(find.text('App 未订阅'), findsOneWidget);
    expect(find.text('抓取失败 3 次'), findsOneWidget);
    expect(find.text('server returned 500'), findsOneWidget);

    final row2 = find.byKey(const ValueKey('miniflux-feed-2'));
    await tester.tap(find.descendant(
      of: row2,
      matching: find.byIcon(Icons.delete_outline),
    ));
    await tester.pumpAndSettle();
    expect(find.text('删除服务器订阅'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deleted, isFalse);
    expect(find.text('未订源'), findsOneWidget);

    await tester.tap(find.descendant(
      of: row2,
      matching: find.byIcon(Icons.delete_outline),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(deleted, isTrue);
    expect(find.text('未订源'), findsNothing);
    expect(find.text('共 1 个 · App 未订阅 0 个'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('load failure shows error and retry reloads', (tester) async {
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    store.minifluxBaseUrl = 'http://mf.test:18080';
    store.minifluxUsername = 'admin';
    store.minifluxPassword = 'pw';

    var fail = true;
    final client = MinifluxClient(
      baseUrl: 'http://mf.test:18080',
      username: 'admin',
      password: 'pw',
      client: MockClient((req) async {
        if (fail) return http.Response('', 401);
        return http.Response('[]', 200);
      }),
    );
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: MinifluxPage(store: store, client: client),
    ));
    await tester.pumpAndSettle();
    expect(find.text('invalid username or password'), findsOneWidget);
    fail = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('服务器上没有订阅'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}