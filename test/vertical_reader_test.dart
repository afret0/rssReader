import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/article_list.dart';
import 'package:rss_reader/ui/floating_pager.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_icons.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';
import 'package:rss_reader/ui/vertical_reader.dart';
import 'package:rss_reader/ui/video_viewer.dart';

import 'fake_miniflux_server.dart';

Future<(AppDb, FakeMinifluxServer, AppStore)> _serverStore() async {
  final db = AppDb(NativeDatabase.memory());
  final server = FakeMinifluxServer();
  final store = AppStore(db, httpClient: MockClient(server.handle));
  await store.init();
  store.minifluxBaseUrl = 'http://fake';
  store.minifluxUsername = 'u';
  store.minifluxPassword = 'p';
  return (db, server, store);
}

Future<AppStore> _store() async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  return store;
}

Future<void> _seed(
  AppStore store, {
  int longFirst = 0,
  int longSecond = 0,
  String firstSuffix = '',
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
    for (var i = 1; i <= 3; i++)
      ArticlesCompanion.insert(
        id: 'mf-$i',
        feedId: 'f1',
        title: 'T$i',
        contentHtml: Value(
          ((i == 1 && longFirst > 0) || (i == 2 && longSecond > 0)
                  ? List.generate(
                      i == 1 ? longFirst : longSecond,
                      (p) => '<p>paragraph $p of the long article body</p>',
                    ).join()
                  : '<p>body $i</p>') +
              (i == 1 ? firstSuffix : ''),
        ),
        publishedAt: 1000 + i,
        fetchedAt: 1,
      ),
  ]);
  await store.reloadArticles();
}

Future<void> _settleEndBlank(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 20));
  await tester.pump(const Duration(milliseconds: 20));
}

Future<void> _innerToBottom(WidgetTester tester, String id) async {
  final scroll = find.descendant(
    of: find.byKey(ValueKey(id)),
    matching: find.byType(SingleChildScrollView),
  );
  final controller = tester.widget<SingleChildScrollView>(scroll).controller!;
  controller.jumpTo(controller.position.maxScrollExtent);
  await tester.pump();
}

Future<void> _landFlip(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 320));
  await tester.pump();
  await tester.pump();
}

