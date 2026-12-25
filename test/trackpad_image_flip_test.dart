import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/desktop_reader_pager.dart';
import 'package:rss_reader/ui/image_fallback.dart';
import 'package:rss_reader/ui/rss_image.dart';

Future<Uint8List> _png(WidgetTester tester, int w, int h) async {
  late Uint8List bytes;
  await tester.runAsync(() async {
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
  List<String>? operator [](String name) => null;
  @override
  void forEach(void Function(String name, List<String> values) action) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._response);
  final HttpClientResponse _response;
  @override
  HttpHeaders get headers => _FakeHeaders();
  @override
  set contentLength(int value) {}
  @override
  set persistentConnection(bool value) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();
  @override
  Future<HttpClientResponse> close() async => _response;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeResponse implements HttpClientResponse {
  _FakeResponse(this._bytes);
  final Uint8List _bytes;
  @override
  HttpHeaders get headers => _FakeHeaders();
  @override
  bool get isRedirect => false;
  @override
  List<RedirectInfo> get redirects => const [];
  @override
  bool get persistentConnection => true;
  @override
  String get reasonPhrase => 'OK';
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

class _FakeClient implements HttpClient {
  _FakeClient(this._bytes);
  final Uint8List _bytes;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest(_FakeResponse(_bytes));
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeRequest(_FakeResponse(_bytes));
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

const _imgUrl = 'https://img.example.com/trackpad-repro/pic.png';

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  store.videoPreload = false;
  return store;
}

Future<void> _seed(AppStore store, {bool carouselAtEnd = false}) async {
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f1',
      url: 'https://f.example/feed',
      title: const Value('BBC 中文（简体）'),
      createAt: 1,
    ),
  );
  final paras = [
    for (var i = 0; i < 8; i++)
      '<p>段落 $i：法院裁定，Meta 必须立即停止在荷兰销售其智慧眼镜。'
          '阿姆斯特丹地方法院表示，这家科技巨头负责提供缺乏足够有效保障、以保护他人隐私的眼镜。</p>',
  ];
  final tail = [
    for (var i = 0; i < 8; i++)
      '<p>尾段 $i：此案由消费者协会 Consumentenbond 以及权利团体 Offlimits 与 '
          'The Firewall 提告。发言人称这项裁定对荷兰是极好的消息。</p>',
  ];
  final carousel = [
    for (var i = 0; i < 4; i++) '<img src="$_imgUrl#$i"/>',
  ].join();
  await store.db.insertArticlesBatch([
    ArticlesCompanion.insert(
      id: 'mf-1',
      feedId: 'f1',
      title: '荷兰法院宣布禁售Meta智慧眼镜',
      contentHtml: Value(
        carouselAtEnd
            ? '${paras.join()}$carousel'
            : '<img src="$_imgUrl"/>${paras.join()}$carousel${tail.join()}',
      ),
      publishedAt: 1001,
      fetchedAt: 1,
    ),
    for (var i = 2; i <= 3; i++)
      ArticlesCompanion.insert(
        id: 'mf-$i',
        feedId: 'f1',
        title: 'T$i',
        contentHtml: const Value('<p>body</p>'),
        publishedAt: 1000 + i,
        fetchedAt: 1,
      ),
  ]);
  await store.reloadArticles();
  await store.openArticle('mf-1');
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets('trackpad vertical swipe past image carousel scrolls then flips at bottom', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 1153, 755);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(store);
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(
      () => precacheImage(
        NetworkImage(_imgUrl, headers: imageRequestHeaders(_imgUrl)),
        tester.element(find.byType(SizedBox)),
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 400));

    final pane = tester.getRect(find.byType(DesktopReaderPager));
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const ValueKey('mf-1')),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;

    Future<void> swipe(Offset at, Offset pan) async {
      final g = await tester.startGesture(at, kind: PointerDeviceKind.trackpad);
      await g.panZoomUpdate(at, pan: pan);
      await g.panZoomEnd();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    var guard = 0;
    while (scroll.pixels < scroll.maxScrollExtent - 1 && guard < 40) {
      await swipe(pane.center, const Offset(0, -300));
      guard++;
      if (store.selectedArticleId != 'mf-1') break;
    }
    expect(scroll.pixels, greaterThan(0), reason: '触摸板应能滚动正文');
    expect(store.selectedArticleId, 'mf-1', reason: '滚到底的手势不应翻页');
    await tester.pump(const Duration(milliseconds: 600));
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));

    await tester.pump(const Duration(milliseconds: 200));
    await swipe(pane.center, const Offset(0, -120));
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    await tester.pump();
    expect(
      store.selectedArticleId,
      'mf-2',
      reason: '底部新手势触摸板竖滑应翻到下一篇',
    );

    debugDefaultTargetPlatformOverride = null;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('trackpad horizontal swipe over single image flips article', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 1153, 755);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(store);
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(
      () => precacheImage(
        NetworkImage(_imgUrl, headers: imageRequestHeaders(_imgUrl)),
        tester.element(find.byType(SizedBox)),
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 400));

    final imgFinder = find.descendant(
      of: find.byType(DesktopReaderPager),
      matching: find.byType(RssFallbackImage),
    );
    expect(imgFinder, findsWidgets);
    final img = tester.getRect(imgFinder.first).center;

    final g = await tester.startGesture(img, kind: PointerDeviceKind.trackpad);
    await g.panZoomUpdate(img, pan: const Offset(-120, 0));
    await g.panZoomUpdate(img, pan: const Offset(-420, 0));
    await g.panZoomEnd();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    await tester.pump();
    expect(
      store.selectedArticleId,
      'mf-2',
      reason: '单图上触摸板横滑应翻到下一篇',
    );

    debugDefaultTargetPlatformOverride = null;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('vertical trackpad on last carousel image at article bottom flips', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 1153, 755);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(store, carouselAtEnd: true);
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(
      () => precacheImage(
        NetworkImage(_imgUrl, headers: imageRequestHeaders(_imgUrl)),
        tester.element(find.byType(SizedBox)),
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 400));

    final pane = tester.getRect(find.byType(DesktopReaderPager));
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const ValueKey('mf-1')),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;

    Future<void> swipe(Offset at, Offset pan) async {
      final g = await tester.startGesture(at, kind: PointerDeviceKind.trackpad);
      await g.panZoomUpdate(at, pan: pan);
      await g.panZoomEnd();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    final textAt = Offset(pane.center.dx, pane.top + 80);
    var guard = 0;
    while (scroll.pixels < scroll.maxScrollExtent - 1 && guard < 40) {
      await swipe(textAt, const Offset(0, -300));
      guard++;
    }
    await tester.pump(const Duration(milliseconds: 600));
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));

    final band = tester.getRect(
      find
          .descendant(
            of: find.byKey(const ValueKey('mf-1')),
            matching: find.byType(PageView),
          )
          .first,
    );
    for (var i = 0; i < 3; i++) {
      await swipe(band.center, const Offset(0, -130));
    }
    expect(store.selectedArticleId, 'mf-1', reason: '翻图手势不应翻文章');

    await swipe(band.center, const Offset(0, -120));
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    await tester.pump();
    expect(
      store.selectedArticleId,
      'mf-2',
      reason: '末张图+文末的竖滑应翻下一篇（consumed 推迟到识别器 accept）',
    );

    debugDefaultTargetPlatformOverride = null;
    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });
}