import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'article_filter.dart';
import 'sync_client.dart';

typedef FilterApply =
    Future<void> Function(
      List<String> global,
      Map<String, List<String>> byFeed,
    );

class FilterSync {
  final AppDb db;
  final FilterApply? onApplied;
  static const objectName = 'filters.json';
  static const keywordsKey = ArticleFilter.keywordsKey;
  static const keywordsAtKey = 'filter.keywordsAt';
  static const feedKeywordsKey = ArticleFilter.feedKeywordsKey;
  static const feedKeywordsAtKey = 'filter.feedKeywordsAt';

  FilterSync(this.db, {this.onApplied});

  static String canonicalRule(List<String> keywords, int at) =>
      jsonEncode({'k': keywords, 't': at});

  static Map<String, int> decodeStamps(String? raw) {
    final out = <String, int>{};
    if (raw == null || raw.isEmpty) return out;
    try {
      final m = jsonDecode(raw);
      if (m is! Map<String, dynamic>) return out;
      m.forEach((key, t) {
        if (key.isEmpty || t is! int) return;
        out[key] = t;
      });
    } on FormatException {
      debugPrint('skip, 订阅黑名单时间戳表解析失败, 按空表处理');
    }
    return out;
  }

  static (List<String>, int)? decodeRule(Object? entry, String label) {
    if (entry == null) return null;
    final keywords = entry is Map ? entry['k'] : null;
    final at = entry is Map ? entry['t'] : null;
    if (keywords is! List || at is! int) {
      debugPrint('skip, 云端$label黑名单条目非法, 按无远端处理');
      return null;
    }
    return (parseKeywords(keywords.whereType<String>().join(',')), at);
  }

  static Map<String, (List<String>, int)> decodeRemoteFeeds(Object? entries) {
    final out = <String, (List<String>, int)>{};
    if (entries is! Map<String, dynamic>) return out;
    entries.forEach((key, entry) {
      final rule = decodeRule(entry, '订阅');
      if (key.isNotEmpty && rule != null) out[key] = rule;
    });
    return out;
  }

  static ({List<String> keywords, int at, bool applied, bool push}) resolveRule(
    List<String> local,
    int localAt,
    (List<String>, int)? remote,
  ) {
    if (remote == null) {
      return (keywords: local, at: localAt, applied: false, push: localAt > 0);
    }
    final remoteCanonical = canonicalRule(remote.$1, remote.$2);
    final localCanonical = canonicalRule(local, localAt);
    final remoteWins =
        remote.$2 > localAt ||
        (remote.$2 == localAt && remoteCanonical.compareTo(localCanonical) > 0);
    if (remoteWins) {
      return (
        keywords: remote.$1,
        at: remote.$2,
        applied: true,
        push: false,
      );
    }
    return (
      keywords: local,
      at: localAt,
      applied: false,
      push: localAt > 0 &&
          (remote.$2 < localAt || remoteCanonical != localCanonical),
    );
  }

  Future<void> sync(
    HistorySyncClient client, {
    required String device,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic>? remote;
    final raw = await client.getRootObject(objectName);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) remote = decoded;
      } on FormatException {
        debugPrint('skip, 云端标题黑名单解析失败, 按无远端处理');
      }
    }

    final localGlobal = decodeKeywords(await db.readSetting(keywordsKey));
    var localGlobalAt =
        int.tryParse(await db.readSetting(keywordsAtKey) ?? '') ?? 0;
    if (localGlobal.isNotEmpty && localGlobalAt == 0) {
      localGlobalAt = now;
      await db.writeSetting(keywordsAtKey, '$localGlobalAt');
      debugPrint('done, 既有全局标题黑名单迁移打时间戳, at: $localGlobalAt');
    }
    final localFeeds = decodeFeedKeywords(await db.readSetting(feedKeywordsKey));
    final localFeedStamps = decodeStamps(await db.readSetting(feedKeywordsAtKey));
    var stampsMigrated = false;
    for (final entry in localFeeds.entries) {
      if (entry.value.isEmpty || (localFeedStamps[entry.key] ?? 0) > 0) continue;
      localFeedStamps[entry.key] = now;
      stampsMigrated = true;
    }
    if (stampsMigrated) {
      await db.writeSetting(feedKeywordsAtKey, jsonEncode(localFeedStamps));
      debugPrint('done, 既有订阅标题黑名单迁移打时间戳, at: $now');
    }

    final global = resolveRule(
      localGlobal,
      localGlobalAt,
      decodeRule(remote?['g'], '全局'),
    );
    final remoteFeeds = decodeRemoteFeeds(remote?['f']);
    final feeds = <String, List<String>>{};
    final feedStamps = <String, int>{};
    var feedsApplied = false;
    final pushedFeeds = <String>[];
    for (final key in {...localFeeds.keys, ...remoteFeeds.keys}) {
      final resolved = resolveRule(
        localFeeds[key] ?? const [],
        localFeedStamps[key] ?? 0,
        remoteFeeds[key],
      );
      feeds[key] = resolved.keywords;
      feedStamps[key] = resolved.at;
      if (resolved.applied) feedsApplied = true;
      if (resolved.push) pushedFeeds.add(key);
    }

    if (global.applied) {
      await db.writeSetting(keywordsKey, jsonEncode(global.keywords));
      await db.writeSetting(keywordsAtKey, '${global.at}');
    }
    if (feedsApplied) {
      await db.writeSetting(feedKeywordsKey, jsonEncode(feeds));
      await db.writeSetting(feedKeywordsAtKey, jsonEncode(feedStamps));
    }
    if (global.applied || feedsApplied) {
      final callback = onApplied;
      if (callback != null) await callback(global.keywords, feeds);
      debugPrint(
        'done, 标题黑名单同步自云端, globalApplied: ${global.applied}, '
        'globalCount: ${global.keywords.length}, feedRules: ${feeds.length}',
      );
    }

    if (global.push || pushedFeeds.isNotEmpty) {
      await client.putRootObject(
        objectName,
        jsonEncode({
          'v': 1,
          'g': {'k': global.keywords, 't': global.at},
          'f': {
            for (final entry in feeds.entries)
              entry.key: {'k': entry.value, 't': feedStamps[entry.key]},
          },
          'device': device,
        }),
      );
      debugPrint(
        'done, 标题黑名单上传云端, pushedGlobal: ${global.push}, '
        'pushedFeed: ${pushedFeeds.join(',')}',
      );
    }
  }
}