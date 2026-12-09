import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/image_fallback.dart';
import 'package:rss_reader/ui/reader.dart';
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

  test('direct mode resolves proxy url to origin, proxy mode keeps it', () {
    const origin = 'https://i0.hdslb.com/mw600/a.jpg';
    final proxied = _proxyUrl(origin);
    expect(resolveImageUrl(proxied), proxied);
    imageProxyEnabledNotifier.value = false;
    expect(resolveImageUrl(proxied), origin);
    expect(resolveImageUrl(origin), origin);
    imageProxyEnabledNotifier.value = true;
    expect(resolveImageUrl(proxied), proxied);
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

  test('sinaimg fallback carries weibo referer, mirrors carry none', () {
    expect(imageRequestHeaders('https://wx1.sinaimg.cn/orj360/a.jpg'), {
      'Referer': 'https://weibo.com/',
    });
    expect(imageRequestHeaders('https://img.toto.im/mw600/a.jpg'), isNull);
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

  testWidgets('proxied image retries origin then mirror chain', (tester) async {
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
    expect(_imageUrl(tester), proxied);
    await _pumpUntilUrl(tester, 'https://img.toto.im/orj360/retry.jpg');
    await _pumpUntilUrl(tester, 'https://img.toto.im/mw600/retry.jpg');
    await _pumpUntilUrl(tester, 'https://img.toto.im/large/retry.jpg');
    await _pumpUntilUrl(tester, 'https://wx1.sinaimg.cn/orj360/retry.jpg');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('toggling direct mode switches live image url', (tester) async {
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
    expect(_imageUrl(tester), proxied);
    imageProxyEnabledNotifier.value = false;
    await tester.pump();
    expect(_imageUrl(tester), origin);
    imageProxyEnabledNotifier.value = true;
    await tester.pump();
    expect(_imageUrl(tester), proxied);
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
}