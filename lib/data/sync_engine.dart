import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'app_db.dart';
import 'sync_client.dart';

class HistorySyncResult {
  final int uploaded;
  final int merged;
  final int expiredLocal;
  final int expiredCloud;
  final int tombsRemoved;
  final int baselines;
  const HistorySyncResult({
    required this.uploaded,
    required this.merged,
    required this.expiredLocal,
    required this.expiredCloud,
    this.tombsRemoved = 0,
    this.baselines = 0,
  });
}

class HistoryTomb {
  final String articleId;
  final int viewedAt;
  final int deletedAt;
  const HistoryTomb(this.articleId, this.viewedAt, this.deletedAt);

  Map<String, dynamic> toJson() =>
      {'a': articleId, 'v': viewedAt, 'd': deletedAt};

  static HistoryTomb? tryParse(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final id = raw['a'];
    final viewedAt = raw['v'];
    final deletedAt = raw['d'];
    if (id is! String || viewedAt is! int || deletedAt is! int) return null;
    return HistoryTomb(id, viewedAt, deletedAt);
  }
}

class HistorySegmentPayload {
  final List<HistoryMerge> records;
  final List<HistoryTomb> tombs;
  const HistorySegmentPayload(this.records, this.tombs);
}

class OwnSegment {
  final String name;
  final int seq;
  final int maxAt;
  const OwnSegment(this.name, this.seq, this.maxAt);
}

class HistorySyncEngine {
  final AppDb db;
  static const cursorsKey = 'sync.history.cursors';
  static const ownSegmentsKey = 'sync.history.ownSegments';
  static const tombsKey = 'sync.history.pendingTombs';
  static const deviceKey = 'sync.device';
  static const maxSegmentsPerDeviceSync = 2000;
  static const _uuid = Uuid();

  HistorySyncEngine(this.db);

  Future<String> ensureDevice() async {
    var device = await db.readSetting(deviceKey) ?? '';
    if (device.isEmpty) {
      device = _uuid.v4();
      await db.writeSetting(deviceKey, device);
    }
    return device;
  }

