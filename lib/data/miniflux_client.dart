import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class MinifluxException implements Exception {
  final String message;
  MinifluxException(this.message);

  @override
  String toString() => message;
}

class MinifluxFeed {
  final int id;
  final String title;
  final String feedUrl;
  final String siteUrl;
  final String categoryTitle;
  final int checkedAtMs;
  final String parsingError;
  final int parsingErrorCount;

  MinifluxFeed({
    required this.id,
    required this.title,
    required this.feedUrl,
    required this.siteUrl,
    required this.categoryTitle,
    required this.checkedAtMs,
    required this.parsingError,
    required this.parsingErrorCount,
  });

  factory MinifluxFeed.fromJson(Map<String, dynamic> json) {
    final category = json['category'];
    return MinifluxFeed(
      id: (json['id'] as num).toInt(),
      title: json['title'] as String? ?? '',
      feedUrl: json['feed_url'] as String? ?? '',
      siteUrl: json['site_url'] as String? ?? '',
      categoryTitle: category is Map<String, dynamic>
          ? category['title'] as String? ?? ''
          : '',
      checkedAtMs:
          DateTime.tryParse(json['checked_at'] as String? ?? '')
              ?.millisecondsSinceEpoch ??
          0,
      parsingError: json['parsing_error_message'] as String? ?? '',
      parsingErrorCount: (json['parsing_error_count'] as num? ?? 0).toInt(),
    );
  }
}

const List<String> rsshubEquivalentAuthorities = [
  '127.0.0.1:1200',
  '121.40.66.234:11200',
];

String feedMatchKey(String raw) {
  var url = raw.trim();
  if (url.isEmpty) return '';
  if (!url.contains('://')) url = 'https://$url';
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return url.toLowerCase();
  var authority = '${uri.host.toLowerCase()}:${uri.port}';
  if (rsshubEquivalentAuthorities.contains(authority)) {
    authority = rsshubEquivalentAuthorities.first;
  }
  var path = uri.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  final key = '${uri.scheme.toLowerCase()}://$authority$path';
  return uri.query.isEmpty ? key : '$key?${uri.query}';
}

class MinifluxClient {
  final String baseUrl;
  final String username;
  final String password;
  final http.Client client;
  static const requestTimeout = Duration(seconds: 15);

  MinifluxClient({
    required this.baseUrl,
    required this.username,
    required this.password,
    http.Client? client,
  }) : client = client ?? http.Client();

  static String normalizeBaseUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) throw MinifluxException('server address is empty');
    if (!url.contains('://')) url = 'http://$url';
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      throw MinifluxException('invalid server address');
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw MinifluxException('only http/https addresses are supported');
    }
    var base = uri.toString();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  Map<String, String> get _authHeaders => {
    'Authorization':
        'Basic ${base64Encode(utf8.encode('$username:$password'))}',
    'Accept': 'application/json',
  };

  Future<void> verify() async {
    final resp = await _send('GET', '/v1/me');
    _ensure(resp, const {200});
  }

  Future<List<MinifluxFeed>> listFeeds() async {
    final resp = await _send('GET', '/v1/feeds');
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! List) {
      throw MinifluxException('unexpected response from server');
    }
    return decoded
        .whereType<Map<String, dynamic>>()
        .map(MinifluxFeed.fromJson)
        .toList();
  }

  Future<void> deleteFeed(int id) async {
    final resp = await _send('DELETE', '/v1/feeds/$id');
    _ensure(resp, const {204});
  }

  Future<http.Response> _send(String method, String path) async {
    final uri = Uri.parse('$baseUrl$path');
    try {
      final request = http.Request(method, uri)..headers.addAll(_authHeaders);
      final streamed = await client.send(request).timeout(requestTimeout);
      return await http.Response.fromStream(streamed);
    } on TimeoutException {
      throw MinifluxException('request timeout');
    } on http.ClientException {
      throw MinifluxException('network error');
    }
  }

  void _ensure(http.Response resp, Set<int> ok) {
    if (ok.contains(resp.statusCode)) return;
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw MinifluxException('invalid username or password');
    }
    if (resp.statusCode == 404) {
      throw MinifluxException('feed not found on server');
    }
    throw MinifluxException(
      'server returned HTTP ${resp.statusCode}${_serverMessage(resp)}',
    );
  }

  String _serverMessage(http.Response resp) {
    try {
      final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map<String, dynamic>) {
        final message = decoded['error_message'];
        if (message is String && message.isNotEmpty) return ': $message';
      }
    } catch (_) {}
    return '';
  }
}
