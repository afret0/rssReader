import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'bili_manifest.dart';
import 'bili_relay.dart';
import 'video_cache.dart';

enum VideoProvider { weibo, bilibili, douyin, youtube }

class RssVideoRef {
  final VideoProvider provider;
  final String id;
  final String pageUrl;
  final String posterUrl;
  final String streamUrl;
  final List<String> streamUrlL;
  const RssVideoRef({
    required this.provider,
    required this.id,
    required this.pageUrl,
    this.posterUrl = '',
    this.streamUrl = '',
    this.streamUrlL = const [],
  });

  bool get playable => id.isNotEmpty && provider != VideoProvider.youtube;
  String get label => switch (provider) {
    VideoProvider.weibo => '微博视频',
    VideoProvider.bilibili => 'b站视频',
    VideoProvider.douyin => '抖音视频',
    VideoProvider.youtube => 'YouTube 视频',
  };

  RssVideoRef copyWith({String? posterUrl}) => RssVideoRef(
    provider: provider,
    id: id,
    pageUrl: pageUrl,
    posterUrl: posterUrl ?? this.posterUrl,
    streamUrl: streamUrl,
    streamUrlL: streamUrlL,
  );
}

class VideoQuality {
  final int id;
  final String label;
  const VideoQuality({required this.id, required this.label});
}

bool videoQualitiesSame(List<VideoQuality> a, List<VideoQuality> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].id != b[i].id || a[i].label != b[i].label) return false;
  }
  return true;
}

String plainVideoQualityLabel(String label) {
  return label
      .replaceAll('+', '')
      .replaceAll('60帧', '')
      .replaceAll('P60', 'P')
      .replaceAll(RegExp(r'\s*高码率'), '')
      .trim();
}

List<VideoQuality> dedupeVideoQualities(List<VideoQuality> tiers, int current) {
  final order = <String>[];
  final groups = <String, List<int>>{};
  for (final q in tiers) {
    final label = plainVideoQualityLabel(q.label);
    final ids = groups.putIfAbsent(label, () {
      order.add(label);
      return <int>[];
    });
    ids.add(q.id);
  }
  return [
    for (final label in order)
      VideoQuality(
        id: groups[label]!.contains(current)
            ? current
            : groups[label]!.reduce((a, b) => a > b ? a : b),
        label: label,
      ),
  ];
}

class VideoStream {
  final String url;
  final Map<String, String> headers;
  List<VideoQuality> qualities;
  final int quality;
  final String? manifestPath;
  final VideoCacheSpec? cache;
  Future<List<VideoQuality>> Function()? qualitiesProbe;
  VoidCallback? onQualities;
  Future<void>? _probing;
  VideoStream({
    required this.url,
    this.headers = const {},
    this.qualities = const [],
    this.quality = 0,
    this.manifestPath,
    this.cache,
    this.qualitiesProbe,
  });

  Future<void> probeQualities() {
    final probe = qualitiesProbe;
    if (probe == null) return Future.value();
    return _probing ??= () async {
      final tiers = await probe();
      if (tiers.isEmpty) return;
      qualities = tiers;
      onQualities?.call();
    }();
  }
}

int? _weiboDurationMs(Map? pageInfo, Map media) {
  for (final v in [
    media['duration'],
    pageInfo?['duration'],
  ]) {
    if (v is int && v > 0) return v * 1000;
    if (v is double && v > 0) return (v * 1000).round();
    if (v is String) {
      final n = num.tryParse(v);
      if (n != null && n > 0) return (n * 1000).round();
    }
  }
  return null;
}

int? _totalOfContentRange(String? value) {
  if (value == null) return null;
  final i = value.indexOf('/');
  if (i < 0) return null;
  return int.tryParse(value.substring(i + 1).trim());
}

class VideoResolveException implements Exception {
  final String message;
  final bool sourceGone;
  VideoResolveException(this.message, {this.sourceGone = false});
  @override
  String toString() => message;
}

const _desktopUa =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const _mobileUa =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';

String? weiboBidFromLink(String link) {
  final uri = Uri.tryParse(link);
  if (uri == null) return null;
  final host = uri.host;
  final seg = uri.pathSegments;
  if ((host == 'weibo.com' || host == 'www.weibo.com') && seg.length >= 2) {
    if (RegExp(r'^\d+$').hasMatch(seg[0]) &&
        RegExp(r'^[A-Za-z0-9]+$').hasMatch(seg[1])) {
      return seg[1];
    }
  }
  if (host == 'm.weibo.cn' && seg.length >= 2) {
    if ((seg[0] == 'detail' || seg[0] == 'status') &&
        RegExp(r'^[A-Za-z0-9]+$').hasMatch(seg[1])) {
      return seg[1];
    }
  }
  return null;
}

