import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' hide isNull, isNotNull, Column;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/image_cache_engine.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/image_fallback.dart';
import 'package:rss_reader/ui/image_viewer.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_image.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/ui/vertical_reader.dart';
import 'package:rss_reader/ui/video_viewer.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:video_player/video_player.dart';

class _NoVideoCache extends VideoCache {
  @override
  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async => null;

  @override
  void enqueue(VideoCacheSpec spec) {}

  @override
  Future<String?> streamUrl(VideoCacheSpec spec) async => null;

  @override
  Future<void> idle() async {}

  @override
  Future<int> bytes() async => 0;

  @override
  Future<void> clear() async {}
}

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  store.videoPreload = false;
  return store;
}

Future<void> _seed(
  AppStore store,
  String html, {
  String link = 'https://example.com/o',
}) async {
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
      link: Value(link),
      contentHtml: Value(html),
      publishedAt: 1,
      fetchedAt: 1,
    ),
  ]);
  await store.reloadArticles();
  await store.openArticle('mf-11');
}

Future<void> _warm(WidgetTester tester, String url) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(
    () => precacheImage(
      NetworkImage(url, headers: imageRequestHeaders(url)),
      tester.element(find.byType(SizedBox)),
    ),
  );
}

Future<void> _pumpReader(WidgetTester tester, AppStore store) async {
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
}

Future<void> _teardown(WidgetTester tester, AppStore store) async {
  store.dispose();
  await tester.pump(const Duration(milliseconds: 20));
  await store.db.close();
}

String _sinaProxy(String origin) {
  final digest = base64Url.encode(
    utf8.encode('0123456789abcdef0123456789abcdef'),
  );
  return 'http://192.168.31.122:8080/proxy/$digest/${base64Url.encode(utf8.encode(origin))}';
}

Set<String> _imageUrls(WidgetTester tester) {
  return tester.widgetList<Image>(find.byType(Image)).map((w) {
    var p = w.image;
    if (p is ResizeImage) p = p.imageProvider;
    return (p as NetworkImage).url;
  }).toSet();
}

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
  _FakeHeaders([this._values = const {}]);
  final Map<String, List<String>> _values;
  @override
  List<String>? operator [](String name) => _values[name];
  @override
  void forEach(void Function(String name, List<String> values) action) =>
      _values.forEach(action);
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
  _FakeResponse(this._bytes, [this._contentType]);
  final Uint8List _bytes;
  final String? _contentType;
  @override
  HttpHeaders get headers => _FakeHeaders(
    _contentType == null
        ? const {}
        : {
            'content-type': [_contentType],
          },
  );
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
  _FakeClient(this._bytes, [this._contentType]);
  final Uint8List _bytes;
  final String? _contentType;
  final requestedL = <(String, Uri)>[];
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest(_FakeResponse(_bytes, _contentType));
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    requestedL.add((method, url));
    return _FakeRequest(_FakeResponse(_bytes, _contentType));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpOverrides extends HttpOverrides {
  _FakeHttpOverrides(this.client);
  final HttpClient client;
  @override
  HttpClient createHttpClient(SecurityContext? context) => client;
}

