import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'traffic_log.dart';
import 'video_cache.dart';

class _PartialEntry {
  _PartialEntry({
    required this.hash,
    required this.videoKey,
    required this.quality,
    required this.urls,
    required this.headers,
    required this.qualities,
    required this.durationMs,
    required this.total,
    required this.ranges,
  });

  final String hash;
  final String videoKey;
  final int quality;
  final List<String> urls;
  final Map<String, String> headers;
  List<VideoCacheQuality> qualities;
  final int? durationMs;
  int total;
  final List<List<int>> ranges;
  Future<void> lane = Future.value();
  bool readAheadRunning = false;
  String trigger = 'play';
  bool served = false;
  bool completeLogged = false;
  int serving = 0;
}

class VideoPartialCache {
  static const windowBytes = 4 * 1024 * 1024;
  static const chunkBytes = 256 * 1024;
  static const serveSliceBytes = 256 * 1024;
  static const readAheadSliceBytes = 256 * 1024;
  static const upstreamTimeout = Duration(seconds: 20);
  static const rangeAttempts = 3;
  static const rangeRetryGap = Duration(milliseconds: 250);
  static const indexPrefetchBytes = 256 * 1024;
  static const indexPrefetchTimeout = Duration(seconds: 3);

  http.Client? _client;
  http.Client? _own;
  Future<bool> Function()? meteredProbe;
  void Function(String hash, bool complete)? onPersist;
  Directory? _dir;
  HttpServer? _server;
  Future<int>? _starting;
  final String _token = _newToken();
  final Map<String, _PartialEntry> _entries = {};
  final Map<String, Future<void>> _persistLocks = {};

  set client(http.Client? client) => _client = client;

  http.Client get _http => _client ?? (_own ??= http.Client());

  void useDir(Directory dir) => _dir = dir;

