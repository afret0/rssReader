import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/update/update_checker.dart';
import 'package:rss_reader/update/update_download.dart';
import 'package:rss_reader/update/update_installer_io.dart';
import 'package:rss_reader/update/update_mirror.dart';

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
      mirrorResolve: (version, asset) async => null,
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

  test('cancel 删除已下载完成的更新包', () async {
    const asset = UpdateAsset(
        name: 'rssReader_9.9.9.dmg', url: 'https://x/dmg', size: 100);
    final deleted = <String>[];
    final m = SilentUpdateDownload(
      installSupported: true,
      existingCheck: (name, size) async => '${tempDir.path}/$name',
      mirrorResolve: (version, a) async => null,
      deletePackage: (n) async => deleted.add(n),
      downloader: (url, name,
              {required void Function(int, int) onProgress,
              required bool Function() isCancelled}) async =>
          '${tempDir.path}/$name',
    );
    m.ensureStarted(const UpdateRelease(
        version: '9.9.9', pageUrl: 'https://x', assets: [asset]));
    await m.waitReady();
    m.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(deleted, ['rssReader_9.9.9.dmg']);
    expect(m.readyPath, isNull);
  });

  group('WebDAV 镜像', () {
    const asset = UpdateAsset(
        name: 'rssReader_9.9.9.dmg', url: 'https://github/x.dmg', size: 100);

    test('sha256 副文件自证不依赖 release; 无副文件回落大小比对; 404 回落', () async {
      var sidecarStatus = 200;
      var sidecarBody = 'a' * 64;
      var fileStatus = 200;
      var len = '100';
      server.listen((req) async {
        if (req.method == 'GET' && req.uri.path.endsWith('.sha256')) {
          req.response.statusCode = sidecarStatus;
          if (sidecarStatus == 200) req.response.write(sidecarBody);
          await req.response.close();
          return;
        }
        expect(req.method, 'HEAD');
        expect(req.uri.path, '/9.9.9/rssReader_9.9.9.dmg');
        req.response.statusCode = fileStatus;
        if (fileStatus == 200) req.response.headers.set('content-length', len);
        await req.response.close();
      });
      UpdateMirror.baseUrl = 'http://127.0.0.1:${server.port}';
      addTearDown(() => UpdateMirror.baseUrl = updateMirrorBase);
      final url = 'http://127.0.0.1:${server.port}/9.9.9/rssReader_9.9.9.dmg';

      len = '999';
      expect(await UpdateMirror.resolve('9.9.9', asset), url);

      sidecarStatus = 404;
      len = '100';
      expect(await UpdateMirror.resolve('9.9.9', asset), url);
      len = '99';
      expect(await UpdateMirror.resolve('9.9.9', asset), isNull);

      sidecarStatus = 200;
      sidecarBody = 'not-a-sha';
      len = '100';
      expect(await UpdateMirror.resolve('9.9.9', asset), url);

      fileStatus = 404;
      expect(await UpdateMirror.resolve('9.9.9', asset), isNull);
    });

    test('镜像命中时静默下载走镜像地址', () async {
      final urls = <String>[];
      final silent = SilentUpdateDownload(
        installSupported: true,
        existingCheck: (name, size) async => null,
        mirrorResolve: (version, a) async => 'http://mirror/$version/${a.name}',
        downloader: (url, name,
            {required void Function(int, int) onProgress,
            required bool Function() isCancelled}) async {
          urls.add(url);
          onProgress(100, 100);
          return '${tempDir.path}/$name';
        },
      );
      silent.ensureStarted(const UpdateRelease(
          version: '9.9.9', pageUrl: 'https://x', assets: [asset]));
      await silent.waitReady();
      expect(urls, ['http://mirror/9.9.9/rssReader_9.9.9.dmg']);
    });

    test('镜像下载失败自动回落 GitHub 直连', () async {
      final urls = <String>[];
      final silent = SilentUpdateDownload(
        installSupported: true,
        existingCheck: (name, size) async => null,
        mirrorResolve: (version, a) async => 'http://mirror/$version/${a.name}',
        downloader: (url, name,
            {required void Function(int, int) onProgress,
            required bool Function() isCancelled}) async {
          urls.add(url);
          if (url.startsWith('http://mirror/')) {
            onProgress(40, 100);
            throw const HttpException('镜像断流');
          }
          onProgress(100, 100);
          return '${tempDir.path}/$name';
        },
      );
      silent.ensureStarted(const UpdateRelease(
          version: '9.9.9', pageUrl: 'https://x', assets: [asset]));
      expect(await silent.waitReady(),
          '${tempDir.path}/rssReader_9.9.9.dmg');
      expect(urls, ['http://mirror/9.9.9/rssReader_9.9.9.dmg', asset.url]);
      expect(silent.error, isNull);
    });

    group('版本检查', () {
      Map<String, dynamic> dirEntry(String type, String name, int size) =>
          {'path_type': type, 'name': name, 'size': size};

      MockClient mirrorClient({
        required List<Map<String, dynamic>> rootPaths,
        required Map<String, List<Map<String, dynamic>>> dirs,
        Map<String, dynamic>? githubLatest,
        int rootStatus = 200,
        List<String>? seen,
      }) {
        return MockClient((req) async {
          seen?.add(req.url.toString());
          if (req.url.host == 'api.github.com') {
            if (githubLatest == null) return http.Response('', 404);
            return http.Response.bytes(
                utf8.encode(jsonEncode(githubLatest)), 200);
          }
          final path = req.url.path;
          if (path == '/updates/rssreader/' || path == '/updates/rssreader') {
            if (rootStatus != 200) return http.Response('', rootStatus);
            return http.Response.bytes(
                utf8.encode(jsonEncode({'paths': rootPaths})), 200);
          }
          final ver = path.split('/').where((s) => s.isNotEmpty).last;
          final entries = dirs[ver];
          if (entries == null) return http.Response('', 404);
          return http.Response.bytes(
              utf8.encode(jsonEncode({'paths': entries})), 200);
        });
      }

      test('镜像最大版本目录+副文件齐全才成资产, URL 仍指 GitHub', () async {
        final seen = <String>[];
        final client = mirrorClient(
          seen: seen,
          rootPaths: [
            dirEntry('Dir', '1.0.9', 8),
            dirEntry('Dir', '1.0.80', 8),
            dirEntry('Dir', 'garbage', 8),
            dirEntry('File', 'notes.txt', 3),
          ],
          dirs: {
            '1.0.80': [
              dirEntry('File', 'rssReader_1.0.80.apk', 100),
              dirEntry('File', 'rssReader_1.0.80.apk.sha256', 65),
              dirEntry('File', 'rssReader_1.0.80.dmg', 200),
              dirEntry('File', 'rssReader_1.0.80.dmg.sha256', 65),
              dirEntry('File', 'rssReader_1.0.80_web.zip', 300),
              dirEntry('File', 'rssReader_1.0.80_windows.zip', 0),
              dirEntry('File', 'rssReader_1.0.80_windows.zip.sha256', 65),
            ],
          },
        );
        final release = await fetchLatestRelease(
            client: client, platform: 'android');
        expect(release, isNotNull);
        expect(release!.version, '1.0.80');
        expect(release.assets.map((a) => a.name),
            ['rssReader_1.0.80.apk', 'rssReader_1.0.80.dmg']);
        expect(release.assetFor('android')!.url,
            '$updateRepoDownloadBase/v1.0.80/rssReader_1.0.80.apk');
        expect(release.assetFor('android')!.size, 100);
        expect(seen.where((u) => u.contains('api.github.com')), isEmpty);
      });

      test('镜像缺当前平台完整包回落 GitHub', () async {
        final seen = <String>[];
        final client = mirrorClient(
          seen: seen,
          rootPaths: [dirEntry('Dir', '1.0.80', 8)],
          dirs: {
            '1.0.80': [
              dirEntry('File', 'rssReader_1.0.80.apk', 100),
              dirEntry('File', 'rssReader_1.0.80.apk.sha256', 65),
            ],
          },
          githubLatest: {
            'tag_name': 'v1.0.79',
            'assets': [
              {
                'name': 'rssReader_1.0.79.dmg',
                'browser_download_url': 'https://github/x.dmg',
                'size': 5,
              }
            ],
          },
        );
        final release = await fetchLatestRelease(
            client: client, platform: 'macos');
        expect(release!.version, '1.0.79');
        expect(seen.last, contains('api.github.com'));
      });

      test('镜像列举失败回落 GitHub', () async {
        final client = mirrorClient(
          rootStatus: 500,
          rootPaths: const [],
          dirs: const {},
          githubLatest: {
            'tag_name': 'v1.0.79',
            'assets': [
              {
                'name': 'rssReader_1.0.79.dmg',
                'browser_download_url': 'https://github/x.dmg',
                'size': 5,
              }
            ],
          },
        );
        final release = await fetchLatestRelease(
            client: client, platform: 'macos');
        expect(release!.version, '1.0.79');
      });

      test('镜像无副文件不算完整包, 全缺回落 GitHub', () async {
        final client = mirrorClient(
          rootPaths: [dirEntry('Dir', '1.0.80', 8)],
          dirs: {
            '1.0.80': [dirEntry('File', 'rssReader_1.0.80.apk', 100)],
          },
          githubLatest: {'tag_name': 'v1.0.79', 'assets': []},
        );
        final release = await fetchLatestRelease(
            client: client, platform: 'android');
        expect(release!.version, '1.0.79');
      });
    });

    test('GitHub 直连也失败时错误 surfaced, 不无限重试', () async {
      var calls = 0;
      final silent = SilentUpdateDownload(
        installSupported: true,
        existingCheck: (name, size) async => null,
        mirrorResolve: (version, a) async => 'http://mirror/$version/${a.name}',
        downloader: (url, name,
            {required void Function(int, int) onProgress,
            required bool Function() isCancelled}) async {
          calls++;
          throw const HttpException('都断了');
        },
      );
      silent.ensureStarted(const UpdateRelease(
          version: '9.9.9', pageUrl: 'https://x', assets: [asset]));
      await expectLater(silent.waitReady(), throwsA(isA<HttpException>()));
      expect(calls, 2);
      expect(silent.error, isA<HttpException>());
    });
  });
}