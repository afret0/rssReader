import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';

List<String> parseKeywords(String raw) {
  final normalized = raw.replaceAll('，', ',').replaceAll(RegExp(r'\r\n|\r|\n'), ',');
  final out = <String>[];
  final seen = <String>{};
  for (final part in normalized.split(',')) {
    final kw = part.trim();
    if (kw.isEmpty) continue;
    if (!seen.add(kw.toLowerCase())) continue;
    out.add(kw);
  }
  return out;
}

String formatKeywords(List<String> keywords) => keywords.join(', ');

List<String> decodeKeywords(String? raw) {
  if (raw == null || raw.isEmpty) return [];
  try {
    final parsed = jsonDecode(raw);
    if (parsed is! List) return [];
    return parseKeywords(parsed.whereType<String>().join(','));
  } catch (e) {
    debugPrint('skip, 全局标题黑名单不是合法 JSON 数组, 按空处理, err: $e');
    return [];
  }
}

Map<String, List<String>> decodeFeedKeywords(String? raw) {
  if (raw == null || raw.isEmpty) return {};
  try {
    final parsed = jsonDecode(raw);
    if (parsed is! Map) return {};
    final out = <String, List<String>>{};
    parsed.forEach((key, value) {
      if (key is! String || value is! List) return;
      out[key] = parseKeywords(value.whereType<String>().join(','));
    });
    return out;
  } catch (e) {
    debugPrint('skip, 订阅标题黑名单不是合法 JSON 对象, 按空处理, err: $e');
    return {};
  }
}

class ArticleFilter {
  static const keywordsKey = 'filter.keywords';
  static const feedKeywordsKey = 'filter.feedKeywords';

  final List<String> global;
  final Map<int, List<String>> byFeed;
  final List<String> _globalLower;
  final Map<int, List<String>> _byFeedLower;

  ArticleFilter({
    this.global = const [],
    this.byFeed = const {},
  })  : _globalLower = global.map((k) => k.toLowerCase()).toList(),
        _byFeedLower = byFeed.map(
          (k, v) => MapEntry(k, v.map((e) => e.toLowerCase()).toList()),
        );

  bool get isEmpty => global.isEmpty && byFeed.isEmpty;

  String? hit(String title, int feedServerId) {
    final lower = title.toLowerCase();
    for (var i = 0; i < _globalLower.length; i++) {
      if (lower.contains(_globalLower[i])) return global[i];
    }
    final feedKeys = byFeed[feedServerId];
    if (feedKeys == null) return null;
    final lowers = _byFeedLower[feedServerId]!;
    for (var i = 0; i < lowers.length; i++) {
      if (lower.contains(lowers[i])) return feedKeys[i];
    }
    return null;
  }

  static Future<ArticleFilter> load(AppDb db) async {
    final byFeed = <int, List<String>>{};
    decodeFeedKeywords(await db.readSetting(feedKeywordsKey))
        .forEach((key, value) {
      final serverId = int.tryParse(key);
      if (serverId != null && value.isNotEmpty) byFeed[serverId] = value;
    });
    return ArticleFilter(
      global: decodeKeywords(await db.readSetting(keywordsKey)),
      byFeed: byFeed,
    );
  }
}