String? douyinAwemeIdFromLink(String link) {
  final uri = Uri.tryParse(link);
  if (uri == null) return null;
  final host = uri.host;
  if (host != 'www.douyin.com' &&
      host != 'douyin.com' &&
      host != 'www.iesdouyin.com' &&
      host != 'iesdouyin.com') {
    return null;
  }
  final seg = uri.pathSegments;
  if (seg.length >= 2 && seg[0] == 'video' && RegExp(r'^\d+$').hasMatch(seg[1])) {
    return seg[1];
  }
  if (seg.length >= 3 &&
      seg[0] == 'share' &&
      seg[1] == 'video' &&
      RegExp(r'^\d+$').hasMatch(seg[2])) {
    return seg[2];
  }
  return null;
}

bool isDouyinDashLine(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  return uri.path.contains('/aweme/v1/play/dash');
}

bool isWeiboVideoPageUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  return uri.host == 'video.weibo.com' && uri.path == '/show';
}

bool isBilibiliVideoUrl(String url) =>
    bilibiliVideoIdFromUrl(url) != null;

({String bvid, String aid})? bilibiliVideoIdFromUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final host = uri.host;
  if (host == 'player.bilibili.com') {
    final bvid = uri.queryParameters['bvid'] ?? '';
    final aid = uri.queryParameters['aid'] ?? '';
    if (bvid.isEmpty && aid.isEmpty) return null;
    return (bvid: bvid, aid: aid);
  }
  if (host == 'bilibili.com' ||
      host == 'www.bilibili.com' ||
      host == 'm.bilibili.com') {
    final seg = uri.pathSegments;
    if (seg.length >= 2 && seg[0] == 'video') {
      if (RegExp(r'^BV[A-Za-z0-9]+$').hasMatch(seg[1])) {
        return (bvid: seg[1], aid: '');
      }
      if (RegExp(r'^av\d+$', caseSensitive: false).hasMatch(seg[1])) {
        return (bvid: '', aid: seg[1].substring(2));
      }
    }
  }
  return null;
}

String bilibiliPageUrl(String bvid, String aid) => bvid.isNotEmpty
    ? 'https://www.bilibili.com/video/$bvid'
    : 'https://www.bilibili.com/video/av$aid';

const _youtubeIdRe = r'^[A-Za-z0-9_-]{11}$';

String? youtubeVideoIdFromUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final host = uri.host;
  if (host == 'youtu.be') {
    final id = uri.pathSegments.isEmpty ? '' : uri.pathSegments.first;
    return RegExp(_youtubeIdRe).hasMatch(id) ? id : null;
  }
  if (host == 'youtube.com' ||
      host == 'www.youtube.com' ||
      host == 'm.youtube.com' ||
      host == 'youtube-nocookie.com' ||
      host == 'www.youtube-nocookie.com') {
    final seg = uri.pathSegments;
    if (seg.length >= 2 && (seg[0] == 'embed' || seg[0] == 'shorts')) {
      return RegExp(_youtubeIdRe).hasMatch(seg[1]) ? seg[1] : null;
    }
    if (seg.isNotEmpty && seg[0] == 'watch') {
      final id = uri.queryParameters['v'] ?? '';
      return RegExp(_youtubeIdRe).hasMatch(id) ? id : null;
    }
  }
  return null;
}

String youtubeWatchUrl(String id) => 'https://www.youtube.com/watch?v=$id';

(int, int)? _mp4TopBox(Uint8List buf, String type) {
  var i = 0;
  while (i + 8 <= buf.length) {
    final view = ByteData.sublistView(buf, i, i + 8);
    var size = view.getUint32(0);
    final tag = String.fromCharCodes(buf.sublist(i + 4, i + 8));
    if (size == 0) size = buf.length - i;
    if (size < 8) return null;
    if (tag == type) return (i, size);
    i += size;
  }
  return null;
}

const _mp4VideoEntryTags = {
  'avc1',
  'avc3',
  'hvc1',
  'hev1',
  'vp08',
  'vp09',
  'av01',
  'mp4v',
};

