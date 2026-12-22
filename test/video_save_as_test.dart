import 'dart:io';

import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/video_cache.dart';
import 'package:rss_reader/data/video_cache_engine.dart';
import 'package:rss_reader/data/video_source.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/ui/video_save_as.dart';
import 'package:rss_reader/ui/video_viewer.dart';

import 'fmp4_fixtures.dart';

class _FakeSavePicker extends FilePickerPlatform {
  final calls = <({String name, Uint8List bytes, String? dir})>[];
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
    calls.add((name: fileName, bytes: bytes, dir: initialDirectory));
    final uri = result;
    if (uri != null) File(uri.toFilePath()).writeAsBytesSync(bytes);
    return uri;
  }
}

class _FakeCache extends VideoCache {
  final VideoCacheHit? hit;
  _FakeCache(this.hit);
  @override
  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async => hit;
}

const _ref = RssVideoRef(
  provider: VideoProvider.bilibili,
  id: 'BV1',
  pageUrl: 'https://www.bilibili.com/video/BV1',
);

VideoStream _progressive() => const VideoStream(
  url: 'https://x.example/v.mp4',
  cache: VideoCacheSpec(
    videoKey: 'bilibili:BV1',
    quality: 64,
    parts: [
      VideoCachePart(role: videoCacheRoleMedia, urls: ['https://x.example/v.mp4']),
    ],
  ),
);

VideoStream _dash() => const VideoStream(
  url: 'https://x.example/v.m4s',
  quality: 80,
  manifestPath: '/tmp/rss_bili_test.mp4',
  cache: VideoCacheSpec(
    videoKey: 'bilibili:BV1',
    quality: 80,
    parts: [
      VideoCachePart(role: videoCacheRoleVideo, urls: ['https://cdn.example/v.m4s']),
      VideoCachePart(role: videoCacheRoleAudio, urls: ['https://cdn.example/a.m4s']),
    ],
    headers: {'Referer': 'https://www.bilibili.com'},
  ),
);