  static Map<String, int> decodeCursors(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return {};
      return {
        for (final e in decoded.entries)
          if (e.value is int && e.value >= 0) e.key: e.value as int,
      };
    } catch (_) {
      return {};
    }
  }

  static List<OwnSegment> decodeManifest(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final result = <OwnSegment>[];
      for (final e in decoded.whereType<Map<String, dynamic>>()) {
        final name = e['n'];
        final seq = e['s'];
        final maxAt = e['m'];
        if (name is String && seq is int && maxAt is int) {
          result.add(OwnSegment(name, seq, maxAt));
        }
      }
      result.sort((a, b) => a.seq.compareTo(b.seq));
      return result;
    } catch (_) {
      return [];
    }
  }

  static String encodeManifest(List<OwnSegment> manifest) => jsonEncode([
    for (final s in manifest) {'n': s.name, 's': s.seq, 'm': s.maxAt},
  ]);

  static List<HistoryTomb> decodeTombs(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return [
        for (final e in decoded) ?HistoryTomb.tryParse(e),
      ];
    } catch (_) {
      return [];
    }
  }

  static String encodeSegment(List<HistoryRow> rows, List<HistoryTomb> tombs) =>
      jsonEncode({
        'v': 1,
        'r': [
          for (final r in rows)
            {
              'a': r.articleId,
              'f': r.feedId,
              't': r.title,
              'l': r.link,
              's': r.feedTitle,
              'v': r.viewedAt,
            },
        ],
        'd': [for (final t in tombs) t.toJson()],
      });

  static HistorySegmentPayload parseSegment(String body, int cutoffMs) {
    final dynamic decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      return const HistorySegmentPayload([], []);
    }
    final records = <HistoryMerge>[];
    final list = decoded['r'];
    if (list is List) {
      for (final raw in list.whereType<Map<String, dynamic>>()) {
        final id = raw['a'];
        final viewedAt = raw['v'];
        if (id is! String ||
            !id.startsWith('mf-') ||
            int.tryParse(id.substring(3)) == null) {
          continue;
        }
        if (viewedAt is! int || viewedAt < cutoffMs) continue;
        final title = raw['t'] is String ? raw['t'] as String : '';
        records.add(
          HistoryMerge(
            articleId: id,
            feedId: raw['f'] is String ? raw['f'] as String : '',
            title: title,
            link: raw['l'] is String ? raw['l'] as String : '',
            feedTitle: raw['s'] is String ? raw['s'] as String : '',
            plainLower: title.toLowerCase(),
            viewedAt: viewedAt,
            syncedAt: viewedAt,
          ),
        );
      }
    }
    final tombs = <HistoryTomb>[];
    final tombList = decoded['d'];
    if (tombList is List) {
      for (final raw in tombList) {
        final tomb = HistoryTomb.tryParse(raw);
        if (tomb != null) tombs.add(tomb);
      }
    }
    return HistorySegmentPayload(records, tombs);
  }

  Future<HistorySyncResult> sync(
    HistorySyncClient client, {
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final retentionDays = await db.historyRetentionDays();
    final cutoff = now - retentionDays * 24 * 3600 * 1000;
    final device = await ensureDevice();
    final expired = await db.takeExpiredHistory(cutoff);
    var tombs = decodeTombs(await db.readSetting(tombsKey));
    tombs = _mergeTombs([
      ...tombs,
      for (final r in expired) HistoryTomb(r.articleId, r.viewedAt, now),
    ]);
    tombs.removeWhere((t) => t.deletedAt < cutoff);
    await db.writeSetting(
      tombsKey,
      jsonEncode([for (final t in tombs) t.toJson()]),
    );
    final cursors = decodeCursors(await db.readSetting(cursorsKey));
    var manifest = decodeManifest(await db.readSetting(ownSegmentsKey));

    final ownHead = await client.getHead(device);
    var ownSeq = ownHead?.seq ?? 0;
    final manifestMax = manifest.fold<int>(
      0,
      (m, s) => s.seq > m ? s.seq : m,
    );
    if (manifestMax > ownSeq) {
      ownSeq = manifestMax;
      await client.putHead(device, SyncHead(ownSeq, _baseOf(manifest, ownSeq)));
      debugPrint('hit, 修复落后的 head, device: $device, seq: $ownSeq');
    } else if (ownSeq > 0 && manifest.isEmpty) {
      manifest = await _rebuildOwnManifest(client, device);
    }

    var uploaded = 0;
    final pending = await db.pendingHistory();
    if (pending.isNotEmpty || tombs.isNotEmpty) {
      final seq = ownSeq + 1;
      final name = SyncSegmentMeta.nameOf(seq);
      var maxAt = pending.fold<int>(
        0,
        (m, r) => r.viewedAt > m ? r.viewedAt : m,
      );
      for (final t in tombs) {
        if (t.deletedAt > maxAt) maxAt = t.deletedAt;
      }
      await client.putSegment(device, name, encodeSegment(pending, tombs));
      manifest = [...manifest, OwnSegment(name, seq, maxAt)];
      await client.putHead(device, SyncHead(seq, _baseOf(manifest, seq)));
      ownSeq = seq;
      if (pending.isNotEmpty) {
        await db.markHistorySynced(
          [for (final r in pending) r.articleId],
          now,
        );
      }
      uploaded = pending.length;
      tombs = [];
    }
    cursors[device] = ownSeq;

    var merged = 0;
    var tombsRemoved = 0;
    var baselines = 0;
    final seen = (await client.devices()).toSet();
    cursors.removeWhere((d, _) => d != device && !seen.contains(d));
    for (final d in seen) {
      if (d == device) continue;
      final head = await client.getHead(d);
      if (head == null || head.seq <= 0) {
        cursors[d] = 0;
        continue;
      }
      var cursor = cursors[d] ?? 0;
      var from = cursor + 1;
      if (cursor > head.seq || (head.base > 0 && from < head.base)) {
        baselines++;
        from = head.base > 0 ? head.base : 1;
        debugPrint(
          'hit, 设备失步走基线重建, device: $d, cursor: $cursor, '
          'base: ${head.base}, seq: ${head.seq}',
        );
      }
      if (from > head.seq) {
        cursors[d] = head.seq;
        continue;
      }
      final stop = head.seq < from + maxSegmentsPerDeviceSync - 1
          ? head.seq
          : from + maxSegmentsPerDeviceSync - 1;
      for (var s = from; s <= stop; s++) {
        final body = await client.getSegment(d, SyncSegmentMeta.nameOf(s));
        if (body != null) {
          try {
            final payload = parseSegment(body, cutoff);
            merged += await db.mergeHistory(payload.records);
            tombsRemoved += await db.applyHistoryTombstones([
              for (final t in payload.tombs) (id: t.articleId, at: t.viewedAt),
            ]);
          } on FormatException {
            debugPrint(
              'skip, 同步段解析失败, device: $d, seq: $s',
            );
          }
        }
        cursor = s;
      }
      cursors[d] = cursor;
    }

    var expiredCloud = 0;
    final keep = <OwnSegment>[];
    for (final s in manifest) {
      if (s.maxAt >= cutoff) {
        keep.add(s);
        continue;
      }
      await client.deleteSegment(device, s.name);
      expiredCloud++;
    }
    if (expiredCloud > 0) {
      manifest = keep;
      await client.putHead(device, SyncHead(ownSeq, _baseOf(manifest, ownSeq)));
    }

    await db.writeSetting(cursorsKey, jsonEncode(cursors));
    await db.writeSetting(ownSegmentsKey, encodeManifest(manifest));
    await db.writeSetting(
      tombsKey,
      jsonEncode([for (final t in tombs) t.toJson()]),
    );
    debugPrint(
      'done, 浏览记录云同步, uploaded: $uploaded, merged: $merged, '
      'expiredLocal: ${expired.length}, expiredCloud: $expiredCloud, '
      'tombsRemoved: $tombsRemoved, baselines: $baselines, '
      'retentionDays: $retentionDays',
    );
    return HistorySyncResult(
      uploaded: uploaded,
      merged: merged,
      expiredLocal: expired.length,
      expiredCloud: expiredCloud,
      tombsRemoved: tombsRemoved,
      baselines: baselines,
    );
  }

  static int _baseOf(List<OwnSegment> manifest, int ownSeq) {
    if (manifest.isEmpty) return ownSeq + 1;
    return manifest.fold<int>(
      manifest.first.seq,
      (m, s) => s.seq < m ? s.seq : m,
    );
  }

  static List<HistoryTomb> _mergeTombs(List<HistoryTomb> tombs) {
    final byId = <String, HistoryTomb>{};
    for (final t in tombs) {
      final existing = byId[t.articleId];
      if (existing == null || t.viewedAt > existing.viewedAt) {
        byId[t.articleId] = t;
      }
    }
    return byId.values.toList();
  }

  Future<List<OwnSegment>> _rebuildOwnManifest(
    HistorySyncClient client,
    String device,
  ) async {
    final segments = await client.listSegments(device)
      ..sort((a, b) => a.seq.compareTo(b.seq));
    final result = <OwnSegment>[];
    for (final s in segments) {
      final body = await client.getSegment(device, s.name);
      if (body == null) continue;
      try {
        final payload = parseSegment(body, 0);
        var maxAt = 0;
        for (final r in payload.records) {
          if (r.viewedAt > maxAt) maxAt = r.viewedAt;
        }
        for (final t in payload.tombs) {
          if (t.deletedAt > maxAt) maxAt = t.deletedAt;
        }
        result.add(OwnSegment(s.name, s.seq, maxAt));
      } on FormatException {
        debugPrint('skip, 重建自身段清单时段解析失败, seq: ${s.seq}');
      }
    }
    debugPrint(
      'hit, 重建自身段清单, device: $device, segments: ${result.length}',
    );
    return result;
  }
}