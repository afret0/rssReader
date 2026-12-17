import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'sync_client.dart';

typedef AuthorVolumeApply =
    Future<void> Function(Map<String, double> volumes, Map<String, int> stamps);

class AuthorVolumeSync {
  final AppDb db;
  final AuthorVolumeApply? onApplied;
  static const objectName = 'volume.json';
  static const volumesKey = 'video.authorVolumes';
  static const stampsKey = 'video.authorVolumesAt';

  AuthorVolumeSync(this.db, {this.onApplied});

  static String canonicalEntry(double gain, int at) =>
      jsonEncode({'g': gain, 't': at});

  static Map<String, double> decodeVolumes(String? raw) {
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
        debugPrint('skip, 作者音量表存在非法条目, skipped: $skipped');
      }
    } on FormatException {
      debugPrint('skip, 作者音量表解析失败, 按空表处理');
    }
    return out;
  }

  static Map<String, int> decodeStamps(String? raw) {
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
      debugPrint('skip, 作者音量时间戳表解析失败, 按空表处理');
    }
    return out;
  }

  Future<void> sync(
    HistorySyncClient client, {
    required String device,
    int? nowMs,
  }) async {
    final remoteEntries = <String, (double, int)>{};
    final raw = await client.getRootObject(objectName);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        final entries = decoded is Map<String, dynamic> ? decoded['a'] : null;
        if (entries is Map<String, dynamic>) {
          var skipped = 0;
          entries.forEach((author, e) {
            final g = e is Map ? e['g'] : null;
            final t = e is Map ? e['t'] : null;
            if (author.isEmpty ||
                g is! num ||
                !g.toDouble().isFinite ||
                g <= 0 ||
                t is! int) {
              skipped++;
              return;
            }
            remoteEntries[author] = (g.toDouble(), t);
          });
          if (skipped > 0) {
            debugPrint('skip, 云端作者音量存在非法条目, 按无该远端处理, skipped: $skipped');
          }
        }
      } on FormatException {
        debugPrint('skip, 云端作者音量解析失败, 按无远端处理');
      }
    }

    final localVolumes = decodeVolumes(await db.readSetting(volumesKey));
    final localStamps = decodeStamps(await db.readSetting(stampsKey));
    final resolvedVolumes = <String, double>{};
    final resolvedStamps = <String, int>{};
    final appliedVolumes = <String, double>{};
    final appliedStamps = <String, int>{};
    final pushed = <String>[];
    for (final author in {...localVolumes.keys, ...remoteEntries.keys}) {
      final local = localVolumes[author];
      final localAt = localStamps[author] ?? 0;
      final remote = remoteEntries[author];
      if (local != null && localAt > 0 && remote == null) {
        resolvedVolumes[author] = local;
        resolvedStamps[author] = localAt;
        pushed.add(author);
        continue;
      }
      if (local == null || localAt <= 0) {
        if (remote != null) {
          resolvedVolumes[author] = remote.$1;
          resolvedStamps[author] = remote.$2;
          appliedVolumes[author] = remote.$1;
          appliedStamps[author] = remote.$2;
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
        resolvedVolumes[author] = remote.$1;
        resolvedStamps[author] = remote.$2;
        appliedVolumes[author] = remote.$1;
        appliedStamps[author] = remote.$2;
      } else {
        resolvedVolumes[author] = local;
        resolvedStamps[author] = localAt;
        if (remote.$2 < localAt || remote.$1 != local) pushed.add(author);
      }
    }

    if (appliedVolumes.isNotEmpty) {
      await db.writeSetting(volumesKey, jsonEncode(resolvedVolumes));
      await db.writeSetting(stampsKey, jsonEncode(resolvedStamps));
      final callback = onApplied;
      if (callback != null) {
        await callback(
          Map.of(resolvedVolumes),
          Map.of(resolvedStamps),
        );
      }
      debugPrint(
        'done, 作者音量同步自云端, applied: ${appliedVolumes.keys.join(',')}',
      );
    }
    if (pushed.isNotEmpty) {
      await client.putRootObject(
        objectName,
        jsonEncode({
          'v': 1,
          'a': {
            for (final e in resolvedVolumes.entries)
              e.key: {'g': e.value, 't': resolvedStamps[e.key]},
          },
          'device': device,
        }),
      );
      debugPrint('done, 作者音量上传云端, pushed: ${pushed.join(',')}');
    }
  }
}