import 'dart:convert';

import 'package:http/http.dart' as http;

enum VideoProvider { weibo, bilibili }

class RssVideoRef {
  final VideoProvider provider;
  final String id;
  final String pageUrl;
  final String posterUrl;
  const RssVideoRef({
    required this.provider,
    required this.id,
    required this.pageUrl,
    this.posterUrl = '',
  });

  bool get playable => id.isNotEmpty;
  String get label => provider == VideoProvider.weibo ? '微博视频' : 'b站视频';

  RssVideoRef copyWith({String? posterUrl}) => RssVideoRef(
    provider: provider,
    id: id,
    pageUrl: pageUrl,
    posterUrl: posterUrl ?? this.posterUrl,
  );
}

class VideoStream {
  final String url;
  final Map<String, String> headers;
  const VideoStream({required this.url, this.headers = const {}});
}

class VideoResolveException implements Exception {
  final String message;
  VideoResolveException(this.message);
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

class VideoResolver {
  final http.Client client;
  static const requestTimeout = Duration(seconds: 15);
  VideoResolver(this.client);

  Future<VideoStream> resolve(RssVideoRef ref) => switch (ref.provider) {
    VideoProvider.weibo => _resolveWeibo(ref.id),
    VideoProvider.bilibili => _resolveBilibili(ref.id),
  };

  Future<Map<String, dynamic>> _getJson(
    Uri uri,
    Map<String, String> headers,
  ) async {
    final resp = await client.get(uri, headers: headers).timeout(requestTimeout);
    if (resp.statusCode != 200) {
      throw VideoResolveException('HTTP ${resp.statusCode}');
    }
    final data = jsonDecode(resp.body);
    if (data is! Map<String, dynamic>) {
      throw VideoResolveException('bad response');
    }
    return data;
  }

  Future<VideoStream> _resolveWeibo(String bid) async {
    final data = await _getJson(
      Uri.parse('https://m.weibo.cn/statuses/show?id=$bid'),
      {
        'User-Agent': _mobileUa,
        'Referer': 'https://m.weibo.cn/detail/$bid',
        'X-Requested-With': 'XMLHttpRequest',
      },
    );
    if (data['ok'] != 1) throw VideoResolveException('weibo api not ok');
    final pageInfo = (data['data'] as Map?)?['page_info'] as Map?;
    if (pageInfo == null || pageInfo['type'] != 'video') {
      throw VideoResolveException('weibo post has no video');
    }
    final urls = pageInfo['urls'] as Map? ?? const {};
    final media = pageInfo['media_info'] as Map? ?? const {};
    final candidates = [
      urls['mp4_720p_mp4'],
      urls['mp4_hd_mp4'],
      urls['mp4_ld_mp4'],
      media['stream_url_hd'],
      media['stream_url'],
    ];
    final url = candidates.whereType<String>().firstWhere(
      (u) => u.isNotEmpty,
      orElse: () => '',
    );
    if (url.isEmpty) throw VideoResolveException('weibo no stream url');
    return VideoStream(
      url: url,
      headers: const {
        'User-Agent': _desktopUa,
        'Referer': 'https://weibo.com/',
      },
    );
  }

  Future<VideoStream> _resolveBilibili(String id) async {
    final isBvid = id.startsWith('BV');
    final query = isBvid ? 'bvid=$id' : 'aid=$id';
    const headers = {
      'User-Agent': _desktopUa,
      'Referer': 'https://www.bilibili.com',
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
    final playQuery = bvid.isNotEmpty ? 'bvid=$bvid' : 'aid=$aid';
    final play = await _getJson(
      Uri.parse(
        'https://api.bilibili.com/x/player/playurl'
        '?$playQuery&cid=$cid&qn=64&platform=html5&high_quality=1&fnval=1',
      ),
      headers,
    );
    if (play['code'] != 0) {
      throw VideoResolveException('bilibili playurl ${play['message']}');
    }
    final durl = (play['data'] as Map?)?['durl'] as List?;
    final url = (durl?.firstOrNull as Map?)?['url'] as String? ?? '';
    if (url.isEmpty) throw VideoResolveException('bilibili no stream url');
    return VideoStream(url: url, headers: headers);
  }
}