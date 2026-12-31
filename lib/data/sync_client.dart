import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

const String syncRootDirName = 'rssReader_history';
const int syncMaxListPages = 50;

class SyncFeedException implements Exception {
  final String message;
  SyncFeedException(this.message);

  @override
  String toString() => message;
}

class SyncSegmentMeta {
  final String name;
  final int seq;
  const SyncSegmentMeta(this.name, this.seq);

  static String nameOf(int seq) => '${seq.toString().padLeft(12, '0')}.json';

  static SyncSegmentMeta? tryParse(String name) {
    final match = RegExp(r'^(\d{12})\.json$').firstMatch(name);
    if (match == null) return null;
    return SyncSegmentMeta(name, int.parse(match.group(1)!));
  }
}

class SyncHead {
  final int seq;
  final int base;
  const SyncHead(this.seq, this.base);

  String encode() => jsonEncode({'v': 1, 'seq': seq, 'base': base});

  static SyncHead? tryDecode(String? body) {
    if (body == null || body.isEmpty) return null;
    try {
      final dynamic decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) return null;
      final seq = decoded['seq'];
      final base = decoded['base'];
      if (seq is! int || seq < 0) return null;
      return SyncHead(seq, base is int && base >= 0 ? base : 0);
    } catch (_) {
      return null;
    }
  }
}

abstract class HistorySyncClient {
  Future<List<String>> devices();
  Future<SyncHead?> getHead(String device);
  Future<void> putHead(String device, SyncHead head);
  Future<List<SyncSegmentMeta>> listSegments(String device);
  Future<String?> getSegment(String device, String name);
  Future<void> putSegment(String device, String name, String body);
  Future<void> deleteSegment(String device, String name);
  Future<String?> getRootObject(String name);
  Future<void> putRootObject(String name, String body);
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
    return await http.Response.fromStream(streamed).timeout(_requestTimeout);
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

String _xmlText(String block, String tag) {
  final match = RegExp(
    '<(?:\\w+:)?$tag>(.*?)</(?:\\w+:)?$tag>',
    dotAll: true,
  ).firstMatch(block);
  return match?.group(1)?.trim() ?? '';
}

Iterable<String> _xmlBlocks(String body, String tag) {
  return RegExp(
    '<(?:\\w+:)?$tag\\b[^>]*>(.*?)</(?:\\w+:)?$tag>',
    dotAll: true,
  ).allMatches(body).map((m) => m.group(1)!);
}

String _xmlUnescape(String raw) => raw
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");

class S3HistorySyncClient implements HistorySyncClient {
  final String endpoint;
  final String region;
  final String bucket;
  final String accessKey;
  final String secretKey;
  final http.Client client;
  final DateTime Function() now;

