import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/image_cache_engine.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/image_fallback.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_image.dart';
import 'package:rss_reader/ui/theme.dart';

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  return store;
}

Future<void> _seedImage(AppStore store, String src) async {
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f1',
      url: 'https://f.example/feed',
      title: const Value('F'),
      createAt: 1,
    ),
  );
  await store.db.insertArticlesBatch([
    ArticlesCompanion.insert(
      id: 'mf-11',
      feedId: 'f1',
      title: 'T',
      link: const Value('https://example.com/o'),
      contentHtml: Value('<img src="$src" loading="lazy"/>'),
      publishedAt: 1,
      fetchedAt: 1,
    ),
  ]);
  await store.reloadArticles();
  await store.openArticle('mf-11');
}

NetworkImage _imageNetwork(WidgetTester tester) {
  final img = tester.widget<Image>(find.byType(Image));
  var provider = img.image;
  if (provider is ResizeImage) provider = provider.imageProvider;
  return provider as NetworkImage;
}

String _imageUrl(WidgetTester tester) => _imageNetwork(tester).url;

Future<void> _pumpUntilUrl(WidgetTester tester, String url) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (_imageUrl(tester) == url) return;
  }
  fail('image never advanced to $url, stuck at ${_imageUrl(tester)}');
}

String _proxyUrl(String origin) {
  final digest = base64Url.encode(utf8.encode('0123456789abcdef0123456789abcdef'));
  final encoded = base64Url.encode(utf8.encode(origin));
  return 'http://192.168.31.122:8080/proxy/$digest/$encoded';
}

Future<Uint8List> _png(WidgetTester tester) async {
  late Uint8List bytes;
  await tester.runAsync(() async {
    const w = 8, h = 6;
    final pixels = Uint8List(w * h * 4);
    for (var i = 0; i < pixels.length; i += 4) {
      pixels[i] = 200;
      pixels[i + 1] = 100;
      pixels[i + 2] = 100;
      pixels[i + 3] = 255;
    }
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      pixels,
      w,
      h,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    final image = await completer.future;
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    bytes = data!.buffer.asUint8List();
    image.dispose();
  });
  return bytes;
}

