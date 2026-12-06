import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/miniflux_client.dart';

void main() {
  MinifluxClient clientWith(
    Future<http.Response> Function(http.Request) handler,
  ) {
    return MinifluxClient(
      baseUrl: 'http://mf.test:18080',
      username: 'admin',
      password: 'pw',
      client: MockClient(handler),
    );
  }

  group('normalizeBaseUrl', () {
    test('defaults to http and strips trailing slashes', () {
      expect(
        MinifluxClient.normalizeBaseUrl(' mf.test:18080// '),
        'http://mf.test:18080',
      );
      expect(
        MinifluxClient.normalizeBaseUrl('https://mf.test/'),
        'https://mf.test',
      );
    });

    test('rejects empty, invalid and non-http addresses', () {
      expect(() => MinifluxClient.normalizeBaseUrl(''), throwsA(isA<MinifluxException>()));
      expect(() => MinifluxClient.normalizeBaseUrl('ftp://x'), throwsA(isA<MinifluxException>()));
      expect(() => MinifluxClient.normalizeBaseUrl('http://'), throwsA(isA<MinifluxException>()));
    });
  });

  group('feedMatchKey', () {
    test('treats server-loopback and frp-public RSSHub as the same feed', () {
      expect(
        feedMatchKey('http://127.0.0.1:1200/bilibili/user/video/1?x=2'),
        feedMatchKey('http://121.40.66.234:11200/bilibili/user/video/1?x=2'),
      );
    });

    test('normalizes trailing slash, default port and case', () {
      expect(
        feedMatchKey('https://E.com:443/feed/'),
        feedMatchKey('https://e.com/feed'),
      );
      expect(
        feedMatchKey('http://e.com:80/feed'),
        feedMatchKey('http://e.com/feed'),
      );
    });

    test('keeps different paths and hosts distinct', () {
      expect(
        feedMatchKey('http://127.0.0.1:1200/a'),
        isNot(feedMatchKey('http://121.40.66.234:11200/b')),
      );
      expect(
        feedMatchKey('http://other:1200/a'),
        isNot(feedMatchKey('http://127.0.0.1:1200/a')),
      );
      expect(feedMatchKey(''), '');
    });
  });

  test('listFeeds sends basic auth and parses feed fields', () async {
    final client = clientWith((req) async {
      expect(req.method, 'GET');
      expect(req.url.path, '/v1/feeds');
      expect(
        req.headers['Authorization'],
        'Basic ${base64Encode(utf8.encode('admin:pw'))}',
      );
      return http.Response(
        jsonEncode([
          {
            'id': 7,
            'title': '中文源',
            'feed_url': 'http://127.0.0.1:1200/readhub/topic',
            'site_url': 'https://readhub.cn',
            'category': {'id': 1, 'title': '新闻'},
            'checked_at': '2026-12-06T03:00:00Z',
            'parsing_error_message': 'server error',
            'parsing_error_count': 3,
          },
          {'id': 8},
        ]),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final feeds = await client.listFeeds();
    expect(feeds.length, 2);
    final first = feeds.first;
    expect(first.id, 7);
    expect(first.title, '中文源');
    expect(first.categoryTitle, '新闻');
    expect(
      first.checkedAtMs,
      DateTime.utc(2026, 12, 6, 3).millisecondsSinceEpoch,
    );
    expect(first.parsingError, 'server error');
    expect(first.parsingErrorCount, 3);
    expect(feeds.last.title, '');
    expect(feeds.last.checkedAtMs, 0);
  });

  test('verify hits /v1/me and maps 401 to credential error', () async {
    final ok = clientWith((req) async {
      expect(req.url.path, '/v1/me');
      return http.Response('{}', 200);
    });
    await ok.verify();
    final bad = clientWith((req) async => http.Response(
          '{"error_message":"wrong credentials"}',
          401,
        ));
    expect(
      bad.verify(),
      throwsA(
        isA<MinifluxException>().having(
          (e) => e.message,
          'message',
          'invalid username or password',
        ),
      ),
    );
  });

  test('deleteFeed issues DELETE and accepts 204', () async {
    final client = clientWith((req) async {
      expect(req.method, 'DELETE');
      expect(req.url.path, '/v1/feeds/7');
      return http.Response('', 204);
    });
    await client.deleteFeed(7);
  });

  test('deleteFeed maps 404 and surfaces server error message', () async {
    final missing = clientWith((req) async => http.Response('', 404));
    expect(
      missing.deleteFeed(9),
      throwsA(
        isA<MinifluxException>()
            .having((e) => e.message, 'message', 'feed not found on server'),
      ),
    );
    final broken = clientWith((req) async => http.Response(
          '{"error_message":"database is locked"}',
          500,
        ));
    expect(
      broken.deleteFeed(9),
      throwsA(
        isA<MinifluxException>().having(
          (e) => e.message,
          'message',
          contains('database is locked'),
        ),
      ),
    );
  });
}