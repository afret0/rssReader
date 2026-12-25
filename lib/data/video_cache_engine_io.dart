import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import 'traffic_log.dart';
import 'video_cache.dart';
import 'video_partial.dart';

class _CacheEntry {
  final String hash;
  final String videoKey;
  final int quality;
  final bool dash;
  final List<String> roles;
  final List<VideoCacheQuality> qualities;
  const _CacheEntry({
    required this.hash,
    required this.videoKey,
    required this.quality,
    required this.dash,
    required this.roles,
    required this.qualities,
  });
}

class VideoCache {
  http.Client? _client;
  http.Client? _own;
  String? dirOverride;
  bool? meteredOverride;
  int maxConcurrent = videoPreloadDefaultLimit;
  bool allowCellular = true;
  int capBytes = videoCacheCapBytes;

  final _queue = <VideoCacheSpec>[];
  final _active = <String, Future<void>>{};
  final _activeBySource = <String, int>{};
  final _ready = <String>{};
  final _downloaded = <String, String>{};
  final _used = <String>{};
  final _hitLogged = <String>{};
  Future<Directory>? _dir;
  int _epoch = 0;
  bool _legacyDouyinSwept = false;
  bool lastMetered = false;

  set client(http.Client? client) {
    _client = client;
    videoPartial.client = client;
  }

  http.Client get _http => _client ?? (_own ??= http.Client());

  int get pending => _queue.length + _active.length;

