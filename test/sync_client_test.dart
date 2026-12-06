import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/sync_client.dart';
import 'package:rss_reader/data/sync_model.dart';

void main() {
  group('S3SyncClient', () {
    S3SyncClient clientWith(
      Future<http.Response> Function(http.Request) handler,
    ) {
      return S3SyncClient(
        endpoint: 'http://127.0.0.1:9000',
        region: 'us-east-1',
        bucket: 'testbucket',
        accessKey: 'AKIAEXAMPLE',
        secretKey: 'secretExample',
        client: MockClient(handler),
        now: () => DateTime.utc(2026, 12, 6, 5, 0, 0),
      );
    }

    test('signs GET with reference SigV4 signature and path-style url',
        () async {
      late http.Request seen;
      final client = clientWith((req) async {
        seen = req;
        return http.Response('{"version":1}', 200);
      });
      final body = await client.download();
      expect(body, '{"version":1}');
      expect(
        seen.url.toString(),
        'http://127.0.0.1:9000/testbucket/rssReader_sync.json',
      );
      expect(seen.headers['x-amz-date'], '20261206T050000Z');
      expect(
        seen.headers['Authorization'],
        'AWS4-HMAC-SHA256 '
        'Credential=AKIAEXAMPLE/20261206/us-east-1/s3/aws4_request, '
        'SignedHeaders=host;x-amz-content-sha256;x-amz-date, '
        'Signature=0383a07c5bd6be83e9359a22bb1e542b64c11fb9b4fbe211e743efd364df1017',
      );
    });

    test('download returns null on 404', () async {
      final client = clientWith((req) async => http.Response('', 404));
      expect(await client.download(), isNull);
    });

    test('upload PUTs json body and accepts 200', () async {
      late http.Request seen;
      final client = clientWith((req) async {
        seen = req;
        return http.Response('', 200);
      });
      await client.upload('{"version":1}');
      expect(seen.method, 'PUT');
      expect(seen.body, '{"version":1}');
      expect(seen.headers['content-type'], contains('application/json'));
    });

    test('verify lists bucket, maps 403 and 404 to clear errors', () async {
      late http.Request seen;
      final ok = clientWith((req) async {
        seen = req;
        return http.Response('<ListBucketResult/>', 200);
      });
      await ok.verify();
      expect(seen.url.queryParameters['list-type'], '2');

      final denied = clientWith((req) async => http.Response(
            '<Error><Code>AccessDenied</Code>'
            '<Message>no access</Message></Error>',
            403,
          ));
      expect(
        () => denied.verify(),
        throwsA(
          isA<SyncFeedException>().having(
            (e) => e.message,
            'message',
            allOf(contains('access denied'), contains('no access')),
          ),
        ),
      );

      final missing = clientWith((req) async => http.Response(
            '<Error><Code>NoSuchBucket</Code></Error>',
            404,
          ));
      expect(
        () => missing.verify(),
        throwsA(
          isA<SyncFeedException>()
              .having((e) => e.message, 'message', contains('bucket not found')),
        ),
      );
    });

    test('rejects empty config and non-http endpoint', () {
      expect(
        () => S3SyncClient(
          endpoint: '',
          region: 'r',
          bucket: 'b',
          accessKey: 'a',
          secretKey: 's',
        ),
        throwsA(isA<SyncFeedException>()),
      );
      expect(
        () => S3SyncClient(
          endpoint: 'ftp://x',
          region: 'r',
          bucket: 'b',
          accessKey: 'a',
          secretKey: 's',
        ),
        throwsA(isA<SyncFeedException>()),
      );
      expect(
        () => S3SyncClient(
          endpoint: 'http://x',
          region: 'r',
          bucket: '',
          accessKey: 'a',
          secretKey: 's',
        ),
        throwsA(isA<SyncFeedException>()),
      );
    });
  });

  group('WebDavSyncClient', () {
    WebDavSyncClient clientWith(
      Future<http.Response> Function(http.Request) handler, {
      String baseUrl = 'https://dav.test/dav/rssReader',
    }) {
      return WebDavSyncClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'pw',
        client: MockClient(handler),
      );
    }

    test('download sends basic auth and maps 404 to null', () async {
      late http.Request seen;
      final client = clientWith((req) async {
        seen = req;
        return http.Response('{"version":1}', 200);
      });
      expect(await client.download(), '{"version":1}');
      expect(
        seen.url.toString(),
        'https://dav.test/dav/rssReader/rssReader_sync.json',
      );
      expect(
        seen.headers['Authorization'],
        'Basic ${base64Encode(utf8.encode('user:pw'))}',
      );

      final missing = clientWith((req) async => http.Response('', 404));
      expect(await missing.download(), isNull);
    });

    test('upload creates missing collections then retries PUT', () async {
      final calls = <String>[];
      final client = clientWith((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.method == 'PUT' &&
            calls.where((c) => c.startsWith('PUT')).length == 1) {
          return http.Response('', 409);
        }
        if (req.method == 'MKCOL') return http.Response('', 201);
        return http.Response('', 201);
      });
      await client.upload('{}');
      expect(calls, [
        'PUT /dav/rssReader/rssReader_sync.json',
        'MKCOL /dav',
        'MKCOL /dav/rssReader',
        'PUT /dav/rssReader/rssReader_sync.json',
      ]);
    });

    test('upload accepts 204 overwrite', () async {
      final client = clientWith((req) async => http.Response('', 204));
      await client.upload('{}');
    });

    test('verify uses PROPFIND depth 0 and maps auth errors', () async {
      late http.Request seen;
      final ok = clientWith((req) async {
        seen = req;
        return http.Response('', 207);
      });
      await ok.verify();
      expect(seen.method, 'PROPFIND');
      expect(seen.headers['Depth'], '0');

      final denied = clientWith((req) async => http.Response('', 401));
      expect(
        () => denied.verify(),
        throwsA(
          isA<SyncFeedException>().having(
            (e) => e.message,
            'message',
            contains('invalid username or password'),
          ),
        ),
      );
    });

    test('verify falls back to GET when PROPFIND unsupported', () async {
      final noDir = clientWith((req) async {
        if (req.method == 'PROPFIND') return http.Response('', 405);
        return http.Response('', 404);
      });
      expect(
        () => noDir.verify(),
        throwsA(
          isA<SyncFeedException>().having(
            (e) => e.message,
            'message',
            contains('directory not found'),
          ),
        ),
      );

      final ok = clientWith((req) async {
        if (req.method == 'PROPFIND') return http.Response('', 405);
        return http.Response('listing', 200);
      });
      await ok.verify();
    });

    test('normalizes url and rejects empty credentials', () {
      expect(
        WebDavSyncClient(
          baseUrl: ' dav.test/dav// ',
          username: 'u',
          password: 'p',
        ).baseUrl,
        'https://dav.test/dav',
      );
      expect(
        () => WebDavSyncClient(
          baseUrl: 'https://dav.test',
          username: '',
          password: 'p',
        ),
        throwsA(isA<SyncFeedException>()),
      );
      expect(
        () => WebDavSyncClient(
          baseUrl: 'https://dav.test',
          username: 'u',
          password: '',
        ),
        throwsA(isA<SyncFeedException>()),
      );
    });
  });
}
