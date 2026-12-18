import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'image_cache.dart';
import 'traffic_log.dart';

class ImageDiskCache {
  http.Client? _client;
  http.Client? _own;
  String? dirOverride;
  bool allowCellular = false;
  Future<bool> Function()? meteredProbe;
  int maxConcurrent = imageCacheConcurrency;
  Duration startGap = imageCacheStartGap;
  int capBytes = imageCacheCapBytes;

  final _index = <String>{};
  final _downloaded = <String, String>{};
  final _used = <String>{};
  final _hitLogged = <String>{};
  final _queue = <_ImageJob>[];
  final _queued = <String>{};
  final _active = <String>{};
  Future<void>? _initRun;
  Directory? _dir;
  bool _ready = false;
  int _epoch = 0;
  int _writesSinceCheck = 0;
  int _totalBytes = 0;

  bool get ready => _ready;

  set client(http.Client? client) => _client = client;

  http.Client get _http => _client ?? (_own ??= http.Client());

  static String hashOf(String url) =>
      sha1.convert(utf8.encode(url)).toString();

  String? filePathFor(String url) {
    final dir = _dir;
    if (!_ready || dir == null) return null;
    final hash = hashOf(url);
    if (!_index.contains(hash)) return null;
    _used.add(hash);
    if (_hitLogged.add(hash)) {
      trafficLog.hit(source: sourceOf(url), kind: 'image', trigger: 'view');
    }
    return '${dir.path}/ic_$hash';
  }

  static String sourceOf(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? 'other' : host;
  }

  Future<void> init() {
    return _initRun ??= _init();
  }