((int, int)?, bool) _mp4VideoDims(Uint8List buf, int trakOff, int trakSize) {
  final end = trakOff + trakSize < buf.length ? trakOff + trakSize : buf.length;
  var parsed = false;
  (int, int)? walk(int start, int stop, int depth) {
    if (depth > 6) return null;
    var i = start;
    while (i + 8 <= stop) {
      final view = ByteData.sublistView(buf, i, i + 8);
      var size = view.getUint32(0);
      final tag = String.fromCharCodes(buf.sublist(i + 4, i + 8));
      if (size == 0) size = stop - i;
      if (size < 8) return null;
      if (tag == 'trak' || tag == 'mdia' || tag == 'minf' || tag == 'stbl') {
        final r = walk(i + 8, i + size < stop ? i + size : stop, depth + 1);
        if (r != null) return r;
      } else if (tag == 'stsd') {
        if (i + 16 > stop) return null;
        final n = ByteData.sublistView(buf, i + 12, i + 16).getUint32(0);
        var p = i + 16;
        for (var k = 0; k < n; k++) {
          if (p + 8 > stop) return null;
          final esize = ByteData.sublistView(buf, p, p + 4).getUint32(0);
          final fmt = String.fromCharCodes(buf.sublist(p + 4, p + 8));
          if (esize < 8 || p + esize > stop) return null;
          if (_mp4VideoEntryTags.contains(fmt) && p + 36 <= stop) {
            final d = ByteData.sublistView(buf, p, p + 36);
            final w = d.getUint16(32);
            final h = d.getUint16(34);
            if (w > 0 && h > 0) {
              parsed = true;
              return (w, h);
            }
          }
          p += esize;
        }
        parsed = true;
        return null;
      }
      i += size;
    }
    return null;
  }

  return (walk(trakOff + 8, end, 0), parsed);
}

class VideoResolver {
  final http.Client client;
  static const requestTimeout = Duration(seconds: 15);
  static const douyinProbeTimeout = Duration(seconds: 5);
  static const douyinProbeMaxHops = 5;
  static const douyinProbePasses = 2;
  static const douyinProbeGrace = Duration(milliseconds: 300);
  static const douyinTierPasses = 2;
  static const douyinTierTrakWindow = 256 * 1024;
  final Map<String, List<VideoQuality>> _douyinTierCache = {};
  VideoResolver(this.client);

  Future<VideoStream> resolve(
    RssVideoRef ref, {
    int? quality,
    String? biliCookie,
    String? weiboCookie,
    bool forceProgressive = false,
  }) => switch (ref.provider) {
    VideoProvider.weibo => _resolveWeibo(ref.id, quality, weiboCookie),
    VideoProvider.bilibili => _resolveBilibili(
      ref.id,
      quality,
      biliCookie,
      forceProgressive,
    ),
    VideoProvider.douyin => _resolveDouyin(ref, quality),
    VideoProvider.youtube => throw VideoResolveException(
      'youtube playback unsupported',
    ),
  };

  Future<VideoStream> _resolveDouyin(RssVideoRef ref, int? quality) async {
    final all = <String>{
      if (ref.streamUrl.isNotEmpty) ref.streamUrl,
      ...ref.streamUrlL,
    }.toList();
    final lines = [for (final u in all) if (!isDouyinDashLine(u)) u];
    if (all.length != lines.length) {
      debugPrint(
        'skip, 抖音 dash 线路只有画面没有声音, 跳过: ${all.length - lines.length}, '
        '剩余: ${lines.length}, id: ${ref.id}',
      );
    }
    if (lines.isEmpty) {
      throw VideoResolveException('douyin no stream url');
    }
    const headers = <String, String>{
      'User-Agent': _desktopUa,
      'Referer': 'https://www.douyin.com/',
    };
    final sw = Stopwatch()..start();
    final failures = <String>[];
    var goneCount = 0;
    for (var pass = 0; pass < douyinProbePasses; pass++) {
      goneCount = 0;
      failures.clear();
      final results =
          List<({String? url, String? err, int? size})?>.filled(lines.length, null);
      final settled = [for (var i = 0; i < lines.length; i++) Completer<void>()];
      final anySuccess = Completer<void>();
      final allDone = Completer<void>();
      var firstSuccessIndex = -1;
      var settledCount = 0;
      final probes = [
        for (var i = 0; i < lines.length; i++)
          _probeDouyinLine(lines[i], headers).then((r) {
            results[i] = r;
            settledCount++;
            settled[i].complete();
            if (r.url != null && !anySuccess.isCompleted) {
              firstSuccessIndex = i;
              anySuccess.complete();
            }
            if (settledCount == lines.length && !allDone.isCompleted) {
              allDone.complete();
            }
            return r;
          }),
      ];
      Future.wait(probes);
      final requested = quality != null && quality >= 0 && quality < lines.length
          ? quality
          : null;
      if (requested != null) {
        await settled[requested].future;
      } else {
        await Future.any<void>([anySuccess.future, allDone.future]);
      }
      var pick = -1;
      if (requested != null) {
        if (results[requested]?.url != null) pick = requested;
      } else if (anySuccess.isCompleted) {
        final earlier = [
          for (var j = 0; j < firstSuccessIndex; j++)
            if (results[j] == null) settled[j].future,
        ];
        if (earlier.isNotEmpty) {
          await Future.any<void>([
            Future.wait(earlier),
            Future<void>.delayed(douyinProbeGrace),
          ]);
        }
        for (var j = 0; j < lines.length; j++) {
          if (results[j]?.url != null) {
            pick = j;
            break;
          }
        }
      }
      if (pick >= 0) {
        final r = results[pick]!;
        for (var j = 0; j < pick; j++) {
          final e = results[j];
          failures.add(e == null ? 'line$j 宽限内未就绪' : 'line$j ${e.err}');
        }
        final verified = r.url!;
        debugPrint(
          'done, 抖音探测选中线路, line: $pick, count: ${lines.length}, '
          'pass: $pass, cdn: ${Uri.parse(verified).host}, '
          'cost: ${sw.elapsedMilliseconds}ms, 前序失败: ${failures.join('; ')}',
        );
        final cacheKey = '${ref.provider.name}:${ref.id}';
        final known = _douyinTierCache[cacheKey];
        return VideoStream(
          url: verified,
          headers: headers,
          qualities: known ?? const [],
          quality: pick,
          cache: VideoCacheSpec(
            videoKey: cacheKey,
            quality: pick,
            parts: [
              VideoCachePart(
                role: videoCacheRoleMedia,
                urls: <String>{verified, ...lines}.toList(),
              ),
            ],
            headers: headers,
            sizeBytes: r.size,
            relay: true,
          ),
          qualitiesProbe: known != null
              ? null
              : () async {
                  final tiers = await _douyinTiers(
                    ref.id,
                    lines,
                    results,
                    headers,
                  );
                  if (tiers.isNotEmpty) _douyinTierCache[cacheKey] = tiers;
                  return tiers;
                },
        );
      }
      for (var i = 0; i < lines.length; i++) {
        final r = results[i]!;
        if (r.err == 'play 404') goneCount++;
        failures.add('line$i ${r.err}');
      }
      if (goneCount == lines.length) break;
    }
    final gone = goneCount == lines.length;
    debugPrint(
      'fail, 抖音全部线路探测失败, count: ${lines.length}, '
      'cost: ${sw.elapsedMilliseconds}ms, gone: $gone, 明细: ${failures.join('; ')}',
    );
    throw VideoResolveException(
      'douyin all lines failed: ${failures.join('; ')}',
      sourceGone: gone,
    );
  }

