import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/article_list.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_widgets.dart';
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

void main() {
  test('theme text contrast >= 4.5 in both modes', () {
    for (final t in [RssTokens.dark(), RssTokens.light()]) {
      expect(contrastRatio(t.ink, t.paper), greaterThanOrEqualTo(4.5));
      expect(contrastRatio(t.inkMuted, t.paper), greaterThanOrEqualTo(4.5));
      expect(contrastRatio(t.accentText, t.paper), greaterThanOrEqualTo(4.5));
    }
  });

  testWidgets('escape clears search before anything else', (tester) async {
    final store = await _store();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, '');
    expect(store.query, '');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('cmd+F focuses search on desktop', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final store = await _store();

    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.focusNode!.hasFocus, isTrue);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('cmd+click on reader link opens browser', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();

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
        contentHtml: const Value(
          '<p>hello <a href="https://example.com/target">world</a></p>',
        ),
        publishedAt: 1,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final rich = find.textContaining('world', findRichText: true);
    expect(rich, findsWidgets);
    final rect = tester.getRect(rich.first);
    final pos = rect.topLeft + Offset(150, rect.height / 2);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    final gesture = await tester.startGesture(
      pos,
      kind: PointerDeviceKind.mouse,
    );
    await gesture.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(fake.launched, contains('https://example.com/target'));
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('article card shows title and meta without snippet', (
    tester,
  ) async {
    final store = await _store();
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
        contentHtml: const Value('<p>hello body</p>'),
        plain: const Value('snippet body text'),
        plainLower: const Value('snippet body text'),
        publishedAt: DateTime.now().millisecondsSinceEpoch,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(
          body: ArticleListPane(
            store: store,
            queryController: TextEditingController(),
            queryFocus: FocusNode(),
            scrollController: ScrollController(),
            onOpen: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('T', findRichText: true), findsOneWidget);
    expect(find.textContaining('snippet', findRichText: true), findsNothing);
    expect(find.text('F'), findsOneWidget);
    expect(find.text('刚刚'), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('narrow home toolbar stays below status bar inset', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(top: 32, bottom: 12);
    tester.view.padding = const FakeViewPadding(top: 32, bottom: 12);
    addTearDown(tester.view.reset);
    final store = await _store();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    final menu = find.byIcon(Icons.menu);
    final button = find.ancestor(
      of: menu,
      matching: find.byType(RssIconButton),
    );
    expect(tester.getRect(button).top, greaterThanOrEqualTo(32));
    await tester.tap(menu);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('rssReader'), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });
}