  Future<void> _init() async {
    try {
      final base = dirOverride ?? (await getApplicationSupportDirectory()).path;
      final dir = Directory('$base/image_cache');
      if (!await dir.exists()) await dir.create(recursive: true);
      var bytes = 0;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        if (!name.startsWith('ic_') || name.endsWith('.part')) continue;
        _index.add(name.substring(3));
        bytes += (await f.stat()).size;
      }
      _dir = dir;
      _totalBytes = bytes;
      _ready = true;
    } catch (e) {
      debugPrint('skip, 图片磁盘缓存不可用, err: $e');
    }
  }

  void enqueue(
    String url, {
    Map<String, String>? headers,
    String trigger = 'view',
    bool allowMetered = false,
  }) {
    if (!_ready || !url.startsWith('http')) return;
    final hash = hashOf(url);
    if (_index.contains(hash) ||
        _queued.contains(hash) ||
        _active.contains(hash)) {
      return;
    }
    _queued.add(hash);
    _queue.add(
      _ImageJob(
        url: url,
        hash: hash,
        headers: headers,
        trigger: trigger,
        allowMetered: allowMetered,
      ),
    );
    _drain();
  }

  void _drain() {
    while (_active.length < maxConcurrent && _queue.isNotEmpty) {
      final job = _queue.removeAt(0);
      _queued.remove(job.hash);
      _active.add(job.hash);
      unawaited(
        _run(job).whenComplete(() {
          _active.remove(job.hash);
          _drain();
        }),
      );
    }
  }

  Future<void> idle() async {
    while (_active.isNotEmpty) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> _run(_ImageJob job) async {
    final epoch = _epoch;
    try {
      if (startGap > Duration.zero) await Future.delayed(startGap);
      final metered = await _metered();
      if (!allowCellular && !job.allowMetered && metered) {
        debugPrint('skip, 蜂窝网络不缓存图片, url: ${job.url}');
        return;
      }
      final dir = _dir;
      if (dir == null) return;
      final tmp = File('${dir.path}/ic_${job.hash}.part');
      final bytes = await _download(job, tmp, epoch);
      if (epoch != _epoch) {
        await _deleteQuiet(tmp);
        return;
      }
      await tmp.rename('${dir.path}/ic_${job.hash}');
      _index.add(job.hash);
      _downloaded[job.hash] = sourceOf(job.url);
      trafficLog.add(
        source: sourceOf(job.url),
        kind: 'image',
        trigger: job.trigger,
        bytes: bytes,
        metered: metered,
      );
      _totalBytes += bytes;
      _writesSinceCheck++;
      if (_writesSinceCheck >= imageCacheCapCheckEvery ||
          _totalBytes > capBytes) {
        _writesSinceCheck = 0;
        await enforceCap();
      }
    } catch (e) {
      if (epoch != _epoch) return;
      debugPrint('fail, 图片缓存失败, url: ${job.url}, err: $e');
    }
  }

  Future<int> _download(_ImageJob job, File out, int epoch) async {
    IOSink? sink;
    try {
      final req = http.Request('GET', Uri.parse(job.url));
      if (job.headers != null) req.headers.addAll(job.headers!);
      final resp = await _http.send(req).timeout(imageCacheHeadTimeout);
      if (resp.statusCode != 200) {
        await resp.stream.drain<void>();
        throw ImageCacheException('HTTP ${resp.statusCode}');
      }
      sink = out.openWrite();
      var bytes = 0;
      await for (final chunk in resp.stream.timeout(imageCacheIdleTimeout)) {
        if (epoch != _epoch) throw ImageCacheException('cache cleared');
        sink.add(chunk);
        bytes += chunk.length;
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (bytes == 0) throw ImageCacheException('empty body');
      return bytes;
    } catch (e) {
      await sink?.close().catchError((_) {});
      await _deleteQuiet(out);
      rethrow;
    }
  }

  Future<bool> _metered() async {
    final probe = meteredProbe;
    if (probe == null) return false;
    return probe();
  }

  void touch(String url) {
    final path = filePathFor(url);
    if (path == null) return;
    _used.add(hashOf(url));
    unawaited(
      File(path).setLastModified(DateTime.now()).then((_) {}, onError: (_) {}),
    );
  }

  Future<void> evict(String url) async {
    final hash = hashOf(url);
    _index.remove(hash);
    final dir = _dir;
    if (dir == null) return;
    await _deleteQuiet(File('${dir.path}/ic_$hash'));
  }

  Future<void> enforceCap() async {
    final dir = _dir;
    if (dir == null) return;
    try {
      final files = <({String hash, int bytes, DateTime at})>[];
      var total = 0;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        if (!name.startsWith('ic_')) continue;
        final stat = await f.stat();
        total += stat.size;
        if (name.endsWith('.part')) continue;
        files.add((
          hash: name.substring(3),
          bytes: stat.size,
          at: stat.modified,
        ));
      }
      _totalBytes = total;
      if (total <= capBytes) return;
      files.sort((a, b) => a.at.compareTo(b.at));
      var deleted = 0;
      for (final f in files) {
        if (total <= capBytes) break;
        if (_active.contains(f.hash)) continue;
        total -= f.bytes;
        _index.remove(f.hash);
        final src = _downloaded[f.hash];
        if (src != null && !_used.contains(f.hash)) {
          trafficLog.waste(source: src, kind: 'image', bytes: f.bytes);
        }
        await _deleteQuiet(File('${dir.path}/ic_${f.hash}'));
        deleted++;
      }
      _totalBytes = total;
      debugPrint(
        'done, 图片缓存超限清理, cap: $capBytes, bytes: $total, deleted: $deleted',
      );
    } catch (e) {
      debugPrint('fail, 图片缓存限额清理失败, err: $e');
    }
  }

  Future<int> bytes() async {
    final dir = _dir;
    if (dir == null) return 0;
    try {
      var total = 0;
      await for (final f in dir.list()) {
        if (f is File) total += (await f.stat()).size;
      }
      return total;
    } catch (e) {
      debugPrint('fail, 统计图片缓存占用失败, err: $e');
      return 0;
    }
  }

  Future<void> clear() async {
    _epoch++;
    _queue.clear();
    _queued.clear();
    final dir = _dir;
    if (dir == null) return;
    try {
      var deleted = 0;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        await _deleteQuiet(f);
        deleted++;
      }
      _index.clear();
      _downloaded.clear();
      _used.clear();
      _hitLogged.clear();
      _totalBytes = 0;
      debugPrint('done, 清空图片缓存, deleted: $deleted');
    } catch (e) {
      debugPrint('fail, 清空图片缓存失败, err: $e');
    }
  }

  Future<void> _deleteQuiet(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

class _ImageJob {
  final String url;
  final String hash;
  final Map<String, String>? headers;
  final String trigger;
  final bool allowMetered;
  const _ImageJob({
    required this.url,
    required this.hash,
    this.headers,
    this.trigger = 'view',
    this.allowMetered = false,
  });
}

ImageDiskCache? imageDiskCacheOverride;
ImageDiskCache _default = ImageDiskCache();
ImageDiskCache get imageDiskCache => imageDiskCacheOverride ?? _default;

@visibleForTesting
void resetImageDiskCache() {
  _default = ImageDiskCache();
}