  Future<List<VideoQuality>> _douyinTiers(
    String id,
    List<String> lines,
    List<({String? url, String? err, int? size})?> results,
    Map<String, String> headers,
  ) async {
    final labels = List<String?>.filled(lines.length, null);
    final misses = <String>[];
    var dead = 0;
    await Future.wait([
      for (var i = 0; i < lines.length; i++)
        () async {
          final url = results[i]?.url;
          if (url == null) {
            dead++;
            return;
          }
          final (dims, why) = await _douyinLineDims(url, headers);
          if (dims == null) {
            misses.add('line$i $why');
            return;
          }
          labels[i] = '${dims.$1 < dims.$2 ? dims.$1 : dims.$2}P';
        }(),
    ]);
    final tiers = <VideoQuality>[];
    for (var i = 0; i < lines.length; i++) {
      final label = labels[i];
      if (label == null) continue;
      final same = tiers.where((t) => t.label == label).toList();
      if (same.isEmpty) {
        tiers.add(VideoQuality(id: i, label: label));
      } else if (!same.any((t) => t.id == i)) {
        tiers.add(VideoQuality(id: i, label: '$label·${same.length + 1}'));
      }
    }
    debugPrint(
      'done, 抖音画质档, id: $id, tiers: ${tiers.length}, '
      'labels: ${labels.join(',')}, dead: $dead, '
      'miss: ${misses.join('; ')}',
    );
    return tiers;
  }

  Future<((int, int)?, String?)> _douyinLineDims(
    String url,
    Map<String, String> headers,
  ) async {
    var reason = 'probe failed';
    for (var attempt = 0; attempt < douyinTierPasses; attempt++) {
      try {
        final head = await _douyinFetchRange(url, headers, 256 * 1024);
        if (head == null) {
          reason = 'head fetch failed';
          continue;
        }
        final moov = _mp4TopBox(head, 'moov');
        if (moov == null) return (null, 'moov not in head 256KB');
        final traks = await _douyinTraks(url, headers, head, moov.$1, moov.$2);
        if (traks == null) {
          reason = 'trak header fetch failed';
          continue;
        }
        if (traks.isEmpty) return (null, 'no trak in moov');
        var networkFail = false;
        for (final (off, size) in traks) {
          final (inHead, parsed) = _mp4VideoDims(head, off, size);
          if (inHead != null) return (inHead, null);
          if (parsed || off + size <= head.length) continue;
          final win = await _douyinFetchWindow(
            url,
            headers,
            off,
            off + (size < douyinTierTrakWindow ? size : douyinTierTrakWindow),
          );
          if (win == null) {
            networkFail = true;
            break;
          }
          final (dims, done) = _mp4VideoDims(win, 0, size);
          if (dims != null) return (dims, null);
          if (!done) reason = 'stsd beyond trak window $douyinTierTrakWindow';
        }
        if (networkFail) {
          reason = 'trak window fetch failed';
          continue;
        }
        return (null, reason == 'probe failed' ? 'no video trak' : reason);
      } catch (_) {}
    }
    return (null, reason);
  }

