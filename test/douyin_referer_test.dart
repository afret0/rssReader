import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/video_source.dart';

void main() {
  const referer = 'https://www.douyin.com/';
  const ref = RssVideoRef(
    provider: VideoProvider.douyin,
    id: '7640418765007989627',
    pageUrl: 'https://www.douyin.com/video/7640418765007989627',
    streamUrl: 'https://www.douyin.com/aweme/v1/play/?file_id=a',
    streamUrlL: ['https://www.douyin.com/aweme/v1/play/?file_id=b'],
  );

  test('douyin probe, playback and cache headers all carry the referer',
      () async {
    final seen = <http.Request>[];
    final resolver = VideoResolver(MockClient((req) async {
      seen.add(req);
      if (req.url.path.contains('/aweme/v1/play')) {
        return http.Response('', 302, headers: {
          'location': 'https://v26-web.douyinvod.example/v.mp4',
        });
      }
      return http.Response('', 206);
    }));
    final stream = await resolver.resolve(ref);
    expect(stream.url, 'https://v26-web.douyinvod.example/v.mp4');
    expect(seen.length, 4);
    for (final req in seen) {
      expect(req.headers['Referer'], referer, reason: '${req.url}');
      expect(req.headers['User-Agent'], contains('Mozilla/5.0'));
    }
    expect(stream.headers['Referer'], referer);
    expect(stream.cache!.headers['Referer'], referer);
  });

  test('douyin retry pass keeps the referer after all lines 403', () async {
    final seen = <http.Request>[];
    var cdnHits = 0;
    final resolver = VideoResolver(MockClient((req) async {
      seen.add(req);
      if (req.url.path.contains('/aweme/v1/play')) {
        return http.Response('', 302, headers: {
          'location': 'https://v26-web.douyinvod.example/v.mp4',
        });
      }
      cdnHits++;
      if (cdnHits <= 2) return http.Response('403 Forbidden', 403);
      return http.Response('', 206);
    }));
    final stream = await resolver.resolve(ref);
    expect(stream.url, 'https://v26-web.douyinvod.example/v.mp4');
    expect(seen.length, 8);
    for (final req in seen) {
      expect(req.headers['Referer'], referer, reason: '${req.url}');
    }
  });
}