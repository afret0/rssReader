import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/update/update_checker.dart';
import 'package:rss_reader/update/update_download.dart';
import 'package:rss_reader/update/update_installer_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HttpServer server;

  setUp(() async {
    HttpOverrides.global = null;
    tempDir = await Directory.systemTemp.createTemp('update_dl_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => tempDir.path);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  });

  tearDown(() async {
    await server.close(force: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('下载停滞超过 idleTimeout 报错并删除半截文件', () async {
    server.listen((req) async {
      req.response.bufferOutput = false;
      req.response.add(List.filled(90, 7));
      await req.response.flush();
    });
    var received = 0;
    await expectLater(
      downloadUpdate('http://127.0.0.1:${server.port}/stall.dmg', 'stall.dmg',
          onProgress: (r, t) => received = r,
          isCancelled: () => false,
          idleTimeout: const Duration(milliseconds: 200)),
      throwsA(isA<HttpException>()),
    );
    expect(received, 90);
    expect(File('${tempDir.path}/stall.dmg').existsSync(), isFalse);
  });

  test('完整下载不受 idleTimeout 影响', () async {
    server.listen((req) async {
      req.response.contentLength = 100;
      req.response.add(List.filled(100, 7));
      await req.response.close();
    });
    final path = await downloadUpdate(
        'http://127.0.0.1:${server.port}/ok.dmg', 'ok.dmg',
        onProgress: (r, t) {},
        isCancelled: () => false,
        idleTimeout: const Duration(milliseconds: 200));
    expect(File(path).lengthSync(), 100);
  });

  void mockSystemChannel(Future<Object?> Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('rss_reader/update'),
            (call) async => handler(call));
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('rss_reader/update'), null));
  }

  test('安卓系统下载器: 轮询进度到完成返回文件路径', () async {
    final file = File('${tempDir.path}/rssReader_9.9.9.apk')
      ..writeAsBytesSync(List.filled(100, 7));
    var polls = 0;
    final calls = <String>[];
    mockSystemChannel((call) async {
      calls.add(call.method);
      if (call.method == 'enqueueDownload') {
        expect(call.arguments['url'], 'https://x/a.apk');
        expect(call.arguments['fileName'], 'rssReader_9.9.9.apk');
        return 42;
      }
      polls++;
      if (polls == 1) return {'status': 2, 'downloaded': 40, 'total': 100};
      return {
        'status': 8,
        'downloaded': 100,
        'total': 100,
        'localUri': 'file://${file.path}',
      };
    });
    final progress = <List<int>>[];
    final path = await downloadViaSystem(
        'https://x/a.apk', 'rssReader_9.9.9.apk',
        onProgress: (r, t) => progress.add([r, t]),
        isCancelled: () => false,
        pollInterval: const Duration(milliseconds: 1));
    expect(path, file.path);
    expect(progress.first, [40, 100]);
    expect(calls, ['enqueueDownload', 'downloadStatus', 'downloadStatus']);
  });

  test('安卓系统下载器: 失败状态抛错带 reason', () async {
    mockSystemChannel((call) async {
      if (call.method == 'enqueueDownload') return 42;
      return {'status': 16, 'reason': 490};
    });
    await expectLater(
      downloadViaSystem('https://x/a.apk', 'a.apk',
          onProgress: (r, t) {},
          isCancelled: () => false,
          pollInterval: const Duration(milliseconds: 1)),
      throwsA(isA<HttpException>().having(
          (e) => e.message, 'message', contains('reason: 490'))),
    );
  });

  test('安卓系统下载器: 取消会移除系统任务', () async {
    var cancelled = false;
    final cancelArgs = <Map>[];
    mockSystemChannel((call) async {
      if (call.method == 'enqueueDownload') return 42;
      if (call.method == 'cancelDownload') {
        cancelArgs.add(Map.of(call.arguments as Map));
        return 'ok';
      }
      return {'status': 2, 'downloaded': 10, 'total': 100};
    });
    await expectLater(
      downloadViaSystem('https://x/a.apk', 'a.apk',
          onProgress: (r, t) => cancelled = true,
          isCancelled: () => cancelled,
          pollInterval: const Duration(milliseconds: 1)),
      throwsA(isA<HttpException>()
          .having((e) => e.message, 'message', contains('下载已取消'))),
    );
    expect(cancelArgs, [
      {'id': 42, 'fileName': 'a.apk'}
    ]);
  });

  test('安卓系统下载器: 任务不存在抛错', () async {
    mockSystemChannel((call) async {
      if (call.method == 'enqueueDownload') return 42;
      return {'status': -1};
    });
    await expectLater(
      downloadViaSystem('https://x/a.apk', 'a.apk',
          onProgress: (r, t) {},
          isCancelled: () => false,
          pollInterval: const Duration(milliseconds: 1)),
      throwsA(isA<HttpException>()),
    );
  });

  test('静默下载失败后 restart 可恢复并 waitReady 拿到路径', () async {
    var calls = 0;
    final silent = SilentUpdateDownload(
      installSupported: true,
      existingCheck: (name, size) async => null,
      downloader: (url, name,
          {required void Function(int, int) onProgress,
          required bool Function() isCancelled}) async {
        calls++;
        if (calls == 1) {
          onProgress(90, 100);
          throw const HttpException('下载停滞');
        }
        onProgress(100, 100);
        return '${tempDir.path}/ok.dmg';
      },
    );
    silent.version = '9.9.9';
    silent.asset =
        const UpdateAsset(name: 'x.dmg', url: 'http://x/x.dmg', size: 100);
    silent.restart();
    await expectLater(silent.waitReady(), throwsA(isA<HttpException>()));
    expect(silent.downloading, isFalse);
    silent.restart();
    expect(await silent.waitReady(), '${tempDir.path}/ok.dmg');
    expect(silent.ready, isTrue);
  });
}