  Future<Uint8List?> _douyinFetchRange(
    String url,
    Map<String, String> headers,
    int end,
  ) async {
    final r = await _douyinWalk(url, headers, 'bytes=0-${end - 1}');
    return r.bytes;
  }

  Future<Uint8List?> _douyinFetchWindow(
    String url,
    Map<String, String> headers,
    int start,
    int end,
  ) async {
    final r = await _douyinWalk(url, headers, 'bytes=$start-${end - 1}');
    return r.bytes;
  }

  Future<List<(int, int)>?> _douyinTraks(
    String url,
    Map<String, String> headers,
    Uint8List head,
    int moovOff,
    int moovSize,
  ) async {
    final out = <(int, int)>[];
    var i = moovOff + 8;
    final end = moovOff + moovSize;
    while (i + 8 <= end) {
      Uint8List h;
      if (i + 8 <= head.length) {
        h = Uint8List.sublistView(head, i, i + 8);
      } else {
        final w = await _douyinFetchWindow(url, headers, i, i + 8);
        if (w == null || w.length < 8) return null;
        h = w;
      }
      var size = ByteData.sublistView(h, 0, 4).getUint32(0);
      final tag = String.fromCharCodes(h.sublist(4, 8));
      if (size == 0) size = end - i;
      if (size < 8) return null;
      if (tag == 'trak') out.add((i, size));
      i += size;
    }
    return out;
  }

  Future<({String? url, String? err, int? size})> _probeDouyinLine(
    String url,
    Map<String, String> headers,
  ) async {
    final r = await _douyinWalk(url, headers, 'bytes=0-1');
    return (url: r.url, err: r.err, size: r.size);
  }

  Future<({String? url, String? err, int? size, Uint8List? bytes})>
  _douyinWalk(String url, Map<String, String> headers, String range) async {
    var current = Uri.parse(url);
    var hop = 0;
    try {
      while (true) {
        final req = http.Request('GET', current)
          ..headers.addAll(headers)
          ..headers['Range'] = range
          ..followRedirects = false;
        final resp = await client.send(req).timeout(douyinProbeTimeout);
        if (resp.statusCode >= 300 && resp.statusCode < 400) {
          final loc = resp.headers['location'];
          await resp.stream.drain<void>();
          final stage = hop == 0 ? 'play' : 'cdn';
          if (loc == null || loc.isEmpty) {
            return (
              url: null,
              err: '$stage ${resp.statusCode} no location',
              size: null,
              bytes: null,
            );
          }
          hop++;
          if (hop >= douyinProbeMaxHops) {
            return (
              url: null,
              err: 'too many redirects @${current.host}',
              size: null,
              bytes: null,
            );
          }
          current = current.resolve(loc);
          continue;
        }
        final ok = resp.statusCode == 200 || resp.statusCode == 206;
        final total = _totalOfContentRange(resp.headers['content-range']);
        final bytes = ok
            ? (await resp.stream.fold<BytesBuilder>(
                BytesBuilder(),
                (b, chunk) => b..add(chunk),
              )).takeBytes()
            : null;
        if (!ok) await resp.stream.drain<void>();
        if (ok) {
          return (
            url: current.toString(),
            err: null,
            size: total,
            bytes: bytes != null && bytes.isEmpty ? null : bytes,
          );
        }
        return hop == 0
            ? (url: null, err: 'play ${resp.statusCode}', size: null, bytes: null)
            : (
                url: null,
                err: 'cdn ${resp.statusCode} @${current.host}',
                size: null,
                bytes: null,
              );
      }
    } on TimeoutException {
      return (
        url: null,
        err: hop == 0 ? 'play timeout' : 'cdn timeout @${current.host}',
        size: null,
        bytes: null,
      );
    } catch (e) {
      return (
        url: null,
        err: hop == 0 ? 'play $e' : 'cdn @${current.host} $e',
        size: null,
        bytes: null,
      );
    }
  }

  Future<Map<String, dynamic>> _getJson(
    Uri uri,
    Map<String, String> headers,
  ) async {
    final resp = await client.get(uri, headers: headers).timeout(requestTimeout);
    if (resp.statusCode != 200) {
      throw VideoResolveException('HTTP ${resp.statusCode}');
    }
    final data = jsonDecode(utf8.decode(resp.bodyBytes));
    if (data is! Map<String, dynamic>) {
      throw VideoResolveException('bad response');
    }
    return data;
  }

