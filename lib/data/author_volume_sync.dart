import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'sync_client.dart';

typedef AuthorVolumeApply =
    Future<void> Function(Map<String, double> volumes, Map<String, int> stamps);

class AuthorVolumeSync {
  final AppDb db;
  final AuthorVolumeApply? onApplied;
  final AuthorVolumeApply? onFeedApplied;
  static const objectName = 'volume.json';
  static const volumesKey = 'video.authorVolumes';
  static const stampsKey = 'video.authorVolumesAt';
  static const feedVolumesKey = 'video.feedVolumes';
  static const feedStampsKey = 'video.feedVolumesAt';

  AuthorVolumeSync(this.db, {this.onApplied, this.onFeedApplied});

  static String canonicalEntry(double gain, int at) =>
      jsonEncode({'g': gain, 't': at});

  static Map<String, double> decodeVolumes(
    String? raw, {
    String label = '作者',
  }) {
    final out = <String, double>{};
    if (raw == null || raw.isEmpty) return out;
    try {
      final m = jsonDecode(raw);
      if (m is! Map<String, dynamic>) return out;
      var skipped = 0;
      m.forEach((author, v) {
        if (author.isEmpty || v is! num) {
          skipped++;
          return;
        }
        final g = v.toDouble();
        if (!g.isFinite || g <= 0) {
          skipped++;
          return;
        }
        out[author] = g;
      });
      if (skipped > 0) {
        debugPrint('skip, $label音量表存在非法条目, skipped: $skipped');
      }
    } on FormatException {
      debugPrint('skip, $label音量表解析失败, 按空表处理');
    }
    return out;
  }

  static Map<String, int> decodeStamps(String? raw, {String label = '作者'}) {
    final out = <String, int>{};
    if (raw == null || raw.isEmpty) return out;
    try {
      final m = jsonDecode(raw);
      if (m is! Map<String, dynamic>) return out;
      m.forEach((author, t) {
        if (author.isEmpty || t is! int) return;
        out[author] = t;
      });
    } on FormatException {
      debugPrint('skip, $label音量时间戳表解析失败, 按空表处理');
    }
    return out;
  }

  static Map<String, (double, int)> decodeRemoteEntries(
    Object? entries,
    String label,
  ) {
    final out = <String, (double, int)>{};
    if (entries is! Map<String, dynamic>) return out;
    var skipped = 0;
    entries.forEach((key, e) {
      final g = e is Map ? e['g'] : null;
      final t = e is Map ? e['t'] : null;
      if (key.isEmpty ||
          g is! num ||
          !g.toDouble().isFinite ||
          g <= 0 ||
          t is! int) {
        skipped++;
        return;
      }
      out[key] = (g.toDouble(), t);
    });
    if (skipped > 0) {
      debugPrint('skip, 云端$label音量存在非法条目, 按无该远端处理, skipped: $skipped');
    }
    return out;
  }

  static ({
    Map<String, double> volumes,
    Map<String, int> stamps,
    Map<String, double> applied,
    Map<String, int> appliedStamps,
    List<String> pushed,
  })
  mergeEntries(
    Map<String, double> localVolumes,
    Map<String, int> localStamps,
    Map<String, (double, int)> remoteEntries,
  ) {
    final resolvedVolumes = <String, double>{};
    final resolvedStamps = <String, int>{};
    final appliedVolumes = <String, double>{};
    final appliedStamps = <String, int>{};
    final pushed = <String>[];
    for (final key in {...localVolumes.keys, ...remoteEntries.keys}) {
      final local = localVolumes[key];
      final localAt = localStamps[key] ?? 0;
      final remote = remoteEntries[key];
      if (local != null && localAt > 0 && remote == null) {
        resolvedVolumes[key] = local;
        resolvedStamps[key] = localAt;
        pushed.add(key);
        continue;
      }
      if (local == null || localAt <= 0) {
        if (remote != null) {
          resolvedVolumes[key] = remote.$1;
          resolvedStamps[key] = remote.$2;
          appliedVolumes[key] = remote.$1;
          appliedStamps[key] = remote.$2;
        }
        continue;
      }
      if (remote == null) continue;
      final remoteWins =
          remote.$2 > localAt ||
          (remote.$2 == localAt &&
              remote.$1 != local &&
              canonicalEntry(remote.$1, remote.$2).compareTo(
                    canonicalEntry(local, localAt),
                  ) >
                  0);
      if (remoteWins) {
        resolvedVolumes[key] = remote.$1;
        resolvedStamps[key] = remote.$2;
        appliedVolumes[key] = remote.$1;
        appliedStamps[key] = remote.$2;
      } else {
        resolvedVolumes[key] = local;
        resolvedStamps[key] = localAt;
        if (remote.$2 < localAt || remote.$1 != local) pushed.add(key);
      }
    }
    return (
      volumes: resolvedVolumes,
      stamps: resolvedStamps,
      applied: appliedVolumes,
      appliedStamps: appliedStamps,
      pushed: pushed,
    );
  }

  Future<void> sync(
    HistorySyncClient client, {
    required String device,
    int? nowMs,
  }) async {
    Map<String, dynamic>? remote;
    final raw = await client.getRootObject(objectName);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) remote = decoded;
      } on FormatException {
        debugPrint('skip, 云端音量解析失败, 按无远端处理');
      }
    }

    final authors = mergeEntries(
      decodeVolumes(await db.readSetting(volumesKey)),
      decodeStamps(await db.readSetting(stampsKey)),
      decodeRemoteEntries(remote?['a'], '作者'),
    );
    final feeds = mergeEntries(
      decodeVolumes(await db.readSetting(feedVolumesKey), label: '源'),
      decodeStamps(await db.readSetting(feedStampsKey), label: '源'),
      decodeRemoteEntries(remote?['f'], '源'),
    );

    if (authors.applied.isNotEmpty) {
      await db.writeSetting(volumesKey, jsonEncode(authors.volumes));
      await db.writeSetting(stampsKey, jsonEncode(authors.stamps));
      final callback = onApplied;
      if (callback != null) {
        await callback(Map.of(authors.volumes), Map.of(authors.stamps));
      }
      debugPrint(
        'done, 作者音量同步自云端, applied: ${authors.applied.keys.join(',')}',
      );
    }
    if (feeds.applied.isNotEmpty) {
      await db.writeSetting(feedVolumesKey, jsonEncode(feeds.volumes));
      await db.writeSetting(feedStampsKey, jsonEncode(feeds.stamps));
      final callback = onFeedApplied;
      if (callback != null) {
        await callback(Map.of(feeds.volumes), Map.of(feeds.stamps));
      }
      debugPrint('done, 源音量同步自云端, applied: ${feeds.applied.keys.join(',')}');
    }
    if (authors.pushed.isNotEmpty || feeds.pushed.isNotEmpty) {
      await client.putRootObject(
        objectName,
        jsonEncode({
          'v': 1,
          'a': {
            for (final e in authors.volumes.entries)
              e.key: {'g': e.value, 't': authors.stamps[e.key]},
          },
          'f': {
            for (final e in feeds.volumes.entries)
              e.key: {'g': e.value, 't': feeds.stamps[e.key]},
          },
          'device': device,
        }),
      );
      debugPrint(
        'done, 音量上传云端, pushedAuthor: ${authors.pushed.join(',')}, '
        'pushedFeed: ${feeds.pushed.join(',')}',
      );
    }
  }
}