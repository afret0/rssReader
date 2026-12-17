import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/login_check.dart';
import 'package:rss_reader/data/weibo_login.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/ui/weibo_login_dialog.dart';

String _jsonp(Map<String, dynamic> body) =>
    'window.STK_1 && STK_1(${jsonEncode(body)});';

http.Response _ok(String body, {Map<String, String>? headers}) =>
    http.Response.bytes(utf8.encode(body), 200, headers: headers ?? {});

void main() {
  group('WeiboLogin.generate', () {
    test('parses jsonp qrid and protocol-relative image', () async {
      late http.Request seen;
      final client = MockClient((req) async {
        seen = req;
        return _ok(
          'window.STK_1 && STK_1({"retcode":20000000,"data":{'
          '"qrid":"QR-1..","image":"\\/\\/v2.qr.weibo.cn\\/inf\\/gen?x=1"}});',
        );
      });
      final qr = await WeiboLogin(client).generate();
      expect(qr.qrid, 'QR-1..');
      expect(qr.imageUrl, 'https://v2.qr.weibo.cn/inf/gen?x=1');
      expect(seen.url.host, 'login.sina.com.cn');
      expect(seen.url.path, '/sso/qrcode/image');
      expect(seen.url.queryParameters['entry'], 'miniblog');
    });

    test('non-success retcode throws', () async {
      final client = MockClient(
        (req) async => _ok(_jsonp({'retcode': 500, 'data': null})),
      );
      expect(() => WeiboLogin(client).generate(), throwsStateError);
    });
  });

  group('WeiboLogin.poll', () {
    Future<String> pollWith(Map<String, dynamic> body) => WeiboLogin(
          MockClient((req) async => _ok(_jsonp(body))),
        ).poll('QR-1..');

    test('state codes map to waiting/scanned/expired', () async {
      expect(await pollWith({'retcode': 50114001}), 'waiting');
      expect(await pollWith({'retcode': 50114002}), 'scanned');
      expect(await pollWith({'retcode': 50114003}), 'expired');
      expect(await pollWith({'retcode': 50114004}), 'expired');
      expect(await pollWith({'retcode': 50114015}), 'expired');
    });

    test('network failure keeps waiting for next tick', () async {
      final client = MockClient((req) async => throw Exception('reset'));
      expect(await WeiboLogin(client).poll('QR-1..'), 'waiting');
    });

    test('confirmed exchanges alt across crossdomain hops into cookie',
        () async {
      final seen = <http.BaseRequest>[];
      final client = MockClient((req) async {
        seen.add(req);
        final path = req.url.path;
        if (path == '/sso/qrcode/check') {
          expect(req.url.queryParameters['qrid'], 'QR-1..');
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'alt': 'ALT-1'},
          }));
        }
        if (path == '/sso/login.php') {
          expect(req.url.queryParameters['alt'], 'ALT-1');
          expect(req.url.queryParameters['crossdomain'], '1');
          expect(req.url.queryParameters['callback'], startsWith('STK_'));
          expect(req.url.queryParameters['entry'], 'miniblog');
          expect(req.url.queryParameters['domain'], 'weibo.cn');
          return _ok(
            _jsonp({
              'retcode': 0,
              'nick': 'n',
              'crossDomainUrlList': [
                'https://passport.weibo.com/sso/crossdomain?a=1',
                'https://passport.weibo.cn/sso/crossdomain?b=2',
              ],
            }),
            headers: {'set-cookie': 'SUB=from-login; Path=/'},
          );
        }
        if (req.url.host == 'passport.weibo.com') {
          expect(req.url.queryParameters['action'], 'login');
          return http.Response('', 302, headers: {
            'location': 'https://weibo.com/landing',
            'set-cookie':
                'SUB=sub-w; expires=Thu, 01 Jan 2027 00:00:00 GMT; Path=/; '
                'Domain=.weibo.com, SUBP=subp-w; Path=/',
          });
        }
        if (req.url.host == 'weibo.com') {
          return _ok('', headers: {'set-cookie': 'SSOLoginState=123; Path=/'});
        }
        if (req.url.host == 'passport.weibo.cn') {
          expect(req.url.queryParameters.containsKey('action'), isFalse);
          return _ok('');
        }
        if (req.url.host == 'm.weibo.cn') {
          expect(req.url.path, '/api/config');
          expect(req.headers['X-Requested-With'], 'XMLHttpRequest');
          expect(req.headers['Cookie'], 'SUB=sub-w; SUBP=subp-w; SSOLoginState=123');
          return _ok(jsonEncode({
            'ok': 1,
            'data': {'login': true, 'uid': '1'},
          }));
        }
        throw StateError('unexpected ${req.url}');
      });
      expect(await WeiboLogin(client).poll('QR-1..'),
          'SUB=sub-w; SUBP=subp-w; SSOLoginState=123');
      expect(seen.length, 6);
    });

    test('confirmed without alt follows data.url collecting cookies', () async {
      final seen = <http.BaseRequest>[];
      final client = MockClient((req) async {
        seen.add(req);
        if (req.url.path == '/sso/qrcode/check') {
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'url': 'https://passport.weibo.com/sso/crossdomain?u=1'},
          }));
        }
        if (req.url.host == 'passport.weibo.com') {
          return http.Response('', 302, headers: {
            'location': 'https://weibo.com/landing',
            'set-cookie': 'SUB=sub-w; Path=/, SUBP=subp-w; Path=/',
          });
        }
        if (req.url.host == 'weibo.com') {
          return _ok('');
        }
        if (req.url.host == 'm.weibo.cn') {
          expect(req.headers['Cookie'], 'SUB=sub-w; SUBP=subp-w');
          return _ok(jsonEncode({
            'ok': 1,
            'data': {'login': true},
          }));
        }
        throw StateError('unexpected ${req.url}');
      });
      expect(await WeiboLogin(client).poll('QR-1..'), 'SUB=sub-w; SUBP=subp-w');
      expect(seen.map((r) => r.url.host),
          ['login.sina.com.cn', 'passport.weibo.com', 'weibo.com', 'm.weibo.cn']);
    });

    test('weibo.cn jar preferred over merged when both have SUB', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/sso/qrcode/check') {
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'alt': 'ALT-1'},
          }));
        }
        if (req.url.path == '/sso/login.php') {
          return _ok(_jsonp({
            'retcode': 0,
            'crossDomainUrlList': [
              'https://passport.weibo.cn/sso/crossdomain?a=1',
              'https://passport.weibo.com/sso/crossdomain?b=2',
            ],
          }));
        }
        if (req.url.host == 'passport.weibo.cn') {
          expect(req.url.queryParameters['action'], 'login');
          return _ok('', headers: {'set-cookie': 'SUB=cn-sub; Path=/'});
        }
        if (req.url.host == 'passport.weibo.com') {
          return _ok('', headers: {'set-cookie': 'SUB=com-sub; Path=/'});
        }
        if (req.url.host == 'm.weibo.cn') {
          expect(req.headers['Cookie'], 'SUB=cn-sub');
          return _ok(jsonEncode({
            'ok': 1,
            'data': {'login': true},
          }));
        }
        throw StateError('unexpected ${req.url}');
      });
      expect(await WeiboLogin(client).poll('QR-1..'), 'SUB=cn-sub');
    });

    test('login.php plain json body without jsonp wrapper still exchanges',
        () async {
      final client = MockClient((req) async {
        if (req.url.path == '/sso/qrcode/check') {
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'alt': 'ALT-1'},
          }));
        }
        if (req.url.path == '/sso/login.php') {
          return _ok(
            jsonEncode({'retcode': 0, 'crossDomainUrlList': <String>[]}),
            headers: {'set-cookie': 'SUB=sub-w; Path=/'},
          );
        }
        return _ok(jsonEncode({
          'ok': 1,
          'data': {'login': true},
        }));
      });
      expect(await WeiboLogin(client).poll('QR-1..'), 'SUB=sub-w');
    });

    test('validate not logged in yields error', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/sso/qrcode/check') {
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'alt': 'ALT-1'},
          }));
        }
        if (req.url.path == '/sso/login.php') {
          return _ok(
            _jsonp({'retcode': 0, 'crossDomainUrlList': <String>[]}),
            headers: {'set-cookie': 'SUB=sub-w; Path=/'},
          );
        }
        return _ok(jsonEncode({
          'ok': 1,
          'data': {'login': false},
        }));
      });
      expect(await WeiboLogin(client).poll('QR-1..'), 'error');
    });

    test('missing SUB yields error', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/sso/qrcode/check') {
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'alt': 'ALT-1'},
          }));
        }
        return _ok(_jsonp({'retcode': 0, 'crossDomainUrlList': <String>[]}));
      });
      expect(await WeiboLogin(client).poll('QR-1..'), 'error');
    });
  });

  group('WeiboLogin.validate', () {
    test('sends cookie to m.weibo.cn config', () async {
      late http.Request seen;
      final client = MockClient((req) async {
        seen = req;
        return _ok(jsonEncode({
          'ok': 1,
          'data': {'login': true},
        }));
      });
      expect(await WeiboLogin(client).validate('SUB=x'), isTrue);
      expect(seen.headers['Cookie'], 'SUB=x');
      expect(seen.url.host, 'm.weibo.cn');
    });
  });

  group('WeiboLogin.check', () {
    test('config responses map to valid/expired/error', () async {
      final cases = <(Map<String, dynamic>, LoginCheck)>[
        ({'ok': 1, 'data': {'login': true}}, LoginCheck.valid),
        ({'ok': 1, 'data': {'login': false}}, LoginCheck.expired),
        ({'ok': 0, 'msg': '出错了'}, LoginCheck.error),
      ];
      for (final (body, want) in cases) {
        final client = MockClient((req) async {
          expect(req.url.host, 'm.weibo.cn');
          expect(req.headers['Cookie'], 'SUB=x');
          return _ok(jsonEncode(body));
        });
        expect(await WeiboLogin(client).check('SUB=x'), want);
      }
    });

    test('network failure yields error not expired', () async {
      final client = MockClient((req) async => throw Exception('offline'));
      expect(await WeiboLogin(client).check('SUB=x'), LoginCheck.error);
    });
  });

  group('weibo login dialog', () {
    testWidgets('scan flow stores cookie and closes', (tester) async {
      final db = AppDb(NativeDatabase.memory());
      var stage = 0;
      final client = MockClient((req) async {
        final path = req.url.path;
        if (path == '/sso/qrcode/image') {
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'qrid': 'QR-1..', 'image': '//v2.qr.weibo.cn/x'},
          }));
        }
        if (path == '/sso/qrcode/check') {
          if (stage == 0) return _ok(_jsonp({'retcode': 50114001}));
          if (stage == 1) return _ok(_jsonp({'retcode': 50114002}));
          return _ok(_jsonp({
            'retcode': 20000000,
            'data': {'alt': 'ALT'},
          }));
        }
        if (path == '/sso/login.php') {
          return _ok(
            _jsonp({'retcode': 0, 'crossDomainUrlList': <String>[]}),
            headers: {'set-cookie': 'SUB=sub-w; Path=/'},
          );
        }
        return _ok(jsonEncode({
          'ok': 1,
          'data': {'login': true},
        }));
      });
      final store = AppStore(db, httpClient: client);
      await tester.pumpWidget(MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Builder(
          builder: (context) => FilledButton(
            onPressed: () => showWeiboLoginDialog(context, store),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('用微博 App 扫码登录'), findsOneWidget);
      stage = 1;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('已扫码，请在手机上确认'), findsOneWidget);
      stage = 2;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(store.weiboCookie, 'SUB=sub-w');
      expect(find.text('微博扫码登录'), findsNothing);
      store.dispose();
      await tester.pump(const Duration(milliseconds: 20));
      await db.close();
    });
  });
}