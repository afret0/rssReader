import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'sync_client.dart';

class VideoProgressEntry {
  final int positionMs;
  final int durationMs;
  final int updatedAt;
  const VideoProgressEntry(this.positionMs, this.durationMs, this.updatedAt);

  Map<String, dynamic> toJson() => {
    'p': positionMs,
    'd': durationMs,
    't': updatedAt,
  };

  bool get cloudEligible => durationMs > VideoProgressSync.cloudMinDurationMs;
}

typedef VideoProgressApply =
    Future<void> Function(Map<String, VideoProgressEntry> entries);

class VideoProgressSync {
  final AppDb db;
  final VideoProgressApply? onApplied;
  static const objectName = 'progress.json';
  static const progressKey = 'video.progress';
  static const localMinDurationMs = 2 * 60 * 1000;
  static const cloudMinDurationMs = 10 * 60 * 1000;
  static const retentionMs = 7 * 24 * 3600 * 1000;

  VideoProgressSync(this.db, {this.onApplied});

  static String canonicalEntry(VideoProgressEntry e) =>
      jsonEncode({'p': e.positionMs, 'd': e.durationMs, 't': e.updatedAt});

  static VideoProgressEntry? _entryFrom(Object? raw) {
    if (raw is! Map) return null;
    final p = raw['p'];
    final d = raw['d'];
    final t = raw['t'];
    if (p is! int || p < 0 || d is! int || d <= 0 || t is! int || t <= 0) {
      return null;
    }
    return VideoProgressEntry(p > d ? d : p, d, t);
  }

  static Map<String, VideoProgressEntry> decodeEntries(
    String? raw, {
    String label = '本地',
  }) {
    final out = <String, VideoProgressEntry>{};
    if (raw == null || raw.isEmpty) return out;
    try {
      final m = jsonDecode(raw);
      if (m is! Map<String, dynamic>) return out;
      var skipped = 0;
      m.forEach((key, v) {
        final e = _entryFrom(v);
        if (key.isEmpty || e == null) {
          skipped++;
          return;
        }
        out[key] = e;
      });
      if (skipped > 0) {
        debugPrint('skip, $label播放进度存在非法条目, skipped: $skipped');
      }
    } on FormatException {
      debugPrint('skip, $label播放进度解析失败, 按空表处理');
    }
    return out;
  }

  static Map<String, VideoProgressEntry> decodeRemote(Object? entries) {
    final out = <String, VideoProgressEntry>{};
    if (entries is! Map<String, dynamic>) return out;
    var skipped = 0;
    entries.forEach((key, v) {
      final e = _entryFrom(v);
      if (key.isEmpty || e == null) {
        skipped++;
        return;
      }
      out[key] = e;
    });
    if (skipped > 0) {
      debugPrint('skip, 云端播放进度存在非法条目, 按无该远端处理, skipped: $skipped');
    }
    return out;
  }

  static String encodeEntries(Map<String, VideoProgressEntry> entries) =>
      jsonEncode({for (final e in entries.entries) e.key: e.value.toJson()});

  static Map<String, VideoProgressEntry> sweepExpired(
    Map<String, VideoProgressEntry> entries,
    int nowMs,
  ) {
    final cutoff = nowMs - retentionMs;
    final out = <String, VideoProgressEntry>{};
    var removed = 0;
    entries.forEach((key, e) {
      if (e.updatedAt < cutoff) {
        removed++;
        return;
      }
      out[key] = e;
    });
    if (removed > 0) {
      debugPrint('done, 播放进度过期清理, removed: $removed, days: 7');
    }
    return out;
  }

  static ({
    Map<String, VideoProgressEntry> resolved,
    List<String> applied,
    List<String> pushed,
  })
  mergeEntries(
    Map<String, VideoProgressEntry> local,
    Map<String, VideoProgressEntry> remote,
  ) {
    final resolved = <String, VideoProgressEntry>{};
    final applied = <String>[];
    final pushed = <String>[];
    for (final key in {...local.keys, ...remote.keys}) {
      final l = local[key];
      final r = remote[key];
      if (l == null) {
        if (r != null) {
          resolved[key] = r;
          applied.add(key);
        }
        continue;
      }
      if (r == null) {
        resolved[key] = l;
        pushed.add(key);
        continue;
      }
      final remoteWins =
          r.updatedAt > l.updatedAt ||
          (r.updatedAt == l.updatedAt &&
              canonicalEntry(r).compareTo(canonicalEntry(l)) > 0);
      if (remoteWins) {
        resolved[key] = r;
        applied.add(key);
        if (canonicalEntry(r) != canonicalEntry(l)) pushed.add(key);
      } else {
        resolved[key] = l;
        if (r.updatedAt < l.updatedAt ||
            canonicalEntry(r) != canonicalEntry(l)) {
          pushed.add(key);
        }
      }
    }
    return (resolved: resolved, applied: applied, pushed: pushed);
  }

  Future<void> sync(
    HistorySyncClient client, {
    required String device,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - retentionMs;
    Map<String, dynamic>? remote;
    final raw = await client.getRootObject(objectName);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) remote = decoded;
      } on FormatException {
        debugPrint('skip, 云端播放进度解析失败, 按无远端处理');
      }
    }

    final localAll = decodeEntries(await db.readSetting(progressKey));
    final freshAll = sweepExpired(localAll, now);
    final localCloud = <String, VideoProgressEntry>{
      for (final e in freshAll.entries)
        if (e.value.cloudEligible) e.key: e.value,
    };
    final remoteAll = decodeRemote(remote?['a']);
    final remoteFresh = <String, VideoProgressEntry>{
      for (final e in remoteAll.entries)
        if (e.value.updatedAt >= cutoff && e.value.cloudEligible) e.key: e.value,
    };
    final remoteExpired = remoteAll.length - remoteFresh.length;

    final merged = mergeEntries(localCloud, remoteFresh);
    final resultAll = {...freshAll, ...merged.resolved};
    final changed =
        merged.applied.isNotEmpty || resultAll.length != localAll.length;
    if (changed) {
      await db.writeSetting(progressKey, encodeEntries(resultAll));
      final callback = onApplied;
      if (callback != null) await callback(Map.of(resultAll));
      if (merged.applied.isNotEmpty) {
        debugPrint(
          'done, 播放进度同步自云端, applied: ${merged.applied.join(',')}',
        );
      }
    }
    if (merged.pushed.isNotEmpty || remoteExpired > 0) {
      await client.putRootObject(
        objectName,
        jsonEncode({
          'v': 1,
          'a': {
            for (final e in merged.resolved.entries)
              if (e.value.updatedAt >= cutoff) e.key: e.value.toJson(),
          },
          'device': device,
        }),
      );
      debugPrint(
        'done, 播放进度上传云端, pushed: ${merged.pushed.join(',')}, '
        'prunedExpired: $remoteExpired',
      );
    }
  }
}