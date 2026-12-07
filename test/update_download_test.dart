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

  const reusedName = 'rssReader_9.9.9.apk';

  test('下载完成后 existingDownloadPath 命中同一路径复用', () async {
    server.listen((req) async {
      req.response.contentLength = 100;
      req.response.add(List.filled(100, 7));
      await req.response.close();
    });
    expect(await existingDownloadPath(reusedName, 100), isNull);
    final path = await downloadUpdate(
        'http://127.0.0.1:${server.port}/$reusedName', reusedName,
        onProgress: (r, t) {}, isCancelled: () => false);
    expect(await existingDownloadPath(reusedName, 100), path);
    expect(await existingDownloadPath(reusedName, 99), isNull);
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