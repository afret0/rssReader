import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'login_check.dart';

class WeiboQr {
  final String qrid;
  final String imageUrl;
  const WeiboQr({required this.qrid, required this.imageUrl});
}

class WeiboLogin {
  final http.Client client;
  static const timeout = Duration(seconds: 15);
  static const _ua =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const _mobileUa =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
  static const _headers = {
    'User-Agent': _ua,
    'Referer': 'https://passport.weibo.com/',
  };
  static const _cookieAttrNames = {
    'expires',
    'path',
    'domain',
    'max-age',
    'secure',
    'httponly',
    'samesite',
    'priority',
    'partitioned',
  };
  WeiboLogin(this.client);

  Future<WeiboQr> generate() async {
    final resp = await client
        .get(
          Uri.https('login.sina.com.cn', '/sso/qrcode/image', {
            'entry': 'miniblog',
            'size': '180',
            'callback': 'STK_${DateTime.now().millisecondsSinceEpoch}',
          }),
          headers: _headers,
        )
        .timeout(timeout);
    final data = _jsonp(resp.body);
    if (data['retcode'] != 20000000) {
      throw StateError('qrcode generate failed');
    }
    final d = data['data'] as Map;
    var image = d['image'] as String;
    if (image.startsWith('//')) image = 'https:$image';
    return WeiboQr(qrid: d['qrid'] as String, imageUrl: image);
  }

  Future<String> poll(String qrid) async {
    http.Response resp;
    try {
      resp = await client
          .get(
            Uri.https('login.sina.com.cn', '/sso/qrcode/check', {
              'entry': 'miniblog',
              'qrid': qrid,
              'callback': 'STK_${DateTime.now().millisecondsSinceEpoch}',
            }),
            headers: _headers,
          )
          .timeout(timeout);
    } catch (e) {
      debugPrint('skip, 微博扫码轮询网络失败, 下一轮重试, err: $e');
      return 'waiting';
    }
    final data = _jsonp(resp.body);
    final code = data['retcode'];
    if (code != 50114001 && code != 20000000) {
      debugPrint('skip, 微博扫码状态, retcode: $code, msg: ${data['msg']}');
    }
    if (code == 20000000) {
      final d = data['data'] as Map?;
      final alt = d?['alt'];
      final url = d?['url'];
      try {
        if (alt is String && alt.isNotEmpty) {
          return await _exchange(alt) ?? 'error';
        }
        if (url is String && url.isNotEmpty) {
          return await _exchangeUrl(url) ?? 'error';
        }
        debugPrint('fail, 微博扫码成功但无alt/url, keys: ${d?.keys.join(',')}');
        return 'error';
      } catch (e) {
        debugPrint('fail, 微博扫码换票失败, err: $e');
        return 'error';
      }
    }
    if (code == 50114002) return 'scanned';
    if (code == 50114003 || code == 50114004 || code == 50114015) {
      return 'expired';
    }
    return 'waiting';
  }

  Future<String?> _exchange(String alt) async {
    final resp = await client
        .get(
          Uri.https('login.sina.com.cn', '/sso/login.php', {
            'entry': 'miniblog',
            'returntype': 'TEXT',
            'crossdomain': '1',
            'cdult': '3',
            'domain': 'weibo.cn',
            'alt': alt,
            'savestate': '30',
            'callback': 'STK_${DateTime.now().millisecondsSinceEpoch}',
          }),
          headers: _headers,
        )
        .timeout(timeout);
    final cookies = <String, String>{};
    final cnCookies = <String, String>{};
    _collectCookies(resp.headers['set-cookie'], cookies);
    final data = _payload(resp.body);
    final urls =
        (data['crossDomainUrlList'] as List?)?.whereType<String>().toList() ??
        const [];
    for (var i = 0; i < urls.length; i++) {
      final url = i == 0 ? '${urls[i]}&action=login' : urls[i];
      await _followCollect(url, cookies, cnCookies);
    }
    final context =
        'retcode: ${data['retcode']}, '
        'hops: ${urls.map((u) => Uri.tryParse(u)?.host).join(',')}';
    if ((cnCookies['SUB'] ?? '').isNotEmpty) {
      final r = await _finish(cnCookies, '$context, jar: weibo.cn');
      if (r != null) return r;
    }
    return _finish(cookies, '$context, jar: merged');
  }

