import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class MinifluxException implements Exception {
  final String message;
  final int? statusCode;
  MinifluxException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

class MinifluxFeed {
  final int id;
  final String title;
  final String feedUrl;
  final String siteUrl;
  final int categoryId;
  final String categoryTitle;
  final int checkedAtMs;
  final String parsingError;
  final int parsingErrorCount;

  MinifluxFeed({
    required this.id,
    required this.title,
    required this.feedUrl,
    required this.siteUrl,
    required this.categoryId,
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
      categoryId: category is Map<String, dynamic>
          ? (category['id'] as num? ?? 0).toInt()
          : 0,
      categoryTitle: category is Map<String, dynamic>
          ? category['title'] as String? ?? ''
          : '',
      checkedAtMs: _parseTimeMs(json['checked_at']),
      parsingError: json['parsing_error_message'] as String? ?? '',
      parsingErrorCount: (json['parsing_error_count'] as num? ?? 0).toInt(),
    );
  }
}

int _parseTimeMs(dynamic raw) =>
    DateTime.tryParse(raw as String? ?? '')?.millisecondsSinceEpoch ?? 0;

class MinifluxCategory {
  final int id;
  final String title;
  MinifluxCategory({required this.id, required this.title});

  factory MinifluxCategory.fromJson(Map<String, dynamic> json) =>
      MinifluxCategory(
        id: (json['id'] as num).toInt(),
        title: json['title'] as String? ?? '',
      );
}

class MinifluxEntry {
  final int id;
  final int feedId;
  final String title;
  final String url;
  final String author;
  final String content;
  final bool isRead;
  final bool starred;
  final int publishedAtMs;
  final int changedAtMs;
  final int createdAtMs;

  MinifluxEntry({
    required this.id,
    required this.feedId,
    required this.title,
    required this.url,
    required this.author,
    required this.content,
    required this.isRead,
    required this.starred,
    required this.publishedAtMs,
    required this.changedAtMs,
    required this.createdAtMs,
  });

  factory MinifluxEntry.fromJson(Map<String, dynamic> json) {
    final published = _parseTimeMs(json['published_at']);
    final created = _parseTimeMs(json['created_at']);
    return MinifluxEntry(
      id: (json['id'] as num).toInt(),
      feedId: (json['feed_id'] as num).toInt(),
      title: json['title'] as String? ?? '',
      url: json['url'] as String? ?? '',
      author: json['author'] as String? ?? '',
      content: json['content'] as String? ?? '',
      isRead: json['status'] == 'read',
      starred: json['starred'] == true,
      publishedAtMs: published > 0 ? published : created,
      changedAtMs: _parseTimeMs(json['changed_at']),
      createdAtMs: created,
    );
  }
}

class MinifluxEntryPage {
  final int total;
  final List<MinifluxEntry> entries;
  MinifluxEntryPage({required this.total, required this.entries});
}

class MinifluxClient {
  final String baseUrl;
  final String username;
  final String password;
  final http.Client client;
  static const requestTimeout = Duration(seconds: 15);
  static const fetchContentTimeout = Duration(seconds: 90);

  MinifluxClient({
    required this.baseUrl,
    required this.username,
    required this.password,
    http.Client? client,
  }) : client = client ?? http.Client();

  static String normalizeFeedUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) throw MinifluxException('feed URL is empty');
    if (!url.contains('://')) url = 'https://$url';
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      throw MinifluxException('invalid feed URL');
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw MinifluxException('only http/https URLs are supported');
    }
    return uri.toString();
  }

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

  Future<String> counterSignature() async {
    final resp = await _send('GET', '/v1/feeds/counters');
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw MinifluxException('unexpected response from server');
    }
    final parts = <String>[];
    for (final kind in const ['reads', 'unreads']) {
      final counters = decoded[kind];
      if (counters is! Map<String, dynamic>) continue;
      final ids = counters.keys.toList()
        ..sort(
          (a, b) => (int.tryParse(a) ?? 0).compareTo(int.tryParse(b) ?? 0),
        );
      for (final id in ids) {
        parts.add('$kind:$id=${counters[id]}');
      }
    }
    return parts.join(',');
  }

  static const entryPageLimit = 100;

  Future<MinifluxEntryPage> entriesPage({
    int offset = 0,
    int? changedAfterMs,
    int? feedId,
    bool starredOnly = false,
    String order = 'changed_at',
    String direction = 'asc',
  }) async {
    final resp = await _send('GET', '/v1/entries', query: {
      'limit': '$entryPageLimit',
      'offset': '$offset',
      'order': order,
      'direction': direction,
      if (changedAfterMs != null)
        'changed_after': '${changedAfterMs ~/ 1000}',
      if (feedId != null) 'feed_id': '$feedId',
      if (starredOnly) 'starred': 'true',
    });
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw MinifluxException('unexpected response from server');
    }
    final raw = decoded['entries'];
    return MinifluxEntryPage(
      total: (decoded['total'] as num? ?? 0).toInt(),
      entries: raw is List
          ? raw
              .whereType<Map<String, dynamic>>()
              .map(MinifluxEntry.fromJson)
              .toList()
          : [],
    );
  }

  Future<String> fetchEntryContent(int entryId) async {
    final resp = await _send(
      'GET',
      '/v1/entries/$entryId/fetch-content',
      query: {'update_content': 'true'},
      timeout: fetchContentTimeout,
    );
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is Map<String, dynamic> && decoded['content'] is String) {
      return decoded['content'] as String;
    }
    throw MinifluxException('unexpected response from server');
  }

  Future<MinifluxEntry> entry(int id) async {
    final resp = await _send('GET', '/v1/entries/$id');
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is Map<String, dynamic>) {
      return MinifluxEntry.fromJson(decoded);
    }
    throw MinifluxException('unexpected response from server');
  }

  Future<List<MinifluxCategory>> listCategories() async {
    final resp = await _send('GET', '/v1/categories');
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! List) {
      throw MinifluxException('unexpected response from server');
    }
    return decoded
        .whereType<Map<String, dynamic>>()
        .map(MinifluxCategory.fromJson)
        .toList();
  }

  Future<int> createCategory(String title) async {
    final resp = await _send(
      'POST',
      '/v1/categories',
      body: {'title': title},
    );
    _ensure(resp, const {200, 201});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is Map<String, dynamic> && decoded['id'] is num) {
      return (decoded['id'] as num).toInt();
    }
    throw MinifluxException('unexpected response from server');
  }

  Future<void> renameCategory(int id, String title) async {
    final resp = await _send(
      'PUT',
      '/v1/categories/$id',
      body: {'title': title},
    );
    _ensure(resp, const {200, 201});
  }

  Future<void> deleteCategory(int id) async {
    final resp = await _send('DELETE', '/v1/categories/$id');
    _ensure(resp, const {204});
  }

  Future<int> createFeed(String feedUrl, int categoryId) async {
    final resp = await _send(
      'POST',
      '/v1/feeds',
      body: {'feed_url': feedUrl, 'category_id': categoryId},
    );
    _ensure(resp, const {200, 201});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is Map<String, dynamic> && decoded['feed_id'] is num) {
      return (decoded['feed_id'] as num).toInt();
    }
    throw MinifluxException('unexpected response from server');
  }

  Future<void> updateFeed(
    int id, {
    String? title,
    int? categoryId,
    String? feedUrl,
  }) async {
    final resp = await _send('PUT', '/v1/feeds/$id', body: {
      'title': ?title,
      'category_id': ?categoryId,
      'feed_url': ?feedUrl,
    });
    _ensure(resp, const {200, 201});
  }

  Future<void> setEntriesStatus(List<int> ids, String status) async {
    if (ids.isEmpty) return;
    final resp = await _send(
      'PUT',
      '/v1/entries',
      body: {'entry_ids': ids, 'status': status},
    );
    _ensure(resp, const {204});
  }

  Future<void> setEntriesStarred(List<int> ids, bool starred) async {
    if (ids.isEmpty) return;
    final resp = await _send(
      'PUT',
      '/v1/entries',
      body: {'entry_ids': ids, 'starred': starred},
    );
    _ensure(resp, const {204});
  }

  Future<void> markFeedRead(int feedId) async {
    final resp = await _send('PUT', '/v1/feeds/$feedId/mark-all-as-read');
    _ensure(resp, const {204});
  }

  Future<void> markCategoryRead(int categoryId) async {
    final resp = await _send(
      'PUT',
      '/v1/categories/$categoryId/mark-all-as-read',
    );
    _ensure(resp, const {204});
  }

  Future<void> markUserRead(int userId) async {
    final resp = await _send('PUT', '/v1/users/$userId/mark-all-as-read');
    _ensure(resp, const {204});
  }

  Future<int> userId() async {
    final resp = await _send('GET', '/v1/me');
    _ensure(resp, const {200});
    final dynamic decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is Map<String, dynamic> && decoded['id'] is num) {
      return (decoded['id'] as num).toInt();
    }
    throw MinifluxException('unexpected response from server');
  }

  Future<void> importOpml(String xml) async {
    final resp = await _send('POST', '/v1/import', rawBody: xml);
    _ensure(resp, const {200, 201});
  }

  Future<String> exportOpml() async {
    final resp = await _send('GET', '/v1/export');
    _ensure(resp, const {200});
    return utf8.decode(resp.bodyBytes);
  }

  void close() => client.close();

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    String? rawBody,
    Duration? timeout,
  }) async {
    final base = Uri.parse('$baseUrl$path');
    final uri = query == null || query.isEmpty
        ? base
        : base.replace(queryParameters: {...base.queryParameters, ...query});
    try {
      final request = http.Request(method, uri)..headers.addAll(_authHeaders);
      if (body != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode(body);
      } else if (rawBody != null) {
        request.headers['Content-Type'] = 'application/x-www-form-urlencoded';
        request.bodyBytes = utf8.encode(rawBody);
      }
      final streamed =
          await client.send(request).timeout(timeout ?? requestTimeout);
      return await http.Response.fromStream(streamed)
          .timeout(timeout ?? requestTimeout);
    } on TimeoutException {
      throw MinifluxException('request timeout');
    } on http.ClientException {
      throw MinifluxException('network error');
    }
  }

  void _ensure(http.Response resp, Set<int> ok) {
    if (ok.contains(resp.statusCode)) return;
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw MinifluxException(
        'invalid username or password',
        statusCode: resp.statusCode,
      );
    }
    if (resp.statusCode == 404) {
      throw MinifluxException(
        'feed not found on server',
        statusCode: resp.statusCode,
      );
    }
    throw MinifluxException(
      'server returned HTTP ${resp.statusCode}${_serverMessage(resp)}',
      statusCode: resp.statusCode,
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