class _GatedClient implements HttpClient {
  _GatedClient(this._bytes);
  final Uint8List _bytes;
  final gate = Completer<void>();
  final requestedL = <(String, Uri)>[];
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    requestedL.add((method, url));
    await gate.future;
    return _FakeRequest(_FakeResponse(_bytes));
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MultiSizeClient implements HttpClient {
  _MultiSizeClient(this._byUrl);
  final Map<String, HttpClient> _byUrl;
  HttpClient _for(Uri url) {
    final c = _byUrl[url.toString()];
    if (c == null) throw StateError('unexpected image url: $url');
    return c;
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _for(url).getUrl(url);
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _for(url).openUrl(method, url);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSavePicker extends FilePickerPlatform {
  final calls = <(String, Uint8List)>[];
  Completer<Uri?>? gate;
  Uri? result;
  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls.add((fileName, bytes));
    final uri = gate == null ? result : await gate!.future;
    if (uri != null) File(uri.toFilePath()).writeAsBytesSync(bytes);
    return uri;
  }
}

class _FakeLauncher extends UrlLauncherPlatform {
  final launched = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launched.add(url);
    return true;
  }
}

void main() {
  setUp(() {
    videoCacheOverride = _NoVideoCache();
  });

  tearDown(() {
    videoCacheOverride = null;
  });

  testWidgets('consecutive images collapse into one carousel with counter', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>',
    );
    await _pumpReader(tester, store);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    await _teardown(tester, store);
  });

  testWidgets('single image stays inline and tap opens immersive viewer', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await _pumpReader(tester, store);
    expect(find.byType(PageView), findsNothing);
    expect(find.byType(RssFallbackImage), findsOneWidget);
    await tester.tap(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ImageViewerPage), findsOneWidget);
    expect(find.text('1/1'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing);
    await _teardown(tester, store);
  });

  testWidgets('inline natural aspect flows into the gallery ref', (tester) async {
    final png = await _png(tester, 800, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(store, '<img src="https://x.example/hero-flow.png"/>');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.tap(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final page = tester.widget<ImageViewerPage>(find.byType(ImageViewerPage));
    expect(page.images.single.aspect, closeTo(2, 0.01));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('tall image shrinks to fit fully within 0.8 viewport', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _FakeClient(tall);
    final store = await _store();
    await _seed(store, '<img src="https://x.example/tall.png"/>');
    await _warm(tester, 'https://x.example/tall.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('长图'), findsNothing);
    final box = tester.getSize(find.byType(RssFallbackImage));
    expect(box.height, closeTo(800 * 0.8, 0.5));
    expect(box.width, closeTo(800 * 0.8 / 4, 0.5));
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('carousel tall image shrinks to fit instead of cropping', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final wide = await _png(tester, 800, 400);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/fit-wide.png': _FakeClient(wide),
      'https://x.example/fit-tall.png': _FakeClient(tall),
    });
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/fit-wide.png"/>'
      '<img src="https://x.example/fit-tall.png"/>',
    );
    await _warm(tester, 'https://x.example/fit-wide.png');
    await _warm(tester, 'https://x.example/fit-tall.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final pageView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    final wideRect = tester.getRect(
      find
          .descendant(of: pageView, matching: find.byType(RssFallbackImage))
          .hitTestable()
          .first,
    );
    expect(wideRect.height, closeTo(wideRect.width / 2, 1));
    await tester.drag(pageView, const Offset(-300, 0));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('2/2'), findsOneWidget);
    final tallRect = tester.getRect(
      find
          .descendant(of: pageView, matching: find.byType(RssFallbackImage))
          .hitTestable()
          .first,
    );
    expect(tallRect.height, closeTo(800 * 0.8, 1));
    expect(tallRect.width, closeTo(800 * 0.8 / 4, 1));
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('carousel band stays fixed so paging arrows never move', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final wide = await _png(tester, 800, 400);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/stable-wide.png': _FakeClient(wide),
      'https://x.example/stable-tall.png': _FakeClient(tall),
    });
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/stable-wide.png"/>'
      '<img src="https://x.example/stable-tall.png"/>',
    );
    await _warm(tester, 'https://x.example/stable-wide.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    final pageView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    final before = tester.getRect(pageView);
    expect(before.height, closeTo(800 * 0.8, 1));
    await tester.drag(pageView, const Offset(-300, 0));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('2/2'), findsOneWidget);
    final after = tester.getRect(pageView);
    expect(after.height, closeTo(before.height, 1));
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('carousel band is fixed from the first frame before images load', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final wide = await _png(tester, 800, 400);
    final tall = await _png(tester, 400, 1600);
    final wideGate = _GatedClient(wide);
    final tallGate = _GatedClient(tall);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/first-frame-wide.png': wideGate,
      'https://x.example/first-frame-tall.png': tallGate,
    });
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/first-frame-wide.png"/>'
      '<img src="https://x.example/first-frame-tall.png"/>',
    );
    await _pumpReader(tester, store);
    final pageView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    expect(tester.getRect(pageView).height, closeTo(800 * 0.8, 1));
    wideGate.gate.complete();
    tallGate.gate.complete();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.getRect(pageView).height, closeTo(800 * 0.8, 1));
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('small image keeps natural size without upscaling', (
    tester,
  ) async {
    final small = await _png(tester, 20, 10);
    debugNetworkImageHttpClientProvider = () => _FakeClient(small);
    final store = await _store();
    await _seed(store, '<img src="https://x.example/small.png"/>');
    await _warm(tester, 'https://x.example/small.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('长图'), findsNothing);
    final box = tester.getSize(find.byType(RssFallbackImage));
    expect(box.width, 20);
    expect(box.height, 10);
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('large image decodes at display width, layout unchanged', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final big = await _png(tester, 1200, 600);
    debugNetworkImageHttpClientProvider = () => _FakeClient(big);
    final store = await _store();
    await _seed(store, '<img src="https://x.example/big.png"/>');
    await _warm(tester, 'https://x.example/big.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final box = tester.getSize(find.byType(RssFallbackImage));
    final raw = tester.widget<RawImage>(find.byType(RawImage));
    expect(raw.image!.width, box.width.ceil());
    expect(raw.image!.width, lessThan(1200));
    expect(box.height, closeTo(box.width / 2, 0.5));
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('cmd+tap on image opens original instead of viewer', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await _pumpReader(tester, store);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(fake.launched, ['https://x.example/a.jpg']);
    expect(find.byType(ImageViewerPage), findsNothing);
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('right-click on image shows menu, 打开图片 opens browser', (
    tester,
  ) async {
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('打开图片'), findsOneWidget);
    expect(find.text('复制图片链接'), findsOneWidget);
    expect(find.text('图片另存为'), findsOneWidget);
    expect(find.text('复制图片'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsNothing);
    await tester.tap(find.text('打开图片'));
    await tester.pumpAndSettle();
    expect(fake.launched, ['https://x.example/a.jpg']);
    await _teardown(tester, store);
  });

  testWidgets('long-press on image shows menu', (tester) async {
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await _pumpReader(tester, store);
    await tester.longPress(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('打开图片'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsNothing);
    await _teardown(tester, store);
  });

  testWidgets('android menu saves original bytes to gallery', (tester) async {
    final png = await _png(tester, 8, 8);
    final client = _FakeClient(png);
    debugNetworkImageHttpClientProvider = () => client;
    HttpOverrides.global = _FakeHttpOverrides(client);
    final saved = <List<Object>>[];
    rssGallerySaveOverride = (name, mime, bytes) async {
      saved.add([name, mime, bytes]);
      return 'ok';
    };
    final store = await _store();
    await _seed(store, '<img src="https://x.example/pic.png"/>');
    await _warm(tester, 'https://x.example/pic.png');
    await _pumpReader(tester, store);
    await tester.longPress(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('保存到相册'), findsOneWidget);
    expect(find.text('图片另存为'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('保存到相册')).dy,
      lessThan(tester.getTopLeft(find.text('复制图片')).dy),
    );
    expect(
      tester.getTopLeft(find.text('复制图片')).dy,
      lessThan(tester.getTopLeft(find.text('图片另存为')).dy),
    );
    expect(
      tester.getTopLeft(find.text('图片另存为')).dy,
      lessThan(tester.getTopLeft(find.text('复制图片链接')).dy),
    );
    expect(
      tester.getTopLeft(find.text('复制图片链接')).dy,
      lessThan(tester.getTopLeft(find.text('打开图片')).dy),
    );
    await tester.tap(find.text('保存到相册'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      client.requestedL
          .map((r) => r.$2.toString())
          .where((u) => u.startsWith('https://')),
      ['https://x.example/pic.png'],
    );
    expect(saved, hasLength(1));
    expect(saved[0][0], 'pic.png');
    expect(saved[0][1], 'image/png');
    expect(saved[0][2], png);
    expect(find.text('已保存到相册'), findsOneWidget);
    rssGallerySaveOverride = null;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
  });

  testWidgets('album save on old android shows unsupported error', (
    tester,
  ) async {
    final png = await _png(tester, 8, 8);
    final client = _FakeClient(png, 'image/png');
    debugNetworkImageHttpClientProvider = () => client;
    HttpOverrides.global = _FakeHttpOverrides(client);
    final saved = <List<Object>>[];
    rssGallerySaveOverride = (name, mime, bytes) async {
      saved.add([name, mime, bytes]);
      return 'unsupported';
    };
    final store = await _store();
    await _seed(store, '<img src="https://x.example/raw"/>');
    await _warm(tester, 'https://x.example/raw');
    await _pumpReader(tester, store);
    await tester.longPress(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('保存到相册'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(saved.single[0], 'raw.png');
    expect(saved.single[1], 'image/png');
    expect(find.text('保存失败: Android 10 以下不支持保存到相册'), findsOneWidget);
    rssGallerySaveOverride = null;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
  });

  testWidgets('desktop menu has no album save item', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('图片另存为'), findsOneWidget);
    expect(find.text('保存到相册'), findsNothing);
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('desktop menu copies original image bytes first', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 8, 8);
    final client = _FakeClient(png);
    debugNetworkImageHttpClientProvider = () => client;
    HttpOverrides.global = _FakeHttpOverrides(client);
    final copied = <Uint8List>[];
    rssClipboardImageOverride = (bytes) async {
      copied.add(bytes);
    };
    final store = await _store();
    await _seed(store, '<img src="https://x.example/copy.png"/>');
    await _warm(tester, 'https://x.example/copy.png');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester.getTopLeft(find.text('复制图片')).dy,
      lessThan(tester.getTopLeft(find.text('图片另存为')).dy),
    );
    expect(
      tester.getTopLeft(find.text('图片另存为')).dy,
      lessThan(tester.getTopLeft(find.text('复制图片链接')).dy),
    );
    expect(
      tester.getTopLeft(find.text('复制图片链接')).dy,
      lessThan(tester.getTopLeft(find.text('打开图片')).dy),
    );
    await tester.tap(find.text('复制图片'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      client.requestedL
          .map((r) => r.$2.toString())
          .where((u) => u.startsWith('https://')),
      ['https://x.example/copy.png'],
    );
    expect(copied, hasLength(1));
    expect(copied.single, png);
    expect(find.text('图片已复制'), findsOneWidget);
    rssClipboardImageOverride = null;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('copy image failure shows error toast', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 8, 8);
    final client = _FakeClient(png);
    debugNetworkImageHttpClientProvider = () => client;
    HttpOverrides.global = _FakeHttpOverrides(client);
    rssClipboardImageOverride = (bytes) async {
      throw PlatformException(code: 'Error', message: 'Failed to write image');
    };
    final store = await _store();
    await _seed(store, '<img src="https://x.example/copyfail.png"/>');
    await _warm(tester, 'https://x.example/copyfail.png');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('复制图片'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('复制失败: Failed to write image'), findsOneWidget);
    expect(find.text('图片已复制'), findsNothing);
    rssClipboardImageOverride = null;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('desktop save-as opens panel before download finishes', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 8, 8);
    final download = _GatedClient(png);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    HttpOverrides.global = _FakeHttpOverrides(download);
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    final dir = Directory.systemTemp.createTempSync('rss_save_test');
    final target = File('${dir.path}/pic.png');
    picker.gate = Completer<Uri?>();
    final store = await _store();
    await _seed(store, '<img src="https://x.example/pic.png"/>');
    await _warm(tester, 'https://x.example/pic.png');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('图片另存为'));
    await tester.pump();
    expect(
      download.requestedL
          .map((r) => r.$2.toString())
          .where((u) => u.startsWith('https://')),
      ['https://x.example/pic.png'],
    );
    expect(picker.calls, hasLength(1));
    expect(picker.calls.single.$1, 'pic.png');
    expect(picker.calls.single.$2, isEmpty);
    download.gate.complete();
    await tester.pump();
    await tester.pump();
    expect(target.existsSync(), isFalse);
    picker.gate!.complete(Uri.file(target.path));
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(target.readAsBytesSync(), png);
    expect(find.text('已保存'), findsOneWidget);
    dir.deleteSync(recursive: true);
    FilePickerPlatform.instance = prevPicker;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('cancelled save-as swallows late download failure', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 8, 8);
    final download = _GatedClient(png);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    HttpOverrides.global = _FakeHttpOverrides(download);
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    final store = await _store();
    await _seed(store, '<img src="https://x.example/pic.png"/>');
    await _warm(tester, 'https://x.example/pic.png');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('图片另存为'));
    await tester.pump();
    expect(picker.calls, hasLength(1));
    download.gate.completeError(Exception('network down'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('保存失败'), findsNothing);
    expect(find.text('已保存'), findsNothing);
    FilePickerPlatform.instance = prevPicker;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('failed download after picking path removes empty placeholder', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 8, 8);
    final download = _GatedClient(png);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    HttpOverrides.global = _FakeHttpOverrides(download);
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    final dir = Directory.systemTemp.createTempSync('rss_save_test');
    final target = File('${dir.path}/pic.png');
    picker.result = Uri.file(target.path);
    final store = await _store();
    await _seed(store, '<img src="https://x.example/pic.png"/>');
    await _warm(tester, 'https://x.example/pic.png');
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('图片另存为'));
    await tester.pump();
    expect(target.existsSync(), isTrue);
    expect(target.lengthSync(), 0);
    download.gate.completeError(Exception('network down'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(target.existsSync(), isFalse);
    expect(find.textContaining('保存失败'), findsOneWidget);
    dir.deleteSync(recursive: true);
    FilePickerPlatform.instance = prevPicker;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('android save-as still downloads bytes before SAF picker', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final png = await _png(tester, 8, 8);
    final download = _GatedClient(png);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    HttpOverrides.global = _FakeHttpOverrides(download);
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    final dir = Directory.systemTemp.createTempSync('rss_save_test');
    final target = File('${dir.path}/pic.png');
    picker.result = Uri.file(target.path);
    final store = await _store();
    await _seed(store, '<img src="https://x.example/pic.png"/>');
    await _warm(tester, 'https://x.example/pic.png');
    await _pumpReader(tester, store);
    await tester.longPress(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('图片另存为'));
    await tester.pump();
    expect(
      download.requestedL
          .map((r) => r.$2.toString())
          .where((u) => u.startsWith('https://')),
      ['https://x.example/pic.png'],
    );
    expect(picker.calls, isEmpty);
    download.gate.complete();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(picker.calls, hasLength(1));
    expect(picker.calls.single.$2, png);
    expect(find.text('已保存'), findsOneWidget);
    dir.deleteSync(recursive: true);
    FilePickerPlatform.instance = prevPicker;
    debugNetworkImageHttpClientProvider = null;
    HttpOverrides.global = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('viewer plain tap does not launch, right-click shows menu', (
    tester,
  ) async {
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await _pumpReader(tester, store);
    await tester.tap(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ImageViewerPage), findsOneWidget);
    final center = tester.getCenter(find.byType(ImageViewerPage));
    await tester.tapAt(center);
    await tester.pump();
    expect(fake.launched, isEmpty);
    await tester.tapAt(center, buttons: kSecondaryButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('打开图片'), findsOneWidget);
    await _teardown(tester, store);
  });

  testWidgets('viewer tap on blank closes, tap on image stays', (tester) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/v.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ImageViewerPage(
                      images: [
                        RssImageRef(url: 'https://x.example/v.png', tag: 'v'),
                      ],
                      initialIndex: 0,
                      onOpen: (_) {},
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.tapAt(const Offset(400, 300));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.tapAt(const Offset(100, 50));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery scales a small image up to fill the window', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/fit-small.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: 'https://x.example/fit-small.png', tag: 'fs'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final image = find.byType(RssFallbackImage);
    expect(tester.getSize(image), const Size(800, 400));
    expect(tester.getCenter(image), const Offset(400, 300));
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery fits a large image down keeping its aspect', (
    tester,
  ) async {
    final png = await _png(tester, 1200, 900);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/fit-large.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: 'https://x.example/fit-large.png', tag: 'fl'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final image = find.byType(RssFallbackImage);
    expect(tester.getSize(image), const Size(800, 600));
    expect(tester.getCenter(image), const Offset(400, 300));
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery shows the cached display image until the original lands', (
    tester,
  ) async {
    const display = 'https://x.example/preview-display.png';
    const full = 'https://x.example/preview-full.png';
    final small = await _png(tester, 200, 100);
    final big = await _png(tester, 1200, 900);
    final gated = _GatedClient(big);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      display: _FakeClient(small),
      full: gated,
    });
    await _warm(tester, display);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [RssImageRef(url: display, fullUrl: full, tag: 'pv')],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final preview = find.byWidgetPredicate(
      (w) => w is RssFallbackImage && w.url == display,
    );
    expect(preview, findsOneWidget);
    expect(tester.getSize(preview), const Size(800, 400));
    await tester.runAsync(() async {
      gated.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await tester.pump();
    expect(preview, findsNothing);
    expect(tester.getSize(find.byType(RssFallbackImage)), const Size(800, 600));
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery reserves window-fit box from aspect before original lands', (
    tester,
  ) async {
    const full = 'https://x.example/hero-aspect-full.png';
    final big = await _png(tester, 1200, 600);
    final gated = _GatedClient(big);
    debugNetworkImageHttpClientProvider = () => gated;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [RssImageRef(url: full, tag: 'hero', aspect: 2)],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    expect(tester.getSize(find.byType(RssFallbackImage)), const Size(800, 400));
    await tester.runAsync(() async {
      gated.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await tester.pump();
    expect(tester.getSize(find.byType(RssFallbackImage)), const Size(800, 400));
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery original is disk-cached and reopens without network', (
    tester,
  ) async {
    final png = await _png(tester, 400, 200);
    final dir = Directory.systemTemp.createTempSync('rss_gallery_disk');
    final cache = ImageDiskCache()
      ..dirOverride = dir.path
      ..startGap = Duration.zero;
    cache.client = MockClient((req) async => http.Response.bytes(png, 200));
    imageDiskCacheOverride = cache;
    await tester.runAsync(() => cache.init());
    const full = 'https://x.example/gallery-disk-full.png';
    Widget page() => MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: ImageViewerPage(
        images: [RssImageRef(url: full, tag: 'gd')],
        initialIndex: 0,
        onOpen: (_) {},
      ),
    );

    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await tester.pumpWidget(page());
    await tester.pump();
    for (var i = 0; i < 30 && cache.filePathFor(full) == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(cache.filePathFor(full), isNotNull);

    await tester.pumpWidget(const SizedBox());
    debugNetworkImageHttpClientProvider =
        () => throw StateError('disk hit must not use network');
    await tester.pumpWidget(page());
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    expect(tester.widget<Image>(find.byType(Image)).image, isA<FileImage>());
    debugNetworkImageHttpClientProvider = null;
    imageDiskCacheOverride = null;
    dir.deleteSync(recursive: true);
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('gallery prefetches the next original only', (tester) async {
    final png = await _png(tester, 200, 100);
    final dir = Directory.systemTemp.createTempSync('rss_gallery_next');
    final requested = <String>[];
    final cache = ImageDiskCache()
      ..dirOverride = dir.path
      ..startGap = Duration.zero;
    cache.client = MockClient((req) async {
      requested.add(req.url.toString());
      return http.Response.bytes(png, 200);
    });
    imageDiskCacheOverride = cache;
    await tester.runAsync(() => cache.init());
    const a = 'https://x.example/next-a.png';
    const b = 'https://x.example/next-b.png';
    const c = 'https://x.example/next-c.png';
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: a, tag: 'na'),
            RssImageRef(url: b, tag: 'nb'),
            RssImageRef(url: c, tag: 'nc'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 30 && cache.filePathFor(b) == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(cache.filePathFor(b), isNotNull);
    expect(requested, isNot(contains(c)));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    for (var i = 0; i < 30 && cache.filePathFor(c) == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(cache.filePathFor(c), isNotNull);
    debugNetworkImageHttpClientProvider = null;
    imageDiskCacheOverride = null;
    dir.deleteSync(recursive: true);
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('gallery next-original prefetch obeys the prefetch switch', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    final dir = Directory.systemTemp.createTempSync('rss_gallery_nopre');
    final requested = <String>[];
    final cache = ImageDiskCache()
      ..dirOverride = dir.path
      ..startGap = Duration.zero;
    cache.client = MockClient((req) async {
      requested.add(req.url.toString());
      return http.Response.bytes(png, 200);
    });
    imageDiskCacheOverride = cache;
    await tester.runAsync(() => cache.init());
    const a = 'https://x.example/nopre-a.png';
    const b = 'https://x.example/nopre-b.png';
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: a, tag: 'pa'),
            RssImageRef(url: b, tag: 'pb'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
          prefetchNext: false,
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 30 && cache.filePathFor(a) == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(cache.filePathFor(a), isNotNull);
    expect(requested, [a]);
    debugNetworkImageHttpClientProvider = null;
    imageDiskCacheOverride = null;
    dir.deleteSync(recursive: true);
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('gallery next-original prefetch downloads on metered too', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    final dir = Directory.systemTemp.createTempSync('rss_gallery_cell');
    final requested = <String>[];
    final cache = ImageDiskCache()
      ..dirOverride = dir.path
      ..startGap = Duration.zero
      ..meteredProbe = () async => true;
    cache.client = MockClient((req) async {
      requested.add(req.url.toString());
      return http.Response.bytes(png, 200);
    });
    imageDiskCacheOverride = cache;
    await tester.runAsync(() => cache.init());
    const a = 'https://x.example/cell-a.png';
    const b = 'https://x.example/cell-b.png';
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: a, tag: 'ca'),
            RssImageRef(url: b, tag: 'cb'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 30 && cache.filePathFor(b) == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(cache.filePathFor(b), isNotNull);
    expect(requested, [b]);
    debugNetworkImageHttpClientProvider = null;
    imageDiskCacheOverride = null;
    dir.deleteSync(recursive: true);
    await tester.pump(const Duration(milliseconds: 20));
  });

  testWidgets('viewer double-tap zoom keeps image centered, again resets', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/z.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [RssImageRef(url: 'https://x.example/z.png', tag: 'z')],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final image = find.byType(RssFallbackImage);
    final controller = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    expect(tester.getCenter(image), const Offset(400, 300));
    Future<void> doubleTap() async {
      await tester.tapAt(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 350));
    }

    await doubleTap();
    expect(controller.value.getMaxScaleOnAxis(), closeTo(2.5, 0.01));
    var center = tester.getCenter(image);
    expect(center.dx, closeTo(400, 0.5));
    expect(center.dy, closeTo(300, 0.5));
    await doubleTap();
    expect(controller.value.getMaxScaleOnAxis(), closeTo(1.0, 0.01));
    center = tester.getCenter(image);
    expect(center.dx, closeTo(400, 0.5));
    expect(center.dy, closeTo(300, 0.5));
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('viewer pinch out zooms back, never swipes page', (tester) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/p0.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: 'https://x.example/p0.png', tag: 'p0'),
            RssImageRef(url: 'https://x.example/p1.png', tag: 'p1'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final controller = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer).first)
        .transformationController!;
    await tester.tapAt(const Offset(400, 300));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(400, 300));
    await tester.pump(const Duration(milliseconds: 350));
    expect(controller.value.getMaxScaleOnAxis(), closeTo(2.5, 0.01));
    final g1 = await tester.startGesture(
      const Offset(300, 300),
      pointer: 11,
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 16));
    final g2 = await tester.startGesture(
      const Offset(500, 300),
      pointer: 12,
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 8; i++) {
      await g1.moveTo(Offset(300 + i * 24.0, 300));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g1.up();
    await g2.up();
    await tester.pumpAndSettle();
    expect(controller.value.getMaxScaleOnAxis(), closeTo(1.0, 0.01));
    expect(find.text('1/2'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('viewer one-sided pinch in still zooms, not swipes', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/p0.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: 'https://x.example/p0.png', tag: 'p0'),
            RssImageRef(url: 'https://x.example/p1.png', tag: 'p1'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final controller = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer).first)
        .transformationController!;
    final g1 = await tester.startGesture(
      const Offset(380, 300),
      pointer: 11,
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 16));
    final g2 = await tester.startGesture(
      const Offset(420, 300),
      pointer: 12,
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 8; i++) {
      await g1.moveTo(Offset(380 - i * 24.0, 300));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g1.up();
    await g2.up();
    await tester.pumpAndSettle();
    expect(controller.value.getMaxScaleOnAxis(), greaterThan(2.0));
    expect(find.text('1/2'), findsOneWidget);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('carousel thumb strip follows swipe', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(
      store,
      List.generate(10, (i) => '<img src="https://x.example/c$i.jpg"/>').join(),
    );
    await _pumpReader(tester, store);
    final strip = find.byType(RssImageThumbStrip);
    expect(strip, findsOneWidget);
    final scrollable = find.descendant(
      of: strip,
      matching: find.byType(Scrollable),
    );
    expect(tester.state<ScrollableState>(scrollable).position.pixels, 0);
    for (var i = 0; i < 3; i++) {
      await tester.drag(find.byType(PageView).first, const Offset(-300, 0));
      await tester.pumpAndSettle();
    }
    expect(find.text('4/10'), findsOneWidget);
    expect(
      tester.state<ScrollableState>(scrollable).position.pixels,
      greaterThan(0),
    );
    await _teardown(tester, store);
  });

  testWidgets('gallery touch swipe at the edges closes, middle pages', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/touch.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ImageViewerPage(
                      images: [
                        for (var i = 0; i < 3; i++)
                          RssImageRef(
                            url: 'https://x.example/touch.png',
                            tag: 't$i',
                          ),
                      ],
                      initialIndex: 0,
                      onOpen: (_) {},
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);

    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);

    await tester.drag(find.byType(PageView), const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 2; i++) {
      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pumpAndSettle();
    }
    expect(find.text('3/3'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing);

    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery single image swipe both directions closes', (tester) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/single-probe.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ImageViewerPage(
                      images: [
                        RssImageRef(
                          url: 'https://x.example/single-probe.png',
                          tag: 'sp',
                        ),
                      ],
                      initialIndex: 0,
                      onOpen: (_) {},
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing, reason: 'right swipe');

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing, reason: 'left swipe');
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery return syncs the reader carousel to the last image', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/r0.jpg"/>'
      '<img src="https://x.example/r1.jpg"/>'
      '<img src="https://x.example/r2.jpg"/>',
    );
    await _pumpReader(tester, store);
    expect(find.text('1/3'), findsOneWidget);
    await tester.tap(find.byType(RssFallbackImage).hitTestable().first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ImageViewerPage), findsOneWidget);
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
    }
    expect(find.text('3/3'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing);
    expect(find.text('3/3'), findsOneWidget);
    expect(
      tester.widget<RssImageThumbStrip>(find.byType(RssImageThumbStrip)).activeIndex,
      2,
    );
    await _teardown(tester, store);
  });

  testWidgets('viewer thumb strip follows, tap jumps, tap does not close', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            for (var i = 0; i < 10; i++)
              RssImageRef(url: 'https://x.example/g$i.jpg', tag: 'g$i'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final strip = find.byType(RssImageThumbStrip);
    expect(strip, findsOneWidget);
    final scrollable = find.descendant(
      of: strip,
      matching: find.byType(Scrollable),
    );
    expect(tester.state<ScrollableState>(scrollable).position.pixels, 0);
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
    }
    expect(find.text('7/10'), findsOneWidget);
    expect(
      tester.state<ScrollableState>(scrollable).position.pixels,
      greaterThan(0),
    );
    await tester.drag(scrollable, const Offset(300, 0));
    await tester.pumpAndSettle();
    final stripRect = tester.getRect(strip);
    await tester.tapAt(Offset(stripRect.left + 36, stripRect.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('1/10'), findsOneWidget);
    expect(
      tester.state<ScrollableState>(scrollable).position.pixels,
      closeTo(0, 0.1),
    );
    await tester.tapAt(Offset(stripRect.left + 60, stripRect.center.dy));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('cmd+tap on carousel image opens original', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>',
    );
    await _pumpReader(tester, store);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(find.byType(RssFallbackImage).hitTestable().first);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(fake.launched, ['https://x.example/a.jpg']);
    expect(find.byType(ImageViewerPage), findsNothing);
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('media-only article merges images and videos into two carousels', (
    tester,
  ) async {
    const video =
        '<video poster="https://example.com/p.jpg">'
        '<source src="https://f.video.weibocdn.com/v1.mp4"/></video>';
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/>$video'
      '<img src="https://x.example/b.jpg"/>',
      link: 'https://weibo.com/1835110811/Ru4TwcDrj',
    );
    await _pumpReader(tester, store);
    final images = find.byKey(const ValueKey('image-carousel:mf-11:merged'));
    expect(images, findsOneWidget);
    expect(find.byType(VideoBlock), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    expect(
      tester.getTopLeft(images).dy,
      lessThan(tester.getTopLeft(find.byType(VideoBlock)).dy),
    );
    await _teardown(tester, store);
  });

  testWidgets('media-only merge keeps first-appearance order with videos first', (
    tester,
  ) async {
    const v1 =
        '<video poster="https://example.com/p1.jpg">'
        '<source src="https://f.video.weibocdn.com/v1.mp4"/></video>';
    const v2 =
        '<video poster="https://example.com/p2.jpg">'
        '<source src="https://f.video.weibocdn.com/v2.mp4"/></video>';
    final store = await _store();
    await _seed(
      store,
      '$v1<img src="https://x.example/a.jpg"/>$v2'
      '<img src="https://x.example/b.jpg"/>',
      link: 'https://weibo.com/1835110811/Ru4TwcDrj',
    );
    await _pumpReader(tester, store);
    final videos = find.byKey(const ValueKey('video-carousel:mf-11:merged'));
    final images = find.byKey(const ValueKey('image-carousel:mf-11:merged'));
    expect(videos, findsOneWidget);
    expect(images, findsOneWidget);
    expect(tester.getTopLeft(videos).dy, lessThan(tester.getTopLeft(images).dy));
    await _teardown(tester, store);
  });

  testWidgets('article with text keeps images and videos unmerged', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><p>body text</p>'
      '<img src="https://x.example/b.jpg"/>',
    );
    await _pumpReader(tester, store);
    expect(
      find.byKey(const ValueKey('image-carousel:mf-11:merged')),
      findsNothing,
    );
    expect(find.byType(PageView), findsNothing);
    await _teardown(tester, store);
  });

  testWidgets('leading caption still merges media into two carousels', (
    tester,
  ) async {
    const video =
        '<video poster="https://example.com/p.jpg">'
        '<source src="https://f.video.weibocdn.com/v1.mp4"/></video>';
    final store = await _store();
    await _seed(
      store,
      '<p>你可能是爱上我了</p><br/><br/><img src="https://x.example/a.jpg"/>'
      '$video<img src="https://x.example/b.jpg"/>',
      link: 'https://weibo.com/1835110811/Ru4TwcDrj',
    );
    await _pumpReader(tester, store);
    final images = find.byKey(const ValueKey('image-carousel:mf-11:merged'));
    expect(images, findsOneWidget);
    expect(find.byType(VideoBlock), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    final caption = find.text('你可能是爱上我了');
    expect(caption, findsOneWidget);
    expect(
      tester.getTopLeft(caption).dy,
      lessThan(tester.getTopLeft(images).dy),
    );
    await _teardown(tester, store);
  });

  testWidgets('caption between media keeps article unmerged', (tester) async {
    final store = await _store();
    await _seed(
      store,
      '<p>开头文案</p><img src="https://x.example/a.jpg"/><p>中间文案</p>'
      '<img src="https://x.example/b.jpg"/>',
    );
    await _pumpReader(tester, store);
    expect(
      find.byKey(const ValueKey('image-carousel:mf-11:merged')),
      findsNothing,
    );
    await _teardown(tester, store);
  });

  testWidgets('carousel boundary arrow absorbs tap instead of opening viewer', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>',
    );
    await _pumpReader(tester, store);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.byType(PageView).first));
    await tester.pump();
    await tester.pump();
    final leftArrow = find.byIcon(Icons.chevron_left);
    expect(leftArrow, findsOneWidget);
    final arrow = find.byIcon(Icons.chevron_right);
    expect(arrow, findsOneWidget);
    final hit = find
        .ancestor(of: arrow, matching: find.byType(GestureDetector))
        .first;
    expect(tester.getSize(hit), const Size(60, 60));
    final spot = tester.getCenter(arrow);
    await tester.tapAt(spot);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
    expect(arrow, findsOneWidget);
    await tester.tapAt(spot);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ImageViewerPage), findsNothing);
    expect(find.text('2/2'), findsOneWidget);
    await tester.tapAt(tester.getCenter(leftArrow) + const Offset(25, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(ImageViewerPage), findsNothing);
    expect(find.text('1/2'), findsOneWidget);
    await _teardown(tester, store);
  });

  testWidgets('wheel over carousel pages images, outside scrolls article', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '<img src="https://x.example/c.jpg"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await _pumpReader(tester, store);
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    Future<void> wheel(Offset delta, Offset pos) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: pos, scrollDelta: delta),
      );
      await tester.pump();
    }

    expect(inner().position.pixels, 0);
    final band = tester.getCenter(find.byType(PageView).first);
    await wheel(const Offset(120, 0), band);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('2/3'), findsOneWidget);
    expect(inner().position.pixels, 0);

    await wheel(const Offset(0, 120), band);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('3/3'), findsOneWidget);
    expect(inner().position.pixels, 0);

    await wheel(const Offset(0, 120), band);
    expect(find.text('3/3'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));

    await wheel(const Offset(0, 120), tester.getCenter(find.text('T')));
    expect(find.text('3/3'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));
    await _teardown(tester, store);
  });

  testWidgets('wheel beside a narrowed carousel image scrolls the article', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/margin-a.png': _FakeClient(tall),
      'https://x.example/margin-b.png': _FakeClient(tall),
    });
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/margin-a.png"/>'
      '<img src="https://x.example/margin-b.png"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await _warm(tester, 'https://x.example/margin-a.png');
    await _warm(tester, 'https://x.example/margin-b.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    Future<void> wheel(Offset delta, Offset pos) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: pos, scrollDelta: delta),
      );
      await tester.pump();
    }

    var band = tester.getRect(find.byType(PageView).first);
    expect(band.width, greaterThan(400));
    await wheel(const Offset(0, 120), Offset(band.right - 20, band.center.dy));
    expect(find.text('1/2'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));

    final gesture = await tester.startGesture(
      Offset(band.right - 20, band.center.dy),
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(
      Offset(band.right - 20, band.center.dy),
      pan: const Offset(0, -60),
    );
    await tester.pump();
    await gesture.panZoomUpdate(
      Offset(band.right - 20, band.center.dy),
      pan: const Offset(0, -180),
    );
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);

    band = tester.getRect(find.byType(PageView).first);
    await wheel(const Offset(0, 120), band.center);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('2/2'), findsOneWidget);
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('trackpad beside a narrowed carousel image scrolls only the article', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/tpmargin-a.png': _FakeClient(tall),
      'https://x.example/tpmargin-b.png': _FakeClient(tall),
    });
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/tpmargin-a.png"/>'
      '<img src="https://x.example/tpmargin-b.png"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await _warm(tester, 'https://x.example/tpmargin-a.png');
    await _warm(tester, 'https://x.example/tpmargin-b.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    final band = tester.getRect(find.byType(PageView).first);
    expect(band.width, greaterThan(400));
    final margin = Offset(band.right - 20, band.center.dy);
    final gesture = await tester.startGesture(
      margin,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(margin, pan: const Offset(0, -60));
    await tester.pump();
    await gesture.panZoomUpdate(margin, pan: const Offset(0, -240));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(inner().position.pixels, greaterThan(0));
    expect(find.text('1/2'), findsOneWidget);
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('trackpad past the last carousel image scrolls the article', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await _pumpReader(tester, store);
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    final band = tester.getCenter(find.byType(PageView).first);
    await tester.sendEventToBinding(
      PointerScrollEvent(position: band, scrollDelta: const Offset(0, 120)),
    );
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    expect(inner().position.pixels, 0);

    final gesture = await tester.startGesture(
      band,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(band, pan: const Offset(0, -60));
    await tester.pump();
    await gesture.panZoomUpdate(band, pan: const Offset(0, -240));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(inner().position.pixels, greaterThan(0));
    expect(find.text('2/2'), findsOneWidget);
    await _teardown(tester, store);
  });

  testWidgets('wheel beside a narrowed carousel video scrolls the article', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/vmargin-a.png': _FakeClient(tall),
      'https://x.example/vmargin-b.png': _FakeClient(tall),
    });
    final store = await _store();
    await _seed(
      store,
      '<video controls poster="https://x.example/vmargin-a.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v1"></source>'
      '</video>'
      '<video controls poster="https://x.example/vmargin-b.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v2"></source>'
      '</video>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/vmargin-a.png');
    await _warm(tester, 'https://x.example/vmargin-b.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    Future<void> wheel(Offset delta, Offset pos) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: pos, scrollDelta: delta),
      );
      await tester.pump();
    }

    var band = tester.getRect(find.byType(PageView).first);
    expect(band.width, greaterThan(400));
    await wheel(const Offset(0, 120), Offset(band.right - 20, band.center.dy));
    expect(find.text('1/2'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));

    band = tester.getRect(find.byType(PageView).first);
    await wheel(const Offset(0, 120), band.center);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('2/2'), findsOneWidget);
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('trackpad beside a narrowed carousel video scrolls only the article', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tall = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/vtpmargin-a.png': _FakeClient(tall),
      'https://x.example/vtpmargin-b.png': _FakeClient(tall),
    });
    final store = await _store();
    store.videoPrefetch = false;
    store.imagePrefetch = false;
    store.imagePreload = false;
    store.imageFullPrefetch = false;
    await _seed(
      store,
      '<video controls poster="https://x.example/vtpmargin-a.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v1"></source>'
      '</video>'
      '<video controls poster="https://x.example/vtpmargin-b.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v2"></source>'
      '</video>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/vtpmargin-a.png');
    await _warm(tester, 'https://x.example/vtpmargin-b.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    final band = tester.getRect(find.byType(PageView).first);
    expect(band.width, greaterThan(400));
    final margin = Offset(band.right - 20, band.center.dy);
    final gesture = await tester.startGesture(
      margin,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(margin, pan: const Offset(0, -60));
    await tester.pump();
    await gesture.panZoomUpdate(margin, pan: const Offset(0, -240));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(inner().position.pixels, greaterThan(0));
    expect(find.text('1/2'), findsOneWidget);
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('wheel past last image scrolls to the video below, no article flip', (
    tester,
  ) async {
    const video =
        '<video poster="https://example.com/p.jpg">'
        '<source src="https://f.video.weibocdn.com/v1.mp4"/></video>';
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '<img src="https://x.example/c.jpg"/>$video'
      '${List.generate(20, (i) => '<p>body $i</p>').join()}',
      link: 'https://weibo.com/1835110811/Ru4TwcDrj',
    );
    await _pumpReader(tester, store);
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    Future<void> wheel(Offset delta, Offset pos) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: pos, scrollDelta: delta),
      );
      await tester.pump();
    }

    final band = tester.getCenter(find.byType(PageView).first);
    await wheel(const Offset(120, 0), band);
    await tester.pump(const Duration(milliseconds: 400));
    await wheel(const Offset(120, 0), band);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('3/3'), findsOneWidget);
    expect(inner().position.pixels, 0);

    final videoTopBefore = tester.getTopLeft(find.byType(VideoBlock)).dy;
    await wheel(const Offset(0, 120), band);
    await tester.pump();
    expect(find.text('3/3'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));
    expect(
      tester.getTopLeft(find.byType(VideoBlock)).dy,
      lessThan(videoTopBefore),
    );
    expect(store.selectedArticleId, 'mf-11');
    await _teardown(tester, store);
  });

  testWidgets('vertical trackpad swipe over carousel pages images not article', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await _pumpReader(tester, store);
    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find
              .descendant(
                of: find.byType(ReaderPane),
                matching: find.byType(SingleChildScrollView),
              )
              .first,
        )
        .controller!;
    final band = tester.getCenter(find.byType(PageView).first);
    final gesture = await tester.startGesture(
      band,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(band, pan: const Offset(0, -60));
    await tester.pump();
    await gesture.panZoomUpdate(band, pan: const Offset(0, -180));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('2/2'), findsOneWidget);
    expect(inner().position.pixels, 0);
    expect(find.byType(ImageViewerPage), findsNothing);
    await _teardown(tester, store);
  });

  testWidgets('vertical reader long-press on image shows menu', (tester) async {
    final store = await _store();
    await _seed(store, '<img src="https://x.example/a.jpg"/>');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
      ),
    );
    await tester.pump();
    await tester.longPress(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('打开图片'), findsOneWidget);
    await _teardown(tester, store);
  });

  testWidgets('desktop video ending gets a quarter-viewport blank', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '${List.generate(40, (i) => '<p>body paragraph $i</p>').join()}'
      '<video controls>'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    final scrollView = find.byType(SingleChildScrollView).first;
    final spacer = find.byKey(const ValueKey('reader-center-spacer'));
    expect(spacer, findsOneWidget);
    expect(
      tester.getSize(spacer).height,
      closeTo(
        tester.getRect(scrollView).height * ReaderPane.endSwipeFraction,
        1,
      ),
    );
    await _teardown(tester, store);
  });

  testWidgets('desktop video carousel ending gets a quarter-viewport blank', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '${List.generate(40, (i) => '<p>body paragraph $i</p>').join()}'
      '<video controls>'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v1"></source>'
      '</video>'
      '<video controls>'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v2"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('1/2'), findsOneWidget);
    final scrollView = find.byType(SingleChildScrollView).first;
    final spacer = find.byKey(const ValueKey('reader-center-spacer'));
    expect(spacer, findsOneWidget);
    expect(
      tester.getSize(spacer).height,
      closeTo(
        tester.getRect(scrollView).height * ReaderPane.endSwipeFraction,
        1,
      ),
    );
    await _teardown(tester, store);
  });

  testWidgets('video carousel stays within article column on wide pane', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(
      store,
      '<video controls>'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v1"></source>'
      '</video>'
      '<video controls>'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v2"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _pumpReader(tester, store);
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);
    final band = tester.getRect(find.byType(PageView));
    expect(band.width, closeTo(1400 - 2 * RssLayout.readerDesktopSidePad, 1));
    expect(band.center.dx, closeTo(700, 1));
    await _teardown(tester, store);
  });

  testWidgets('desktop image ending gets a quarter-viewport blank', (
    tester,
  ) async {
    final png = await _png(tester, 400, 300);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(
      store,
      '${List.generate(40, (i) => '<p>body paragraph $i</p>').join()}'
      '<img src="https://x.example/desktop-end.jpg"/>',
    );
    await _warm(tester, 'https://x.example/desktop-end.jpg');
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final scrollView = find.byType(SingleChildScrollView).first;
    final spacer = find.byKey(const ValueKey('reader-center-spacer'));
    expect(spacer, findsOneWidget);
    expect(
      tester.getSize(spacer).height,
      closeTo(
        tester.getRect(scrollView).height * ReaderPane.endSwipeFraction,
        1,
      ),
    );
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('vertical image ending gets a long-overflow swipe blank', (
    tester,
  ) async {
    final png = await _png(tester, 400, 300);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(
      store,
      '${List.generate(40, (i) => '<p>body paragraph $i</p>').join()}'
      '<img src="https://x.example/vertical-end.jpg"/>',
    );
    await _warm(tester, 'https://x.example/vertical-end.jpg');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump(const Duration(milliseconds: 20));
    final scrollView = find
        .descendant(
          of: find.byType(ReaderPane),
          matching: find.byType(SingleChildScrollView),
        )
        .first;
    final spacer = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byKey(const ValueKey('reader-center-spacer')),
    );
    expect(spacer, findsOneWidget);
    expect(
      tester.getSize(spacer).height,
      closeTo(
        tester.getRect(scrollView).height * ReaderPane.endSwipeLongFraction,
        1,
      ),
    );
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('desktop text ending gets blank, fitting article does not', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      '${List.generate(40, (i) => '<p>body paragraph $i</p>').join()}'
      '<video controls>'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>'
      '<p>trailing text after the video</p>',
      link: 'https://www.douyin.com/video/1',
    );
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    final scrollView = find.byType(SingleChildScrollView).first;
    final spacer = find.byKey(const ValueKey('reader-center-spacer'));
    expect(spacer, findsOneWidget);
    expect(
      tester.getSize(spacer).height,
      closeTo(
        tester.getRect(scrollView).height * ReaderPane.endSwipeFraction,
        1,
      ),
    );
    await _teardown(tester, store);

    final shortStore = await _store();
    await _seed(shortStore, '<p>fits in one screen</p>');
    await tester.pumpWidget(const SizedBox());
    await _pumpReader(tester, shortStore);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.byKey(const ValueKey('reader-center-spacer')), findsNothing);
    await _teardown(tester, shortStore);
  });

  testWidgets('tall video poster shows complete within cap height', (
    tester,
  ) async {
    final png = await _png(tester, 400, 1600);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    await _seed(
      store,
      '<video controls poster="https://x.example/p.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/p.png');
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final image = find.descendant(
      of: find.byType(VideoBlock),
      matching: find.byType(RssFallbackImage),
    );
    expect(image, findsOneWidget);
    final size = tester.getSize(image);
    final cap =
        tester.view.physicalSize.height / tester.view.devicePixelRatio * 0.8;
    expect(size.height, lessThanOrEqualTo(cap + 0.5));
    expect(size.width, closeTo(size.height / 4, 0.5));
    expect(size.width, lessThan(700));
    await _teardown(tester, store);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('video box smoothly resizes to the real video aspect', (
    tester,
  ) async {
    final png = await _png(tester, 1600, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final fake = _AspectFakeVideoPlatform();
    VideoPlayerPlatform.instance = fake;
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(
      db,
      httpClient: MockClient(
        (req) async => http.Response.bytes(
          [],
          206,
          headers: {'content-range': 'bytes 0-1/1000'},
        ),
      ),
    );
    await store.init();
    store.videoPreload = false;
    await _seed(
      store,
      '<video controls poster="https://x.example/lock.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/lock.png');
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final card = find.descendant(
      of: find.byType(VideoBlock),
      matching: find.byType(RssFallbackImage),
    );
    final before = tester.getSize(card.first);
    expect(before.width / before.height, closeTo(4, 0.05));
    await tester.tap(find.byIcon(Icons.play_arrow).first);
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    fake.position = const Duration(seconds: 1);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(VideoPlayer), findsOneWidget);
    final videoBox = tester.getSize(find.byType(VideoPlayer));
    expect(videoBox.width / videoBox.height, closeTo(9 / 16, 0.05));
    expect(videoBox.height, isNot(closeTo(before.height, 0.5)));
    expect(find.byType(ImageFiltered), findsNothing);
    expect(
      find.descendant(
        of: find.byType(VideoBlock),
        matching: find.byType(RssFallbackImage),
      ),
      findsNothing,
    );
    await _teardown(tester, store);
    await fake.closeAll();
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('video aspect resize keeps a fully visible card in view', (
    tester,
  ) async {
    final png = await _png(tester, 1600, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final fake = _AspectFakeVideoPlatform();
    VideoPlayerPlatform.instance = fake;
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(
      db,
      httpClient: MockClient(
        (req) async => http.Response.bytes(
          [],
          206,
          headers: {'content-range': 'bytes 0-1/1000'},
        ),
      ),
    );
    await store.init();
    store.videoPreload = false;
    await _seed(
      store,
      '<p>intro</p>'
      '<video controls poster="https://x.example/follow.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>'
      '${List.generate(30, (i) => '<p>tail paragraph $i</p>').join()}',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/follow.png');
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final scrollable = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable).position;
    final block = find.byType(VideoBlock);
    final viewport = tester.getRect(scrollable);
    position.jumpTo(
      tester.getRect(block).bottom + position.pixels - viewport.bottom + 8,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final before = tester.getRect(block);
    expect(before.bottom, lessThanOrEqualTo(viewport.bottom + 0.5));
    final pixelsBefore = position.pixels;
    await tester.tap(find.byIcon(Icons.play_arrow).first);
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    fake.position = const Duration(seconds: 1);
    for (var i = 0; i < 14; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(find.byType(VideoPlayer), findsOneWidget);
    final after = tester.getRect(block);
    expect(after.height, greaterThan(before.height + 100));
    expect(after.top, greaterThanOrEqualTo(viewport.top - 0.5));
    expect(after.bottom, lessThanOrEqualTo(viewport.bottom + 0.5));
    expect(position.pixels, greaterThan(pixelsBefore + 100));
    await _teardown(tester, store);
    await fake.closeAll();
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('video box keeps its aspect when playback errors mid-video', (
    tester,
  ) async {
    final png = await _png(tester, 1600, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final fake = _AspectFakeVideoPlatform();
    VideoPlayerPlatform.instance = fake;
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(
      db,
      httpClient: MockClient(
        (req) async => http.Response.bytes(
          [],
          206,
          headers: {'content-range': 'bytes 0-1/1000'},
        ),
      ),
    );
    await store.init();
    store.videoPreload = false;
    await _seed(
      store,
      '<video controls poster="https://x.example/err.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/err.png');
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.play_arrow).first);
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    fake.position = const Duration(seconds: 1);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 300));
    final before = tester.getSize(find.byType(VideoPlayer));
    expect(before.width / before.height, closeTo(9 / 16, 0.05));
    tester.widget<VideoPlayer>(find.byType(VideoPlayer)).controller.value =
        const VideoPlayerValue.erroneous('cdn 403');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 400));
    final after = tester.getSize(find.byType(VideoPlayer));
    expect(after.height, closeTo(before.height, 0.5));
    expect(after.width, closeTo(before.width, 0.5));
    await _teardown(tester, store);
    await fake.closeAll();
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('poster landing tweens from placeholder to poster aspect', (
    tester,
  ) async {
    final png = await _png(tester, 1600, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final fake = _AspectFakeVideoPlatform();
    VideoPlayerPlatform.instance = fake;
    final store = await _store();
    await _seed(
      store,
      '<video controls poster="https://x.example/land.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/land.png');
    await _pumpReader(tester, store);
    await tester.pump();
    final card = find.descendant(
      of: find.byType(VideoBlock),
      matching: find.byType(RssFallbackImage),
    );
    expect(tester.getSize(card.first).height, closeTo(120, 1));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    double? mid;
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      final h = tester.getSize(card.first).height;
      if (h > 121) {
        mid = h;
        break;
      }
    }
    expect(mid, isNotNull);
    expect(mid, lessThan(180));
    await tester.pump(const Duration(milliseconds: 400));
    final settled = tester.getSize(card.first);
    expect(settled.width / settled.height, closeTo(4, 0.05));
    expect(settled.height, greaterThan(mid! + 20));
    await _teardown(tester, store);
    await fake.closeAll();
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('first frame crossfades the poster out instead of popping', (
    tester,
  ) async {
    final png = await _png(tester, 1600, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final fake = _AspectFakeVideoPlatform();
    VideoPlayerPlatform.instance = fake;
    final store = AppStore(
      AppDb(NativeDatabase.memory()),
      httpClient: MockClient(
        (req) async => http.Response.bytes(
          [],
          206,
          headers: {'content-range': 'bytes 0-1/1000'},
        ),
      ),
    );
    await store.init();
    store.videoPreload = false;
    await _seed(
      store,
      '<video controls poster="https://x.example/fade.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/fade.png');
    await _pumpReader(tester, store);
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    final poster = find.descendant(
      of: find.byType(VideoBlock),
      matching: find.byType(RssFallbackImage),
    );
    expect(poster, findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_arrow).first);
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    fake.position = const Duration(seconds: 1);
    double? midOpacity;
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 25));
      final fades = find.descendant(
        of: find.byType(VideoBlock),
        matching: find.byType(FadeTransition),
      );
      if (fades.evaluate().isNotEmpty) {
        final o = tester.widget<FadeTransition>(fades.first).opacity.value;
        if (o > 0.05 && o < 0.95) {
          midOpacity = o;
          break;
        }
      }
    }
    expect(midOpacity, isNotNull);
    expect(poster, findsOneWidget);
    for (var i = 0; i < 20 && poster.evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(poster, findsNothing);
    await _teardown(tester, store);
    await fake.closeAll();
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('video carousel band stays fixed while the video box follows '
      'its aspect', (tester) async {
    final png = await _png(tester, 1600, 400);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final fake = _AspectFakeVideoPlatform();
    VideoPlayerPlatform.instance = fake;
    final store = AppStore(
      AppDb(NativeDatabase.memory()),
      httpClient: MockClient(
        (req) async => http.Response.bytes(
          [],
          206,
          headers: {'content-range': 'bytes 0-1/1000'},
        ),
      ),
    );
    await store.init();
    store.videoPreload = false;
    await _seed(
      store,
      '<video controls poster="https://x.example/c1.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v1"></source>'
      '</video>'
      '<video controls poster="https://x.example/c2.png">'
      '<source src="https://www.douyin.com/aweme/v1/play/?video_id=v2"></source>'
      '</video>',
      link: 'https://www.douyin.com/video/1',
    );
    await _warm(tester, 'https://x.example/c1.png');
    await _warm(tester, 'https://x.example/c2.png');
    await _pumpReader(tester, store);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    final band = find.byKey(const ValueKey('video-carousel-band'));
    expect(band, findsOneWidget);
    expect(tester.getSize(band).height, closeTo(600 * 0.8, 1));
    await tester.tap(find.byIcon(Icons.play_arrow).first);
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var i = 0; i < 65; i++) {
      await tester.pump(const Duration(milliseconds: 25));
      expect(tester.getSize(band).height, closeTo(600 * 0.8, 1));
    }
    final player = tester.getSize(find.byType(VideoPlayer));
    expect(player.height, closeTo(600 * 0.8, 1));
    expect(player.width, closeTo(player.height * 720 / 1280, 1));
    await _teardown(tester, store);
    await fake.closeAll();
    await tester.pump();
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('carousel edge swipe flips article only on a fresh gesture', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-12',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>next article</p>'),
        publishedAt: 2,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
      ),
    );
    await tester.pump();
    final carousel = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    expect(find.text('1/2'), findsOneWidget);

    await tester.drag(carousel, const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    expect(store.selectedArticleId, 'mf-11');

    await tester.drag(carousel, const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-12');

    await _teardown(tester, store);
  });

  testWidgets('carousel first image right swipe flips to previous article', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-10',
        feedId: 'f1',
        title: 'T0',
        contentHtml: const Value('<p>previous article</p>'),
        publishedAt: 0,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
      ),
    );
    await tester.pump();
    final carousel = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    expect(find.text('1/2'), findsOneWidget);

    await tester.drag(carousel, const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-10');

    await _teardown(tester, store);
  });

  testWidgets('reaching carousel edge mid-gesture never flips article', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg"/><img src="https://x.example/b.jpg"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-12',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>next article</p>'),
        publishedAt: 2,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
      ),
    );
    await tester.pump();
    final carousel = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    final gesture = await tester.startGesture(tester.getCenter(carousel));
    await gesture.moveBy(const Offset(-40, 0));
    await gesture.moveBy(const Offset(-300, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-300, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    expect(store.selectedArticleId, 'mf-11');

    await _teardown(tester, store);
  });

  testWidgets('touch swipe on blank carousel band pages images, edge flips', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final wide = await _png(tester, 400, 200);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/band-a.png': _FakeClient(wide),
      'https://x.example/band-b.png': _FakeClient(wide),
    });
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/band-a.png"/>'
      '<img src="https://x.example/band-b.png"/>'
      '${List.generate(30, (i) => '<p>body $i</p>').join()}',
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-12',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>next article</p>'),
        publishedAt: 2,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-11');
    await _warm(tester, 'https://x.example/band-a.png');
    await _warm(tester, 'https://x.example/band-b.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final pageView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    final band = tester.getRect(pageView);
    final imageRect = tester.getRect(
      find
          .descendant(of: pageView, matching: find.byType(RssFallbackImage))
          .hitTestable()
          .first,
    );
    final blank = Offset(band.center.dx, band.top + 30);
    expect(blank.dy, lessThan(imageRect.top));
    expect(find.text('1/2'), findsOneWidget);

    await tester.dragFrom(blank, const Offset(-300, 0));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('2/2'), findsOneWidget);
    expect(store.selectedArticleId, 'mf-11');

    await tester.dragFrom(blank, const Offset(-300, 0));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(store.selectedArticleId, 'mf-12');
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('carousel switch keeps the article scroll position', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tall = await _png(tester, 400, 640);
    final short = await _png(tester, 400, 200);
    debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
      'https://x.example/ctr-tall.png': _FakeClient(tall),
      'https://x.example/ctr-short.png': _FakeClient(short),
    });
    final store = await _store();
    await _seed(
      store,
      '${List.generate(20, (i) => '<p>lead $i</p>').join()}'
      '<img src="https://x.example/ctr-tall.png"/>'
      '<img src="https://x.example/ctr-short.png"/>'
      '${List.generate(20, (i) => '<p>tail $i</p>').join()}',
    );
    await _warm(tester, 'https://x.example/ctr-tall.png');
    await _warm(tester, 'https://x.example/ctr-short.png');
    await _pumpReader(tester, store);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final scrollView = find
        .descendant(
          of: find.byType(ReaderPane),
          matching: find.byType(SingleChildScrollView),
        )
        .first;
    final inner = tester.widget<SingleChildScrollView>(scrollView).controller!;
    final pageView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(PageView),
    );
    final viewportRect = tester.getRect(scrollView);
    final bandOffset =
        tester.getRect(pageView).top - viewportRect.top + inner.position.pixels;
    inner.jumpTo(
      (bandOffset - 250).clamp(0.0, inner.position.maxScrollExtent),
    );
    await tester.pump();
    final before = inner.position.pixels;
    await tester.drag(pageView, const Offset(-300, 0));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('2/2'), findsOneWidget);
    expect(inner.position.pixels, closeTo(before, 1));
    final bandRect = tester.getRect(pageView);
    final shortRect = tester.getRect(
      find
          .descendant(of: pageView, matching: find.byType(RssFallbackImage))
          .hitTestable()
          .first,
    );
    expect(shortRect.height, closeTo(shortRect.width * 0.5, 1));
    expect(shortRect.center.dy, closeTo(bandRect.center.dy, 2));
    await tester.drag(pageView, const Offset(300, 0));
    for (var k = 0; k < 8; k++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('1/2'), findsOneWidget);
    expect(inner.position.pixels, closeTo(before, 1));
    final tallRect = tester.getRect(
      find
          .descendant(of: pageView, matching: find.byType(RssFallbackImage))
          .hitTestable()
          .first,
    );
    expect(tallRect.height, closeTo(tallRect.width * 1.6, 1));
    expect(tallRect.center.dy, closeTo(bandRect.center.dy, 2));
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets(
    'vertical carousel flip and late load never move the article scroll',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final tall = await _png(tester, 400, 640);
      final short = await _png(tester, 400, 200);
      final tallGate = _GatedClient(tall);
      final lateGate = _GatedClient(short);
      debugNetworkImageHttpClientProvider = () => _MultiSizeClient({
        'https://x.example/vr-short.png': _FakeClient(short),
        'https://x.example/vr-tall.png': tallGate,
        'https://x.example/vr-late.png': lateGate,
      });
      final store = await _store();
      await _seed(
        store,
        '${List.generate(20, (i) => '<p>lead $i</p>').join()}'
        '<img src="https://x.example/vr-short.png"/>'
        '<img src="https://x.example/vr-tall.png"/>'
        '<img src="https://x.example/vr-late.png"/>'
        '${List.generate(20, (i) => '<p>tail $i</p>').join()}',
      );
      await _warm(tester, 'https://x.example/vr-short.png');
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: VerticalReaderPage(store: store, initialArticleId: 'mf-11'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final scrollView = find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          )
          .first;
      final inner =
          tester.widget<SingleChildScrollView>(scrollView).controller!;
      final pageView = find.descendant(
        of: find.byType(ReaderPane),
        matching: find.byType(PageView),
      );
      final viewportRect = tester.getRect(scrollView);
      final bandOffset =
          tester.getRect(pageView).top -
          viewportRect.top +
          inner.position.pixels;
      inner.jumpTo(
        (bandOffset - 250).clamp(0.0, inner.position.maxScrollExtent),
      );
      await tester.pump();
      final parked = inner.position.pixels;
      await tester.drag(pageView, const Offset(-300, 0));
      for (var k = 0; k < 8; k++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('2/3'), findsOneWidget);
      expect(inner.position.pixels, closeTo(parked, 1));
      tallGate.gate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      for (var k = 0; k < 8; k++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(inner.position.pixels, closeTo(parked, 1));
      final bandRect = tester.getRect(pageView);
      final tallRect = tester.getRect(
        find.descendant(of: pageView, matching: find.byType(RssFallbackImage)),
      );
      expect(tallRect.height, closeTo(tallRect.width * 1.6, 1));
      expect(tallRect.center.dy, closeTo(bandRect.center.dy, 2));
      await tester.drag(pageView, const Offset(-300, 0));
      for (var k = 0; k < 8; k++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('3/3'), findsOneWidget);
      expect(inner.position.pixels, closeTo(parked, 1));
      inner.jumpTo(parked + 150);
      await tester.pump();
      lateGate.gate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      for (var k = 0; k < 8; k++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(inner.position.pixels, closeTo(parked + 150, 1));
      debugNetworkImageHttpClientProvider = null;
      await _teardown(tester, store);
    },
  );

  testWidgets('gallery trackpad swipe pages images, edges close', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/s.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ImageViewerPage(
                      images: [
                        RssImageRef(url: 'https://x.example/s.png', tag: 's0'),
                        RssImageRef(url: 'https://x.example/s.png', tag: 's1'),
                        RssImageRef(url: 'https://x.example/s.png', tag: 's2'),
                      ],
                      initialIndex: 0,
                      onOpen: (_) {},
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);

    Future<void> swipe(double dx) async {
      final gesture = await tester.startGesture(
        const Offset(400, 300),
        kind: PointerDeviceKind.trackpad,
      );
      await gesture.moveBy(Offset(dx / 2, 0));
      await gesture.moveBy(Offset(dx / 2, 0));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await swipe(120);
    expect(find.byType(ImageViewerPage), findsNothing);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await swipe(-120);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    expect(find.text('2/3'), findsOneWidget);
    await swipe(120);
    expect(find.text('1/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await swipe(-120);
    await swipe(-120);
    expect(find.text('3/3'), findsOneWidget);
    await swipe(-120);
    expect(find.byType(ImageViewerPage), findsNothing);

    debugNetworkImageHttpClientProvider = null;
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('gallery paging arrows page images and gray out at the edges', (
    tester,
  ) async {
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/garrow.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: 'https://x.example/garrow.png', tag: 'ga0'),
            RssImageRef(url: 'https://x.example/garrow.png', tag: 'ga1'),
            RssImageRef(url: 'https://x.example/garrow.png', tag: 'ga2'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    expect(find.text('1/3'), findsOneWidget);
    final left = find.byIcon(Icons.chevron_left);
    final right = find.byIcon(Icons.chevron_right);
    expect(left, findsOneWidget);
    expect(right, findsOneWidget);
    final leftHit = find
        .ancestor(of: left, matching: find.byType(GestureDetector))
        .first;
    expect(tester.getSize(leftHit), const Size(60, 60));
    expect(
      tester
          .widget<Opacity>(
            find.ancestor(of: left, matching: find.byType(Opacity)).first,
          )
          .opacity,
      0.35,
    );
    await tester.tapAt(tester.getCenter(left));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);

    final rightSpot = tester.getCenter(right);
    await tester.tapAt(rightSpot + const Offset(25, 0));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.tapAt(rightSpot);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    expect(
      tester
          .widget<Opacity>(
            find.ancestor(of: right, matching: find.byType(Opacity)).first,
          )
          .opacity,
      0.35,
    );
    await tester.tapAt(rightSpot);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.tapAt(tester.getCenter(left));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('gallery trackpad pinch does not page or close', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 200, 100);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    await _warm(tester, 'https://x.example/pinch.png');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [
            RssImageRef(url: 'https://x.example/pinch.png', tag: 'pz0'),
            RssImageRef(url: 'https://x.example/pinch.png', tag: 'pz1'),
          ],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    final gesture = await tester.startGesture(
      const Offset(400, 300),
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(
      const Offset(400, 300),
      pan: const Offset(60, 0),
      scale: 1.4,
    );
    await gesture.panZoomUpdate(
      const Offset(400, 300),
      pan: const Offset(120, 0),
      scale: 1.8,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    debugNetworkImageHttpClientProvider = null;
    debugDefaultTargetPlatformOverride = null;
  });

  group('srcset variant selection', () {
    const srcset =
        'https://x.example/a.jpg?width=400 400w, '
        'https://x.example/a.jpg?width=800 800w, '
        'https://x.example/a.jpg?width=1200 1200w, '
        'https://x.example/a.jpg?width=1600 1600w';
    test('display picks smallest width at or above target', () {
      expect(
        pickSrcsetUrl(
          srcset,
          'https://x.example/a.jpg',
          imageDisplaySrcsetTarget,
          null,
        ),
        'https://x.example/a.jpg?width=1200',
      );
    });
    test('thumb picks smallest width at or above target', () {
      expect(
        pickSrcsetUrl(
          srcset,
          'https://x.example/a.jpg',
          imageThumbSrcsetTarget,
          null,
        ),
        'https://x.example/a.jpg?width=400',
      );
    });
    test('all candidates below target falls back to largest', () {
      expect(
        pickSrcsetUrl(
          'https://x.example/a.jpg?width=400 400w, '
              'https://x.example/a.jpg?width=800 800w',
          'https://x.example/a.jpg',
          imageDisplaySrcsetTarget,
          null,
        ),
        'https://x.example/a.jpg?width=800',
      );
    });
    test('no width descriptors keeps src', () {
      expect(
        pickSrcsetUrl(
          'https://x.example/a.jpg 1x, https://x.example/b.jpg 2x',
          'https://x.example/a.jpg',
          imageDisplaySrcsetTarget,
          null,
        ),
        'https://x.example/a.jpg',
      );
      expect(
        pickSrcsetUrl(
          '',
          'https://x.example/a.jpg',
          imageDisplaySrcsetTarget,
          null,
        ),
        'https://x.example/a.jpg',
      );
    });
    test('relative candidate resolves against article base', () {
      expect(
        pickSrcsetUrl(
          '/a.jpg?width=800 800w',
          'https://x.example/a.jpg',
          imageThumbSrcsetTarget,
          Uri.parse('https://x.example/post'),
        ),
        'https://x.example/a.jpg?width=800',
      );
    });
    test('parse keeps original and thumb alongside display', () {
      final blocks = parseHtmlBlocks(
        '<p>t<img src="https://x.example/a.jpg" srcset="$srcset"/></p>',
        LinkCursorHolder(),
      );
      final img = blocks.where((b) => b.kind == BlockKind.image).single;
      expect(img.imageUrl, 'https://x.example/a.jpg?width=1200');
      expect(img.imageFullUrl, 'https://x.example/a.jpg');
      expect(img.imageThumbUrl, 'https://x.example/a.jpg?width=400');
    });
  });

  testWidgets(
    'srcset: carousel display variant, strip thumb, viewer original',
    (tester) async {
      final png = await _png(tester, 120, 60);
      debugNetworkImageHttpClientProvider = () => _FakeClient(png);
      const setA =
          'https://x.example/a.jpg?width=400 400w, '
          'https://x.example/a.jpg?width=1200 1200w';
      const setB =
          'https://x.example/b.jpg?width=400 400w, '
          'https://x.example/b.jpg?width=1200 1200w';
      final store = await _store();
      await _seed(
        store,
        '<img src="https://x.example/a.jpg" srcset="$setA"/>'
        '<img src="https://x.example/b.jpg" srcset="$setB"/>',
      );
      for (final u in [
        'https://x.example/a.jpg',
        'https://x.example/b.jpg',
        'https://x.example/a.jpg?width=1200',
        'https://x.example/b.jpg?width=1200',
        'https://x.example/a.jpg?width=400',
        'https://x.example/b.jpg?width=400',
      ]) {
        await _warm(tester, u);
      }
      debugNetworkImageHttpClientProvider = null;
      await _pumpReader(tester, store);
      List<String> urls() => tester
          .widgetList<RssFallbackImage>(find.byType(RssFallbackImage))
          .map((w) => w.url)
          .toList();
      expect(
        urls(),
        containsAll([
          'https://x.example/a.jpg?width=1200',
          'https://x.example/a.jpg?width=400',
        ]),
      );
      expect(urls(), isNot(contains('https://x.example/a.jpg')));
      await tester.tap(find.byType(RssFallbackImage).hitTestable().first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(ImageViewerPage), findsOneWidget);
      final viewerHero = tester.widget<Hero>(
        find.descendant(
          of: find.byType(ImageViewerPage),
          matching: find.byType(Hero),
        ),
      );
      expect(
        (viewerHero.child as RssFallbackImage).url,
        'https://x.example/a.jpg',
      );
      final stripUrls = tester
          .widgetList<RssFallbackImage>(
            find.descendant(
              of: find.byType(RssImageThumbStrip),
              matching: find.byType(RssFallbackImage),
            ),
          )
          .map((w) => w.url)
          .toList();
      expect(stripUrls.toSet(), {
        'https://x.example/a.jpg?width=400',
        'https://x.example/b.jpg?width=400',
      });
      await _teardown(tester, store);
    },
  );

  testWidgets('srcset: menu and cmd+tap give original url', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seed(
      store,
      '<img src="https://x.example/a.jpg" srcset="'
      'https://x.example/a.jpg?width=400 400w, '
      'https://x.example/a.jpg?width=1200 1200w"/>',
    );
    await _pumpReader(tester, store);
    await tester.tapAt(
      tester.getCenter(find.byType(RssFallbackImage)),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('打开图片'));
    await tester.pumpAndSettle();
    expect(fake.launched, ['https://x.example/a.jpg']);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(fake.launched, [
      'https://x.example/a.jpg',
      'https://x.example/a.jpg',
    ]);
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('cmd+tap on sina image opens direct original', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final png = await _png(tester, 20, 10);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    const origin = 'https://tvax2.sinaimg.cn/mw2000/cmd.jpg';
    await _seed(store, '<img src="${_sinaProxy(origin)}"/>');
    await _pumpReader(tester, store);
    expect(
      _imageUrls(tester),
      contains('https://tvax2.sinaimg.cn/mw690/cmd.jpg'),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(find.byType(RssFallbackImage));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(fake.launched, [origin]);
    expect(find.byType(ImageViewerPage), findsNothing);
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('sina carousel displays mw690 and strip uses orj360', (
    tester,
  ) async {
    final png = await _png(tester, 20, 10);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    final store = await _store();
    final a = _sinaProxy('https://wx1.sinaimg.cn/mw2000/g1.jpg');
    final b = _sinaProxy('https://wx1.sinaimg.cn/mw2000/g2.jpg');
    await _seed(store, '<img src="$a"/><img src="$b"/>');
    await _pumpReader(tester, store);
    expect(
      _imageUrls(tester),
      containsAll([
        'https://wx1.sinaimg.cn/mw690/g1.jpg',
        'https://wx1.sinaimg.cn/orj360/g1.jpg',
        'https://wx1.sinaimg.cn/orj360/g2.jpg',
      ]),
    );
    debugNetworkImageHttpClientProvider = null;
    await _teardown(tester, store);
  });

  testWidgets('sina gallery loads direct original', (tester) async {
    final png = await _png(tester, 20, 10);
    debugNetworkImageHttpClientProvider = () => _FakeClient(png);
    const origin = 'https://tvax3.sinaimg.cn/mw2000/gal.jpg';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: ImageViewerPage(
          images: [RssImageRef(url: _sinaProxy(origin), tag: 'g')],
          initialIndex: 0,
          onOpen: (_) {},
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(_imageUrls(tester), contains(origin));
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets('hovering an image shows the hand cursor', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final png = await _png(tester, 8, 8);
    final client = _FakeClient(png);
    debugNetworkImageHttpClientProvider = () => client;

    Future<void> expectHand(WidgetTester tester) async {
      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        pointer: 1,
      );
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(
        tester.getCenter(find.byType(RssFallbackImage).hitTestable().first),
      );
      await tester.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.click,
      );
      await gesture.removePointer();
      await tester.pump();
    }

    final store = await _store();
    await _seed(store, '<img src="https://x.example/hover-single.png"/>');
    await _warm(tester, 'https://x.example/hover-single.png');
    await _pumpReader(tester, store);
    await expectHand(tester);
    await _teardown(tester, store);

    final carousel = await _store();
    await _seed(
      carousel,
      '<img src="https://x.example/hover-a.png"/>'
      '<img src="https://x.example/hover-b.png"/>',
    );
    await _warm(tester, 'https://x.example/hover-a.png');
    await tester.runAsync(
      () => precacheImage(
        NetworkImage(
          'https://x.example/hover-b.png',
          headers: imageRequestHeaders('https://x.example/hover-b.png'),
        ),
        tester.element(find.byType(SizedBox)),
      ),
    );
    await _pumpReader(tester, carousel);
    expect(find.text('1/2'), findsOneWidget);
    await expectHand(tester);
    await _teardown(tester, carousel);
    debugNetworkImageHttpClientProvider = null;
    debugDefaultTargetPlatformOverride = null;
  });
}

class _AspectFakeVideoPlatform extends VideoPlayerPlatform {
  final _streams = <int, StreamController<VideoEvent>>{};
  int _next = 0;
  Duration position = Duration.zero;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = ++_next;
    final c = StreamController<VideoEvent>();
    _streams[id] = c;
    c.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 30),
        size: const Size(720, 1280),
      ),
    );
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _streams[playerId]!.stream;

  @override
  Widget buildView(int playerId) => const SizedBox.expand();

  @override
  Future<void> dispose(int playerId) async {
    _streams.remove(playerId)?.close().ignore();
  }

  @override
  Future<void> play(int playerId) async {
    _streams[playerId]?.add(
      VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true),
    );
  }

  @override
  Future<void> pause(int playerId) async {
    _streams[playerId]?.add(
      VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false),
    );
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async => position;

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  Future<void> closeAll() async {
    for (final c in _streams.values) {
      c.close().ignore();
    }
    _streams.clear();
  }
}