  Future<String> bilibiliCover(String id) async {
    final query = id.startsWith('BV') ? 'bvid=$id' : 'aid=$id';
    final data = await _getJson(
      Uri.parse('https://api.bilibili.com/x/web-interface/view?$query'),
      const {
        'User-Agent': _desktopUa,
        'Referer': 'https://www.bilibili.com',
      },
    );
    if (data['code'] != 0) {
      throw VideoResolveException('bilibili view ${data['message']}');
    }
    final pic = (data['data'] as Map?)?['pic'];
    return pic is String ? pic : '';
  }

  Future<VideoStream> _resolveWeibo(
    String bid,
    int? quality,
    String? cookie,
  ) async {
    final data = await _getJson(
      Uri.parse('https://m.weibo.cn/statuses/show?id=$bid'),
      {
        'User-Agent': _mobileUa,
        'Referer': 'https://m.weibo.cn/detail/$bid',
        'X-Requested-With': 'XMLHttpRequest',
        if ((cookie ?? '').isNotEmpty) 'Cookie': cookie!,
      },
    );
    if (data['ok'] != 1) throw VideoResolveException('weibo api not ok');
    final pageInfo = (data['data'] as Map?)?['page_info'] as Map?;
    if (pageInfo == null || pageInfo['type'] != 'video') {
      throw VideoResolveException('weibo post has no video');
    }
    final urls = pageInfo['urls'] as Map? ?? const {};
    final media = pageInfo['media_info'] as Map? ?? const {};
    final byId = <int, String>{};
    final numericTier = RegExp(r'^mp4_(\d+)p_mp4$');
    for (final e in urls.entries) {
      final m = numericTier.firstMatch('${e.key}');
      final url = e.value;
      if (m != null && url is String && url.isNotEmpty) {
        byId[int.parse(m.group(1)!)] = url;
      }
    }
    final hd = (urls['mp4_hd_mp4'] ?? media['stream_url_hd']) as String?;
    final ld = (urls['mp4_ld_mp4'] ?? media['stream_url']) as String?;
    if ((hd ?? '').isNotEmpty) byId.putIfAbsent(480, () => hd!);
    if ((ld ?? '').isNotEmpty) byId.putIfAbsent(360, () => ld!);
    if (byId.isEmpty) throw VideoResolveException('weibo no stream url');
    final ids = byId.keys.toList()..sort((a, b) => b.compareTo(a));
    final pick = ids.contains(quality) ? quality! : ids.first;
    const streamHeaders = {
      'User-Agent': _desktopUa,
      'Referer': 'https://weibo.com/',
    };
    return VideoStream(
      url: byId[pick]!,
      qualities: [
        for (final id in ids) VideoQuality(id: id, label: '${id}p'),
      ],
      quality: pick,
      headers: streamHeaders,
      cache: VideoCacheSpec(
        videoKey: '${VideoProvider.weibo.name}:$bid',
        quality: pick,
        durationMs: _weiboDurationMs(pageInfo, media),
        parts: [
          VideoCachePart(role: videoCacheRoleMedia, urls: [byId[pick]!]),
        ],
        headers: streamHeaders,
        qualities: [
          for (final id in ids)
            VideoCacheQuality(id: id, label: '${id}p'),
        ],
      ),
    );
  }

  Future<VideoStream> _resolveBilibili(
    String id,
    int? quality,
    String? biliCookie,
    bool forceProgressive,
  ) async {
    final isBvid = id.startsWith('BV');
    final query = isBvid ? 'bvid=$id' : 'aid=$id';
    final headers = {
      'User-Agent': _desktopUa,
      'Referer': 'https://www.bilibili.com',
      if ((biliCookie ?? '').isNotEmpty) 'Cookie': 'SESSDATA=$biliCookie',
    };
    final view = await _getJson(
      Uri.parse('https://api.bilibili.com/x/web-interface/view?$query'),
      headers,
    );
    if (view['code'] != 0) {
      throw VideoResolveException('bilibili view ${view['message']}');
    }
    final viewData = view['data'] as Map?;
    final cid = viewData?['cid'];
    final bvid = (viewData?['bvid'] as String?) ?? (isBvid ? id : '');
    final aid = viewData?['aid']?.toString() ?? (isBvid ? '' : id);
    if (cid == null) throw VideoResolveException('bilibili no cid');
    final videoKey = '${VideoProvider.bilibili.name}:$id';
    final epId = _pgcEpId(viewData);
    if (epId != null) {
      return _resolveBilibiliPgc(
        epId,
        cid,
        quality,
        headers,
        videoKey,
        forceProgressive,
      );
    }
    final playQuery = bvid.isNotEmpty ? 'bvid=$bvid' : 'aid=$aid';
    if (!forceProgressive && (biliCookie ?? '').isNotEmpty) {
      final dash = await _resolveBilibiliDash(
        Uri.parse(
          'https://api.bilibili.com/x/player/playurl'
          '?$playQuery&cid=$cid&qn=${quality ?? 120}&fnval=16&fourk=1',
        ),
        cid,
        quality,
        headers,
        bvid.isNotEmpty ? bvid : 'av$aid',
        videoKey,
      );
      if (dash != null) return dash;
    }
    final play = await _getJson(
      Uri.parse(
        'https://api.bilibili.com/x/player/playurl'
        '?$playQuery&cid=$cid&qn=${quality ?? 120}'
        '&platform=html5&high_quality=1&fnval=1',
      ),
      headers,
    );
    if (play['code'] != 0) {
      throw VideoResolveException('bilibili playurl ${play['message']}');
    }
    return _biliProgressive(play['data'] as Map?, headers, videoKey, quality);
  }