void main() {
  testWidgets('desktop save-as opens the panel first and remembers the directory', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    final fetched = <String>[];
    videoSaveAsFetchOverride = (urls, headers) async {
      fetched.addAll(urls);
      return Uint8List.fromList([1, 2, 3]);
    };
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final session = VideoSession(store, _ref)..stream = _progressive();
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final dir = Directory.systemTemp.createTempSync('rss_video_save');
    picker.result = Uri.file('${dir.path}/out.mp4');
    await tester.runAsync(
      () => saveVideoAs(ctx, store: store, ref: _ref, session: session),
    );
    expect(picker.calls, hasLength(1));
    expect(picker.calls.single.bytes, isEmpty);
    expect(picker.calls.single.name, 'v.mp4');
    expect(picker.calls.single.dir, isNull);
    expect(fetched, ['https://x.example/v.mp4']);
    expect(File('${dir.path}/out.mp4').readAsBytesSync(), [1, 2, 3]);
    expect(await store.db.readSetting(videoSaveAsDirKey), dir.path);
    picker.calls.clear();
    picker.result = Uri.file('${dir.path}/out2.mp4');
    await tester.runAsync(
      () => saveVideoAs(ctx, store: store, ref: _ref, session: session),
    );
    expect(picker.calls.single.dir, dir.path);
    expect(File('${dir.path}/out2.mp4').existsSync(), isTrue);
    dir.deleteSync(recursive: true);
    session.release();
    videoSaveAsFetchOverride = null;
    FilePickerPlatform.instance = prevPicker;
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('cancel writes nothing and swallows the in-flight download', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    videoSaveAsFetchOverride = (urls, headers) async =>
        Uint8List.fromList([7, 7, 7]);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final session = VideoSession(store, _ref)..stream = _progressive();
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final dir = Directory.systemTemp.createTempSync('rss_video_save');
    picker.result = null;
    await tester.runAsync(
      () => saveVideoAs(ctx, store: store, ref: _ref, session: session),
    );
    expect(picker.calls, hasLength(1));
    expect(dir.listSync(), isEmpty);
    expect(await store.db.readSetting(videoSaveAsDirKey), isNull);
    dir.deleteSync(recursive: true);
    session.release();
    videoSaveAsFetchOverride = null;
    FilePickerPlatform.instance = prevPicker;
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('dash video and audio are muxed into one saved file', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    final v = buildFmp4Track(
      sizes: [3, 4],
      durations: [100, 100],
    );
    final a = buildFmp4Track(
      handler: 'soun',
      timescale: 44100,
      sizes: [2, 2],
      defaultDuration: 1024,
      useTrexDefaults: true,
    );
    final seenHeaders = <Map<String, String>>[];
    videoSaveAsFetchOverride = (urls, headers) async {
      seenHeaders.add(headers);
      return urls.first.endsWith('v.m4s') ? v.file : a.file;
    };
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final session = VideoSession(store, _ref)..stream = _dash();
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final dir = Directory.systemTemp.createTempSync('rss_video_save');
    picker.result = Uri.file('${dir.path}/saved.mp4');
    await tester.runAsync(
      () => saveVideoAs(ctx, store: store, ref: _ref, session: session),
    );
    expect(picker.calls.single.name, 'bilibili_BV1.mp4');
    expect(seenHeaders, [
      {'Referer': 'https://www.bilibili.com'},
      {'Referer': 'https://www.bilibili.com'},
    ]);
    final saved = File('${dir.path}/saved.mp4').readAsBytesSync();
    final top = parseTBoxes(saved);
    expect(top.map((b) => b.type), ['ftyp', 'moov', 'mdat']);
    expect(top[1].all('trak'), hasLength(2));
    expect(top[1].child('mvex'), isNull);
    dir.deleteSync(recursive: true);
    session.release();
    videoSaveAsFetchOverride = null;
    FilePickerPlatform.instance = prevPicker;
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('a complete cache hit is saved without network', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    videoSaveAsFetchOverride = (urls, headers) async =>
        throw StateError('network must not be used');
    final v = buildFmp4Track(sizes: [3, 4], durations: [100, 100]);
    final a = buildFmp4Track(
      handler: 'soun',
      timescale: 44100,
      sizes: [2, 2],
      defaultDuration: 1024,
      useTrexDefaults: true,
    );
    final dir = Directory.systemTemp.createTempSync('rss_video_cache');
    final hash = VideoCache.hashOf('bilibili:BV1', 80);
    File('${dir.path}/vc_${hash}_v.m4s').writeAsBytesSync(v.file);
    File('${dir.path}/vc_${hash}_a.m4s').writeAsBytesSync(a.file);
    final prevCache = videoCacheOverride;
    videoCacheOverride = _FakeCache(
      VideoCacheHit(
        url: Uri.file('${dir.path}/vc_$hash.mp4').toString(),
        quality: 80,
      ),
    );
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final session = VideoSession(store, _ref)..stream = _dash();
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final outDir = Directory.systemTemp.createTempSync('rss_video_save');
    picker.result = Uri.file('${outDir.path}/saved.mp4');
    await tester.runAsync(
      () => saveVideoAs(ctx, store: store, ref: _ref, session: session),
    );
    final saved = File('${outDir.path}/saved.mp4').readAsBytesSync();
    final top = parseTBoxes(saved);
    expect(top.map((b) => b.type), ['ftyp', 'moov', 'mdat']);
    expect(top[1].all('trak'), hasLength(2));
    dir.deleteSync(recursive: true);
    outDir.deleteSync(recursive: true);
    session.release();
    videoCacheOverride = prevCache;
    videoSaveAsFetchOverride = null;
    FilePickerPlatform.instance = prevPicker;
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('android saves bytes first and still remembers the directory', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    videoSaveAsFetchOverride = (urls, headers) async =>
        Uint8List.fromList([9, 9]);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final session = VideoSession(store, _ref)..stream = _progressive();
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final dir = Directory.systemTemp.createTempSync('rss_video_save');
    picker.result = Uri.file('${dir.path}/out.mp4');
    await tester.runAsync(
      () => saveVideoAs(ctx, store: store, ref: _ref, session: session),
    );
    expect(picker.calls.single.bytes, [9, 9]);
    expect(await store.db.readSetting(videoSaveAsDirKey), dir.path);
    dir.deleteSync(recursive: true);
    session.release();
    videoSaveAsFetchOverride = null;
    FilePickerPlatform.instance = prevPicker;
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('fullscreen menu offers save-as and runs the flow', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final picker = _FakeSavePicker();
    final prevPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    videoSaveAsFetchOverride = (urls, headers) async =>
        Uint8List.fromList([1]);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final session = VideoSession(store, _ref)..stream = _progressive();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: VideoViewerPage(store: store, ref: _ref, session: session),
      ),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('打开原网页'), findsOneWidget);
    expect(find.text('复制视频链接'), findsOneWidget);
    expect(find.text('视频另存为'), findsOneWidget);
    await tester.tap(find.text('视频另存为'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(picker.calls, hasLength(1));
    expect(picker.calls.single.bytes, isEmpty);
    session.release();
    videoSaveAsFetchOverride = null;
    FilePickerPlatform.instance = prevPicker;
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}
