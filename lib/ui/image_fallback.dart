import 'dart:convert';

import 'package:flutter/foundation.dart';

enum ImageLoadMode { direct, proxy, race }

final ValueNotifier<ImageLoadMode> imageLoadModeNotifier =
    ValueNotifier<ImageLoadMode>(ImageLoadMode.race);
final ValueNotifier<int> imageHedgeSecondsNotifier = ValueNotifier<int>(
  imageHedgeDefaultSeconds,
);

bool get imageDirectFirst {
  final mode = imageLoadModeNotifier.value;
  if (mode == ImageLoadMode.direct) return true;
  return mode == ImageLoadMode.race && !kIsWeb;
}

String resolveImageUrl(String url) {
  if (!imageDirectFirst) return url;
  return minifluxProxyOriginUrl(url) ?? url;
}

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

String? minifluxProxyOriginUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final segL = uri.pathSegments;
  if (segL.length != 3 || segL.first != 'proxy') return null;
  try {
    final origin = utf8.decode(base64Url.decode(base64Url.normalize(segL.last)));
    final originUri = Uri.tryParse(origin);
    if (originUri == null ||
        !(originUri.isScheme('http') || originUri.isScheme('https')) ||
        originUri.host.isEmpty) {
      return null;
    }
    return origin;
  } on FormatException {
    return null;
  }
}

List<String> imageUrlFallbackL(String url) {
  final origin = minifluxProxyOriginUrl(url);
  return [?origin, ..._mirrorVariantL(origin ?? url)];
}

List<String> _mirrorVariantL(String url) {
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
  final uri = Uri.tryParse(url);
  final host = uri?.host ?? '';
  if (host.endsWith('.sinaimg.cn')) {
    return const {'Referer': 'https://weibo.com/'};
  }
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
    return null;
  }
  if (minifluxProxyOriginUrl(url) != null) return null;
  return {'Referer': '${uri.scheme}://$host/'};
}

enum RssImageTier { display, thumb, full }

const sinaDisplayTier = 'mw690';
const sinaThumbTier = 'orj360';
const imageHedgeDefaultSeconds = 2;
const imageHedgeMinSeconds = 1;
const imageHedgeMaxSeconds = 10;

final _sinaTierPattern = RegExp(
  r'^(mw\d+|large|orj\d+|thumb\d+|bmiddle|small|square)$',
);

bool isSinaTierUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.host.endsWith('.sinaimg.cn')) return false;
  final segL = uri.pathSegments;
  return segL.length == 2 &&
      _sinaTierPattern.hasMatch(segL.first) &&
      segL.last.isNotEmpty;
}

String? sinaTierUrl(String url, String tier) {
  if (!isSinaTierUrl(url)) return null;
  final uri = Uri.parse(url);
  final segL = uri.pathSegments;
  if (segL.first == tier) return url;
  return uri.replace(pathSegments: [tier, segL.last]).toString();
}

String resolveImageTierUrl(String url, RssImageTier tier) {
  final base = minifluxProxyOriginUrl(url) ?? url;
  if (!imageDirectFirst || !isSinaTierUrl(base)) return resolveImageUrl(url);
  return switch (tier) {
    RssImageTier.display => sinaTierUrl(base, sinaDisplayTier)!,
    RssImageTier.thumb => sinaTierUrl(base, sinaThumbTier)!,
    RssImageTier.full => base,
  };
}

List<String> imageTierFallbackL(String url, RssImageTier tier) {
  final resolved = resolveImageTierUrl(url, tier);
  final origin = minifluxProxyOriginUrl(url);
  final mode = imageLoadModeNotifier.value;
  if (kIsWeb || origin == null) return imageUrlFallbackL(resolved);
  if (mode == ImageLoadMode.direct) {
    return [
      if (isSinaTierUrl(origin) && resolved != origin) origin,
      ..._mirrorVariantL(origin),
    ];
  }
  if (mode == ImageLoadMode.proxy) {
    return [origin, ..._mirrorVariantL(origin)];
  }
  if (isSinaTierUrl(origin)) {
    return [
      if (resolved != origin) origin,
      if (url != resolved && url != origin) url,
    ];
  }
  return [url, ..._mirrorVariantL(origin)];
}