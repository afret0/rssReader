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

const _imgUrl = 'https://img.example.com/wheel-repro/pic.png';

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  store.videoPreload = false;
  return store;
}

Future<void> _seed(AppStore store) async {
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'f1',
      url: 'https://f.example/feed',
      title: const Value('F'),
      createAt: 1,
    ),
  );
  final paras = [
    for (var i = 0; i < 12; i++)
      '<p>段落 $i：微软 XBOX 服务处于中断状态，导致玩家无法登录账户及游玩游戏。'
          '官方表示团队正展开调查，努力恢复服务，感谢大家的耐心等待。</p>',
  ];
  await store.db.insertArticlesBatch([
    ArticlesCompanion.insert(
      id: 'mf-1',
      feedId: 'f1',
      title: '腾讯新闻图片文',
      contentHtml: Value(
        '${paras.join()}<p><img src="$_imgUrl"/></p>'
        '<p>此外，本次故障导致用户可能无法登录 XBOX 服务，即使成功登录也可能断开连接。</p>',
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

  testWidgets('wheel over single image scrolls then flips at bottom edge', (
    tester,
  ) async {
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
    expect(imgFinder, findsOneWidget);
    final scroll = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('mf-1')),
            matching: find.byType(Scrollable),
          ),
        )
        .position;

    Future<void> wheel(Offset at, double dy) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: at, scrollDelta: Offset(0, dy)),
      );
      await tester.pump();
    }

    final pane = tester.getRect(find.byType(DesktopReaderPager));
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    Offset imgOnScreen() {
      final r = tester.getRect(imgFinder);
      final c = r.center;
      return Offset(
        c.dx.clamp(pane.left + 1, pane.right - 1),
        c.dy.clamp(pane.top + 60, pane.bottom - 60),
      );
    }

    var guard = 0;
    while (tester.getRect(imgFinder).top > pane.bottom - 200 && guard < 30) {
      await wheel(pane.center, 120);
      guard++;
    }
    final before = scroll.pixels;
    await wheel(imgOnScreen(), 120);
    expect(scroll.pixels, greaterThan(before), reason: 'image 上滚轮应滚动正文');

    guard = 0;
    while (scroll.pixels < scroll.maxScrollExtent - 1 && guard < 100) {
      await wheel(imgOnScreen(), 240);
      guard++;
      if (store.selectedArticleId != 'mf-1') break;
    }
    expect(
      store.selectedArticleId,
      'mf-1',
      reason: '滚动到底的 burst 不应直接翻页',
    );
    expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));

    await tester.pump(const Duration(milliseconds: 200));
    await wheel(imgOnScreen(), 120);
    expect(store.selectedArticleId, 'mf-1', reason: '120 < 160 不应翻页');
    await wheel(imgOnScreen(), 120);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    await tester.pump();
    expect(
      store.selectedArticleId,
      'mf-2',
      reason: '底部新 burst 累计 240 ≥ 160 应翻到下一篇',
    );

    debugNetworkImageHttpClientProvider = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });
}