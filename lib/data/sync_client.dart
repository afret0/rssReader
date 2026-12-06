import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'sync_model.dart';

abstract class SyncClient {
  Future<String?> download();
  Future<void> upload(String body);
  Future<void> verify();
  void close();
}

const _requestTimeout = Duration(seconds: 30);

Future<http.Response> _sendRequest(
  http.Client client,
  String method,
  Uri uri, {
  Map<String, String> headers = const {},
  List<int>? body,
}) async {
  try {
    final request = http.Request(method, uri)
      ..headers.addAll(headers)
      ..followRedirects = false;
    if (body != null) request.bodyBytes = body;
    final streamed = await client.send(request).timeout(_requestTimeout);
    return await http.Response.fromStream(streamed);
  } on TimeoutException {
    throw SyncFeedException('request timeout');
  } on http.ClientException {
    throw SyncFeedException('network error');
  }
}

String _s3PathStyleBase(String raw) {
  var url = raw.trim();
  if (url.isEmpty) throw SyncFeedException('endpoint is empty');
  if (!url.contains('://')) url = 'https://$url';
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) {
    throw SyncFeedException('invalid endpoint');
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw SyncFeedException('only http/https endpoints are supported');
  }
  var base = '${uri.scheme}://${uri.host}';
  if (uri.hasPort) base += ':${uri.port}';
  return base;
}

class S3SyncClient implements SyncClient {
  final String endpoint;
  final String region;
  final String bucket;
  final String accessKey;
  final String secretKey;
  final http.Client client;
  final DateTime Function() now;

  S3SyncClient({
    required String endpoint,
    required String region,
    required this.bucket,
    required this.accessKey,
    required this.secretKey,
    http.Client? client,
    DateTime Function()? now,
  }) : endpoint = _s3PathStyleBase(endpoint),
       region = region.trim().isEmpty ? 'us-east-1' : region.trim(),
       client = client ?? http.Client(),
       now = now ?? DateTime.now {
    if (bucket.trim().isEmpty) throw SyncFeedException('bucket is empty');
    if (accessKey.isEmpty) throw SyncFeedException('access key is empty');
    if (secretKey.isEmpty) throw SyncFeedException('secret key is empty');
  }

  String get _basePath => '$endpoint/${Uri.encodeComponent(bucket.trim())}';

  String get _objectUrl => '$_basePath/$syncFileName';

  @override
  Future<String?> download() async {
    final resp = await _signed('GET', _objectUrl, '', const []);
    if (resp.statusCode == 200) return utf8.decode(resp.bodyBytes);
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> upload(String body) async {
    final bytes = utf8.encode(body);
    final resp = await _signed(
      'PUT',
      _objectUrl,
      '',
      bytes,
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 200 || resp.statusCode == 201) return;
    throw _httpError(resp);
  }

  @override
  Future<void> verify() async {
    final resp = await _signed('GET', '$_basePath/', 'list-type=2&max-keys=1', const []);
    if (resp.statusCode == 200) return;
    if (resp.statusCode == 404) {
      throw SyncFeedException('bucket not found on endpoint');
    }
    throw _httpError(resp);
  }

  Future<http.Response> _signed(
    String method,
    String url,
    String canonicalQuery,
    List<int> payload, {
    String contentType = '',
  }) async {
    final uri = Uri.parse(canonicalQuery.isEmpty ? url : '$url?$canonicalQuery');
    final t = now().toUtc();
    final amzDate = '${_d4(t.year)}${_d2(t.month)}${_d2(t.day)}'
        'T${_d2(t.hour)}${_d2(t.minute)}${_d2(t.second)}Z';
    final dateStamp = amzDate.substring(0, 8);
    final host = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    final payloadHash = sha256.convert(payload).toString();
    final headers = <String, String>{
      'host': host,
      'x-amz-content-sha256': payloadHash,
      'x-amz-date': amzDate,
      if (contentType.isNotEmpty) 'content-type': contentType,
    };
    final sortedNames = headers.keys.toList()..sort();
    final canonicalHeaders =
        sortedNames.map((n) => '$n:${headers[n]}\n').join();
    final signedHeaders = sortedNames.join(';');
    final canonicalRequest = [
      method,
      uri.path,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join('\n');
    final scope = '$dateStamp/$region/s3/aws4_request';
    final stringToSign = [
      'AWS4-HMAC-SHA256',
      amzDate,
      scope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');
    var key = _hmac(utf8.encode('AWS4$secretKey'), dateStamp);
    key = _hmac(key, region);
    key = _hmac(key, 's3');
    key = _hmac(key, 'aws4_request');
    final signature = _hmacHex(key, stringToSign);
    final authorization = 'AWS4-HMAC-SHA256 '
        'Credential=$accessKey/$scope, '
        'SignedHeaders=$signedHeaders, Signature=$signature';
    return _sendRequest(client, method, uri, headers: {
      'x-amz-content-sha256': payloadHash,
      'x-amz-date': amzDate,
      if (contentType.isNotEmpty) 'content-type': contentType,
      'Authorization': authorization,
    }, body: payload);
  }

  SyncFeedException _httpError(http.Response resp) {
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      return SyncFeedException(
        'access denied, check keys and bucket policy'
        '${_s3Message(resp)}',
      );
    }
    return SyncFeedException(
      'server returned HTTP ${resp.statusCode}${_s3Message(resp)}',
    );
  }

  String _s3Message(http.Response resp) {
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    final match = RegExp(r'<Message>(.*?)</Message>', dotAll: true)
        .firstMatch(body);
    final msg = match?.group(1)?.trim() ?? '';
    return msg.isEmpty ? '' : ': $msg';
  }

  @override
  void close() => client.close();
}

List<int> _hmac(List<int> key, String data) =>
    Hmac(sha256, key).convert(utf8.encode(data)).bytes;

String _hmacHex(List<int> key, String data) =>
    Hmac(sha256, key).convert(utf8.encode(data)).toString();

String _d2(int v) => v.toString().padLeft(2, '0');
String _d4(int v) => v.toString().padLeft(4, '0');

class WebDavSyncClient implements SyncClient {
  final String baseUrl;
  final String username;
  final String password;
  final http.Client client;

  WebDavSyncClient({
    required String baseUrl,
    required this.username,
    required this.password,
    http.Client? client,
  }) : baseUrl = _normalizeDirUrl(baseUrl),
       client = client ?? http.Client() {
    if (username.isEmpty) throw SyncFeedException('username is empty');
    if (password.isEmpty) throw SyncFeedException('password is empty');
  }

  static String _normalizeDirUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) throw SyncFeedException('server directory is empty');
    if (!url.contains('://')) url = 'https://$url';
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      throw SyncFeedException('invalid server directory');
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw SyncFeedException('only http/https addresses are supported');
    }
    var base = uri.toString();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  String get _fileUrl => '$baseUrl/$syncFileName';