Future<void> _openPager(WidgetTester tester, AppStore store) async {
  await tester.pumpWidget(
    RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
  );
  await tester.pump();
  await tester.tap(find.textContaining('T1', findRichText: true).first);
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

void main() {
  testWidgets('narrow tap opens vertical pager, swipe and buttons flip pages', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);
    expect(store.selectedArticleId, 'mf-1');

    await tester.drag(find.byType(PageView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    expect((await store.db.articleById('mf-2'))!.isRead, isTrue);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-3');

    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    await tester.tap(find.byIcon(Icons.arrow_back).hitTestable().first);
    await tester.pumpAndSettle();
    expect(find.byType(VerticalReaderPage), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('hard fling snaps one page at uniform speed', (tester) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    await tester.fling(find.byType(PageView), const Offset(0, -100), 20000);
    var maxStep = 0.0;
    var minStep = double.infinity;
    var prev = page.position.pixels;
    var settledAt = -1;
    for (var i = 0; i < 400; i++) {
      await tester.pump(const Duration(milliseconds: 8));
      final now = page.position.pixels;
      final step = (now - prev).abs();
      if (now < 599.5 && step > 0.5) {
        if (step > maxStep) maxStep = step;
        if (step < minStep) minStep = step;
      }
      if (settledAt < 0 && (now - 600).abs() < 0.5) settledAt = i * 8;
      prev = now;
    }
    expect(store.selectedArticleId, 'mf-2');
    expect(maxStep, lessThan(20));
    expect(maxStep - minStep, lessThan(2));
    expect(settledAt, greaterThanOrEqualTo(200));
    expect(settledAt, lessThanOrEqualTo(300));
    await tester.pump(const Duration(milliseconds: 60));
    expect(page.position.pixels, 600);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('gentle overscroll springs back, deliberate drag flips', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    await tester.drag(
      find.byType(PageView),
      const Offset(0, -40),
      touchSlopY: 0,
      warnIfMissed: false,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(page.position.pixels, 0);
    expect(store.selectedArticleId, 'mf-1');

    await _innerToBottom(tester, 'mf-1');
    await tester.drag(
      find.byType(PageView),
      const Offset(0, -200),
      touchSlopY: 0,
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('small drag past a twelfth of viewport flips', (tester) async {
    final store = await _store();
    await _seed(store);
    await _openPager(tester, store);

    await tester.drag(
      find.byType(PageView),
      const Offset(0, -400),
      touchSlopY: 0,
      warnIfMissed: false,
    );
    await tester.pump();
    await tester.drag(
      find.byType(PageView),
      const Offset(0, -120),
      touchSlopY: 0,
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('protection window follows finger but springs back', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    await _innerToBottom(tester, 'mf-1');
    await tester.fling(find.byType(PageView), const Offset(0, -300), 3000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));
    expect(store.selectedArticleId, 'mf-2');
    await _innerToBottom(tester, 'mf-2');

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(0, -300));
    await tester.pump();
    expect(page.position.pixels, greaterThan(600));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(store.selectedArticleId, 'mf-2');
    expect(page.position.pixels, 600);

    await tester.pump(const Duration(milliseconds: 600));
    await tester.fling(find.byType(PageView), const Offset(0, -300), 3000);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-3');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('read flip keeps body widget instances cached', (tester) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final bodyFinder = find.text('body 1', findRichText: true);
    final before = tester.widget<RichText>(bodyFinder);
    await store.markRead('mf-1');
    await tester.pump();
    expect((await store.db.articleById('mf-1'))!.isRead, isTrue);
    expect(identical(tester.widget<RichText>(bodyFinder), before), isTrue);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('landing alone keeps unread, scrolling past title marks read', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longSecond: 80);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    await tester.drag(find.byType(PageView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    expect((await store.db.articleById('mf-2'))!.isRead, isFalse);
    expect((await store.db.articleById('mf-3'))!.isRead, isFalse);

    await tester.drag(find.byType(PageView), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    expect((await store.db.articleById('mf-2'))!.isRead, isTrue);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('neighbor pages prebuilt to keep swipe smooth', (tester) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(
      find.text('body 2', findRichText: true, skipOffstage: false),
      findsOneWidget,
    );
    expect(
      find.text('body 3', findRichText: true, skipOffstage: false),
      findsNothing,
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('long article scrolls inside page before flipping', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    expect(inner().position.maxScrollExtent, greaterThan(0));

    await tester.drag(find.byType(PageView), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-1');
    expect((await store.db.articleById('mf-1'))!.isRead, isTrue);

    var flipped = false;
    for (var i = 0; i < 20 && !flipped; i++) {
      await tester.drag(find.byType(PageView), const Offset(0, -500));
      await tester.pumpAndSettle();
      flipped = store.selectedArticleId == 'mf-2';
    }
    expect(flipped, isTrue);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('inner fling inertia is damped to half velocity', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 300);
    await _openPager(tester, store);
    await tester.pumpAndSettle();

    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    final position = inner().position;
    expect(position.maxScrollExtent, greaterThan(3000));

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    for (var i = 1; i <= 60; i++) {
      await gesture.moveBy(
        const Offset(0, -3),
        timeStamp: Duration(milliseconds: i),
      );
    }
    await gesture.up();
    await tester.pump();
    final start = position.pixels;
    expect(start, greaterThan(140));
    await tester.pump(const Duration(milliseconds: 16));
    final firstStep = position.pixels - start;
    expect(firstStep, greaterThan(12));
    expect(firstStep, lessThan(34));

    await tester.pumpAndSettle();
    final glide = position.pixels - start;
    expect(glide, greaterThan(80));
    expect(glide, lessThan(520));
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('vertical wheel burst tail at bottom does not flip', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    Future<void> wheel(double dy) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(find.byType(PageView)),
          scrollDelta: Offset(0, dy),
        ),
      );
      await tester.pump();
    }

    await tester.pumpAndSettle();
    final max = inner().position.maxScrollExtent;
    expect(max, greaterThan(0));

    await wheel(120);
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-1');

    inner().jumpTo(max - 50);
    await tester.pump();
    await wheel(120);
    expect(inner().position.pixels, max);
    expect(store.selectedArticleId, 'mf-1');

    await wheel(120);
    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');

    await tester.pump(const Duration(milliseconds: 350));
    await wheel(120);
    await wheel(120);
    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');
    await wheel(120);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');
    await _innerToBottom(tester, 'mf-2');

    await wheel(120);
    expect(store.selectedArticleId, 'mf-2');

    await tester.binding.delayed(const Duration(milliseconds: 600));
    await wheel(120);
    await wheel(120);
    await wheel(120);
    expect(store.selectedArticleId, 'mf-2');
    await wheel(120);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-3');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('flick arriving at bottom does not carry velocity into flip', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    await tester.pumpAndSettle();
    final max = inner().position.maxScrollExtent;
    inner().jumpTo(max - 150);
    await tester.pump();

    await tester.fling(find.byType(PageView), const Offset(0, -200), 3000);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');
    expect(inner().position.pixels, max);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('fresh flick at bottom flips only above velocity threshold', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    await tester.pumpAndSettle();
    inner().jumpTo(inner().position.maxScrollExtent);
    await tester.pump();

    Future<void> flick({required int stepMs}) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PageView)),
      );
      for (var i = 1; i <= 10; i++) {
        await gesture.moveBy(
          const Offset(0, -4),
          timeStamp: Duration(milliseconds: i * stepMs),
        );
      }
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await flick(stepMs: 10);
    expect(store.selectedArticleId, 'mf-1');

    await flick(stepMs: 4);
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('reversing a page drag hands back to article scroll', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    await tester.pumpAndSettle();
    final max = inner().position.maxScrollExtent;
    inner().jumpTo(max);
    await tester.pump();

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(0, -250));
    await gesture.moveBy(const Offset(0, -10));
    await tester.pump();
    expect(page.position.pixels, greaterThan(0));
    await gesture.moveBy(const Offset(0, 300));
    await gesture.moveBy(const Offset(0, 10));
    await tester.pump();
    expect(page.position.pixels, 0);
    expect(inner().position.pixels, lessThan(max));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('vertical reader shows left-aligned end marker', (tester) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('reader-end-marker')), findsNothing);
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    final marker = find.byKey(const ValueKey('reader-end-marker'));
    expect(marker, findsOneWidget);
    final paneRect = tester.getRect(find.byType(ReaderPane).first);
    final lineRect = tester.getRect(
      find.descendant(of: marker, matching: find.byType(Container)),
    );
    expect(lineRect.left, greaterThan(paneRect.left));
    expect(lineRect.left, lessThan(paneRect.center.dx));
    expect(lineRect.width, lessThan(paneRect.width / 2));

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('no-more hint shows on the last page only', (tester) async {
    final store = await _store();
    await _seed(store);
    await _openPager(tester, store);
    await tester.pumpAndSettle();
    expect(find.text('没有更多文章了'), findsNothing);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    expect(find.text('没有更多文章了'), findsNothing);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-3');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('mf-3')),
        matching: find.byKey(const ValueKey('reader-end-of-list')),
      ),
      findsOneWidget,
    );
    expect(find.text('没有更多文章了'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('concurrent list paging never latches the reader end', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    store.hasMore = true;
    store.loadingPage = true;
    await _openPager(tester, store);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-3');
    expect(find.text('没有更多文章了'), findsNothing);

    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-4',
        feedId: 'f1',
        title: 'T4',
        contentHtml: const Value('<p>body 4</p>'),
        publishedAt: 1004,
        fetchedAt: 1,
      ),
    ]);
    store.loadingPage = false;
    await store.loadMore();
    await tester.pumpAndSettle();
    expect(store.hasMore, isFalse);
    expect(find.text('没有更多文章了'), findsNothing);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-4');
    expect(find.text('没有更多文章了'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('new pages after the reader reached its end unlock the end', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await _openPager(tester, store);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-3');
    expect(find.text('没有更多文章了'), findsOneWidget);

    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-4',
        feedId: 'f1',
        title: 'T4',
        contentHtml: const Value('<p>body 4</p>'),
        publishedAt: 1004,
        fetchedAt: 1,
      ),
    ]);
    store.hasMore = true;
    await store.loadMore();
    await tester.pumpAndSettle();
    expect(find.text('没有更多文章了'), findsNothing);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-4');
    expect(find.text('没有更多文章了'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('medium article marks read at bottom shorter than title', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store, longSecond: 9);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.drag(find.byType(PageView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    final pane = find.byKey(const ValueKey('mf-2'));
    final scrollView = find.descendant(
      of: pane,
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView).controller!;
    final max = inner().position.maxScrollExtent;
    final titleHeight = tester
        .getSize(
          find.descendant(
            of: pane,
            matching: find.textContaining('T2', findRichText: true),
          ),
        )
        .height;
    final spacer = tester.getSize(
      find.descendant(
        of: pane,
        matching: find.byKey(const ValueKey('reader-center-spacer')),
      ),
    ).height;
    final base = max - spacer;
    expect(base, greaterThan(0), reason: 'base=$base title=$titleHeight');
    expect(base, lessThan(titleHeight), reason: 'base=$base title=$titleHeight');
    expect((await store.db.articleById('mf-2'))!.isRead, isFalse);

    inner().jumpTo(max);
    await tester.pumpAndSettle();
    expect((await store.db.articleById('mf-2'))!.isRead, isTrue);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('fitting vertical article gets a third-viewport nudge blank', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await _openPager(tester, store);
    await tester.pumpAndSettle();

    final pane = find.byKey(const ValueKey('mf-1'));
    final scrollView = find.descendant(
      of: pane,
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView).controller!;
    final spacer = find.descendant(
      of: pane,
      matching: find.byKey(const ValueKey('reader-center-spacer')),
    );
    expect(spacer, findsOneWidget);
    expect(
      inner().position.maxScrollExtent,
      closeTo(
        inner().position.viewportDimension * ReaderPane.endSwipeShortFraction,
        1,
      ),
    );
    expect((await store.db.articleById('mf-1'))!.isRead, isTrue);
    await tester.drag(find.byType(PageView), const Offset(0, -40), touchSlopY: 0);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');
    expect(inner().position.pixels, greaterThan(0));

    inner().jumpTo(inner().position.maxScrollExtent);
    await tester.pump();
    await tester.drag(find.byType(PageView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('text ending uses long-overflow blank, fitting gets nudge room', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 40);
    await _openPager(tester, store);
    await tester.pumpAndSettle();

    final pane = find.byKey(const ValueKey('mf-1'));
    final scrollView = find.descendant(
      of: pane,
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView).controller!;
    final spacerFinder = find.descendant(
      of: pane,
      matching: find.byKey(const ValueKey('reader-center-spacer')),
    );
    expect(spacerFinder, findsOneWidget);
    final viewport = tester.getRect(scrollView);
    expect(
      tester.getSize(spacerFinder).height,
      closeTo(viewport.height * ReaderPane.endSwipeLongFraction, 1),
    );

    inner().jumpTo(inner().position.maxScrollExtent);
    await tester.pump();
    final markerLine = tester.getRect(
      find.descendant(
        of: find.descendant(
          of: pane,
          matching: find.byKey(const ValueKey('reader-end-marker')),
        ),
        matching: find.byType(Container),
      ),
    );
    expect(
      markerLine.bottom,
      closeTo(
        viewport.bottom -
            RssSpacing.xxl -
            viewport.height * ReaderPane.endSwipeLongFraction,
        1,
      ),
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();

    await tester.pumpWidget(const SizedBox());
    final shortStore = await _store();
    await _seed(shortStore);
    await _openPager(tester, shortStore);
    await tester.pumpAndSettle();
    final shortPane = find.byKey(const ValueKey('mf-1'));
    final shortScroll = find.descendant(
      of: shortPane,
      matching: find.byType(SingleChildScrollView),
    );
    final shortSpacer = find.descendant(
      of: shortPane,
      matching: find.byKey(const ValueKey('reader-center-spacer')),
    );
    expect(shortSpacer, findsOneWidget);
    final shortInner = tester
        .widget<SingleChildScrollView>(shortScroll)
        .controller!;
    expect(
      shortInner.position.maxScrollExtent,
      closeTo(
        shortInner.position.viewportDimension *
            ReaderPane.endSwipeShortFraction,
        1,
      ),
    );

    shortStore.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await shortStore.db.close();
  });

  testWidgets('video ending uses long-overflow blank, fresh swipe flips', (
    tester,
  ) async {
    final store = await _store();
    await _seed(
      store,
      longFirst: 30,
      firstSuffix:
          '<p>视频地址：</p>'
          '<a href="https://www.bilibili.com/video/BV1xx411c7mD">视频</a>',
    );
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    final pane = find.byKey(const ValueKey('mf-1'));
    final scrollView = find.descendant(
      of: pane,
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView).controller!;
    final spacerFinder = find.descendant(
      of: pane,
      matching: find.byKey(const ValueKey('reader-center-spacer')),
    );
    expect(spacerFinder, findsOneWidget);
    final viewport = tester.getRect(scrollView);
    expect(
      tester.getSize(spacerFinder).height,
      closeTo(viewport.height * ReaderPane.endSwipeLongFraction, 1),
    );

    final max = inner().position.maxScrollExtent;
    expect(max, greaterThan(0));
    inner().jumpTo(max);
    await tester.pump();
    final markerLine = tester.getRect(
      find.descendant(
        of: find.descendant(
          of: pane,
          matching: find.byKey(const ValueKey('reader-end-marker')),
        ),
        matching: find.byType(Container),
      ),
    );
    expect(
      markerLine.bottom,
      closeTo(
        viewport.bottom -
            RssSpacing.xxl -
            viewport.height * ReaderPane.endSwipeLongFraction,
        1,
      ),
    );
    final video = tester.getRect(
      find.descendant(of: pane, matching: find.byType(VideoBlock)),
    );
    expect(video.bottom, lessThanOrEqualTo(markerLine.top));
    expect(store.selectedArticleId, 'mf-1');

    await tester.drag(find.byType(PageView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('wide floating pager flips selection and persists drag', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byType(FloatingPager), findsOneWidget);
    expect(find.byIcon(Icons.drag_indicator), findsNothing);
    final up = tester.getCenter(find.byIcon(Icons.keyboard_arrow_up));
    final down = tester.getCenter(find.byIcon(Icons.keyboard_arrow_down));
    expect(up.dy, lessThan(down.dy));
    expect((up.dx - down.dx).abs(), lessThan(1));
    final grip = up + const Offset(0, -30);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(grip);
    await tester.pump();
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.grab,
    );
    await mouse.moveTo(down);
    await tester.pump();
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    IconButton button(IconData icon) => tester.widget<IconButton>(
      find.descendant(
        of: find.byType(FloatingPager),
        matching: find.ancestor(
          of: find.byIcon(icon),
          matching: find.byType(IconButton),
        ),
      ),
    );
    expect(button(Icons.keyboard_arrow_up).onPressed, isNull);

    final downButton = find.descendant(
      of: find.byType(FloatingPager),
      matching: find.ancestor(
        of: find.byIcon(Icons.keyboard_arrow_down),
        matching: find.byType(IconButton),
      ),
    );
    expect(tester.getSize(downButton), const Size(56, 56));
    expect(
      tester
          .widget<Icon>(
            find.descendant(
              of: find.byType(FloatingPager),
              matching: find.byIcon(Icons.keyboard_arrow_down),
            ),
          )
          .size,
      28,
    );

    await tester.dragFrom(grip, const Offset(-120, -80));
    await tester.pumpAndSettle();
    expect(store.readerPagerX, lessThan(1));
    expect(store.readerPagerY, lessThan(1));
    final saved = await store.db.readSetting(AppStore.readerPagerKey);
    expect(saved, '${store.readerPagerX},${store.readerPagerY}');

    final store2 = AppStore(store.db);
    await store2.init();
    expect(store2.readerPagerX, store.readerPagerX);
    expect(store2.readerPagerY, store.readerPagerY);
    store2.dispose();

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop arrow keys scroll content first then flip', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store, longFirst: 80);
    await store.openArticle('mf-1');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find.descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          ),
        )
        .controller!;

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-1');

    var flipped = false;
    for (var i = 0; i < 20 && !flipped; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      flipped = store.selectedArticleId == 'mf-2';
    }
    expect(flipped, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    await tester.tap(
      find.descendant(
        of: find.byType(ArticleListPane),
        matching: find.byType(TextField),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop wheel scrolls first, flips only after reaching edge', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store, longFirst: 80);
    await store.openArticle('mf-1');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find.descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          ),
        )
        .controller!;
    Future<void> wheel(double dy) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(find.byType(ReaderPane)),
          scrollDelta: Offset(0, dy),
        ),
      );
      await tester.pump();
    }

    await _settleEndBlank(tester);
    final max = inner().position.maxScrollExtent;
    expect(max, greaterThan(0));

    await wheel(120);
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-1');

    inner().jumpTo(max - 50);
    await tester.pump();
    await wheel(120);
    expect(inner().position.pixels, max);
    expect(store.selectedArticleId, 'mf-1');

    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');

    await tester.pump(const Duration(milliseconds: 350));
    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');
    await wheel(120);
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-2');

    await wheel(120);
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');

    await tester.pump(const Duration(milliseconds: 600));
    await wheel(120);
    expect(store.selectedArticleId, 'mf-2');
    await wheel(120);
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-3');

    await tester.pump(const Duration(milliseconds: 600));
    await wheel(120);
    await tester.pump();
    expect(store.selectedArticleId, 'mf-3');

    await wheel(-120);
    await tester.pump();
    expect(store.selectedArticleId, 'mf-3');

    await tester.pump(const Duration(milliseconds: 600));
    await wheel(-120);
    expect(store.selectedArticleId, 'mf-3');
    await wheel(-120);
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-2');

    await wheel(-120);
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');

    await tester.pump(const Duration(milliseconds: 600));
    await wheel(-120);
    expect(store.selectedArticleId, 'mf-2');
    await wheel(-120);
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-1');

    await tester.pump(const Duration(milliseconds: 600));
    await wheel(-120);
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    expect(inner().position.pixels, 0);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop wheel flips after idle without frames', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store, longFirst: 80);
    await store.openArticle('mf-1');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find.descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          ),
        )
        .controller!;
    Future<void> wheel(double dy) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(find.byType(ReaderPane)),
          scrollDelta: Offset(0, dy),
        ),
      );
      await tester.pump();
    }

    await _settleEndBlank(tester);
    inner().jumpTo(inner().position.maxScrollExtent);
    await tester.pump();

    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');
    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-2');

    await wheel(120);
    expect(store.selectedArticleId, 'mf-2');

    await tester.binding.delayed(const Duration(milliseconds: 600));
    await wheel(120);
    expect(store.selectedArticleId, 'mf-2');
    await wheel(120);
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-3');

    await tester.binding.delayed(const Duration(milliseconds: 600));
    await wheel(-120);
    expect(store.selectedArticleId, 'mf-3');
    await wheel(-120);
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop trackpad needs fresh gesture after edge to flip', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store, longFirst: 80);
    await store.openArticle('mf-1');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find.descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          ),
        )
        .controller!;
    final center = tester.getCenter(find.byType(ReaderPane));
    await _settleEndBlank(tester);
    final max = inner().position.maxScrollExtent;
    expect(max, greaterThan(0));
    inner().jumpTo(max - 30);
    await tester.pump();

    var gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -120));
    await tester.pump();
    expect(inner().position.pixels, max);
    expect(store.selectedArticleId, 'mf-1');
    await gesture.panZoomEnd();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -60));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    await gesture.panZoomEnd();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-2');

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -60));
    await gesture.panZoomEnd();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');

    await tester.pump(const Duration(milliseconds: 600));
    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -60));
    await gesture.panZoomEnd();
    await tester.pump();
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-3');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop trackpad bouncing physics flips after fresh gesture', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store, longFirst: 80);
    await store.openArticle('mf-1');
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();

    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find.descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          ),
        )
        .controller!;
    final center = tester.getCenter(find.byType(ReaderPane));
    await _settleEndBlank(tester);
    final max = inner().position.maxScrollExtent;
    expect(max, greaterThan(0));
    inner().jumpTo(max - 30);
    await tester.pump();

    var gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -200));
    await tester.pump();
    expect(inner().position.pixels, greaterThan(max));
    expect(store.selectedArticleId, 'mf-1');
    await gesture.panZoomEnd();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');
    expect(inner().position.pixels, max);

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -60));
    await tester.pump();
    await gesture.panZoomEnd();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    await _landFlip(tester);
    expect(store.selectedArticleId, 'mf-2');

    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('vertical pager pill is stacked top-to-bottom', (tester) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);
    expect(find.byIcon(Icons.drag_indicator), findsNothing);
    final up = tester.getCenter(find.byIcon(Icons.keyboard_arrow_up));
    final down = tester.getCenter(find.byIcon(Icons.keyboard_arrow_down));
    expect(up.dy, lessThan(down.dy));
    expect((up.dx - down.dx).abs(), lessThan(1));

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('pager switch hides desktop and vertical pagers, persists', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store);
    expect(store.pagerEnabled, isTrue);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byType(FloatingPager), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: SettingsPage(store: store, prefs: DbUpdatePrefs(store.db)),
      ),
    );
    await tester.pump();
    final toggle = find.widgetWithText(SwitchListTile, '悬浮翻页按钮');
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    expect(store.pagerEnabled, isFalse);
    expect(await store.db.readSetting(AppStore.pagerEnabledKey), 'false');

    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    expect(find.byType(FloatingPager), findsNothing);

    tester.view.physicalSize = const Size(400, 800);
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);
    expect(find.byType(FloatingPager), findsNothing);

    final store2 = AppStore(store.db);
    await store2.init();
    expect(store2.pagerEnabled, isFalse);
    store2.dispose();

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('narrow header feed chip pops back to that feed list', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'f2',
        url: 'https://g.example/feed',
        title: const Value('G'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-9',
        feedId: 'f2',
        title: 'G1',
        contentHtml: const Value('<p>g body</p>'),
        publishedAt: 2000,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('G1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);
    expect(store.scope, ViewScope.all);

    await tester.tap(find.byKey(const ValueKey('reader-feed-chip')));
    await tester.pumpAndSettle();
    expect(find.byType(VerticalReaderPage), findsNothing);
    expect(store.scope, const ViewScope(ScopeKind.feed, feedId: 'f2'));
    expect(store.items, isNotEmpty);
    expect(store.items.every((e) => e.feed.id == 'f2'), isTrue);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('wide header feed chip switches list and hovers hand', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store();
    await _seed(store);
    await store.db.insertFeed(
      FeedsCompanion.insert(
        id: 'f2',
        url: 'https://g.example/feed',
        title: const Value('G'),
        serverId: const Value(2),
        createAt: 1,
      ),
    );
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-9',
        feedId: 'f2',
        title: 'G1',
        contentHtml: const Value('<p>g body</p>'),
        publishedAt: 2000,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('G1', findRichText: true).first);
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-9');
    expect(find.byType(VerticalReaderPage), findsNothing);

    final chip = find.byKey(const ValueKey('reader-feed-chip'));
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await tester.pump();
    await gesture.moveTo(tester.getCenter(chip));
    await tester.pump();
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );

    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(store.scope, const ViewScope(ScopeKind.feed, feedId: 'f2'));
    expect(store.items.every((e) => e.feed.id == 'f2'), isTrue);
    expect(find.text('选择一篇文章开始阅读'), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('deleting a feed drops its pages from the open vertical reader', (
    tester,
  ) async {
    final (db, server, store) = await _serverStore();
    final fa = server.addFeed(url: 'https://a.example/feed', title: 'A');
    final fb = server.addFeed(url: 'https://b.example/feed', title: 'B');
    final a1 = server.addEntry(feedId: fa, title: 'A1', publishedAtMs: 3000);
    final a2 = server.addEntry(feedId: fa, title: 'A2', publishedAtMs: 2000);
    final b1 = server.addEntry(feedId: fb, title: 'B1', publishedAtMs: 1000);
    await store.refreshAll(manual: true);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('A1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);

    await store.removeFeed('mf-$fa');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    final pages = find.byType(PageView);
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$a1')),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$a2')),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$b1')),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    expect(store.selectedArticleId, 'mf-$b1');
    expect(find.byType(VerticalReaderPage), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('deleting the last feed closes the vertical reader', (
    tester,
  ) async {
    final (db, server, store) = await _serverStore();
    final fa = server.addFeed(url: 'https://a.example/feed', title: 'A');
    server.addEntry(feedId: fa, title: 'A1', publishedAtMs: 3000);
    await store.refreshAll(manual: true);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('A1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);

    await store.removeFeed('mf-$fa');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(VerticalReaderPage), findsNothing);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('pruning earlier pages keeps the surviving current page', (
    tester,
  ) async {
    final (db, server, store) = await _serverStore();
    final fa = server.addFeed(url: 'https://a.example/feed', title: 'A');
    final fb = server.addFeed(url: 'https://b.example/feed', title: 'B');
    final a1 = server.addEntry(feedId: fa, title: 'A1', publishedAtMs: 3000);
    final b1 = server.addEntry(feedId: fb, title: 'B1', publishedAtMs: 2000);
    final a2 = server.addEntry(feedId: fa, title: 'A2', publishedAtMs: 1000);
    await store.refreshAll(manual: true);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('B1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-$b1');

    await store.removeFeed('mf-$fa');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    final pages = find.byType(PageView);
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$a1')),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$a2')),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: pages,
        matching: find.byKey(ValueKey('mf-$b1')),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    expect(store.selectedArticleId, 'mf-$b1');
    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    expect(page.page, 0);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  test('pager position parse clamps and falls back', () async {
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(AppStore.readerPagerKey, '0.25,0.75');
    await db.writeSetting(AppStore.verticalPagerKey, '2,-1');
    final store = AppStore(db);
    await store.init();
    expect(store.readerPagerX, 0.25);
    expect(store.readerPagerY, 0.75);
    expect(store.verticalPagerX, 1);
    expect(store.verticalPagerY, 0);
    store.dispose();

    await db.writeSetting(AppStore.readerPagerKey, 'garbage');
    final store2 = AppStore(db);
    await store2.init();
    expect(store2.readerPagerX, 1);
    expect(store2.readerPagerY, 1);
    store2.dispose();
    await db.close();
  });

  testWidgets('vertical toolbar star toggles current page state', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('T1', findRichText: true).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(VerticalReaderPage), findsOneWidget);

    expect(find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.star), findsOneWidget);
    await tester.tap(find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.star));
    await tester.pump();
    await tester.pump();

    expect(find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.starFilled), findsOneWidget);
    expect((await store.db.articleById('mf-1'))!.starred, true);
    expect(store.items.first.article.starred, true);

    await tester.tap(find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.starFilled));
    await tester.pump();
    await tester.pump();
    expect(find.byWidgetPredicate((w) => w is RssGlyphIcon && w.glyph == RssGlyph.star), findsOneWidget);
    expect((await store.db.articleById('mf-1'))!.starred, false);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('horizontal swipe flips pages from mid-article', (tester) async {
    final store = await _store();
    await _seed(store, longFirst: 80, longSecond: 80);
    await _openPager(tester, store);

    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;
    final max = inner().position.maxScrollExtent;
    inner().jumpTo(max / 2);
    await tester.pump();
    final mid = inner().position.pixels;

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(-60, 0));
    await gesture.moveBy(const Offset(-200, 0));
    await tester.pump();
    expect(page.position.pixels, moreOrLessEquals(260, epsilon: 0.5));
    expect(inner().position.pixels, mid);
    await gesture.up();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-2');

    await tester.pump(const Duration(milliseconds: 600));
    final back = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await back.moveBy(const Offset(60, 0));
    await back.moveBy(const Offset(200, 0));
    await back.up();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('short horizontal drag does not flip', (tester) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await _openPager(tester, store);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(-30, 0));
    await gesture.moveBy(const Offset(-30, 0));
    await tester.pump();
    expect(
      tester.widget<PageView>(find.byType(PageView)).scrollDirection,
      Axis.horizontal,
    );
    expect(
      tester.widget<PageView>(find.byType(PageView)).controller!.position.pixels,
      moreOrLessEquals(60, epsilon: 0.5),
    );
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    expect(
      tester.widget<PageView>(find.byType(PageView)).scrollDirection,
      Axis.vertical,
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('horizontal fling flips only above velocity threshold', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await _openPager(tester, store);

    await tester.fling(find.byType(PageView), const Offset(-60, 0), 500);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    expect(
      tester.widget<PageView>(find.byType(PageView)).scrollDirection,
      Axis.vertical,
    );

    await tester.fling(find.byType(PageView), const Offset(-60, 0), 1100);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('horizontal flip marks the swiped-away article read', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80, longSecond: 80);
    await _openPager(tester, store);
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(-60, 0));
    await gesture.moveBy(const Offset(-200, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');
    expect((await store.db.articleById('mf-2'))!.isRead, isFalse);

    await tester.pump(const Duration(milliseconds: 600));
    final back = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await back.moveBy(const Offset(60, 0));
    await back.moveBy(const Offset(200, 0));
    await back.up();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    expect((await store.db.articleById('mf-2'))!.isRead, isTrue);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('bounced horizontal swipe keeps article unread', (tester) async {
    final store = await _store();
    await _seed(store, longSecond: 80);
    await _openPager(tester, store);
    await tester.pumpAndSettle();

    await _innerToBottom(tester, 'mf-1');
    await tester.drag(find.byType(PageView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    expect((await store.db.articleById('mf-2'))!.isRead, isFalse);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(-30, 0));
    await gesture.moveBy(const Offset(-30, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');
    expect((await store.db.articleById('mf-2'))!.isRead, isFalse);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('vertical swipe with horizontal drift keeps scrolling', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80);
    await _openPager(tester, store);

    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    final scrollView = find.descendant(
      of: find.byType(ReaderPane),
      matching: find.byType(SingleChildScrollView),
    );
    ScrollController inner() =>
        tester.widget<SingleChildScrollView>(scrollView.first).controller!;

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await gesture.moveBy(const Offset(-12, -180));
    await gesture.moveBy(const Offset(-12, -180));
    await tester.pump();
    expect(inner().position.pixels, greaterThan(0));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-1');
    expect(page.position.pixels, 0);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('protection window blocks horizontal flip', (tester) async {
    final store = await _store();
    await _seed(store);
    await _openPager(tester, store);

    await tester.fling(find.byType(PageView), const Offset(0, -300), 3000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-2');

    final blocked = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await blocked.moveBy(const Offset(-60, 0));
    await blocked.moveBy(const Offset(-200, 0));
    await blocked.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-2');

    await tester.pump(const Duration(milliseconds: 1200));
    final allowed = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await allowed.moveBy(const Offset(-60, 0));
    await allowed.moveBy(const Offset(-200, 0));
    await allowed.up();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(store.selectedArticleId, 'mf-3');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('horizontal swipe slides horizontally, not vertically', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store, longFirst: 80, longSecond: 80);
    await _openPager(tester, store);

    final pvFinder = find.descendant(
      of: find.byType(VerticalReaderPage),
      matching: find.byType(PageView),
    );
    final page = tester.widget<PageView>(pvFinder).controller!;
    final size = tester.getSize(pvFinder);
    Finder paneKey(String id) => find.descendant(
      of: pvFinder,
      matching: find.byKey(ValueKey(id)),
      skipOffstage: false,
    );

    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.byType(VerticalReaderPage)),
      Offset.zero,
    );
    final gesture = await tester.startGesture(tester.getCenter(pvFinder));
    await gesture.moveBy(const Offset(-60, 0));
    await gesture.moveBy(const Offset(-200, 0));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<PageView>(pvFinder).scrollDirection, Axis.horizontal);
    expect(
      tester.getTopLeft(paneKey('mf-1')).dx,
      moreOrLessEquals(-260, epsilon: 0.5),
    );
    expect(
      tester.getTopLeft(paneKey('mf-2')).dx,
      moreOrLessEquals(size.width - 260, epsilon: 0.5),
    );
    await gesture.up();
    await tester.pump();
    await tester.pump();
    expect(tester.widget<PageView>(pvFinder).scrollDirection, Axis.horizontal);

    await tester.pump(const Duration(milliseconds: 150));
    final outgoing = tester.getTopLeft(paneKey('mf-1'));
    final incoming = tester.getTopLeft(paneKey('mf-2'));
    expect(outgoing.dx, lessThan(-size.width * 0.25));
    expect(outgoing.dx, greaterThan(-size.width));
    expect(outgoing.dy, 0);
    expect(
      incoming.dx,
      moreOrLessEquals(outgoing.dx + size.width, epsilon: 0.5),
    );
    expect(incoming.dy, 0);

    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(tester.widget<PageView>(pvFinder).scrollDirection, Axis.vertical);
    expect(page.page, 1);
    expect(store.selectedArticleId, 'mf-2');
    expect(tester.getTopLeft(paneKey('mf-2')), Offset.zero);

    await tester.pump(const Duration(milliseconds: 600));
    final innerFinder = find.descendant(
      of: paneKey('mf-2'),
      matching: find.byType(SingleChildScrollView),
    );
    final inner = tester.widget<SingleChildScrollView>(innerFinder).controller!;
    inner.jumpTo(inner.position.maxScrollExtent);
    await tester.pump();
    await tester.drag(pvFinder, const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-3');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('other-device read marks the kept pager page read like a local read', (
    tester,
  ) async {
    final (db, server, store) = await _serverStore();
    await store.setScope(ViewScope.unread);
    final fa = server.addFeed(url: 'https://a.example/feed', title: 'A');
    final a1 = server.addEntry(feedId: fa, title: 'A1', publishedAtMs: 3000);
    final a2 = server.addEntry(feedId: fa, title: 'A2', publishedAtMs: 2000);
    await store.refreshAll(manual: true);
    await tester.pumpWidget(
      RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
    );
    await tester.pump();
    await tester.tap(find.textContaining('A1', findRichText: true).first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(VerticalReaderPage), findsOneWidget);
    expect(store.selectedArticleId, 'mf-$a1');

    Finder page(String id) => find.byKey(ValueKey(id), skipOffstage: false);
    Finder toggle(String id, RssGlyph glyph) => find.descendant(
      of: page(id),
      matching: find.byWidgetPredicate(
        (w) => w is RssGlyphIcon && w.glyph == glyph,
        skipOffstage: false,
      ),
      skipOffstage: false,
    );
    expect(toggle('mf-$a2', RssGlyph.circleCheck), findsOneWidget);

    server.entries[a2]!['status'] = 'read';
    server.entries[a2]!['changed_at'] =
        iso(DateTime.now().millisecondsSinceEpoch);
    await store.refreshAll(manual: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump(const Duration(milliseconds: 20));

    expect(store.items.any((e) => e.article.id == 'mf-$a2'), isFalse);
    expect(
      find.descendant(
        of: find.byType(PageView),
        matching: page('mf-$a2'),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    expect(toggle('mf-$a2', RssGlyph.circleCheck), findsNothing);
    expect(toggle('mf-$a2', RssGlyph.circleDot), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}