  S3HistorySyncClient({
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

  String _objectUrl(String device, String name) =>
      '$_basePath/$syncRootDirName/$device/$name';

  String _rootObjectUrl(String name) => '$_basePath/$syncRootDirName/$name';

  @override
  Future<String?> getRootObject(String name) async {
    final resp = await _signed('GET', _rootObjectUrl(name), '', const []);
    if (resp.statusCode == 200) return utf8.decode(resp.bodyBytes);
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> putRootObject(String name, String body) async {
    final resp = await _signed(
      'PUT',
      _rootObjectUrl(name),
      '',
      utf8.encode(body),
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 200 || resp.statusCode == 201) return;
    throw _httpError(resp);
  }

  @override
  Future<List<String>> devices() async {
    final query = 'delimiter=%2F&list-type=2'
        '&prefix=${Uri.encodeComponent('$syncRootDirName/')}';
    final resp = await _signed('GET', '$_basePath/', query, const []);
    if (resp.statusCode != 200) throw _httpError(resp);
    final body = utf8.decode(resp.bodyBytes);
    final result = <String>[];
    for (final block in _xmlBlocks(body, 'CommonPrefixes')) {
      final prefix = _xmlUnescape(_xmlText(block, 'Prefix'));
      final parts = prefix.split('/').where((s) => s.isNotEmpty).toList();
      if (parts.length == 2 && parts.first == syncRootDirName) {
        result.add(parts.last);
      }
    }
    return result;
  }

  @override
  Future<SyncHead?> getHead(String device) async {
    final resp = await _signed(
      'GET',
      _objectUrl(device, 'head.json'),
      '',
      const [],
    );
    if (resp.statusCode == 200) {
      return SyncHead.tryDecode(utf8.decode(resp.bodyBytes));
    }
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> putHead(String device, SyncHead head) async {
    final resp = await _signed(
      'PUT',
      _objectUrl(device, 'head.json'),
      '',
      utf8.encode(head.encode()),
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 200 || resp.statusCode == 201) return;
    throw _httpError(resp);
  }

  @override
  Future<List<SyncSegmentMeta>> listSegments(String device) async {
    final prefix = Uri.encodeComponent('$syncRootDirName/$device/');
    final result = <SyncSegmentMeta>[];
    String? token;
    for (var page = 0; page < syncMaxListPages; page++) {
      var query = 'list-type=2&max-keys=1000&prefix=$prefix';
      if (token != null) {
        query = 'continuation-token=${Uri.encodeComponent(token)}&$query';
      }
      final resp = await _signed('GET', '$_basePath/', query, const []);
      if (resp.statusCode != 200) throw _httpError(resp);
      final body = utf8.decode(resp.bodyBytes);
      for (final block in _xmlBlocks(body, 'Contents')) {
        final key = _xmlUnescape(_xmlText(block, 'Key'));
        final name = key.split('/').last;
        final meta = SyncSegmentMeta.tryParse(name);
        if (meta != null) result.add(meta);
      }
      if (!body.contains('<IsTruncated>true</IsTruncated>')) break;
      token = _xmlUnescape(_xmlText(body, 'NextContinuationToken'));
      if (token.isEmpty) break;
    }
    return result;
  }

  @override
  Future<String?> getSegment(String device, String name) async {
    final resp =
        await _signed('GET', _objectUrl(device, name), '', const []);
    if (resp.statusCode == 200) return utf8.decode(resp.bodyBytes);
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> putSegment(String device, String name, String body) async {
    final resp = await _signed(
      'PUT',
      _objectUrl(device, name),
      '',
      utf8.encode(body),
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 200 || resp.statusCode == 201) return;
    throw _httpError(resp);
  }

  @override
  Future<void> deleteSegment(String device, String name) async {
    final resp =
        await _signed('DELETE', _objectUrl(device, name), '', const []);
    if (resp.statusCode == 200 ||
        resp.statusCode == 204 ||
        resp.statusCode == 404) {
      return;
    }
    throw _httpError(resp);
  }

  @override
  Future<void> verify() async {
    final resp =
        await _signed('GET', '$_basePath/', 'list-type=2&max-keys=1', const []);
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
        'access denied, check keys and bucket policy${_s3Message(resp)}',
      );
    }
    return SyncFeedException(
      'server returned HTTP ${resp.statusCode}${_s3Message(resp)}',
    );
  }

  String _s3Message(http.Response resp) {
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    final msg = _xmlText(body, 'Message');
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

class WebDavHistorySyncClient implements HistorySyncClient {
  final String baseUrl;
  final String username;
  final String password;
  final http.Client client;

  WebDavHistorySyncClient({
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

  String get _rootUrl => '$baseUrl/$syncRootDirName';

  String _deviceUrl(String device) => '$_rootUrl/$device';

  String _fileUrl(String device, String name) =>
      '${_deviceUrl(device)}/$name';

  String _rootObjectUrl(String name) => '$_rootUrl/$name';

  @override
  Future<String?> getRootObject(String name) async {
    final resp = await _send('GET', _rootObjectUrl(name));
    if (resp.statusCode == 200) return utf8.decode(resp.bodyBytes);
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> putRootObject(String name, String body) async {
    final bytes = utf8.encode(body);
    var resp = await _send(
      'PUT',
      _rootObjectUrl(name),
      body: bytes,
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 404 || resp.statusCode == 409) {
      await _mkcolChain(_rootUrl);
      resp = await _send(
        'PUT',
        _rootObjectUrl(name),
        body: bytes,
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

  Map<String, String> get _headers => {
    'Authorization':
        'Basic ${base64Encode(utf8.encode('$username:$password'))}',
  };

  List<({String path, bool isDir})> _parsePropfind(String body) {
    final result = <({String path, bool isDir})>[];
    for (final block in _xmlBlocks(body, 'response')) {
      final href = _xmlUnescape(_xmlText(block, 'href'));
      if (href.isEmpty) continue;
      final uri = Uri.tryParse(href);
      if (uri == null) continue;
      final path =
          '/${uri.pathSegments.where((s) => s.isNotEmpty).join('/')}';
      final isDir = RegExp(
        '<(?:\\w+:)?collection\\b',
      ).hasMatch(_xmlText(block, 'resourcetype'));
      result.add((path: path, isDir: isDir));
    }
    return result;
  }

  String _pathOf(String url) {
    final uri = Uri.parse(url);
    return '/${uri.pathSegments.where((s) => s.isNotEmpty).join('/')}';
  }

  @override
  Future<List<String>> devices() async {
    final resp = await _send('PROPFIND', _rootUrl, extra: {'Depth': '1'});
    if (resp.statusCode == 404 || resp.statusCode == 409) return [];
    if (resp.statusCode != 207 && resp.statusCode != 200) {
      throw _httpError(resp);
    }
    final rootPath = _pathOf(_rootUrl);
    final result = <String>[];
    for (final entry in _parsePropfind(utf8.decode(resp.bodyBytes))) {
      if (!entry.isDir || entry.path == rootPath) continue;
      if (!entry.path.startsWith('$rootPath/')) continue;
      final rest = entry.path.substring(rootPath.length + 1);
      if (rest.isNotEmpty && !rest.contains('/')) result.add(rest);
    }
    return result;
  }

  @override
  Future<SyncHead?> getHead(String device) async {
    final resp = await _send('GET', _fileUrl(device, 'head.json'));
    if (resp.statusCode == 200) {
      return SyncHead.tryDecode(utf8.decode(resp.bodyBytes));
    }
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> putHead(String device, SyncHead head) async {
    final bytes = utf8.encode(head.encode());
    var resp = await _send(
      'PUT',
      _fileUrl(device, 'head.json'),
      body: bytes,
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 404 || resp.statusCode == 409) {
      await _mkcolChain(_deviceUrl(device));
      resp = await _send(
        'PUT',
        _fileUrl(device, 'head.json'),
        body: bytes,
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

  @override
  Future<List<SyncSegmentMeta>> listSegments(String device) async {
    final resp =
        await _send('PROPFIND', _deviceUrl(device), extra: {'Depth': '1'});
    if (resp.statusCode == 404 || resp.statusCode == 409) return [];
    if (resp.statusCode != 207 && resp.statusCode != 200) {
      throw _httpError(resp);
    }
    final result = <SyncSegmentMeta>[];
    for (final entry in _parsePropfind(utf8.decode(resp.bodyBytes))) {
      if (entry.isDir) continue;
      final meta = SyncSegmentMeta.tryParse(entry.path.split('/').last);
      if (meta != null) result.add(meta);
    }
    return result;
  }

  @override
  Future<String?> getSegment(String device, String name) async {
    final resp = await _send('GET', _fileUrl(device, name));
    if (resp.statusCode == 200) return utf8.decode(resp.bodyBytes);
    if (resp.statusCode == 404) return null;
    throw _httpError(resp);
  }

  @override
  Future<void> putSegment(String device, String name, String body) async {
    final bytes = utf8.encode(body);
    var resp = await _send(
      'PUT',
      _fileUrl(device, name),
      body: bytes,
      contentType: 'application/json; charset=utf-8',
    );
    if (resp.statusCode == 404 || resp.statusCode == 409) {
      await _mkcolChain(_deviceUrl(device));
      resp = await _send(
        'PUT',
        _fileUrl(device, name),
        body: bytes,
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

  Future<void> _mkcolChain(String url) async {
    final uri = Uri.parse(url);
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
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
  Future<void> deleteSegment(String device, String name) async {
    final resp = await _send('DELETE', _fileUrl(device, name));
    if (resp.statusCode == 200 ||
        resp.statusCode == 204 ||
        resp.statusCode == 404) {
      return;
    }
    throw _httpError(resp);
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
      throw SyncFeedException('invalid username or password');
    }
    if (resp.statusCode == 403) {
      throw SyncFeedException('access denied by server');
    }
    return SyncFeedException('server returned HTTP ${resp.statusCode}');
  }

  @override
  void close() => client.close();
}