  static String _newToken() {
    final rnd = Random.secure();
    return List.generate(
      8,
      (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static String dataName(String hash) => 'vc_$hash.mp4';

  static String indexName(String hash) => 'vc_$hash.json';

  File _dataFile(String hash) => File('${_dir!.path}/${dataName(hash)}');

  File _indexFile(String hash) => File('${_dir!.path}/${indexName(hash)}');

  Future<Map<String, Object?>?> readIndex(String hash) async {
    if (_dir == null) return null;
    final f = _indexFile(hash);
    if (!await f.exists()) return null;
    try {
      final raw = jsonDecode(await f.readAsString());
      return raw is Map<String, Object?> ? raw : null;
    } catch (_) {
      return null;
    }
  }

  static List<List<int>> rangesOf(Map<String, Object?> index) => [
    for (final r in (index['ranges'] as List? ?? const []))
      if (r is List && r.length == 2 && r[0] is int && r[1] is int)
        [r[0] as int, r[1] as int],
  ];

  static int cachedBytesOf(Map<String, Object?> index) {
    var n = 0;
    for (final r in rangesOf(index)) {
      n += r[1] - r[0] + 1;
    }
    return n;
  }

  Future<int> cachedBytes(String hash) async {
    final idx = await readIndex(hash);
    return idx == null ? 0 : cachedBytesOf(idx);
  }

  Future<bool> rememberQualities(
    String hash,
    List<VideoCacheQuality> qualities,
  ) async {
    final e = _entries[hash];
    if (e == null || qualities.isEmpty) return false;
    e.qualities = qualities;
    await _persist(e);
    return true;
  }

  Future<_PartialEntry> _load(VideoCacheSpec spec, String hash) async {
    final live = _entries[hash];
    if (live != null) return live;
    final idx = await readIndex(hash);
    final entry = _PartialEntry(
      hash: hash,
      videoKey: spec.videoKey,
      quality: spec.quality,
      urls: spec.parts.first.urls,
      headers: spec.headers,
      qualities: spec.qualities.isNotEmpty
          ? spec.qualities
          : [
              for (final q in (idx?['qualities'] as List? ?? const []))
                if (q is Map && q['id'] is int)
                  VideoCacheQuality(
                    id: q['id'] as int,
                    label: '${q['label'] ?? q['id']}',
                  ),
            ],
      durationMs: spec.durationMs ?? (idx?['durationMs'] as int?),
      total: (idx?['total'] as int?) ?? spec.sizeBytes ?? 0,
      ranges: idx == null ? [] : rangesOf(idx),
    );
    _entries[hash] = entry;
    return entry;
  }

  Future<void> _persist(_PartialEntry e) {
    final prev = _persistLocks[e.hash] ?? Future<void>.value();
    final gate = Completer<void>();
    _persistLocks[e.hash] = gate.future;
    return prev.then((_) => _persistLocked(e, gate));
  }

  Future<void> _persistLocked(_PartialEntry e, Completer<void> gate) async {
    try {
      await _persistBody(e);
    } finally {
      gate.complete();
    }
  }

  Future<void> _persistBody(_PartialEntry e) async {
    e.ranges.sort((a, b) => a[0].compareTo(b[0]));
    final merged = <List<int>>[];
    for (final r in e.ranges) {
      if (merged.isNotEmpty && r[0] <= merged.last[1] + 1) {
        merged.last[1] = max(merged.last[1], r[1]);
      } else {
        merged.add([r[0], r[1]]);
      }
    }
    e.ranges
      ..clear()
      ..addAll(merged);
    final complete = e.total > 0 && _covers(e, 0, e.total - 1);
    await _indexFile(e.hash).writeAsString(
      jsonEncode({
        'v': 2,
        'key': e.videoKey,
        'quality': e.quality,
        'dash': false,
        'roles': [videoCacheRoleMedia],
        'partial': !complete,
        'total': e.total,
        'durationMs': e.durationMs,
        'ranges': e.ranges,
        'qualities': [
          for (final q in e.qualities) {'id': q.id, 'label': q.label},
        ],
      }),
    );
    if (complete && !e.completeLogged) {
      e.completeLogged = true;
      debugPrint(
        'done, 分段缓存补全转整片, key: ${e.videoKey}, quality: ${e.quality}, '
        'bytes: ${e.total}',
      );
    }
    onPersist?.call(e.hash, complete);
  }

  bool _covers(_PartialEntry e, int start, int end) =>
      e.ranges.any((r) => r[0] <= start && r[1] >= end);

  List<List<int>> _gaps(_PartialEntry e, int start, int end) {
    final gaps = <List<int>>[];
    var pos = start;
    final sorted = [...e.ranges]..sort((a, b) => a[0].compareTo(b[0]));
    for (final r in sorted) {
      if (r[1] < pos) continue;
      if (r[0] > end) break;
      if (r[0] > pos) gaps.add([pos, min(r[0] - 1, end)]);
      pos = max(pos, r[1] + 1);
      if (pos > end) break;
    }
    if (pos <= end) gaps.add([pos, end]);
    return gaps;
  }

  Future<void> _fetchRange(_PartialEntry e, int start, int end) async {
    Object? last;
    for (final url in e.urls) {
      for (var attempt = 1; attempt <= rangeAttempts; attempt++) {
        final retry = await _tryRange(e, url, start, end);
        if (retry == null) return;
        last = retry.err;
        if (!retry.retryable || attempt == rangeAttempts) break;
        debugPrint(
          'skip, 分段取流重试, key: ${e.videoKey}, range: $start-$end, '
          'attempt: $attempt/$rangeAttempts, err: ${retry.err}',
        );
        await Future<void>.delayed(rangeRetryGap * attempt);
      }
    }
    throw VideoCacheException('range fetch failed: $last');
  }

  Future<({Object err, bool retryable})?> _tryRange(
    _PartialEntry e,
    String url,
    int start,
    int end,
  ) async {
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(e.headers)
        ..headers[HttpHeaders.rangeHeader] = 'bytes=$start-$end';
      final resp = await _http.send(req).timeout(upstreamTimeout);
      if (resp.statusCode != 206 && resp.statusCode != 200) {
        await resp.stream.drain<void>();
        final code = resp.statusCode;
        return (
          err: 'HTTP $code',
          retryable: code != 404 && code != 410 && code != 401,
        );
      }
      final total = _totalOf(resp.headers['content-range']) ??
          (resp.statusCode == 200 ? resp.contentLength : null);
      if (total != null && total > 0) e.total = total;
      final file = _dataFile(e.hash);
      if (!await file.exists()) await file.create();
      final raf = await file.open(mode: FileMode.append);
      var pos = resp.statusCode == 200 ? 0 : start;
      try {
        await for (final chunk in resp.stream.timeout(upstreamTimeout)) {
          await raf.setPosition(pos);
          await raf.writeFrom(chunk);
          pos += chunk.length;
        }
      } finally {
        await raf.close();
      }
      if (pos <= (resp.statusCode == 200 ? 0 : start)) {
        return (err: 'empty body', retryable: true);
      }
      final from = resp.statusCode == 200 ? 0 : start;
      e.ranges.add([from, pos - 1]);
      await _persist(e);
      trafficLog.add(
        source: videoSourceOf(e.videoKey),
        kind: 'video',
        trigger: e.trigger,
        bytes: pos - from,
        metered: await (meteredProbe?.call() ?? Future.value(false)),
      );
      return null;
    } catch (err) {
      return (err: err, retryable: true);
    }
  }

  static int? _totalOf(String? contentRange) {
    if (contentRange == null) return null;
    final i = contentRange.indexOf('/');
    if (i < 0) return null;
    return int.tryParse(contentRange.substring(i + 1).trim());
  }

  Future<T> _serial<T>(_PartialEntry e, Future<T> Function() body) {
    final run = e.lane.then((_) => body());
    e.lane = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _ensureRange(_PartialEntry e, int start, int end) async {
    if (_covers(e, start, end)) return;
    for (final g in _gaps(e, start, end)) {
      await _fetchRange(e, g[0], g[1]);
    }
  }

  Future<int> downloadHead(VideoCacheSpec spec, String hash) async {
    final e = await _load(spec, hash);
    return _serial(e, () async {
      e.trigger = spec.trigger;
      try {
        return await _head(e, spec);
      } finally {
        e.trigger = 'play';
      }
    });
  }

  Future<int> _head(_PartialEntry e, VideoCacheSpec spec) async {
    var want = spec.sizeBytes ?? 0;
    if (want <= 0) {
      want = await _probeTotal(e);
    }
    if (want <= 0) throw VideoCacheException('unknown size');
    e.total = want;
    final head = videoHeadBytes(totalBytes: want, durationMs: e.durationMs);
    if (head <= 0) return 0;
    if (_covers(e, 0, head - 1)) return cachedBytesOf({'ranges': e.ranges});
    await _ensureRange(e, 0, head - 1);
    debugPrint(
      'done, 大视频头部缓存, key: ${spec.videoKey}, head: $head, total: $want',
    );
    return head;
  }

  Future<int> _probeTotal(_PartialEntry e) async {
    Object? last;
    for (final url in e.urls) {
      try {
        final req = http.Request('GET', Uri.parse(url))
          ..headers.addAll(e.headers)
          ..headers[HttpHeaders.rangeHeader] = 'bytes=0-0';
        final resp = await _http.send(req).timeout(upstreamTimeout);
        final total = _totalOf(resp.headers['content-range']);
        await resp.stream.drain<void>();
        if (total != null && total > 0) return total;
        last = 'HTTP ${resp.statusCode}';
      } catch (err) {
        last = err;
      }
    }
    throw VideoCacheException('size probe failed: $last');
  }

  Future<int> _ensureStarted() {
    final server = _server;
    if (server != null) return Future.value(server.port);
    return _starting ??= () async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen(_handle, onError: (Object _) {});
      _server = s;
      return s.port;
    }();
  }

  Future<String> streamUrl(VideoCacheSpec spec, String hash) async {
    final port = await _ensureStarted();
    final e = await _load(spec, hash);
    if (e.total <= 0) {
      await _serial(e, () async {
        e.total = await _probeTotal(e);
      });
    }
    if (spec.relay && !spec.big) {
      final end = min(indexPrefetchBytes, e.total) - 1;
      if (!_covers(e, 0, end)) {
        final sw = Stopwatch()..start();
        try {
          await _serial(
            e,
            () => _ensureRange(e, 0, end),
          ).timeout(indexPrefetchTimeout);
          debugPrint(
            'done, 起播前缓存文件头, key: ${spec.videoKey}, head: ${end + 1}, '
            'cost: ${sw.elapsedMilliseconds}ms',
          );
        } catch (err) {
          debugPrint(
            'skip, 起播前缓存文件头未完成先播, key: ${spec.videoKey}, '
            'head: ${end + 1}, cost: ${sw.elapsedMilliseconds}ms, err: $err',
          );
        }
      }
    }
    return 'http://127.0.0.1:$port/vc/$_token/$hash';
  }

  Future<void> _handle(HttpRequest req) async {
    final out = req.response;
    try {
      final seg = req.uri.pathSegments;
      final e = seg.length == 3 && seg[0] == 'vc' && seg[1] == _token
          ? _entries[seg[2]]
          : null;
      if (e == null || e.total <= 0) {
        out.statusCode = HttpStatus.gone;
        await out.close();
        return;
      }
      final range = req.headers.value(HttpHeaders.rangeHeader);
      var start = 0;
      var end = e.total - 1;
      if (range != null && range.startsWith('bytes=')) {
        final parts = range.substring(6).split('-');
        start = int.tryParse(parts.first.trim()) ?? 0;
        if (parts.length > 1 && parts[1].trim().isNotEmpty) {
          end = int.tryParse(parts[1].trim()) ?? end;
        }
      }
      start = start.clamp(0, e.total - 1);
      end = min(min(end, e.total - 1), start + windowBytes - 1);
      e.serving++;
      var clientGone = false;
      unawaited(out.done.then((_) {}, onError: (Object _) {}).whenComplete(() {
        clientGone = true;
      }));
      var served = 0;
      try {
        final firstSliceEnd = min(start + serveSliceBytes - 1, end);
        await _serial(e, () => _ensureRange(e, start, firstSliceEnd));
        if (clientGone) return;
        out.statusCode = HttpStatus.partialContent;
        out.bufferOutput = false;
        out.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        out.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        out.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${e.total}',
        );
        out.contentLength = end - start + 1;
        final raf = await _dataFile(e.hash).open();
        try {
          var pos = start;
          while (pos <= end && !clientGone) {
            final sliceEnd = min(pos + serveSliceBytes - 1, end);
            if (pos > firstSliceEnd) {
              await _serial(e, () => _ensureRange(e, pos, sliceEnd));
              if (clientGone) break;
            }
            final target = min(pos + chunkBytes - 1, sliceEnd);
            final n = target - pos + 1;
            await raf.setPosition(pos);
            final bytes = await raf.read(n);
            if (bytes.isEmpty) break;
            out.add(bytes);
            pos += bytes.length;
            served += bytes.length;
          }
        } finally {
          await raf.close();
        }
        if (served > 0) {
          final source = videoSourceOf(e.videoKey);
          if (!e.served) {
            e.served = true;
            trafficLog.hit(source: source, kind: 'video', trigger: 'play');
          }
          trafficLog.played(source: source, bytes: served);
        }
        try {
          await out.close();
        } catch (_) {}
      } finally {
        e.serving--;
      }
      if (served == end - start + 1) _readAhead(e, end + 1);
    } catch (err) {
      debugPrint('fail, 视频分段中继失败, err: $err');
      try {
        out.statusCode = HttpStatus.badGateway;
      } catch (_) {}
      try {
        await out.close();
      } catch (_) {}
    }
  }

  void _readAhead(_PartialEntry e, int from) {
    if (e.readAheadRunning || e.serving > 0 || from >= e.total) return;
    final span = videoReadAheadBytes(
      totalBytes: e.total,
      durationMs: e.durationMs,
    );
    if (span <= 0) return;
    final end = min(from + span - 1, e.total - 1);
    if (_covers(e, from, end)) return;
    e.readAheadRunning = true;
    unawaited(() async {
      var pos = from;
      var fetched = 0;
      try {
        while (pos <= end) {
          if (e.serving > 0) {
            debugPrint(
              'skip, 大视频提前缓存让路播放, key: ${e.videoKey}, '
              'pos: $pos, end: $end, fetched: $fetched',
            );
            return;
          }
          final sliceEnd = min(pos + readAheadSliceBytes - 1, end);
          await _serial(e, () async {
            if (e.serving > 0) return;
            e.trigger = 'readahead';
            try {
              await _ensureRange(e, pos, sliceEnd);
            } finally {
              e.trigger = 'play';
            }
          });
          pos = sliceEnd + 1;
          fetched++;
        }
        debugPrint(
          'done, 大视频提前缓存, key: ${e.videoKey}, from: $from, end: $end',
        );
      } catch (err) {
        debugPrint('skip, 大视频提前缓存失败, key: ${e.videoKey}, err: $err');
      } finally {
        e.readAheadRunning = false;
      }
    }());
  }

  bool servedOf(String hash) => _entries[hash]?.served ?? false;

  bool servingOf(String hash) => (_entries[hash]?.serving ?? 0) > 0;

  Future<void> forget(String hash) async {
    _entries.remove(hash);
  }

  Future<void> close() async {
    final server = _server;
    _server = null;
    _starting = null;
    _entries.clear();
    _persistLocks.clear();
    _own?.close();
    _own = null;
    await server?.close(force: true);
  }
}

final videoPartial = VideoPartialCache();

@visibleForTesting
Uint8List videoPartialDebugBytes(List<int> bytes) => Uint8List.fromList(bytes);