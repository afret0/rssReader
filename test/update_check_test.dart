import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/update/update_checker.dart';
import 'package:rss_reader/update/update_download.dart';

void main() {
  group('staleUpdatePackageNames', () {
    test('旧版本与同版本删, 新版本留作复用', () {
      expect(
        staleUpdatePackageNames([
          'rssReader_1.0.76.apk',
          'rssReader_1.0.77.apk',
          'rssReader_1.0.78.apk',
          'rssReader_1.0.7.apk',
        ], 'v1.0.77'),
        [
          'rssReader_1.0.76.apk',
          'rssReader_1.0.77.apk',
          'rssReader_1.0.7.apk',
        ],
      );
    });
    test('非更新包命名不动', () {
      expect(
        staleUpdatePackageNames([
          'rssReader_1.0.77.dmg',
          'rssReader_1.0.77_windows.zip',
          'rssReader_1.0.77.apk.tmp',
          'rssReader_x.y.z.apk',
          '其它.apk',
        ], 'v1.0.77'),
        isEmpty,
      );
    });
    test('当前版本不可解析时一律不删', () {
      expect(staleUpdatePackageNames(['rssReader_1.0.76.apk'], ''), isEmpty);
      expect(
          staleUpdatePackageNames(['rssReader_1.0.76.apk'], 'vabc'), isEmpty);
    });
  });

  testWidgets('同版本在途不重复提醒, 定时复查自动发现新版', (tester) async {
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    final oldSilent = SilentUpdateDownload.instance;
    SilentUpdateDownload.instance = SilentUpdateDownload(
      installSupported: true,
      existingCheck: (name, size) async => null,
      mirrorResolve: (version, asset) async => null,
      downloader: (url, name,
              {required void Function(int, int) onProgress,
              required bool Function() isCancelled}) async =>
          '/tmp/$name',
    );
    addTearDown(() => SilentUpdateDownload.instance = oldSilent);
    var fetches = 0;
    Future<UpdateRelease?> fetcher() async {
      fetches++;
      return const UpdateRelease(
        version: '99.0.0',
        pageUrl: 'https://x',
        assets: [
          UpdateAsset(name: 'rssReader_99.0.0.dmg', url: 'https://x/dmg', size: 100),
        ],
      );
    }
    await tester.pumpWidget(RssApp(
      store: store,
      prefs: DbUpdatePrefs(db),
      updateFetcher: fetcher,
      updateCheckInterval: const Duration(minutes: 30),
    ));
    await tester.pump();
    await tester.pump();
    expect(fetches, 1);
    expect(find.text('发现新版本 v99.0.0'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 12));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text('发现新版本 v99.0.0'), findsNothing);
    await tester.pump(const Duration(minutes: 30));
    await tester.pump();
    expect(fetches, 2);
    expect(find.text('发现新版本 v99.0.0'), findsNothing);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}