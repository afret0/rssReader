import 'dart:convert';

import 'package:http/http.dart' as http;

String iso(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

class FakeMinifluxServer {
  final categories = <Map<String, dynamic>>[
    {'id': 1, 'title': 'All'},
  ];
  final feeds = <int, Map<String, dynamic>>{};
  final entries = <int, Map<String, dynamic>>{};
  final fullContent = <int, String>{};
  final requests = <http.Request>[];
  int nextFeedId = 100;
  int nextCategoryId = 10;
  int nextEntryId = 1000;
  int userIdValue = 42;
  int? failStatus;
  String? failPathPrefix;
  Duration fetchContentDelay = Duration.zero;
  Duration entriesGetDelay = Duration.zero;
  Duration entriesPutDelay = Duration.zero;
  String? importedOpml;
  String exportBody = '<opml version="2.0"><body/></opml>';

  int addFeed({
    int? id,
    required String url,
    String title = '源',
    int categoryId = 1,
    String error = '',
    int errorCount = 0,
    int checkedAtMs = 0,
  }) {
    final fid = id ?? nextFeedId++;
    final category = categories.firstWhere((c) => c['id'] == categoryId);
    feeds[fid] = {
      'id': fid,
      'title': title,
      'feed_url': url,
      'site_url': url,
      'category': {'id': category['id'], 'title': category['title']},
      'checked_at': checkedAtMs > 0 ? iso(checkedAtMs) : null,
      'parsing_error_message': error,
      'parsing_error_count': errorCount,
    };
    return fid;
  }

  int addCategory(String title) {
    final id = nextCategoryId++;
    categories.add({'id': id, 'title': title});
    return id;
  }

  int addEntry({
    int? id,
    required int feedId,
    String? title,
    String content = '<p>正文</p>',
    String author = '',
    String status = 'unread',
    bool starred = false,
    int publishedAtMs = 0,
    int changedAtMs = 0,
    int createdAtMs = 0,
  }) {
    final eid = id ?? nextEntryId++;
    final now = DateTime.now().millisecondsSinceEpoch;
    entries[eid] = {
      'id': eid,
      'feed_id': feedId,
      'title': title ?? '文 $eid',
      'url': 'https://e.com/$eid',
      'author': author,
      'content': content,
      'status': status,
      'starred': starred,
      'published_at': iso(publishedAtMs > 0 ? publishedAtMs : now),
      'changed_at': iso(changedAtMs > 0 ? changedAtMs : now),
      'created_at': iso(createdAtMs > 0 ? createdAtMs : now),
    };
    return eid;
  }

  http.Response _json(Object body, [int code = 200]) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    code,
    headers: {'content-type': 'application/json'},
  );

  Map<String, dynamic> _body(http.Request req) =>
      jsonDecode(req.body) as Map<String, dynamic>;

  Future<http.Response> handle(http.Request req) async {
    requests.add(req);
    final path = req.url.path;
    final method = req.method;
    if (failStatus != null &&
        (failPathPrefix == null || path.startsWith(failPathPrefix!))) {
      return _json({'error_message': 'boom'}, failStatus!);
    }
    if (method == 'GET' && path == '/v1/me') {
      return _json({'id': userIdValue});
    }
    if (method == 'GET' && path == '/v1/feeds') {
      return _json(feeds.values.toList());
    }
    if (method == 'GET' && path == '/v1/feeds/counters') {
      final reads = <String, int>{};
      final unreads = <String, int>{};
      for (final fid in feeds.keys) {
        reads['$fid'] = 0;
        unreads['$fid'] = 0;
      }
      for (final e in entries.values) {
        final key = '${e['feed_id']}';
        if (e['status'] == 'read') {
          reads[key] = (reads[key] ?? 0) + 1;
        } else {
          unreads[key] = (unreads[key] ?? 0) + 1;
        }
      }
      return _json({'reads': reads, 'unreads': unreads});
    }
    if (method == 'POST' && path == '/v1/feeds') {
      final body = _body(req);
      final fid = addFeed(
        url: body['feed_url'] as String,
        categoryId: (body['category_id'] as num).toInt(),
        title: '',
      );
      return _json({'feed_id': fid}, 201);
    }
    if (method == 'PUT' && path.startsWith('/v1/feeds/')) {
      final parts = path.split('/');
      final fid = int.parse(parts[3]);
      if (parts.length > 4 && parts[4] == 'mark-all-as-read') {
        for (final e in entries.values) {
          if (e['feed_id'] == fid) e['status'] = 'read';
        }
        return http.Response('', 204);
      }
      final feed = feeds[fid];
      if (feed == null) return _json({'error_message': 'not found'}, 404);
      final body = _body(req);
      if (body['title'] != null) feed['title'] = body['title'];
      if (body['feed_url'] != null) feed['feed_url'] = body['feed_url'];
      if (body['category_id'] != null) {
        final cid = (body['category_id'] as num).toInt();
        final category = categories.firstWhere((c) => c['id'] == cid);
        feed['category'] = {
          'id': category['id'],
          'title': category['title'],
        };
      }
      return _json(feed, 201);
    }
    if (method == 'DELETE' && path.startsWith('/v1/feeds/')) {
      final fid = int.parse(path.split('/').last);
      if (feeds.remove(fid) == null) {
        return _json({'error_message': 'not found'}, 404);
      }
      entries.removeWhere((_, e) => e['feed_id'] == fid);
      return http.Response('', 204);
    }
    if (method == 'GET' && path == '/v1/entries') {
      if (entriesGetDelay > Duration.zero) {
        await Future<void>.delayed(entriesGetDelay);
      }
      final q = req.url.queryParameters;
      final changedAfter = int.tryParse(q['changed_after'] ?? '');
      final feedFilter = int.tryParse(q['feed_id'] ?? '');
      final starredFilter = q['starred'] == 'true';
      var rows = entries.values.where((e) {
        if (feedFilter != null && e['feed_id'] != feedFilter) return false;
        if (starredFilter && e['starred'] != true) return false;
        if (changedAfter != null) {
          final changed = DateTime.parse(e['changed_at'] as String)
              .millisecondsSinceEpoch;
          if (changed ~/ 1000 <= changedAfter) return false;
        }
        return true;
      }).toList();
      final order = q['order'] ?? 'changed_at';
      final desc = q['direction'] == 'desc';
      rows.sort((a, b) {
        final primary = order == 'id'
            ? (a['id'] as num).compareTo(b['id'] as num)
            : (a['changed_at'] as String).compareTo(b['changed_at'] as String);
        final cmp = primary != 0
            ? primary
            : (a['id'] as num).compareTo(b['id'] as num);
        return desc ? -cmp : cmp;
      });
      final total = rows.length;
      final offset = int.tryParse(q['offset'] ?? '0') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '100') ?? 100;
      rows = rows.skip(offset).take(limit).toList();
      return _json({'total': total, 'entries': rows});
    }
    if (method == 'PUT' && path == '/v1/entries') {
      if (entriesPutDelay > Duration.zero) {
        await Future<void>.delayed(entriesPutDelay);
      }
      final body = _body(req);
      for (final id in (body['entry_ids'] as List).cast<num>()) {
        final e = entries[id.toInt()];
        if (e != null) {
          if (body['status'] != null) e['status'] = body['status'];
          if (body['starred'] != null) e['starred'] = body['starred'];
          e['changed_at'] = iso(DateTime.now().millisecondsSinceEpoch);
        }
      }
      return http.Response('', 204);
    }
    if (method == 'GET' &&
        path.startsWith('/v1/entries/') &&
        path.endsWith('/fetch-content')) {
      final eid = int.parse(path.split('/')[3]);
      final e = entries[eid];
      if (e == null) return _json({'error_message': 'not found'}, 404);
      if (fetchContentDelay > Duration.zero) {
        await Future<void>.delayed(fetchContentDelay);
      }
      final content = fullContent[eid] ?? e['content'] as String;
      if (req.url.queryParameters['update_content'] == 'true') {
        e['content'] = content;
      }
      return _json({'content': content, 'reading_time': 1});
    }
    if (method == 'GET' && path.startsWith('/v1/entries/')) {
      final eid = int.tryParse(path.split('/')[3]);
      final e = entries[eid];
      if (e == null) return _json({'error_message': 'not found'}, 404);
      return _json(e);
    }
    if (method == 'GET' && path == '/v1/categories') {
      return _json(categories);
    }
    if (method == 'POST' && path == '/v1/categories') {
      final id = addCategory(_body(req)['title'] as String);
      return _json({'id': id}, 201);
    }
    if (method == 'PUT' && path.startsWith('/v1/categories/')) {
      final parts = path.split('/');
      final cid = int.parse(parts[3]);
      final category = categories.firstWhere((c) => c['id'] == cid);
      if (parts.length > 4 && parts[4] == 'mark-all-as-read') {
        final feedIds = feeds.values
            .where((f) => (f['category'] as Map)['id'] == cid)
            .map((f) => f['id'])
            .toSet();
        for (final e in entries.values) {
          if (feedIds.contains(e['feed_id'])) e['status'] = 'read';
        }
        return http.Response('', 204);
      }
      category['title'] = _body(req)['title'];
      for (final f in feeds.values) {
        if ((f['category'] as Map)['id'] == cid) {
          (f['category'] as Map)['title'] = category['title'];
        }
      }
      return _json(category, 201);
    }
    if (method == 'DELETE' && path.startsWith('/v1/categories/')) {
      final cid = int.parse(path.split('/')[3]);
      final removed = categories.length;
      categories.removeWhere((c) => c['id'] == cid);
      if (categories.length == removed) {
        return _json({'error_message': 'not found'}, 404);
      }
      final deadFeeds = feeds.values
          .where((f) => (f['category'] as Map)['id'] == cid)
          .map((f) => f['id'] as int)
          .toSet();
      feeds.removeWhere((id, _) => deadFeeds.contains(id));
      entries.removeWhere((_, e) => deadFeeds.contains(e['feed_id']));
      return http.Response('', 204);
    }
    if (method == 'PUT' &&
        path == '/v1/users/$userIdValue/mark-all-as-read') {
      for (final e in entries.values) {
        e['status'] = 'read';
      }
      return http.Response('', 204);
    }
    if (method == 'POST' && path == '/v1/import') {
      importedOpml = req.body;
      return _json({'message': 'imported'}, 201);
    }
    if (method == 'GET' && path == '/v1/export') {
      return http.Response.bytes(utf8.encode(exportBody), 200);
    }
    return _json({'error_message': 'no route: $method $path'}, 404);
  }
}