  int? _pgcEpId(Map? viewData) {
    final redirect = viewData?['redirect_url'];
    if (redirect is! String) return null;
    final m = RegExp(r'/ep(\d+)').firstMatch(redirect);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  Future<VideoStream> _resolveBilibiliPgc(
    int epId,
    int cid,
    int? quality,
    Map<String, String> headers,
    String videoKey,
    bool forceProgressive,
  ) async {
    final base =
        'https://api.bilibili.com/pgc/player/web/playurl?ep_id=$epId'
        '&qn=${quality ?? 120}';
    if (!forceProgressive && (headers['Cookie'] ?? '').isNotEmpty) {
      final dash = await _resolveBilibiliDash(
        Uri.parse('$base&fnval=16&fourk=1'),
        cid,
        quality,
        headers,
        'ep$epId',
        videoKey,
        payloadKey: 'result',
      );
      if (dash != null) return dash;
    }
    final play = await _getJson(Uri.parse('$base&fnval=1'), headers);
    if (play['code'] != 0) {
      throw VideoResolveException('bilibili pgc playurl ${play['message']}');
    }
    return _biliProgressive(play['result'] as Map?, headers, videoKey, quality);
  }

  VideoStream _biliProgressive(
    Map? playData,
    Map<String, String> headers,
    String videoKey,
    int? quality,
  ) {
    final durl = playData?['durl'] as List?;
    final url = (durl?.firstOrNull as Map?)?['url'] as String? ?? '';
    if (url.isEmpty) throw VideoResolveException('bilibili no stream url');
    final acceptQuality = (playData?['accept_quality'] as List?) ?? const [];
    final acceptDesc = (playData?['accept_description'] as List?) ?? const [];
    final qualities = <VideoQuality>[];
    for (var i = 0; i < acceptQuality.length; i++) {
      final q = acceptQuality[i];
      if (q is! int) continue;
      final label = i < acceptDesc.length && acceptDesc[i] is String
          ? acceptDesc[i] as String
          : '$q';
      qualities.add(VideoQuality(id: q, label: label));
    }
    final picked = (playData?['quality'] as int?) ?? (quality ?? 64);
    final displayQualities = dedupeVideoQualities(qualities, picked);
    const cdnHeaders = {
      'User-Agent': _desktopUa,
      'Referer': 'https://www.bilibili.com',
    };
    return VideoStream(
      url: url,
      headers: headers,
      qualities: displayQualities,
      quality: picked,
      cache: VideoCacheSpec(
        videoKey: videoKey,
        quality: picked,
        parts: [
          VideoCachePart(role: videoCacheRoleMedia, urls: [url]),
        ],
        durationMs: (playData?['timelength'] as int?),
        sizeBytes: (durl?.firstOrNull as Map?)?['size'] as int?,
        headers: cdnHeaders,
        qualities: [
          for (final q in displayQualities)
            VideoCacheQuality(id: q.id, label: q.label),
        ],
      ),
    );
  }

  Future<VideoStream?> _resolveBilibiliDash(
    Uri url,
    int cid,
    int? quality,
    Map<String, String> headers,
    String nameKey,
    String videoKey, {
    String payloadKey = 'data',
  }) async {
    final play = await _getJson(url, headers);
    if (play['code'] != 0) return null;
    final playData = play[payloadKey] as Map?;
    final dash = playData?['dash'] as Map?;
    if (dash == null) return null;
    final byId = <int, Map>{};
    for (final v in (dash['video'] as List? ?? const [])) {
      if (v is! Map) continue;
      final q = v['id'];
      if (q is! int) continue;
      final cur = byId[q];
      if (cur == null || (v['codecid'] == 7 && cur['codecid'] != 7)) {
        byId[q] = v;
      }
    }
    final audios = (dash['audio'] as List? ?? const [])
        .whereType<Map>()
        .where((a) => a['id'] is int)
        .toList();
    if (byId.isEmpty || audios.isEmpty) return null;
    final tiers = byId.keys.toList()..sort((a, b) => b.compareTo(a));
    final pick = quality != null && byId.containsKey(quality)
        ? quality
        : tiers.first;
    final v = byId[pick]!;
    audios.sort((a, b) => (b['id'] as int).compareTo(a['id'] as int));
    final a = audios.first;
    final vBase = v['segment_base'] as Map?;
    final aBase = a['segment_base'] as Map?;
    final vUrls = _biliCdnUrlL(v);
    final aUrls = _biliCdnUrlL(a);
    if (vBase == null || aBase == null || vUrls.isEmpty || aUrls.isEmpty) {
      return null;
    }
    final String vUrl;
    final String aUrl;
    try {
      await biliRelay.ensureStarted();
      vUrl = biliRelay.register(vUrls);
      aUrl = biliRelay.register(aUrls);
    } catch (_) {
      return null;
    }
    final acceptQ = (playData?['accept_quality'] as List?) ?? const [];
    final acceptD = (playData?['accept_description'] as List?) ?? const [];
    final descById = <int, String>{};
    for (var i = 0; i < acceptQ.length; i++) {
      if (acceptQ[i] is int && i < acceptD.length && acceptD[i] is String) {
        descById[acceptQ[i] as int] = acceptD[i] as String;
      }
    }
    final durationMs = (playData?['timelength'] as int?) ?? 0;
    final template = _biliMpd(
      durationMs: durationMs,
      video: v,
      audio: a,
      videoUrl: videoCacheVideoToken,
      audioUrl: videoCacheAudioToken,
    );
    final mpd = template
        .replaceAll(videoCacheVideoToken, vUrl)
        .replaceAll(videoCacheAudioToken, aUrl);
    final path = writeBiliManifest(
      'rss_bili_${nameKey}_${cid}_${pick}_'
      '${DateTime.now().millisecondsSinceEpoch}.mp4',
      mpd,
    );
    final displayQualities = dedupeVideoQualities([
      for (final q in tiers) VideoQuality(id: q, label: descById[q] ?? '$q'),
    ], pick);
    return VideoStream(
      url: Uri.file(path).toString(),
      qualities: displayQualities,
      quality: pick,
      manifestPath: path,
      cache: VideoCacheSpec(
        videoKey: videoKey,
        quality: pick,
        durationMs: durationMs,
        parts: [
          VideoCachePart(role: videoCacheRoleVideo, urls: vUrls),
          VideoCachePart(role: videoCacheRoleAudio, urls: aUrls),
        ],
        headers: const {
          'User-Agent': _desktopUa,
          'Referer': 'https://www.bilibili.com',
        },
        manifestTemplate: template,
        qualities: [
          for (final q in displayQualities)
            VideoCacheQuality(id: q.id, label: q.label),
        ],
      ),
    );
  }
}

List<String> _biliCdnUrlL(Map r) {
  final out = <String>[];
  void add(Object? u) {
    if (u is String && u.startsWith('https://') && !out.contains(u)) {
      out.add(u);
    }
  }

  add(r['base_url'] ?? r['baseUrl']);
  final backup = r['backup_url'] ?? r['backupUrl'];
  if (backup is List) backup.forEach(add);
  return out;
}

String _biliMpdUrl(String url) => url.replaceAll('&', '&amp;amp;');

String _biliMpdRep(Map r, String url, String extra) {
  final sb = r['segment_base'] as Map;
  final id = r['id'];
  final bandwidth = (r['bandwidth'] as int?) ?? 0;
  final codecs = (r['codecs'] as String?) ?? '';
  return '<Representation id="$id" bandwidth="$bandwidth" '
      'codecs="$codecs"$extra>'
      '<BaseURL>${_biliMpdUrl(url)}</BaseURL>'
      '<SegmentBase indexRange="${sb['index_range']}">'
      '<Initialization range="${sb['initialization']}"/></SegmentBase>'
      '</Representation>';
}

String _biliMpd({
  required int durationMs,
  required Map video,
  required Map audio,
  required String videoUrl,
  required String audioUrl,
}) {
  final seconds = (durationMs / 1000).toStringAsFixed(3);
  final width = video['width'];
  final height = video['height'];
  final frameRate = video['frame_rate'] ?? video['frameRate'];
  final vExtra = StringBuffer();
  if (width is int) vExtra.write(' width="$width"');
  if (height is int) vExtra.write(' height="$height"');
  if (frameRate != null) vExtra.write(' frameRate="$frameRate"');
  return '<?xml version="1.0" encoding="UTF-8"?>'
      '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" '
      'mediaPresentationDuration="PT${seconds}S" minBufferTime="PT1.5S" '
      'profiles="urn:mpeg:dash:profile:isoff-on-demand:2011"><Period>'
      '<AdaptationSet mimeType="video/mp4" contentType="video" '
      'subsegmentAlignment="true">'
      '${_biliMpdRep(video, videoUrl, vExtra.toString())}'
      '</AdaptationSet>'
      '<AdaptationSet mimeType="audio/mp4" contentType="audio" lang="und">'
      '${_biliMpdRep(audio, audioUrl, '')}'
      '</AdaptationSet></Period></MPD>';
}