  Future<String?> _exchangeUrl(String url) async {
    final cookies = <String, String>{};
    final cnCookies = <String, String>{};
    await _followCollect(url, cookies, cnCookies);
    if ((cnCookies['SUB'] ?? '').isNotEmpty) {
      final r = await _finish(cnCookies, 'url跳转, jar: weibo.cn');
      if (r != null) return r;
    }
    return _finish(cookies, 'url跳转, jar: merged');
  }

  Future<String?> _finish(Map<String, String> cookies, String context) async {
    if ((cookies['SUB'] ?? '').isEmpty) {
      debugPrint(
        'fail, 微博扫码换票未拿到SUB, $context, names: ${cookies.keys.join(',')}',
      );
      return null;
    }
    final cookie = cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
    if (!await validate(cookie)) {
      debugPrint(
        'skip, 微博cookie验证未登录, $context, names: ${cookies.keys.join(',')}',
      );
      return null;
    }
    return cookie;
  }

  Future<void> _followCollect(
    String url,
    Map<String, String> cookies,
    Map<String, String> cnCookies,
  ) async {
    var uri = Uri.tryParse(url);
    for (var hop = 0; hop < 5 && uri != null; hop++) {
      final req = http.Request('GET', uri)
        ..headers.addAll(_headers)
        ..followRedirects = false;
      final resp = await client.send(req).timeout(timeout);
      _collectCookies(resp.headers['set-cookie'], cookies);
      if (uri.host.endsWith('weibo.cn')) {
        _collectCookies(resp.headers['set-cookie'], cnCookies);
      }
      await resp.stream.drain<void>();
      final loc = resp.headers['location'];
      if (resp.statusCode < 300 ||
          resp.statusCode >= 400 ||
          loc == null ||
          loc.isEmpty) {
        return;
      }
      uri = uri.resolve(loc);
    }
  }

  static void _collectCookies(String? joined, Map<String, String> out) {
    if (joined == null || joined.isEmpty) return;
    for (final m in RegExp(r'([A-Za-z0-9_-]+)=([^;,]*)').allMatches(joined)) {
      final name = m.group(1)!;
      if (_cookieAttrNames.contains(name.toLowerCase())) continue;
      final value = m.group(2)!.trim();
      if (value.isEmpty || value == 'deleted') continue;
      out[name] = value;
    }
  }

  Future<LoginCheck> check(String cookie) async {
    http.Response resp;
    try {
      resp = await client
          .get(
            Uri.parse('https://m.weibo.cn/api/config'),
            headers: {
              'User-Agent': _mobileUa,
              'Referer': 'https://m.weibo.cn/',
              'X-Requested-With': 'XMLHttpRequest',
              'Cookie': cookie,
            },
          )
          .timeout(timeout);
    } catch (e) {
      debugPrint('skip, 微博登录检测网络失败, err: $e');
      return LoginCheck.error;
    }
    Object? data;
    try {
      data = jsonDecode(utf8.decode(resp.bodyBytes));
    } on FormatException catch (e) {
      debugPrint('skip, 微博登录检测响应非JSON, err: $e');
      return LoginCheck.error;
    }
    if (data is! Map || data['ok'] != 1) {
      debugPrint(
        'skip, 微博登录检测接口异常, ok: ${data is Map ? data['ok'] : '?'}',
      );
      return LoginCheck.error;
    }
    final login = (data['data'] as Map?)?['login'] == true;
    return login ? LoginCheck.valid : LoginCheck.expired;
  }

  Future<bool> validate(String cookie) async {
    final resp = await client
        .get(
          Uri.parse('https://m.weibo.cn/api/config'),
          headers: {
            'User-Agent': _mobileUa,
            'Referer': 'https://m.weibo.cn/',
            'X-Requested-With': 'XMLHttpRequest',
            'Cookie': cookie,
          },
        )
        .timeout(timeout);
    final data = jsonDecode(utf8.decode(resp.bodyBytes));
    return data is Map &&
        data['ok'] == 1 &&
        (data['data'] as Map?)?['login'] == true;
  }

  static Map<String, dynamic> _payload(String body) {
    final t = body.trim();
    if (t.startsWith('{')) {
      final data = jsonDecode(t);
      if (data is! Map<String, dynamic>) throw StateError('bad json payload');
      return data;
    }
    return _jsonp(body);
  }

  static Map<String, dynamic> _jsonp(String body) {
    final start = body.indexOf('(');
    final end = body.lastIndexOf(')');
    if (start < 0 || end <= start) throw StateError('bad jsonp response');
    final data = jsonDecode(body.substring(start + 1, end));
    if (data is! Map<String, dynamic>) throw StateError('bad jsonp payload');
    return data;
  }
}