  Future<Directory> _cacheDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    try {
      final base = dirOverride ?? (await getApplicationSupportDirectory()).path;
      final dir = Directory('$base/video_cache');
      if (!await dir.exists()) await dir.create(recursive: true);
      _dir = Future.value(dir);
      videoPartial.useDir(dir);
      videoPartial.client = _client;
      videoPartial.meteredProbe = isMetered;
      videoPartial.onPersist = _afterPartialPersist;
      if (!_legacyDouyinSwept) {
        _legacyDouyinSwept = true;
        await _sweepLegacyDouyin(dir);
      }
      return dir;
    } catch (e) {
      _dir = null;
      rethrow;
    }
  }

  static String hashOf(String videoKey, int quality) =>
      sha1.convert(utf8.encode('$videoKey:$quality')).toString();

  static String _partName(String hash, String role) => switch (role) {
    videoCacheRoleVideo => 'vc_${hash}_v.m4s',
    videoCacheRoleAudio => 'vc_${hash}_a.m4s',
    _ => 'vc_$hash.mp4',
  };

  static String _sidecarName(String hash) => 'vc_$hash.json';

  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async {
    try {
      final dir = await _cacheDir();
      if (quality != null) {
        final hash = hashOf(videoKey, quality);
        final entry = await _readEntry(dir, hash);
        if (entry == null) return null;
        await _touch(dir, entry);
        _markUsed(entry);
        return _hitOf(dir, entry);
      }
      _CacheEntry? best;
      final higherIsBetter = sourceOf(videoKey) != 'douyin';
      await for (final f in dir.list()) {
        if (f is! File || !f.path.endsWith('.json')) continue;
        final name = f.uri.pathSegments.last;
        if (!name.startsWith('vc_')) continue;
        final hash = name.substring(3, name.length - 5);
        final entry = await _readEntry(dir, hash);
        if (entry == null || entry.videoKey != videoKey) continue;
        if (best == null ||
            (higherIsBetter
                ? entry.quality > best.quality
                : entry.quality < best.quality)) {
          best = entry;
        }
      }
      if (best == null) return null;
      await _touch(dir, best);
      _markUsed(best);
      return _hitOf(dir, best);
    } catch (e) {
      debugPrint(
        'fail, 查视频缓存失败, key: $videoKey, quality: $quality, err: $e',
      );
      return null;
    }
  }

  void _markUsed(_CacheEntry entry) {
    _used.add(entry.hash);
    if (_hitLogged.add(entry.hash)) {
      trafficLog.hit(
        source: sourceOf(entry.videoKey),
        kind: 'video',
        trigger: 'play',
      );
    }
  }

  VideoCacheHit _hitOf(Directory dir, _CacheEntry entry) => VideoCacheHit(
    url: Uri.file('${dir.path}/${_partName(entry.hash, videoCacheRoleMedia)}')
        .toString(),
    quality: entry.quality,
    qualities: entry.qualities,
  );

  Future<_CacheEntry?> _readEntry(Directory dir, String hash) async {
    final sidecar = File('${dir.path}/${_sidecarName(hash)}');
    if (!await sidecar.exists()) return null;
    final raw = jsonDecode(await sidecar.readAsString());
    if (raw is! Map) return null;
    if (raw['partial'] == true) return null;
    final roles = (raw['roles'] as List? ?? const []).whereType<String>().toList();
    if (roles.isEmpty) return null;
    final dash = raw['dash'] == true;
    for (final role in roles) {
      if (!await File('${dir.path}/${_partName(hash, role)}').exists()) {
        return null;
      }
    }
    if (dash) {
      final mpdFile = File('${dir.path}/vc_$hash.mp4');
      if (!await mpdFile.exists()) return null;
      final mpd = await mpdFile.readAsString();
      if (mpd.contains('file://')) {
        final fixed = mpd.replaceAllMapped(
          RegExp(r'<BaseURL>[^<]*(_v\.m4s|_a\.m4s)</BaseURL>'),
          (m) => '<BaseURL>vc_$hash${m[1]}</BaseURL>',
        );
        await mpdFile.writeAsString(fixed);
        debugPrint('done, 缓存MPD改相对BaseURL修%20播放失败, hash: $hash');
      }
    }
    return _CacheEntry(
      hash: hash,
      videoKey: '${raw['key']}',
      quality: (raw['quality'] as int?) ?? 0,
      dash: dash,
      roles: roles,
      qualities: [
        for (final q in (raw['qualities'] as List? ?? const []))
          if (q is Map && q['id'] is int)
            VideoCacheQuality(
              id: q['id'] as int,
              label: '${q['label'] ?? q['id']}',
            ),
      ],
    );
  }

  Future<void> _sweepLegacyDouyin(Directory dir) async {
    final hashes = <String>[];
    try {
      await for (final f in dir.list()) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        if (!name.startsWith('vc_') || !name.endsWith('.json')) continue;
        try {
          final raw = jsonDecode(await f.readAsString());
          if (raw is! Map) continue;
          if (videoSourceOf('${raw['key']}') != 'douyin') continue;
          if ((raw['v'] as int? ?? 1) >= 2) continue;
          hashes.add(name.substring(3, name.length - 5));
        } catch (_) {
          continue;
        }
      }
      for (final hash in hashes) {
        await _deleteHash(dir, hash, partial: true);
        _ready.remove(hash);
      }
      if (hashes.isNotEmpty) {
        debugPrint('done, 清理抖音 dash 时代无声旧缓存, count: ${hashes.length}');
      }
    } catch (e) {
      debugPrint('fail, 清理抖音无声旧缓存失败, swept: ${hashes.length}, err: $e');
    }
  }

  Future<void> _touch(Directory dir, _CacheEntry entry) async {
    try {
      final now = DateTime.now();
      await File('${dir.path}/${_sidecarName(entry.hash)}').setLastModified(now);
      if (entry.dash) {
        await File('${dir.path}/vc_${entry.hash}.mp4').setLastModified(now);
      }
    } catch (_) {}
  }

  void enqueue(VideoCacheSpec spec) {
    if (spec.parts.isEmpty) return;
    final hash = hashOf(spec.videoKey, spec.quality);
    if (_ready.contains(hash) || _active.containsKey(hash)) return;
    if (_queue.any((s) => hashOf(s.videoKey, s.quality) == hash)) return;
    _queue.add(spec);
    _drain();
  }

  static String sourceOf(String videoKey) => videoSourceOf(videoKey);

  /// 并发按源站各算各的：b站 N + 抖音 N，风控是按站点算的。
  void _drain() {
    var i = 0;
    while (i < _queue.length) {
      final spec = _queue[i];
      final source = sourceOf(spec.videoKey);
      if ((_activeBySource[source] ?? 0) >= maxConcurrent) {
        i++;
        continue;
      }
      _queue.removeAt(i);
      final hash = hashOf(spec.videoKey, spec.quality);
      _activeBySource[source] = (_activeBySource[source] ?? 0) + 1;
      _active[hash] = _run(spec, hash).whenComplete(() {
        _active.remove(hash);
        final left = (_activeBySource[source] ?? 1) - 1;
        if (left <= 0) {
          _activeBySource.remove(source);
        } else {
          _activeBySource[source] = left;
        }
        _drain();
      });
    }
  }

  Future<String?> streamUrl(VideoCacheSpec spec) async {
    if (!spec.progressive || (!spec.big && !spec.relay)) return null;
    try {
      await _cacheDir();
      return await videoPartial.streamUrl(
        spec,
        hashOf(spec.videoKey, spec.quality),
      );
    } catch (e) {
      debugPrint(
        'fail, 边播边缓存不可用, key: ${spec.videoKey}, err: $e',
      );
      return null;
    }
  }

  Future<void> idle() async {
    while (_active.isNotEmpty) {
      await Future.wait(_active.values.toList());
    }
  }

  Future<void> _run(VideoCacheSpec spec, String hash) async {
    final sw = Stopwatch()..start();
    final epoch = _epoch;
    try {
      final dir = await _cacheDir();
      final metered = await _metered();
      if (!allowCellular && !spec.allowMetered && metered) {
        debugPrint(
          'skip, 蜂窝网络不缓存视频, key: ${spec.videoKey}, '
          'quality: ${spec.quality}, trigger: ${spec.trigger}',
        );
        return;
      }
      if (await _readEntry(dir, hash) != null) {
        _ready.add(hash);
        return;
      }
      if (spec.big && spec.progressive) {
        final head = await videoPartial.downloadHead(spec, hash);
        _downloaded[hash] = sourceOf(spec.videoKey);
        debugPrint(
          'done, 大视频只缓存头部, key: ${spec.videoKey}, '
          'quality: ${spec.quality}, head: $head, '
          'durationMs: ${spec.durationMs}, sizeBytes: ${spec.sizeBytes}',
        );
        await enforceCap();
        return;
      }
      var total = 0;
      for (final part in spec.parts) {
        final name = _partName(hash, part.role);
        final tmp = File('${dir.path}/$name.part');
        total += await _download(
          part.urls,
          spec.headers,
          tmp,
          epoch,
          source: sourceOf(spec.videoKey),
          trigger: spec.trigger,
          metered: metered,
        );
        await tmp.rename('${dir.path}/$name');
      }
      if (epoch != _epoch) throw VideoCacheException('cache cleared');
      final template = spec.manifestTemplate;
      if (template != null) {
        final mpd = template
            .replaceAll(
              videoCacheVideoToken,
              _partName(hash, videoCacheRoleVideo),
            )
            .replaceAll(
              videoCacheAudioToken,
              _partName(hash, videoCacheRoleAudio),
            );
        await File('${dir.path}/vc_$hash.mp4').writeAsString(mpd);
      }
      await File('${dir.path}/${_sidecarName(hash)}').writeAsString(
        jsonEncode({
          'v': 2,
          'key': spec.videoKey,
          'quality': spec.quality,
          'dash': template != null,
          'roles': [for (final p in spec.parts) p.role],
          'qualities': [
            for (final q in spec.qualities) {'id': q.id, 'label': q.label},
          ],
        }),
      );
      _ready.add(hash);
      _downloaded[hash] = sourceOf(spec.videoKey);
      debugPrint(
        'done, 视频缓存落盘, key: ${spec.videoKey}, quality: ${spec.quality}, '
        'bytes: $total, parts: ${spec.parts.length}, '
        'cost: ${sw.elapsedMilliseconds}ms',
      );
      await enforceCap();
    } catch (e) {
      if (!(spec.big && spec.progressive)) {
        try {
          await _deleteHash(await _cacheDir(), hash, partial: true);
        } catch (_) {}
      }
      if (epoch != _epoch) return;
      debugPrint(
        'fail, 视频缓存失败, key: ${spec.videoKey}, quality: ${spec.quality}, '
        'cost: ${sw.elapsedMilliseconds}ms, err: $e',
      );
    }
  }

  Future<int> _download(
    List<String> urls,
    Map<String, String> headers,
    File out,
    int epoch, {
    required String source,
    required String trigger,
    required bool metered,
  }) async {
    Object? last;
    for (final url in urls) {
      IOSink? sink;
      try {
        final req = http.Request('GET', Uri.parse(url))
          ..headers.addAll(headers);
        final resp = await _http.send(req).timeout(videoCacheHeadTimeout);
        if (resp.statusCode != 200 && resp.statusCode != 206) {
          await resp.stream.drain<void>();
          last = 'HTTP ${resp.statusCode}';
          continue;
        }
        sink = out.openWrite();
        var bytes = 0;
        await for (final chunk in resp.stream.timeout(videoCacheIdleTimeout)) {
          if (epoch != _epoch) throw VideoCacheException('cache cleared');
          sink.add(chunk);
          bytes += chunk.length;
        }
        await sink.flush();
        await sink.close();
        sink = null;
        if (bytes == 0) {
          last = 'empty body';
          continue;
        }
        trafficLog.add(
          source: source,
          kind: 'video',
          trigger: trigger,
          bytes: bytes,
          metered: metered,
        );
        return bytes;
      } catch (e) {
        last = e;
      } finally {
        await sink?.close();
      }
    }
    throw VideoCacheException('download failed: $last');
  }

  DateTime? _lastPartialCap;

  void _afterPartialPersist(String hash, bool complete) {
    if (complete) _ready.add(hash);
    final now = DateTime.now();
    final last = _lastPartialCap;
    if (!complete &&
        last != null &&
        now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastPartialCap = now;
    unawaited(enforceCap());
  }

  Future<void> rememberQualities(
    String videoKey,
    int quality,
    List<VideoCacheQuality> qualities,
  ) async {
    if (qualities.isEmpty) return;
    try {
      final dir = await _cacheDir();
      final hash = hashOf(videoKey, quality);
      if (await videoPartial.rememberQualities(hash, qualities)) return;
      final file = File('${dir.path}/${_sidecarName(hash)}');
      if (!await file.exists()) return;
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return;
      raw['qualities'] = [
        for (final q in qualities) {'id': q.id, 'label': q.label},
      ];
      await file.writeAsString(jsonEncode(raw));
    } catch (e) {
      debugPrint('fail, 缓存画质记录失败, key: $videoKey, err: $e');
    }
  }

  Future<void> enforceCap() async {
    try {
      final dir = await _cacheDir();
      final groups = <String, ({int bytes, DateTime at})>{};
      final partial = await _partialBytes(dir);
      var total = 0;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        if (!name.startsWith('vc_')) continue;
        if (name.length < 43) continue;
        final hash = name.substring(3, 43);
        final stat = await f.stat();
        final size = name == 'vc_$hash.mp4' && partial.containsKey(hash)
            ? partial[hash]!
            : stat.size;
        total += size;
        final cur = groups[hash];
        groups[hash] = (
          bytes: (cur?.bytes ?? 0) + size,
          at: cur == null || stat.modified.isBefore(cur.at)
              ? stat.modified
              : cur.at,
        );
      }
      if (total <= capBytes) return;
      final order = groups.keys.toList()
        ..sort((a, b) => groups[a]!.at.compareTo(groups[b]!.at));
      final deleted = <String>[];
      for (final hash in order) {
        if (total <= capBytes) break;
        if (_active.containsKey(hash) || videoPartial.servingOf(hash)) continue;
        total -= groups[hash]!.bytes;
        await _logWaste(dir, hash, groups[hash]!.bytes);
        await _deleteHash(dir, hash, partial: true);
        _ready.remove(hash);
        deleted.add(hash);
      }
      debugPrint(
        'done, 视频缓存超限清理, cap: $capBytes, bytes: $total, '
        'deleted: ${deleted.length}',
      );
    } catch (e) {
      debugPrint('fail, 视频缓存限额清理失败, err: $e');
    }
  }

  Future<void> _logWaste(Directory dir, String hash, int bytes) async {
    final src = _downloaded[hash];
    if (src == null || _used.contains(hash) || videoPartial.servedOf(hash)) {
      return;
    }
    trafficLog.waste(source: src, kind: 'video', bytes: bytes);
  }

  Future<void> _deleteHash(
    Directory dir,
    String hash, {
    required bool partial,
  }) async {
    await videoPartial.forget(hash);
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (!name.startsWith('vc_$hash')) continue;
      if (!partial && name.endsWith('.part')) continue;
      try {
        await f.delete();
      } catch (_) {}
    }
  }

  Future<Map<String, int>> _partialBytes(Directory dir) async {
    final out = <String, int>{};
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (!name.startsWith('vc_') || !name.endsWith('.json')) continue;
      if (name.length < 43) continue;
      final hash = name.substring(3, 43);
      final idx = await videoPartial.readIndex(hash);
      if (idx == null || idx['partial'] != true) continue;
      out[hash] = VideoPartialCache.cachedBytesOf(idx);
    }
    return out;
  }

  Future<int> bytes() async {
    try {
      final dir = await _cacheDir();
      final partial = await _partialBytes(dir);
      var total = 0;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        if (name.startsWith('vc_') &&
            name.endsWith('.mp4') &&
            name.length >= 43 &&
            partial.containsKey(name.substring(3, 43))) {
          total += partial[name.substring(3, 43)]!;
          continue;
        }
        total += (await f.stat()).size;
      }
      return total;
    } catch (e) {
      debugPrint('fail, 统计视频缓存占用失败, err: $e');
      return 0;
    }
  }

  Future<void> clear() async {
    _queue.clear();
    _epoch++;
    await idle();
    try {
      final dir = await _cacheDir();
      var deleted = 0;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        try {
          await f.delete();
          deleted++;
        } catch (_) {}
      }
      _ready.clear();
      _downloaded.clear();
      _used.clear();
      _hitLogged.clear();
      await videoPartial.close();
      debugPrint('done, 清空视频缓存, deleted: $deleted');
    } catch (e) {
      debugPrint('fail, 清空视频缓存失败, err: $e');
    }
  }

  Future<bool> isMetered() => _metered();

  Future<bool> _metered() async {
    final override = meteredOverride;
    if (override != null) {
      lastMetered = override;
      return override;
    }
    if (kIsWeb || !Platform.isAndroid) {
      lastMetered = false;
      return false;
    }
    try {
      final metered =
          await const MethodChannel(
                'rss_reader/update',
              ).invokeMethod<bool>('isNetworkMetered') ??
              false;
      lastMetered = metered;
      return metered;
    } catch (e) {
      debugPrint('fail, 读蜂窝网络状态失败, err: $e');
      return false;
    }
  }
}

VideoPlayerController videoCacheController(String url) =>
    VideoPlayerController.file(File(Uri.parse(url).toFilePath()));

VideoCache? videoCacheOverride;
VideoCache _default = VideoCache();
VideoCache get videoCache => videoCacheOverride ?? _default;

@visibleForTesting
void resetVideoCache() {
  _default = VideoCache();
}