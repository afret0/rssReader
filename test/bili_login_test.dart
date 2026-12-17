import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/bili_login.dart';
import 'package:rss_reader/data/login_check.dart';

http.Response _json(Map<String, dynamic> body, {Map<String, String>? headers}) =>
    http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json', ...?headers},
    );

void main() {
  group('BiliLogin.poll', () {
    test('legacy url SESSDATA still accepted', () async {
      final client = MockClient((req) async => _json({
            'code': 0,
            'data': {
              'code': 0,
              'url':
                  'https://www.bilibili.com/?SESSDATA=abc%2C123&bili_jct=x',
            },
          }));
      expect(await BiliLogin(client).poll('k'), 'abc,123');
    });

    test('poll response set-cookie accepted', () async {
      final client = MockClient((req) async => _json(
            {
              'code': 0,
              'data': {'code': 0, 'url': ''},
            },
            headers: {'set-cookie': 'SESSDATA=tok%2C9; Path=/; HttpOnly'},
          ));
      expect(await BiliLogin(client).poll('k'), 'tok%2C9');
    });

    test('ticket crossDomain redirect yields SESSDATA', () async {
      final seen = <http.BaseRequest>[];
      final client = MockClient((req) async {
        seen.add(req);
        if (req.url.path.contains('poll')) {
          return _json({
            'code': 0,
            'data': {
              'code': 0,
              'url':
                  'https://passport.bilibili.com/crossDomain?ticket=TCK&goto=https%3A%2F%2Fwww.bilibili.com',
            },
          });
        }
        expect(req.url.host, 'passport.bilibili.com');
        expect(req.url.queryParameters['ticket'], 'TCK');
        return http.Response(
          '',
          302,
          headers: {
            'set-cookie': 'SESSDATA=cross%2C456; Path=/; Domain=.bilibili.com',
            'location': 'https://www.bilibili.com/',
          },
        );
      });
      expect(await BiliLogin(client).poll('k'), 'cross%2C456');
      final follow = seen.last as http.Request;
      expect(follow.followRedirects, isFalse);
      expect(follow.headers['Referer'], 'https://www.bilibili.com/');
      expect(follow.headers['User-Agent'], contains('Mozilla/5.0'));
    });

    test('cookie collected on later redirect hop', () async {
      var hop = 0;
      final client = MockClient((req) async {
        if (req.url.path.contains('poll')) {
          return _json({
            'code': 0,
            'data': {
              'code': 0,
              'url': 'https://passport.bilibili.com/crossDomain?ticket=TCK',
            },
          });
        }
        hop++;
        if (hop == 1) {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://www.bilibili.com/video/BV1x'},
          );
        }
        expect(req.url.host, 'www.bilibili.com');
        return http.Response(
          'ok',
          200,
          headers: {'set-cookie': 'SESSDATA=hop2%2C789; Path=/'},
        );
      });
      expect(await BiliLogin(client).poll('k'), 'hop2%2C789');
      expect(hop, 2);
    });

    test('no cookie anywhere returns error', () async {
      final client = MockClient((req) async {
        if (req.url.path.contains('poll')) {
          return _json({
            'code': 0,
            'data': {
              'code': 0,
              'url': 'https://passport.bilibili.com/crossDomain?ticket=TCK',
            },
          });
        }
        return http.Response('ok', 200);
      });
      expect(await BiliLogin(client).poll('k'), 'error');
    });

    test('scan status codes map unchanged', () async {
      Future<String> pollWith(int code) async {
        final client = MockClient((req) async => _json({
              'code': 0,
              'data': {'code': code, 'url': ''},
            }));
        return BiliLogin(client).poll('k');
      }

      expect(await pollWith(86038), 'expired');
      expect(await pollWith(86090), 'scanned');
      expect(await pollWith(86101), 'waiting');
    });
  });

  group('BiliLogin.check', () {
    test('nav responses map to valid/expired/error', () async {
      final cases = <(Map<String, dynamic>, LoginCheck)>[
        ({'code': 0, 'data': {'isLogin': true}}, LoginCheck.valid),
        ({'code': 0, 'data': {'isLogin': false}}, LoginCheck.expired),
        ({'code': -101, 'message': '账号未登录'}, LoginCheck.expired),
        ({'code': -412, 'message': '请求被拦截'}, LoginCheck.error),
      ];
      for (final (body, want) in cases) {
        final client = MockClient((req) async {
          expect(req.url.host, 'api.bilibili.com');
          expect(req.headers['Cookie'], 'SESSDATA=tok');
          return _json(body);
        });
        expect(await BiliLogin(client).check('tok'), want);
      }
    });

    test('network failure yields error not expired', () async {
      final client = MockClient((req) async => throw Exception('offline'));
      expect(await BiliLogin(client).check('tok'), LoginCheck.error);
    });

    test('non-json body yields error', () async {
      final client = MockClient((req) async => http.Response('<html>', 200));
      expect(await BiliLogin(client).check('tok'), LoginCheck.error);
    });
  });
}