class _FakeHeaders implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._response);
  final HttpClientResponse _response;
  @override
  HttpHeaders get headers => _FakeHeaders();
  @override
  Future<HttpClientResponse> close() async => _response;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _StalledRequest implements HttpClientRequest {
  @override
  HttpHeaders get headers => _FakeHeaders();
  @override
  Future<HttpClientResponse> close() => Completer<HttpClientResponse>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeResponse implements HttpClientResponse {
  _FakeResponse(this._bytes);
  final Uint8List _bytes;
  @override
  int get statusCode => HttpStatus.ok;
  @override
  int get contentLength => _bytes.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(_bytes).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RoutingClient implements HttpClient {
  _RoutingClient(this._bytes, {this.stallSina = false, this.stallHost});
  final Uint8List _bytes;
  final bool stallSina;
  final String? stallHost;
  final requested = <String>[];
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requested.add(url.toString());
    if (stallHost != null && url.host == stallHost) {
      return _StalledRequest();
    }
    if (stallSina && url.host.endsWith('.sinaimg.cn')) {
      return _StalledRequest();
    }
    return _FakeRequest(_FakeResponse(_bytes));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  test('proxy url decodes to origin', () {
    const origin = 'https://wx1.sinaimg.cn/mw600/a.jpg';
    expect(minifluxProxyOriginUrl(_proxyUrl(origin)), origin);
    expect(
      minifluxProxyOriginUrl(
        'http://121.40.66.234:18080/proxy/abc/${base64Url.encode(utf8.encode('https://i0.hdslb.com/a.jpg'))}',
      ),
      'https://i0.hdslb.com/a.jpg',
    );
  });

  test('non proxy or malformed proxy urls decode to null', () {
    expect(minifluxProxyOriginUrl('https://img.toto.im/mw600/a.jpg'), isNull);
    expect(minifluxProxyOriginUrl('http://h/proxy/abc'), isNull);
    expect(minifluxProxyOriginUrl('http://h/proxy/abc/def/ghi'), isNull);
    expect(minifluxProxyOriginUrl('http://h/img/abc/def'), isNull);
    expect(minifluxProxyOriginUrl('http://h/proxy/abc/%%%'), isNull);
    expect(
      minifluxProxyOriginUrl(
        'http://h/proxy/abc/${base64Url.encode(utf8.encode('ftp://x/a.jpg'))}',
      ),
      isNull,
    );
    expect(
      minifluxProxyOriginUrl(
        'http://h/proxy/abc/${base64Url.encode(utf8.encode('not a url'))}',
      ),
      isNull,
    );
  });

  test('proxied mirror image falls back to origin then mirror variants', () {
    const origin = 'https://img.toto.im/orj360/a.jpg';
    expect(imageUrlFallbackL(_proxyUrl(origin)), [
      origin,
      'https://img.toto.im/mw600/a.jpg',
      'https://img.toto.im/large/a.jpg',
      'https://wx1.sinaimg.cn/orj360/a.jpg',
      'https://wx2.sinaimg.cn/orj360/a.jpg',
      'https://wx3.sinaimg.cn/orj360/a.jpg',
      'https://wx4.sinaimg.cn/orj360/a.jpg',
    ]);
  });

  test('proxied non mirror image falls back to origin only', () {
    const origin = 'https://i0.hdslb.com/mw600/a.jpg';
    expect(imageUrlFallbackL(_proxyUrl(origin)), [origin]);
  });

  test('load mode resolution: direct/race decode origin, proxy keeps it', () {
    const origin = 'https://i0.hdslb.com/mw600/a.jpg';
    final proxied = _proxyUrl(origin);
    imageLoadModeNotifier.value = ImageLoadMode.proxy;
    expect(resolveImageUrl(proxied), proxied);
    imageLoadModeNotifier.value = ImageLoadMode.direct;
    expect(resolveImageUrl(proxied), origin);
    expect(resolveImageUrl(origin), origin);
    imageLoadModeNotifier.value = ImageLoadMode.race;
    expect(resolveImageUrl(proxied), origin);
    expect(resolveImageUrl(origin), origin);
  });

  test('orj360 on toto.im falls back to mw600 then large then sinaimg', () {
    final l = imageUrlFallbackL(
      'https://img.toto.im/orj360/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
    );
    expect(l, [
      'https://img.toto.im/mw600/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
      'https://img.toto.im/large/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
      'https://wx1.sinaimg.cn/orj360/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
      'https://wx2.sinaimg.cn/orj360/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
      'https://wx3.sinaimg.cn/orj360/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
      'https://wx4.sinaimg.cn/orj360/006KQAmTly1ijrf9ndqkuj30xc199tgt.jpg',
    ]);
  });

  test('mw600 on wangmoyu falls back to large and orj360 without sinaimg', () {
    final l = imageUrlFallbackL(
      'https://img.wangmoyu.com/mw600/3aa80bd0b21471ba981ab07b5afea464.jpg',
    );
    expect(l, [
      'https://img.wangmoyu.com/large/3aa80bd0b21471ba981ab07b5afea464.jpg',
      'https://img.wangmoyu.com/orj360/3aa80bd0b21471ba981ab07b5afea464.jpg',
    ]);
  });

  test('generic mwNNN size is accepted and excludes the original size', () {
    final l = imageUrlFallbackL('https://img.toto.im/mw1024/a.jpg');
    expect(l.first, 'https://img.toto.im/mw600/a.jpg');
    expect(l, isNot(contains('https://img.toto.im/mw1024/a.jpg')));
  });

  test('query string is preserved in fallback urls', () {
    final l = imageUrlFallbackL('https://img.toto.im/orj360/a.jpg?x=1');
    expect(l.first, 'https://img.toto.im/mw600/a.jpg?x=1');
  });

  test('non mirror hosts, unknown size and wrong path shape get no fallback', () {
    expect(imageUrlFallbackL('https://i0.hdslb.com/mw600/a.jpg'), isEmpty);
    expect(imageUrlFallbackL('https://img.toto.im/random/a.jpg'), isEmpty);
    expect(imageUrlFallbackL('https://img.toto.im/mw600/sub/a.jpg'), isEmpty);
    expect(imageUrlFallbackL('https://img.toto.im/a.jpg'), isEmpty);
    expect(imageUrlFallbackL('not a url'), isEmpty);
  });

  test('sinaimg carries weibo referer, direct hosts carry same-origin referer', () {
    expect(imageRequestHeaders('https://wx1.sinaimg.cn/orj360/a.jpg'), {
      'Referer': 'https://weibo.com/',
    });
    expect(imageRequestHeaders('https://img.toto.im/mw600/a.jpg'), {
      'Referer': 'https://img.toto.im/',
    });
    expect(imageRequestHeaders('https://img.mrhe.net/uploads/2026/12/a.webp'), {
      'Referer': 'https://img.mrhe.net/',
    });
    expect(
      imageRequestHeaders(
        'http://121.40.66.234:18080/proxy/sig/aHR0cHM6Ly9pbWcubXJoZS5uZXQvYS53ZWJw',
      ),
      isNull,
    );
    expect(imageRequestHeaders('not a url'), isNull);
  });

  testWidgets('image block retries fallback chain then keeps failure badge', (
    tester,
  ) async {
    final store = await _store();
    await _seedImage(store, 'https://img.toto.im/orj360/retry.jpg');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), 'https://img.toto.im/orj360/retry.jpg');
    await _pumpUntilUrl(tester, 'https://img.toto.im/mw600/retry.jpg');
    await _pumpUntilUrl(tester, 'https://img.toto.im/large/retry.jpg');
    await _pumpUntilUrl(tester, 'https://wx1.sinaimg.cn/orj360/retry.jpg');
    expect(
      _imageNetwork(tester).headers,
      {'Referer': 'https://weibo.com/'},
    );
    await _pumpUntilUrl(tester, 'https://wx2.sinaimg.cn/orj360/retry.jpg');
    await _pumpUntilUrl(tester, 'https://wx3.sinaimg.cn/orj360/retry.jpg');
    await _pumpUntilUrl(tester, 'https://wx4.sinaimg.cn/orj360/retry.jpg');
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(_imageUrl(tester), 'https://wx4.sinaimg.cn/orj360/retry.jpg');
    expect(find.text('图片加载失败'), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('proxied image starts direct then retries proxy, mirror chain', (
    tester,
  ) async {
    final store = await _store();
    final proxied = _proxyUrl('https://img.toto.im/orj360/retry.jpg');
    await _seedImage(store, proxied);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), 'https://img.toto.im/orj360/retry.jpg');
    await _pumpUntilUrl(tester, proxied);
    await _pumpUntilUrl(tester, 'https://img.toto.im/mw600/retry.jpg');
    await _pumpUntilUrl(tester, 'https://img.toto.im/large/retry.jpg');
    await _pumpUntilUrl(tester, 'https://wx1.sinaimg.cn/orj360/retry.jpg');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('switching load mode switches live image url', (tester) async {
    final store = await _store();
    const origin = 'https://i0.hdslb.com/mw600/plain.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), origin);
    imageLoadModeNotifier.value = ImageLoadMode.proxy;
    await tester.pump();
    expect(_imageUrl(tester), proxied);
    imageLoadModeNotifier.value = ImageLoadMode.direct;
    await tester.pump();
    expect(_imageUrl(tester), origin);
    imageLoadModeNotifier.value = ImageLoadMode.race;
    await tester.pump();
    expect(_imageUrl(tester), origin);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('non mirror image fails without retry', (tester) async {
    final store = await _store();
    await _seedImage(store, 'https://i0.hdslb.com/mw600/plain.jpg');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(_imageUrl(tester), 'https://i0.hdslb.com/mw600/plain.jpg');
    expect(find.text('图片加载失败'), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  test('sina tier resolution covers all roles in direct and race modes', () {
    const origin = 'https://tvax3.sinaimg.cn/mw2000/a.jpg';
    final proxied = _proxyUrl(origin);
    for (final mode in [ImageLoadMode.direct, ImageLoadMode.race]) {
      imageLoadModeNotifier.value = mode;
      expect(
        resolveImageTierUrl(proxied, RssImageTier.display),
        'https://tvax3.sinaimg.cn/mw690/a.jpg',
      );
      expect(
        resolveImageTierUrl(proxied, RssImageTier.thumb),
        'https://tvax3.sinaimg.cn/orj360/a.jpg',
      );
      expect(resolveImageTierUrl(proxied, RssImageTier.full), origin);
      expect(
        resolveImageTierUrl(origin, RssImageTier.display),
        'https://tvax3.sinaimg.cn/mw690/a.jpg',
      );
    }
    imageLoadModeNotifier.value = ImageLoadMode.proxy;
    expect(resolveImageTierUrl(proxied, RssImageTier.display), proxied);
    imageLoadModeNotifier.value = ImageLoadMode.race;
  });

  test('race mode decodes non sina hosts and non tier paths to origin', () {
    final hdslb = _proxyUrl('https://i0.hdslb.com/mw600/a.jpg');
    expect(
      resolveImageTierUrl(hdslb, RssImageTier.display),
      'https://i0.hdslb.com/mw600/a.jpg',
    );
    final card = _proxyUrl(
      'https://h5.sinaimg.cn/upload/2015/09/25/3/x.png',
    );
    expect(
      resolveImageTierUrl(card, RssImageTier.display),
      'https://h5.sinaimg.cn/upload/2015/09/25/3/x.png',
    );
    expect(
      resolveImageTierUrl(
        'https://wx1.sinaimg.cn/large/sub/a.jpg',
        RssImageTier.display,
      ),
      'https://wx1.sinaimg.cn/large/sub/a.jpg',
    );
  });

  test('non sina fallback chain per mode: race proxy first, direct none', () {
    const origin = 'https://i0.hdslb.com/mw600/a.jpg';
    final proxied = _proxyUrl(origin);
    expect(imageTierFallbackL(proxied, RssImageTier.display), [proxied]);
    imageLoadModeNotifier.value = ImageLoadMode.proxy;
    expect(imageTierFallbackL(proxied, RssImageTier.display), [origin]);
    imageLoadModeNotifier.value = ImageLoadMode.direct;
    expect(imageTierFallbackL(proxied, RssImageTier.display), isEmpty);
    imageLoadModeNotifier.value = ImageLoadMode.race;
    const mirror = 'https://img.toto.im/orj360/a.jpg';
    final proxiedMirror = _proxyUrl(mirror);
    expect(imageTierFallbackL(proxiedMirror, RssImageTier.display), [
      proxiedMirror,
      'https://img.toto.im/mw600/a.jpg',
      'https://img.toto.im/large/a.jpg',
      'https://wx1.sinaimg.cn/orj360/a.jpg',
      'https://wx2.sinaimg.cn/orj360/a.jpg',
      'https://wx3.sinaimg.cn/orj360/a.jpg',
      'https://wx4.sinaimg.cn/orj360/a.jpg',
    ]);
    imageLoadModeNotifier.value = ImageLoadMode.direct;
    expect(
      imageTierFallbackL(proxiedMirror, RssImageTier.display),
      imageUrlFallbackL(mirror),
    );
    imageLoadModeNotifier.value = ImageLoadMode.race;
  });

  test('sina fallback chain: display original then proxy, full proxy only', () {
    const origin = 'https://wx2.sinaimg.cn/mw2000/b.jpg';
    final proxied = _proxyUrl(origin);
    expect(imageTierFallbackL(proxied, RssImageTier.display), [origin, proxied]);
    expect(imageTierFallbackL(proxied, RssImageTier.thumb), [origin, proxied]);
    expect(imageTierFallbackL(proxied, RssImageTier.full), [proxied]);
    const small = 'https://wx2.sinaimg.cn/mw690/c.jpg';
    expect(imageTierFallbackL(_proxyUrl(small), RssImageTier.display), [
      _proxyUrl(small),
    ]);
  });

  test('tier rewrite preserves query; mirror chain keeps proxy first', () {
    expect(
      sinaTierUrl('https://wx1.sinaimg.cn/mw2000/a.jpg?x=1', 'mw690'),
      'https://wx1.sinaimg.cn/mw690/a.jpg?x=1',
    );
    expect(sinaTierUrl('https://img.toto.im/mw600/a.jpg', 'mw690'), isNull);
    final mirror = _proxyUrl('https://img.toto.im/orj360/a.jpg');
    expect(imageTierFallbackL(mirror, RssImageTier.display), [
      mirror,
      ...imageUrlFallbackL(mirror).skip(1),
    ]);
  });

  testWidgets('sina display starts at mw690 then falls back original, proxy', (
    tester,
  ) async {
    final store = await _store();
    const origin = 'https://tvax1.sinaimg.cn/mw2000/chain.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), 'https://tvax1.sinaimg.cn/mw690/chain.jpg');
    await _pumpUntilUrl(tester, origin);
    await _pumpUntilUrl(tester, proxied);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('stalled sina direct hedges to server cache after 2s', (
    tester,
  ) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://tvax2.sinaimg.cn/mw2000/hedge.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    final client = _RoutingClient(png, stallSina: true);
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), 'https://tvax2.sinaimg.cn/mw690/hedge.jpg');
    expect(client.requested, ['https://tvax2.sinaimg.cn/mw690/hedge.jpg']);
    await tester.pump(const Duration(seconds: 2));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(_imageUrl(tester), proxied);
    expect(client.requested, [
      'https://tvax2.sinaimg.cn/mw690/hedge.jpg',
      proxied,
    ]);
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('fast sina direct load never triggers hedge', (tester) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://tvax4.sinaimg.cn/mw2000/fast.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    final client = _RoutingClient(png);
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(_imageUrl(tester), 'https://tvax4.sinaimg.cn/mw690/fast.jpg');
    await tester.pump(const Duration(seconds: 2));
    expect(client.requested, ['https://tvax4.sinaimg.cn/mw690/fast.jpg']);
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('disposing before hedge deadline cancels the race', (
    tester,
  ) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://wx3.sinaimg.cn/mw2000/dispose.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    final client = _RoutingClient(png, stallSina: true);
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    expect(client.requested, ['https://wx3.sinaimg.cn/mw690/dispose.jpg']);
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('stalled non sina direct hedges to server cache after 2s', (
    tester,
  ) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://i0.hdslb.com/mw600/hedge.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    final client = _RoutingClient(png, stallHost: 'i0.hdslb.com');
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), origin);
    expect(client.requested, [origin]);
    await tester.pump(const Duration(seconds: 2));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(_imageUrl(tester), proxied);
    expect(client.requested, [origin, proxied]);
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('hedge wait honors configured seconds', (tester) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://i0.hdslb.com/mw600/wait.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    imageHedgeSecondsNotifier.value = 3;
    final client = _RoutingClient(png, stallHost: 'i0.hdslb.com');
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(client.requested, [origin]);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(_imageUrl(tester), proxied);
    imageHedgeSecondsNotifier.value = imageHedgeDefaultSeconds;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('direct mode never hedges to server cache', (tester) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://i0.hdslb.com/mw600/direct.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    imageLoadModeNotifier.value = ImageLoadMode.direct;
    final client = _RoutingClient(png, stallHost: 'i0.hdslb.com');
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(client.requested, [origin]);
    imageLoadModeNotifier.value = ImageLoadMode.race;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('switching to direct mode mid-flight cancels pending hedge', (
    tester,
  ) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://i0.hdslb.com/mw600/cancel.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    final client = _RoutingClient(png, stallHost: 'i0.hdslb.com');
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    imageLoadModeNotifier.value = ImageLoadMode.direct;
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(client.requested, [origin]);
    imageLoadModeNotifier.value = ImageLoadMode.race;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('proxy mode starts proxied without direct attempt', (
    tester,
  ) async {
    final store = await _store();
    final png = await _png(tester);
    const origin = 'https://i0.hdslb.com/mw600/proxymode.jpg';
    final proxied = _proxyUrl(origin);
    await _seedImage(store, proxied);
    imageLoadModeNotifier.value = ImageLoadMode.proxy;
    final client = _RoutingClient(png);
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(_imageUrl(tester), proxied);
    expect(client.requested, [proxied]);
    imageLoadModeNotifier.value = ImageLoadMode.race;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  test('load mode migrates legacy toggle and clamps hedge seconds', () async {
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(AppStore.imageProxyEnabledKey, 'false');
    await db.writeSetting(AppStore.imageHedgeSecondsKey, '99');
    final store = AppStore(db);
    await store.init();
    expect(store.imageLoadMode, ImageLoadMode.direct);
    expect(store.imageHedgeSeconds, imageHedgeMaxSeconds);
    await store.setImageLoadMode(ImageLoadMode.proxy);
    expect(await db.readSetting(AppStore.imageLoadModeKey), 'proxy');
    expect(imageLoadModeNotifier.value, ImageLoadMode.proxy);
    await store.setImageHedgeSeconds(0);
    expect(store.imageHedgeSeconds, imageHedgeMinSeconds);
    expect(await db.readSetting(AppStore.imageHedgeSecondsKey), '1');
    store.dispose();
    imageLoadModeNotifier.value = ImageLoadMode.race;
    imageHedgeSecondsNotifier.value = imageHedgeDefaultSeconds;
    await db.close();
  });

  test('stored load mode wins over legacy toggle', () async {
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(AppStore.imageProxyEnabledKey, 'false');
    await db.writeSetting(AppStore.imageLoadModeKey, 'proxy');
    final store = AppStore(db);
    await store.init();
    expect(store.imageLoadMode, ImageLoadMode.proxy);
    expect(store.imageHedgeSeconds, imageHedgeDefaultSeconds);
    store.dispose();
    imageLoadModeNotifier.value = ImageLoadMode.race;
    await db.close();
  });

  testWidgets('disk-cached display image loads from file without network', (
    tester,
  ) async {
    final png = await _png(tester);
    final dir = Directory.systemTemp.createTempSync('rss_disk_hit');
    final cache = ImageDiskCache()..dirOverride = dir.path;
    imageDiskCacheOverride = cache;
    const url = 'https://img.example/disk-hit.png';
    final path = '${dir.path}/image_cache/ic_${ImageDiskCache.hashOf(url)}';
    await tester.runAsync(() async {
      Directory('${dir.path}/image_cache').createSync(recursive: true);
      File(path).writeAsBytesSync(png);
      await cache.init();
    });
    debugNetworkImageHttpClientProvider =
        () => throw StateError('network must not be used for disk hit');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: const Scaffold(
          body: RssFallbackImage(
            url: url,
            tier: RssImageTier.display,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    final img = tester.widget<Image>(find.byType(Image));
    expect(img.image, isA<FileImage>());
    debugNetworkImageHttpClientProvider = null;
    imageDiskCacheOverride = null;
    dir.deleteSync(recursive: true);
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('corrupt disk cache evicts and falls back to network', (
    tester,
  ) async {
    final png = await _png(tester);
    final dir = Directory.systemTemp.createTempSync('rss_disk_corrupt');
    final cache = ImageDiskCache()..dirOverride = dir.path;
    imageDiskCacheOverride = cache;
    const url = 'https://img.example/disk-corrupt.png';
    final path = '${dir.path}/image_cache/ic_${ImageDiskCache.hashOf(url)}';
    await tester.runAsync(() async {
      Directory('${dir.path}/image_cache').createSync(recursive: true);
      File(path).writeAsBytesSync([1, 2, 3, 4]);
      await cache.init();
    });
    final client = _RoutingClient(png);
    debugNetworkImageHttpClientProvider = () => client;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: const Scaffold(
          body: RssFallbackImage(
            url: url,
            tier: RssImageTier.display,
          ),
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 20 && File(path).existsSync(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(cache.filePathFor(url), isNull);
    expect(File(path).existsSync(), isFalse);
    final img = tester.widget<Image>(find.byType(Image));
    expect(img.image, isA<NetworkImage>());
    debugNetworkImageHttpClientProvider = null;
    imageDiskCacheOverride = null;
    dir.deleteSync(recursive: true);
    await tester.pump(const Duration(milliseconds: 20));
  });
}