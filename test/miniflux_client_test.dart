import 'dart:convert';

import 'package:fake_async/fake_async.dart';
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

  group('normalizeFeedUrl', () {
    test('defaults to https and trims', () {
      expect(
        MinifluxClient.normalizeFeedUrl(' e.com/feed '),
        'https://e.com/feed',
      );
      expect(
        MinifluxClient.normalizeFeedUrl('http://127.0.0.1:1200/a'),
        'http://127.0.0.1:1200/a',
      );
    });

    test('rejects empty, hostless and non-http urls', () {
      expect(() => MinifluxClient.normalizeFeedUrl(''),
          throwsA(isA<MinifluxException>()));
      expect(() => MinifluxClient.normalizeFeedUrl('http://'),
          throwsA(isA<MinifluxException>()));
      expect(() => MinifluxClient.normalizeFeedUrl('ftp://x/a'),
          throwsA(isA<MinifluxException>()));
    });
  });

  test('entriesPage sends incremental query and parses entry fields',
      () async {
    final client = clientWith((req) async {
      expect(req.url.path, '/v1/entries');
      final q = req.url.queryParameters;
      expect(q['limit'], '100');
      expect(q['offset'], '200');
      expect(q['order'], 'changed_at');
      expect(q['direction'], 'asc');
      expect(q['changed_after'], '1700000000');
      expect(q['feed_id'], '7');
      return http.Response.bytes(
        utf8.encode(jsonEncode({
          'total': 3718,
          'entries': [
            {
              'id': 11,
              'feed_id': 7,
              'title': '中文标题',
              'url': 'https://e.com/11',
              'author': '作者',
              'content': '<p>正文</p>',
              'status': 'read',
              'published_at': '2026-12-06T03:00:00Z',
              'changed_at': '2026-12-06T04:00:00Z',
              'created_at': '2026-12-06T02:00:00Z',
            },
            {'id': 12, 'feed_id': 7, 'created_at': '2026-12-06T02:00:00Z'},
          ],
        })),
        200,
      );
    });
    final page = await client.entriesPage(
      offset: 200,
      changedAfterMs: 1700000000123,
      feedId: 7,
    );
    expect(page.total, 3718);
    final first = page.entries.first;
    expect(first.id, 11);
    expect(first.title, '中文标题');
    expect(first.isRead, isTrue);
    expect(
      first.publishedAtMs,
      DateTime.utc(2026, 12, 6, 3).millisecondsSinceEpoch,
    );
    expect(
      first.changedAtMs,
      DateTime.utc(2026, 12, 6, 4).millisecondsSinceEpoch,
    );
    final fallback = page.entries.last;
    expect(fallback.isRead, isFalse);
    expect(fallback.publishedAtMs, fallback.createdAtMs);
  });

  test('updateFeed omits absent fields and accepts 201', () async {
    final client = clientWith((req) async {
      expect(req.method, 'PUT');
      expect(req.url.path, '/v1/feeds/7');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body, {'feed_url': 'https://e.com/new'});
      return http.Response('{}', 201);
    });
    await client.updateFeed(7, feedUrl: 'https://e.com/new');
  });

  test('createFeed and createCategory post json and return ids', () async {
    final client = clientWith((req) async {
      expect(req.method, 'POST');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      if (req.url.path == '/v1/feeds') {
        expect(body, {'feed_url': 'https://e.com/f', 'category_id': 3});
        return http.Response('{"feed_id": 91}', 201);
      }
      expect(req.url.path, '/v1/categories');
      expect(body, {'title': '新组'});
      return http.Response('{"id": 5}', 201);
    });
    expect(await client.createFeed('https://e.com/f', 3), 91);
    expect(await client.createCategory('新组'), 5);
  });

  test('write ops hit mark-all routes and status endpoint with 204',
      () async {
    final seen = <String>[];
    final client = clientWith((req) async {
      seen.add('${req.method} ${req.url.path}');
      if (req.url.path == '/v1/entries') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect(body, {
          'entry_ids': [1, 2],
          'status': 'read',
        });
      }
      if (req.url.path == '/v1/me') {
        return http.Response('{"id": 42}', 200);
      }
      return http.Response('', 204);
    });
    await client.setEntriesStatus([1, 2], 'read');
    await client.setEntriesStatus([], 'read');
    await client.markFeedRead(7);
    await client.markCategoryRead(3);
    await client.markUserRead(42);
    expect(seen, [
      'PUT /v1/entries',
      'PUT /v1/feeds/7/mark-all-as-read',
      'PUT /v1/categories/3/mark-all-as-read',
      'PUT /v1/users/42/mark-all-as-read',
    ]);
  });

  test('importOpml posts raw xml, exportOpml returns body', () async {
    const xml = '<opml version="2.0"><body>中文</body></opml>';
    final client = clientWith((req) async {
      if (req.url.path == '/v1/import') {
        expect(req.method, 'POST');
        expect(utf8.decode(req.bodyBytes), xml);
        return http.Response('{"message":"ok"}', 201);
      }
      expect(req.url.path, '/v1/export');
      return http.Response.bytes(utf8.encode(xml), 200);
    });
    await client.importOpml(xml);
    expect(await client.exportOpml(), xml);
  });

  test('body stall after headers times out instead of hanging', () {
    fakeAsync((async) {
      final client = MinifluxClient(
        baseUrl: 'http://mf.test:18080',
        username: 'admin',
        password: 'pw',
        client: MockClient.streaming((req, body) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromFuture(
              Future<List<int>>.delayed(
                const Duration(seconds: 60),
                () => utf8.encode('[]'),
              ),
            ),
            200,
          );
        }),
      );
      Object? err;
      var done = false;
      client.listFeeds().then(
        (_) {
          done = true;
        },
        onError: (Object e) {
          err = e;
        },
      );
      async.elapse(MinifluxClient.requestTimeout + const Duration(seconds: 1));
      expect(done, false);
      expect(err, isA<MinifluxException>());
      expect((err as MinifluxException).message, 'request timeout');
    });
  });

  test('exceptions carry status codes', () async {
    final missing = clientWith((req) async => http.Response('', 404));
    expect(
      missing.deleteFeed(9),
      throwsA(isA<MinifluxException>()
          .having((e) => e.statusCode, 'statusCode', 404)),
    );
    final bad = clientWith((req) async => http.Response('{}', 401));
    expect(
      bad.verify(),
      throwsA(isA<MinifluxException>()
          .having((e) => e.statusCode, 'statusCode', 401)),
    );
  });
}
