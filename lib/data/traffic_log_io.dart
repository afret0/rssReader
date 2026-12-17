import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 每天每桶六个计数器：下载字节、下载次数、命中次数、未用即淘汰字节、实际播放字节、
/// 其中走手机流量的下载字节。
class TrafficLog {
  static const fields = 6;
  static const keepDays = 30;
  static const maxKeysPerDay = 400;
  static const flushGap = Duration(seconds: 5);

  String? dirOverride;
  Duration flushEvery = flushGap;

  final Map<String, Map<String, List<int>>> _days = {};
  Future<Directory>? _dir;
  DateTime? _lastFlush;
  Future<void>? _writing;
  bool _dirty = false;

  Future<Directory> _cacheDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    String base;
    if (dirOverride != null) {
      base = dirOverride!;
    } else if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      base = (ext ?? await getApplicationSupportDirectory()).path;
    } else {
      base = (await getApplicationSupportDirectory()).path;
    }
    final dir = Directory('$base/traffic');
    if (!await dir.exists()) await dir.create(recursive: true);
    _dir = Future.value(dir);
    return dir;
  }

  Future<void> init() async {
    try {
      final dir = await _cacheDir();
      final f = File('${dir.path}/traffic.json');
      if (!await f.exists()) return;
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return;
      final days = raw['days'];
      if (days is! Map) return;
      for (final e in days.entries) {
        final day = '${e.key}';
        final rows = e.value;
        if (rows is! Map) continue;
        final bucket = <String, List<int>>{};
        for (final r in rows.entries) {
          final v = r.value;
          if (v is List && v.length >= 2) {
            bucket['${r.key}'] = [
              for (var i = 0; i < fields; i++)
                i < v.length && v[i] is int ? v[i] as int : 0,
            ];
          }
        }
        if (bucket.isNotEmpty) _days[day] = bucket;
      }
      _prune();
    } catch (e) {
      debugPrint('fail, 读流量日志失败, err: $e');
    }
  }

  static String dayKey(DateTime at) =>
      '${at.year.toString().padLeft(4, '0')}-'
      '${at.month.toString().padLeft(2, '0')}-'
      '${at.day.toString().padLeft(2, '0')}';

  List<int> _bucket(String kind, String source, String trigger) {
    final day = dayKey(DateTime.now());
    final bucket = _days.putIfAbsent(day, () => {});
    var key = '$kind|$source|$trigger';
    if (!bucket.containsKey(key) && bucket.length >= maxKeysPerDay) {
      key = '$kind|other|$trigger';
    }
    return bucket.putIfAbsent(key, () => List.filled(fields, 0));
  }

  /// 节流靠时间戳不用 Timer：空闲期不落盘，也不给测试留 pending timer。
  void _markDirty() {
    _dirty = true;
    final now = DateTime.now();
    final last = _lastFlush;
    if (last != null && now.difference(last) < flushEvery) return;
    _lastFlush = now;
    unawaited(flush());
  }

  void add({
    required String source,
    required String kind,
    required String trigger,
    required int bytes,
    bool metered = false,
  }) {
    if (bytes <= 0) return;
    final cur = _bucket(kind, source, trigger);
    cur[0] += bytes;
    cur[1] += 1;
    if (metered) cur[5] += bytes;
    _markDirty();
  }

  void hit({
    required String source,
    required String kind,
    String trigger = 'play',
  }) {
    _bucket(kind, source, trigger)[2] += 1;
    _markDirty();
  }

  void waste({
    required String source,
    required String kind,
    required int bytes,
  }) {
    if (bytes <= 0) return;
    _bucket(kind, source, 'evict')[3] += bytes;
    _markDirty();
  }

  void played({required String source, required int bytes}) {
    if (bytes <= 0) return;
    _bucket('video', source, 'play')[4] += bytes;
    _markDirty();
  }

  void _prune() {
    if (_days.length <= keepDays) return;
    final keys = _days.keys.toList()..sort();
    for (final k in keys.take(_days.length - keepDays)) {
      _days.remove(k);
    }
    _dirty = true;
  }

  Map<String, Map<String, List<int>>> snapshot() => {
    for (final e in _days.entries)
      e.key: {for (final r in e.value.entries) r.key: [...r.value]},
  };

  Future<void> flush() async {
    while (_writing != null) {
      await _writing;
    }
    if (!_dirty) return;
    _dirty = false;
    _lastFlush = DateTime.now();
    _prune();
    final run = _write();
    _writing = run;
    try {
      await run;
    } finally {
      _writing = null;
    }
  }

  Future<void> _write() async {
    try {
      final dir = await _cacheDir();
      final tmp = File('${dir.path}/traffic.json.tmp');
      await tmp.writeAsString(jsonEncode({'v': 1, 'days': _days}));
      await tmp.rename('${dir.path}/traffic.json');
    } catch (e) {
      _dirty = true;
      debugPrint('fail, 写流量日志失败, err: $e');
    }
  }

  Future<void> close() async {
    await flush();
  }

  @visibleForTesting
  void reset() {
    _days.clear();
    _dir = null;
    _writing = null;
    _lastFlush = null;
    _dirty = false;
  }
}

TrafficLog? trafficLogOverride;
TrafficLog _default = TrafficLog();
TrafficLog get trafficLog => trafficLogOverride ?? _default;

@visibleForTesting
void resetTrafficLog() {
  _default = TrafficLog();
}