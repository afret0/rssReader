import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/article_list.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_icons.dart';
import 'package:rss_reader/ui/rss_widgets.dart';
import 'package:rss_reader/ui/sidebar.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

class _FakeLauncher extends UrlLauncherPlatform {
  final launched = <String>[];
  final modes = <PreferredLaunchMode>[];
  final failModes = <PreferredLaunchMode>{};
  final throwModes = <PreferredLaunchMode>{};
  final failUrls = <String>{};

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    modes.add(options.mode);
    if (throwModes.contains(options.mode)) {
      throw PlatformException(code: 'NOT_AVAILABLE');
    }
    if (failModes.contains(options.mode) || failUrls.contains(url)) return false;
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

Future<void> _seedArticle(
  AppStore store, {
  String link = '',
  String title = 'T',
  String contentHtml = '<p>hello body</p>',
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
      title: title,
      link: Value(link),
      contentHtml: Value(contentHtml),
      publishedAt: 1,
      fetchedAt: 1,
    ),
  ]);
  await store.reloadArticles();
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

  test('link open mode defaults to app and persists', () async {
    final store = await _store();
    expect(store.linkOpenMode, LinkOpenMode.app);
    await store.setLinkOpenMode(LinkOpenMode.browser);
    store.dispose();
    final reopened = AppStore(store.db);
    await reopened.init();
    expect(reopened.linkOpenMode, LinkOpenMode.browser);
    reopened.dispose();
    await store.db.close();
  });

  test('link open modes map to launch modes per platform', () async {
    final store = await _store();
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    const url = 'https://example.com/x';
    final cases = [
      (TargetPlatform.android, LinkOpenMode.app, [
        PreferredLaunchMode.externalNonBrowserApplication,
      ]),
      (TargetPlatform.android, LinkOpenMode.browser, [
        PreferredLaunchMode.externalApplication,
      ]),
      (TargetPlatform.android, LinkOpenMode.inApp, [
        PreferredLaunchMode.inAppBrowserView,
      ]),
      (TargetPlatform.macOS, LinkOpenMode.app, [
        PreferredLaunchMode.externalApplication,
      ]),
      (TargetPlatform.macOS, LinkOpenMode.inApp, [
        PreferredLaunchMode.externalApplication,
      ]),
      (TargetPlatform.windows, LinkOpenMode.browser, [
        PreferredLaunchMode.externalApplication,
      ]),
    ];
    for (final (platform, mode, expected) in cases) {
      debugDefaultTargetPlatformOverride = platform;
      await store.setLinkOpenMode(mode);
      fake.modes.clear();
      await openRssLink(store, url);
      expect(fake.modes, expected, reason: '$platform $mode');
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await store.setLinkOpenMode(LinkOpenMode.app);
    fake.modes.clear();
    await openRssLink(store, 'mailto:a@b.c');
    expect(fake.modes, [PreferredLaunchMode.externalApplication]);
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await store.db.close();
  });

  test('android app mode falls back when no target app', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final store = await _store();
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    const url = 'https://example.com/x';
    fake.failModes.add(PreferredLaunchMode.externalNonBrowserApplication);
    await openRssLink(store, url);
    expect(fake.modes, [
      PreferredLaunchMode.externalNonBrowserApplication,
      PreferredLaunchMode.externalApplication,
    ]);
    expect(fake.launched, [url]);
    fake.modes.clear();
    fake.launched.clear();
    fake.failModes.clear();
    fake.throwModes.add(PreferredLaunchMode.externalNonBrowserApplication);
    await openRssLink(store, url);
    expect(fake.modes, [
      PreferredLaunchMode.externalNonBrowserApplication,
      PreferredLaunchMode.externalApplication,
    ]);
    expect(fake.launched, [url]);
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await store.db.close();
  });

  test('appSchemeUrl maps bilibili and douyin links to native schemes', () {
    expect(
      appSchemeUrl(Uri.parse('https://www.bilibili.com/video/BV1vJkez1Eec')),
      'bilibili://video/BV1vJkez1Eec',
    );
    expect(
      appSchemeUrl(Uri.parse('https://bilibili.com/video/av117732569777384')),
      'bilibili://video/av117732569777384',
    );
    expect(
      appSchemeUrl(Uri.parse('https://space.bilibili.com/12345')),
      'bilibili://space/12345',
    );
    expect(
      appSchemeUrl(Uri.parse('https://www.douyin.com/video/7716611802474519013')),
      'snssdk1128://aweme/detail/7716611802474519013',
    );
    expect(
      appSchemeUrl(
        Uri.parse('https://v.douyin.com/user/MS4wLjABAAAAabcdef'),
      ),
      'snssdk1128://user/profile/MS4wLjABAAAAabcdef',
    );
    expect(appSchemeUrl(Uri.parse('https://example.com/video/BV1vJkez1Eec')),
        isNull);
    expect(appSchemeUrl(Uri.parse('https://weibo.com/123/abc')), isNull);
  });

  test('android app mode opens bilibili scheme first, https fallbacks after',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final store = await _store();
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    const url = 'https://www.bilibili.com/video/BV1vJkez1Eec';
    await store.setLinkOpenMode(LinkOpenMode.app);

    await openRssLink(store, url);
    expect(fake.launched, ['bilibili://video/BV1vJkez1Eec']);
    expect(fake.modes, [PreferredLaunchMode.externalApplication]);

    fake.launched.clear();
    fake.modes.clear();
    fake.failUrls.add('bilibili://video/BV1vJkez1Eec');
    fake.failModes.add(PreferredLaunchMode.externalNonBrowserApplication);
    await openRssLink(store, url);
    expect(fake.modes, [
      PreferredLaunchMode.externalApplication,
      PreferredLaunchMode.externalNonBrowserApplication,
      PreferredLaunchMode.externalApplication,
    ]);
    expect(fake.launched, [url]);

    fake.failModes.clear();
    fake.launched.clear();
    fake.modes.clear();
    await openRssLink(store, url);
    expect(fake.modes, [
      PreferredLaunchMode.externalApplication,
      PreferredLaunchMode.externalNonBrowserApplication,
    ]);
    expect(fake.launched, [url]);

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    fake.launched.clear();
    fake.modes.clear();
    await openRssLink(store, url);
    expect(fake.launched, [url]);
    expect(fake.modes, [PreferredLaunchMode.externalApplication]);

    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await store.db.close();
  });

  testWidgets('long press on body link opens link menu', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seedArticle(
      store,
      link: 'https://example.com/article',
      contentHtml:
          '<p>hello <a href="https://example.com/target">worldlink</a></p>',
    );
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final rich = find.textContaining('worldlink', findRichText: true);
    final rect = tester.getRect(rich.first);
    await tester.longPressAt(rect.topLeft + Offset(150, rect.height / 2));
    await tester.pumpAndSettle();
    expect(find.text('打开链接'), findsOneWidget);
    await tester.tap(find.text('打开链接'));
    await tester.pumpAndSettle();
    expect(fake.launched, contains('https://example.com/target'));
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('long press on plain body keeps selection', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final store = await _store();
    await _seedArticle(store, link: 'https://example.com/article');
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final rich = find.textContaining('hello', findRichText: true);
    final rect = tester.getRect(rich.first);
    await tester.longPressAt(rect.topLeft + const Offset(10, 8));
    await tester.pumpAndSettle();
    expect(find.text('打开链接'), findsNothing);
    expect(find.text('打开原文'), findsNothing);
    final selectable = tester.state<SelectableRegionState>(
      find.byType(SelectableRegion),
    );
    expect(selectable.selectionOverlay, isNotNull);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('cmd+click on title opens original', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seedArticle(
      store,
      link: 'https://example.com/original',
      title: 'HeadlineTitle',
    );
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final rich = find.textContaining('HeadlineTitle', findRichText: true);
    final rect = tester.getRect(rich.first);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    final gesture = await tester.startGesture(
      rect.topLeft + const Offset(10, 8),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(fake.launched, contains('https://example.com/original'));
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('title hover shows hand cursor without modifier', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final store = await _store();
    await _seedArticle(
      store,
      link: 'https://example.com/original',
      title: 'HeadlineTitle',
    );
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await tester.pump();
    MouseCursor? activeCursor() =>
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);
    final title = find.textContaining('HeadlineTitle', findRichText: true);
    await gesture.moveTo(
      tester.getRect(title.first).topLeft + const Offset(10, 8),
    );
    await tester.pump();
    expect(activeCursor(), SystemMouseCursors.click);
    final body = find.textContaining('hello', findRichText: true);
    await gesture.moveTo(
      tester.getRect(body.first).topLeft + const Offset(10, 8),
    );
    await tester.pump();
    expect(activeCursor(), SystemMouseCursors.text);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('title long press opens original menu', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seedArticle(
      store,
      link: 'https://example.com/original',
      title: 'HeadlineTitle',
    );
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final rich = find.textContaining('HeadlineTitle', findRichText: true);
    final rect = tester.getRect(rich.first);
    await tester.longPressAt(rect.topLeft + const Offset(10, 8));
    await tester.pumpAndSettle();
    expect(find.text('打开原文'), findsOneWidget);
    await tester.tap(find.text('打开原文'));
    await tester.pumpAndSettle();
    expect(fake.launched, contains('https://example.com/original'));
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

  testWidgets('article list footer: no-more hint only when pages exhausted', (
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
    Future<void> seed(int count, int offset) async {
      await store.db.insertArticlesBatch([
        for (var i = offset; i < offset + count; i++)
          ArticlesCompanion.insert(
            id: 'mf-$i',
            feedId: 'f1',
            title: 'T$i',
            contentHtml: const Value('<p>body</p>'),
            publishedAt: 100000 - i,
            fetchedAt: 1,
          ),
      ]);
      await store.reloadArticles();
    }

    await seed(1, 0);
    final query = TextEditingController();
    final focus = FocusNode();
    final scroll = ScrollController();
    Future<void> pumpPane() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRssTheme(Brightness.dark),
          home: Scaffold(
            body: ArticleListPane(
              store: store,
              queryController: query,
              queryFocus: focus,
              scrollController: scroll,
              onOpen: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await pumpPane();
    expect(store.hasMore, isFalse);
    expect(find.byKey(const ValueKey('article-list-end')), findsOneWidget);
    expect(find.text('没有更多文章了'), findsOneWidget);
    expect(find.text('加载更多'), findsNothing);

    await seed(articlePageLength, 1);
    await pumpPane();
    expect(store.hasMore, isTrue);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(find.text('加载更多'), findsOneWidget);
    expect(find.byKey(const ValueKey('article-list-end')), findsNothing);

    await store.loadMore();
    await pumpPane();
    expect(store.hasMore, isFalse);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(find.text('没有更多文章了'), findsOneWidget);
    expect(find.text('加载更多'), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
    query.dispose();
    focus.dispose();
    scroll.dispose();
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

  testWidgets('wide home sidebar hides and restores via header buttons', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.text('rssReader'), findsOneWidget);
    expect(find.byIcon(Icons.menu), findsNothing);

    await tester.tap(
      find.descendant(
        of: find.byType(SidebarPane),
        matching: find.byIcon(Icons.menu_open),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('rssReader'), findsNothing);
    expect(store.sidebarHidden, isTrue);
    expect(await store.db.readSetting(AppStore.sidebarHiddenKey), 'true');

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('rssReader'), findsOneWidget);
    expect(store.sidebarHidden, isFalse);
    expect(await store.db.readSetting(AppStore.sidebarHiddenKey), 'false');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('hidden sidebar stays hidden on next launch', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(AppStore.sidebarHiddenKey, 'true');
    final store = AppStore(db);
    await store.init();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(db), checkUpdates: false),
    );
    await tester.pump();
    expect(store.sidebarHidden, isTrue);
    expect(find.text('rssReader'), findsNothing);
    expect(find.byIcon(Icons.menu), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('wide home article list hides via header button, menu restores', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byType(ArticleListPane), findsOneWidget);
    expect(find.byKey(const Key('reader-show-panes')), findsNothing);

    await tester.tap(find.byKey(const Key('article-list-hide')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.byType(ArticleListPane), findsNothing);
    expect(find.text('rssReader'), findsOneWidget);
    expect(store.listHidden, isTrue);
    expect(store.sidebarHidden, isFalse);
    expect(await store.db.readSetting(AppStore.listHiddenKey), 'true');
    expect(find.text('选择一篇文章开始阅读'), findsOneWidget);

    await tester.tap(find.byKey(const Key('reader-show-panes')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.byType(ArticleListPane), findsOneWidget);
    expect(store.listHidden, isFalse);
    expect(await store.db.readSetting(AppStore.listHiddenKey), 'false');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('reader menu restores both hidden panes at once', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seedArticle(store);
    await store.openArticle('mf-11');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(SidebarPane),
        matching: find.byIcon(Icons.menu_open),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byKey(const Key('article-list-hide')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('rssReader'), findsNothing);
    expect(find.byType(ArticleListPane), findsNothing);
    expect(find.byKey(const Key('reader-show-panes')), findsOneWidget);

    await tester.tap(find.byKey(const Key('reader-show-panes')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('rssReader'), findsOneWidget);
    expect(find.byType(ArticleListPane), findsOneWidget);
    expect(store.sidebarHidden, isFalse);
    expect(store.listHidden, isFalse);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('hidden article list stays hidden on next launch', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(AppStore.listHiddenKey, 'true');
    final store = AppStore(db);
    await store.init();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(db), checkUpdates: false),
    );
    await tester.pump();
    expect(store.listHidden, isTrue);
    expect(find.byType(ArticleListPane), findsNothing);
    expect(find.byKey(const Key('reader-show-panes')), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('narrow home has no article list collapse button', (tester) async {
    final store = await _store();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byType(ArticleListPane), findsOneWidget);
    expect(find.byKey(const Key('article-list-hide')), findsNothing);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('sidebar collapse toggle hides feeds, expands back, persists', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fa',
        url: 'https://a.example/feed',
        title: const Value('FeedA'),
        groupName: const Value('ga'),
        serverId: const Value(1),
        createAt: 1,
      ),
    );
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fb',
        url: 'https://b.example/feed',
        title: const Value('FeedB'),
        groupName: const Value('gb'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fu',
        url: 'https://u.example/feed',
        title: const Value('FeedU'),
        serverId: const Value(3),
        createAt: 1,
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.text('FeedA'), findsOneWidget);
    expect(find.text('FeedU'), findsOneWidget);
    expect(find.text('未分组'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.unfold_less));
    await tester.pump();
    expect(find.text('FeedA'), findsNothing);
    expect(find.text('FeedB'), findsNothing);
    expect(find.text('FeedU'), findsNothing);
    expect(find.text('ga'), findsOneWidget);
    expect(find.text('gb'), findsOneWidget);
    expect(find.text('未分组'), findsOneWidget);
    expect(store.sidebarGroupsCollapsed, isTrue);
    expect(
      jsonDecode(await store.db.readSetting(AppStore.collapsedGroupsKey) ?? ''),
      containsAll(<String>['ga', 'gb', '']),
    );

    await tester.tap(find.byIcon(Icons.unfold_more));
    await tester.pump();
    expect(find.text('FeedA'), findsOneWidget);
    expect(find.text('FeedB'), findsOneWidget);
    expect(find.text('FeedU'), findsOneWidget);
    expect(store.collapsedGroups, isEmpty);
    expect(
      await store.db.readSetting(AppStore.collapsedGroupsKey),
      '[]',
    );
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('tap collapsed group expands only it and selects scope', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fa',
        url: 'https://a.example/feed',
        title: const Value('FeedA'),
        groupName: const Value('ga'),
        serverId: const Value(1),
        createAt: 1,
      ),
    );
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fb',
        url: 'https://b.example/feed',
        title: const Value('FeedB'),
        groupName: const Value('gb'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.unfold_less));
    await tester.pump();
    expect(find.text('FeedA'), findsNothing);

    await tester.tap(find.text('ga'));
    await tester.pump();
    expect(find.text('FeedA'), findsOneWidget);
    expect(find.text('FeedB'), findsNothing);
    expect(store.scope.kind, ScopeKind.group);
    expect(store.scope.groupName, 'ga');
    expect(store.collapsedGroups, equals({'gb'}));
    expect(find.byIcon(Icons.unfold_less), findsOneWidget);
    expect(
      jsonDecode(await store.db.readSetting(AppStore.collapsedGroupsKey) ?? ''),
      equals(<String>['gb']),
    );
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('tap expanded group collapses it and selects scope', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fa',
        url: 'https://a.example/feed',
        title: const Value('FeedA'),
        groupName: const Value('ga'),
        serverId: const Value(1),
        createAt: 1,
      ),
    );
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fb',
        url: 'https://b.example/feed',
        title: const Value('FeedB'),
        groupName: const Value('gb'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'fu',
        url: 'https://u.example/feed',
        title: const Value('FeedU'),
        serverId: const Value(3),
        createAt: 1,
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.text('FeedA'), findsOneWidget);
    Finder sidebarText(String label) => find.descendant(
      of: find.byType(SidebarPane),
      matching: find.text(label),
    );

    await tester.tap(sidebarText('ga'));
    await tester.pump();
    expect(find.text('FeedA'), findsNothing);
    expect(find.text('FeedB'), findsOneWidget);
    expect(store.scope.kind, ScopeKind.group);
    expect(store.scope.groupName, 'ga');
    expect(store.collapsedGroups, equals({'ga'}));
    expect(
      jsonDecode(await store.db.readSetting(AppStore.collapsedGroupsKey) ?? ''),
      equals(<String>['ga']),
    );

    await tester.tap(sidebarText('ga'));
    await tester.pump();
    expect(find.text('FeedA'), findsOneWidget);
    expect(store.collapsedGroups, isEmpty);

    await tester.tap(sidebarText('未分组'));
    await tester.pump();
    expect(find.text('FeedU'), findsNothing);
    expect(store.collapsedGroups, equals({''}));
    expect(store.scope.groupName, 'ga');

    await tester.tap(sidebarText('未分组'));
    await tester.pump();
    expect(find.text('FeedU'), findsOneWidget);
    expect(store.collapsedGroups, isEmpty);
    expect(store.scope.groupName, 'ga');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('collapsed groups stay collapsed on next launch', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(
      AppStore.collapsedGroupsKey,
      jsonEncode(['ga', 'gb']),
    );
    final store = AppStore(db);
    await store.init();
    await db.insertFeed(
      FeedsCompanion.insert(
        id: 'fa',
        url: 'https://a.example/feed',
        title: const Value('FeedA'),
        groupName: const Value('ga'),
        serverId: const Value(1),
        createAt: 1,
      ),
    );
    await db.insertFeed(
      FeedsCompanion.insert(
        id: 'fb',
        url: 'https://b.example/feed',
        title: const Value('FeedB'),
        groupName: const Value('gb'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(db), checkUpdates: false),
    );
    await tester.pump();
    expect(store.collapsedGroups, equals({'ga', 'gb'}));
    expect(find.text('FeedA'), findsNothing);
    expect(find.text('FeedB'), findsNothing);
    expect(find.text('ga'), findsOneWidget);
    expect(find.byIcon(Icons.unfold_more), findsOneWidget);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  test('popup menu theme carries hand cursor', () {
    for (final b in Brightness.values) {
      final cursor =
          buildRssTheme(b).popupMenuTheme.mouseCursor! as WidgetStateMouseCursor;
      expect(cursor.resolve(<WidgetState>{}), SystemMouseCursors.click);
      expect(
        cursor.resolve(<WidgetState>{WidgetState.disabled}),
        SystemMouseCursors.basic,
      );
    }
  });

  testWidgets('sidebar rows and group headers hover with hand cursor', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'f1',
        url: 'https://f.example/feed',
        title: const Value('Feed'),
        groupName: const Value('g'),
        serverId: const Value(1),
        createAt: 1,
      ),
    );
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'f2',
        url: 'https://f.example/other',
        title: const Value('Other'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await tester.pump();
    MouseCursor? activeCursor() =>
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);
    for (final label in ['设置', '全部文章', 'Feed', 'g', '未分组']) {
      final target = find.descendant(
        of: find.byType(SidebarPane),
        matching: find.text(label),
      );
      await gesture.moveTo(tester.getCenter(target));
      await tester.pump();
      expect(activeCursor(), SystemMouseCursors.click, reason: label);
    }
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('article row and its context menu hover with hand cursor', (
    tester,
  ) async {
    final store = await _store();
    await _seedArticle(store);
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
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await tester.pump();
    final row = find.ancestor(
      of: find.text('T', findRichText: true),
      matching: find.byType(InkWell),
    );
    await gesture.moveTo(tester.getCenter(row));
    await tester.pump();
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );
    await tester.tapAt(tester.getCenter(row), buttons: kSecondaryButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.moveTo(tester.getCenter(find.text('标为已读')));
    await tester.pump();
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('starred row below unread scopes list; toolbar star toggles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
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
        title: 'StarredTitle',
        publishedAt: 2,
        fetchedAt: 1,
        starred: const Value(true),
        starredAt: const Value(123),
      ),
      ArticlesCompanion.insert(
        id: 'mf-12',
        feedId: 'f1',
        title: 'PlainTitle',
        publishedAt: 1,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    final unreadRow = find.text('未读');
    final starredRow = find.text('收藏');
    expect(starredRow, findsOneWidget);
    expect(
      tester.getCenter(starredRow).dy,
      greaterThan(tester.getCenter(unreadRow).dy),
    );
    await tester.pump();
    expect(store.starredCount, 1);
    expect(find.text('1'), findsOneWidget);

    await tester.tap(starredRow);
    await tester.pump();
    expect(store.scope.kind, ScopeKind.starred);
    expect(find.text('StarredTitle', findRichText: true), findsOneWidget);
    expect(find.text('PlainTitle', findRichText: true), findsNothing);

    await tester.tap(find.text('StarredTitle', findRichText: true));
    await tester.pump();
    final reader = find.byType(ReaderPane);
    final starFilled = find.descendant(
      of: reader,
      matching: find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.starFilled),
    );
    expect(starFilled, findsOneWidget);
    final readToggle = find.descendant(
      of: reader,
      matching: find.byKey(const Key('reader-toggle-read')),
    );
    final copyLink = find.descendant(
      of: reader,
      matching: find.byKey(const Key('reader-copy-link')),
    );
    expect(
      find.descendant(of: reader, matching: find.byIcon(Icons.open_in_new)),
      findsNothing,
    );
    expect(
      tester.getCenter(starFilled).dx,
      greaterThan(tester.getCenter(readToggle).dx),
    );
    expect(
      tester.getCenter(readToggle).dx,
      greaterThan(tester.getCenter(copyLink).dx),
    );

    await tester.tap(starFilled);
    await tester.pump();
    await tester.pump();
    expect((await store.db.articleById('mf-11'))!.starred, false);
    expect(store.items, isEmpty);
    expect(
      find.descendant(
        of: reader,
        matching: find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.star),
      ),
      findsOneWidget,
    );
    final starOps = (await store.db.pendingReadOps())
        .where((o) => o.kind == 'star')
        .toList();
    expect(starOps.single.id, 11);
    expect(starOps.single.status, 'unstar');
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('history scope: sidebar entry lists opened articles, no done_all',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seedArticle(store, title: '看过的文章');
    await store.openArticle('mf-11', markRead: false);
    await store.setScope(ViewScope.all);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byIcon(Icons.done_all), findsOneWidget);
    await tester.tap(find.text('浏览记录').first);
    await tester.pump();
    expect(store.scope.kind, ScopeKind.history);
    expect(store.items.single.article.id, 'mf-11');
    expect(find.text('看过的文章'), findsWidgets);
    expect(find.byIcon(Icons.done_all), findsNothing);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('orphan history row opens original link in launcher',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final fake = _FakeLauncher();
    UrlLauncherPlatform.instance = fake;
    final store = await _store();
    await _seedArticle(store, title: '已删源文章', link: 'https://e.com/gone');
    await store.openArticle('mf-11', markRead: false);
    await store.db.deleteFeed('f1');
    await store.setScope(ViewScope.history);
    expect(store.historyOrphans, {'mf-11'});
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.text('已删源文章').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(fake.launched, contains('https://e.com/gone'));
    expect(store.selectedArticleId, isNull);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  Future<void> systemBack(WidgetTester tester) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      'flutter/navigation',
      const JSONMessageCodec().encodeMessage(<String, dynamic>{
        'method': 'popRoute',
      }),
      (ByteData? _) {},
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
  }

  testWidgets('reader toolbar copies the article link and toggles read state', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seedArticle(store, link: 'https://example.com/post/1');
    final copied = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await store.openArticle('mf-11');
    await tester.pump();

    final reader = find.byType(ReaderPane);
    await tester.tap(
      find.descendant(
        of: reader,
        matching: find.byKey(const Key('reader-copy-link')),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(copied, ['https://example.com/post/1']);
    expect(find.text('已复制'), findsOneWidget);

    expect(
      tester.getSize(
        find.descendant(
          of: reader,
          matching: find.byKey(const Key('reader-copy-link')),
        ),
      ),
      const Size(48, 48),
    );
    expect(
      find.descendant(
        of: reader,
        matching: find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.circleCheck),
      ),
      findsNothing,
    );
    await tester.tap(
      find.descendant(
        of: reader,
        matching: find.byKey(const Key('reader-toggle-read')),
      ),
    );
    await tester.pump();
    expect((await store.db.articleById('mf-11'))!.isRead, false);
    expect(
      find.descendant(
        of: reader,
        matching: find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.circleCheck),
      ),
      findsOneWidget,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('system back walks scope history then exits app', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seedArticle(store);
    final exits = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') exits.add(call);
      return null;
    });
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    Future<void> tapDrawerRow(String label) async {
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find
            .descendant(of: find.byType(Drawer), matching: find.text(label))
            .last,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tapDrawerRow('F');
    expect(store.scope.kind, ScopeKind.feed);
    await tapDrawerRow('未读');
    expect(store.scope, ViewScope.unread);

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await systemBack(tester);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.byType(Drawer), findsNothing);
    expect(store.scope, ViewScope.unread);
    expect(exits, isEmpty);

    await systemBack(tester);
    expect(store.scope.kind, ScopeKind.feed);
    expect(exits, isEmpty);
    await systemBack(tester);
    expect(store.scope, ViewScope.all);
    expect(exits, isEmpty);
    await systemBack(tester);
    expect(exits, hasLength(1));

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('reader feed chip jump returns to previous list on back', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seedArticle(store);
    final exits = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') exits.add(call);
      return null;
    });
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.text('T').first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('reader-feed-chip')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(store.scope.kind, ScopeKind.feed);
    expect(store.scope.feedId, 'f1');

    await systemBack(tester);
    expect(store.scope, ViewScope.all);
    expect(exits, isEmpty);
    await systemBack(tester);
    expect(exits, hasLength(1));

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  Future<void> seedReturnList(AppStore store, {bool tailUnread = true}) async {
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'f1',
        url: 'https://f.example/feed',
        title: const Value('F'),
        createAt: 1,
      ),
    );
    await store.db.insertArticlesBatch([
      for (var i = 1; i <= 40; i++)
        ArticlesCompanion.insert(
          id: 'mf-$i',
          feedId: 'f1',
          title: 'A$i',
          contentHtml: const Value('<p>body</p>'),
          publishedAt: 1000 + i,
          fetchedAt: 1,
          isRead: Value(i >= 2 && (i <= 30 || !tailUnread)),
        ),
    ]);
    await store.reloadArticles();
  }

  testWidgets('returning from vertical reader reveals and selects next unread', (
    tester,
  ) async {
    final store = await _store();
    await seedReturnList(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.textContaining('A31', findRichText: true), findsNothing);
    await tester.tap(find.textContaining('A1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');

    await tester.tap(find.byIcon(Icons.arrow_back).hitTestable().first);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-31');
    final target = find.textContaining('A31', findRichText: true).first;
    expect(target, findsOneWidget);
    final rect = tester.getRect(target);
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(600));

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('returning with no later unread keeps list position', (
    tester,
  ) async {
    final store = await _store();
    await seedReturnList(store, tailUnread: false);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    final listFinder = find.descendant(
      of: find.byType(ArticleListPane),
      matching: find.byType(ListView),
    );
    final controller = tester.widget<ListView>(listFinder).controller!;
    expect(controller.position.pixels, 0);
    await tester.tap(find.textContaining('A1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');

    await tester.tap(find.byIcon(Icons.arrow_back).hitTestable().first);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');
    expect(controller.position.pixels, 0);
    expect(
      find.textContaining('A2', findRichText: true).hitTestable(),
      findsOneWidget,
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });
}
