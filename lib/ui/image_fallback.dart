const imageFallbackHostL = {'img.toto.im', 'img.wangmoyu.com'};

const _sinaSizeL = ['mw600', 'large', 'orj360'];
const _sinaHostL = [
  'wx1.sinaimg.cn',
  'wx2.sinaimg.cn',
  'wx3.sinaimg.cn',
  'wx4.sinaimg.cn',
];

bool _isSinaSize(String s) =>
    _sinaSizeL.contains(s) || RegExp(r'^mw\d+$').hasMatch(s);

List<String> imageUrlFallbackL(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !imageFallbackHostL.contains(uri.host) ||
      uri.pathSegments.length != 2) {
    return const [];
  }
  final size = uri.pathSegments.first;
  final file = uri.pathSegments.last;
  if (!_isSinaSize(size) || file.isEmpty) return const [];
  final out = <String>[];
  for (final s in _sinaSizeL) {
    if (s == size) continue;
    out.add(uri.replace(pathSegments: [s, file]).toString());
  }
  if (uri.host == 'img.toto.im') {
    for (final h in _sinaHostL) {
      out.add(uri.replace(host: h).toString());
    }
  }
  return out;
}

Map<String, String>? imageRequestHeaders(String url) {
  final host = Uri.tryParse(url)?.host ?? '';
  if (host.endsWith('.sinaimg.cn')) {
    return const {'Referer': 'https://weibo.com/'};
  }
  return null;
}