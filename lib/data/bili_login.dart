import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class BiliQr {
  final String url;
  final String key;
  const BiliQr({required this.url, required this.key});
}

class BiliLogin {
  final http.Client client;
  static const _ua =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const _headers = {
    'User-Agent': _ua,
    'Referer': 'https://www.bilibili.com/',
  };
  BiliLogin(this.client);

  Future<BiliQr> generate() async {
    final resp = await client
        .get(
          Uri.parse(
            'https://passport.bilibili.com/x/passport-login/web/qrcode/generate',
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 15));
    final data = jsonDecode(resp.body);
    if (data is! Map || data['code'] != 0) {
      throw StateError('qrcode generate failed');
    }
    final d = data['data'] as Map;
    return BiliQr(url: d['url'] as String, key: d['qrcode_key'] as String);
  }

  Future<String> poll(String key) async {
    final resp = await client
        .get(
          Uri.parse(
            'https://passport.bilibili.com/x/passport-login/web/qrcode/poll'
            '?qrcode_key=$key',
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 15));
    final data = jsonDecode(resp.body);
    if (data is! Map || data['code'] != 0) return 'error';
    final d = data['data'] as Map;
    final code = d['code'];
    if (code == 86038) return 'expired';
    if (code == 86090) return 'scanned';
    if (code != 0) return 'waiting';
    final cookies = resp.headers['set-cookie'] ?? '';
    final m = RegExp(r'SESSDATA=([^;,\s]+)').firstMatch(cookies);
    if (m != null) return m.group(1)!;
    final url = (d['url'] as String?) ?? '';
    final um = RegExp(r'SESSDATA=([^&\s]+)').firstMatch(url);
    if (um != null) return Uri.decodeComponent(um.group(1)!);
    return 'error';
  }

  Future<bool> validate(String sessdata) async {
    final resp = await client
        .get(
          Uri.parse('https://api.bilibili.com/x/web-interface/nav'),
          headers: {..._headers, 'Cookie': 'SESSDATA=$sessdata'},
        )
        .timeout(const Duration(seconds: 15));
    final data = jsonDecode(resp.body);
    if (data is! Map || data['code'] != 0) return false;
    return (data['data'] as Map?)?['isLogin'] == true;
  }
}