import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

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

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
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
  await store.db.insertArticlesBatch([
    ArticlesCompanion.insert(
      id: 'mf-11',
      feedId: 'f1',
      title: 'HeadlineTitle',
      link: const Value('https://example.com/original'),
      contentHtml: const Value('<p>hello body</p>'),
      publishedAt: 1,
      fetchedAt: 1,
    ),
  ]);
  await store.reloadArticles();
  await store.openArticle('mf-11');
}

void main() {
  testWidgets('plain tap on title opens original without modifier', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final rich = find.textContaining('HeadlineTitle', findRichText: true);
    final rect = tester.getRect(rich.first);
    await tester.tapAt(rect.topLeft + const Offset(10, 8));
    await tester.pump();
    expect(fake.launched, contains('https://example.com/original'));
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });
}