  Map<String, String> get _headers => {
    'Authorization':
        'Basic ${base64Encode(utf8.encode('$username:$password'))}',
  };

  @override
  Future<String?> download() async {
    final resp = await _send('GET', _fileUrl);
    if (resp.statusCode == 200) return utf8.decode(resp.bodyBytes);
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> upload(String body) async {
    var resp = await _send(
      'PUT',
      _fileUrl,
      body: utf8.encode(body),
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 404 || resp.statusCode == 409) {
      await _mkcolChain();
      resp = await _send(
        'PUT',
        _fileUrl,
        body: utf8.encode(body),
        contentType: 'application/json; charset=utf-8',
      );
    }
    if (resp.statusCode == 200 ||
        resp.statusCode == 201 ||
        resp.statusCode == 204) {
      return;
    }
    throw _httpError(resp);
  }

  Future<void> _mkcolChain() async {
    final uri = Uri.parse(baseUrl);
    final segments =
        uri.pathSegments.where((s) => s.isNotEmpty).toList();
    var path = '';
    for (final segment in segments) {
      path += '/${Uri.encodeComponent(segment)}';
      final origin = '${uri.scheme}://${uri.host}'
          '${uri.hasPort ? ':${uri.port}' : ''}';
      final resp = await _send('MKCOL', '$origin$path');
      if (resp.statusCode == 201 || resp.statusCode == 405) continue;
      throw _httpError(resp);
    }
  }

  @override
  Future<void> verify() async {
    final resp = await _send('PROPFIND', baseUrl, extra: {'Depth': '0'});
    if (resp.statusCode == 207 || resp.statusCode == 200) return;
    if (resp.statusCode == 401) {
      throw SyncFeedException('invalid username or password');
    }
    final probe = await _send('GET', baseUrl);
    if (probe.statusCode == 401) {
      throw SyncFeedException('invalid username or password');
    }
    if (probe.statusCode == 404) {
      throw SyncFeedException('directory not found on server');
    }
    if (probe.statusCode >= 200 && probe.statusCode < 400) return;
    throw _httpError(probe);
  }

  Future<http.Response> _send(
    String method,
    String url, {
    List<int>? body,
    String contentType = '',
    Map<String, String> extra = const {},
  }) {
    return _sendRequest(client, method, Uri.parse(url), headers: {
      ..._headers,
      if (contentType.isNotEmpty) 'content-type': contentType,
      ...extra,
    }, body: body);
  }

  SyncFeedException _httpError(http.Response resp) {
    if (resp.statusCode == 401) {
      return SyncFeedException('invalid username or password');
    }
    if (resp.statusCode == 403) {
      return SyncFeedException('access denied by server');
    }
    return SyncFeedException('server returned HTTP ${resp.statusCode}');
  }

  @override
  void close() => client.close();
}
