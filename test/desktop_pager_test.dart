import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/desktop_reader_pager.dart';
import 'package:rss_reader/ui/feed_manage_page.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';

import 'fake_miniflux_server.dart';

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
    for (var i = 1; i <= 3; i++)
      ArticlesCompanion.insert(
        id: 'mf-$i',
        feedId: 'f1',
        title: 'T$i',
        contentHtml: Value('<p>body $i</p>'),
        publishedAt: 1000 + i,
        fetchedAt: 1,
      ),
  ]);
  await store.reloadArticles();
}

Future<void> _wide(WidgetTester tester, AppStore store) async {
  tester.view.physicalSize = const Size(1400, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    RssApp(store: store, prefs: DbUpdatePrefs(store.db), checkUpdates: false),
  );
  await tester.pump();
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets('desktop horizontal swipe follows finger and flips next', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-1');
    await _wide(tester, store);

    final center = tester.getCenter(find.byType(DesktopReaderPager));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(-120, 0));
    await tester.pump();
    expect(find.byType(ReaderPane), findsNWidgets(2));
    expect(store.selectedArticleId, 'mf-1');
    await gesture.panZoomUpdate(center, pan: const Offset(-420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop short horizontal drag bounces back', (tester) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-1');
    await _wide(tester, store);

    final center = tester.getCenter(find.byType(DesktopReaderPager));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(-60, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop right swipe goes to previous', (tester) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-2');
    await _wide(tester, store);

    final center = tester.getCenter(find.byType(DesktopReaderPager));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop horizontal flip protection blocks second swipe', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-1');
    await _wide(tester, store);

    final center = tester.getCenter(find.byType(DesktopReaderPager));
    var gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(-420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(store.selectedArticleId, 'mf-2');

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(-420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(store.selectedArticleId, 'mf-2');

    await tester.binding.delayed(const Duration(milliseconds: 600));
    await tester.pump();
    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(-420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(store.selectedArticleId, 'mf-3');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop external selection jumps pager page', (tester) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-1');
    await _wide(tester, store);

    await store.openArticle('mf-3');
    await tester.pump();
    expect(store.selectedArticleId, 'mf-3');

    final center = tester.getCenter(find.byType(DesktopReaderPager));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop wheel flip slides vertically before opening', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-1');
    await _wide(tester, store);

    final pane = tester.getRect(find.byType(DesktopReaderPager));
    final center = pane.center;
    ScrollPosition pos() =>
        tester.widget<PageView>(find.byType(PageView)).controller!.position;
    Rect pageRect(String id) => tester.getRect(
      find.descendant(
        of: find.byType(DesktopReaderPager),
        matching: find.byKey(ValueKey(id)),
      ),
    );
    Future<void> wheel(double dy) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: center, scrollDelta: Offset(0, dy)),
      );
      await tester.pump();
    }

    await wheel(120);
    await wheel(120);
    await wheel(120);
    expect(store.selectedArticleId, 'mf-1');
    await wheel(120);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(pos().axis, Axis.vertical);
    expect(pos().viewportDimension, closeTo(pane.height, 1));
    expect(pos().pixels, greaterThan(0));
    expect(pos().pixels, lessThan(pane.height));
    final outgoing = pageRect('mf-1');
    final incoming = pageRect('mf-2');
    expect(outgoing.top, lessThan(pane.top));
    expect(incoming.top, greaterThan(outgoing.top));
    expect(incoming.top, lessThan(pane.bottom));
    expect((outgoing.left - pane.left).abs(), lessThan(1));
    expect(store.selectedArticleId, 'mf-1');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');
    expect(pos().axis, Axis.horizontal);
    expect(pos().viewportDimension, closeTo(pane.width, 1));
    expect(pos().pixels, closeTo(pane.width, 1));

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop wheel flip back slides the previous page down', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-2');
    await _wide(tester, store);

    final pane = tester.getRect(find.byType(DesktopReaderPager));
    final center = pane.center;
    Rect pageRect(String id) => tester.getRect(
      find.descendant(
        of: find.byType(DesktopReaderPager),
        matching: find.byKey(ValueKey(id)),
      ),
    );
    Future<void> wheel(double dy) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: center, scrollDelta: Offset(0, dy)),
      );
      await tester.pump();
    }

    await wheel(-120);
    await wheel(-120);
    await wheel(-120);
    expect(store.selectedArticleId, 'mf-2');
    await wheel(-120);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final outgoing = pageRect('mf-2');
    final incoming = pageRect('mf-1');
    expect(outgoing.top, greaterThan(pane.top));
    expect(incoming.top, lessThan(outgoing.top));
    expect(incoming.bottom, greaterThan(pane.top));
    expect(store.selectedArticleId, 'mf-2');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-1');
    expect(
      tester.widget<PageView>(find.byType(PageView)).controller!.position.axis,
      Axis.horizontal,
    );

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop trackpad flip slides vertically before opening', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.openArticle('mf-1');
    await _wide(tester, store);

    final pane = tester.getRect(find.byType(DesktopReaderPager));
    final center = pane.center;
    ScrollPosition pos() =>
        tester.widget<PageView>(find.byType(PageView)).controller!.position;
    Rect pageRect(String id) => tester.getRect(
      find.descendant(
        of: find.byType(DesktopReaderPager),
        matching: find.byKey(ValueKey(id)),
      ),
    );
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -60));
    await tester.pump();
    await gesture.panZoomEnd();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(pos().axis, Axis.vertical);
    expect(pos().pixels, greaterThan(0));
    expect(pos().pixels, lessThan(pane.height));
    final outgoing = pageRect('mf-1');
    final incoming = pageRect('mf-2');
    expect(outgoing.top, lessThan(pane.top));
    expect(incoming.top, greaterThan(outgoing.top));
    expect(incoming.top, lessThan(pane.bottom));
    expect((outgoing.left - pane.left).abs(), lessThan(1));
    expect(store.selectedArticleId, 'mf-1');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    await tester.pump();
    expect(store.selectedArticleId, 'mf-2');
    expect(pos().axis, Axis.horizontal);
    expect(pos().pixels, closeTo(pane.width, 1));

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop vertical trackpad scroll is not stolen by horizontal', (
    tester,
  ) async {
    final store = await _store();
    await _seed(store);
    await store.db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: 'mf-99',
        feedId: 'f1',
        title: 'LONG',
        contentHtml: Value(
          List.generate(
            80,
            (p) => '<p>paragraph $p of the long article body</p>',
          ).join(),
        ),
        publishedAt: 2000,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-99');
    await _wide(tester, store);

    ScrollController inner() => tester
        .widget<SingleChildScrollView>(
          find.descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(SingleChildScrollView),
          ),
        )
        .controller!;
    final center = tester.getCenter(find.byType(DesktopReaderPager));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(0, -120));
    await tester.pump();
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-99');
    await gesture.up();
    await tester.pump();

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop carousel swipe pages images, fresh edge swipe flips', (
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
        id: 'mf-1',
        feedId: 'f1',
        title: 'T1',
        contentHtml: Value(
          '<img src="https://x.example/a.jpg"/>'
          '<img src="https://x.example/b.jpg"/>'
          '${List.generate(30, (i) => '<p>body $i</p>').join()}',
        ),
        publishedAt: 998,
        fetchedAt: 1,
      ),
      ArticlesCompanion.insert(
        id: 'mf-2',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>body 2</p>'),
        publishedAt: 999,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-1');
    await _wide(tester, store);

    final band = tester.getCenter(
      find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(PageView),
          )
          .first,
    );
    final gesture = await tester.startGesture(
      band,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(band, pan: const Offset(-420, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
    expect(store.selectedArticleId, 'mf-1');

    final edge = await tester.startGesture(
      band,
      kind: PointerDeviceKind.trackpad,
    );
    await edge.panZoomUpdate(band, pan: const Offset(-420, 0));
    await tester.pump();
    await edge.up();
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-2');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop vertical trackpad over carousel pages images, not article', (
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
        id: 'mf-1',
        feedId: 'f1',
        title: 'T1',
        contentHtml: Value(
          '<img src="https://x.example/a.jpg"/>'
          '<img src="https://x.example/b.jpg"/>'
          '${List.generate(40, (i) => '<p>body $i</p>').join()}',
        ),
        publishedAt: 999,
        fetchedAt: 1,
      ),
      ArticlesCompanion.insert(
        id: 'mf-2',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>body 2</p>'),
        publishedAt: 998,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-1');
    await _wide(tester, store);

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
    final band = tester.getCenter(
      find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(PageView),
          )
          .first,
    );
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
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop trackpad at carousel edge scrolls body, not article', (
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
        id: 'mf-1',
        feedId: 'f1',
        title: 'T1',
        contentHtml: Value(
          '<img src="https://x.example/a.jpg"/>'
          '<img src="https://x.example/b.jpg"/>'
          '${List.generate(30, (i) => '<p>body $i</p>').join()}',
        ),
        publishedAt: 998,
        fetchedAt: 1,
      ),
      ArticlesCompanion.insert(
        id: 'mf-2',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>body 2</p>'),
        publishedAt: 999,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-1');
    await _wide(tester, store);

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
    final band = tester.getCenter(
      find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(PageView),
          )
          .first,
    );
    await tester.sendEventToBinding(
      PointerScrollEvent(position: band, scrollDelta: const Offset(0, 120)),
    );
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);

    Future<void> swipe(Offset pan) async {
      final gesture = await tester.startGesture(
        band,
        kind: PointerDeviceKind.trackpad,
      );
      await gesture.panZoomUpdate(band, pan: Offset(0, pan.dy / 3));
      await tester.pump();
      await gesture.panZoomUpdate(band, pan: pan);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await swipe(const Offset(0, -240));
    expect(find.text('2/2'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-1');

    await swipe(const Offset(0, -600));
    await swipe(const Offset(0, -600));
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('desktop wheel at carousel edge scrolls body, not article', (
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
        id: 'mf-1',
        feedId: 'f1',
        title: 'T1',
        contentHtml: Value(
          '<img src="https://x.example/a.jpg"/>'
          '<img src="https://x.example/b.jpg"/>'
          '${List.generate(30, (i) => '<p>body $i</p>').join()}',
        ),
        publishedAt: 998,
        fetchedAt: 1,
      ),
      ArticlesCompanion.insert(
        id: 'mf-2',
        feedId: 'f1',
        title: 'T2',
        contentHtml: const Value('<p>body 2</p>'),
        publishedAt: 999,
        fetchedAt: 1,
      ),
    ]);
    await store.reloadArticles();
    await store.openArticle('mf-1');
    await _wide(tester, store);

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
    final band = tester.getCenter(
      find
          .descendant(
            of: find.byType(ReaderPane),
            matching: find.byType(PageView),
          )
          .first,
    );
    Future<void> wheel(Offset delta) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: band, scrollDelta: delta),
      );
      await tester.pump();
    }

    await wheel(const Offset(0, 120));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('2/2'), findsOneWidget);
    expect(store.selectedArticleId, 'mf-1');
    expect(inner().position.pixels, 0);

    await wheel(const Offset(0, 120));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
    expect(inner().position.pixels, greaterThan(0));
    expect(store.selectedArticleId, 'mf-1');

    await wheel(const Offset(0, 120));
    await wheel(const Offset(0, 120));
    await wheel(const Offset(0, 120));
    await wheel(const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(store.selectedArticleId, 'mf-1');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  Future<void> pushSettings(WidgetTester tester, AppStore store) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SettingsPage(
                      store: store,
                      prefs: DbUpdatePrefs(store.db),
                    ),
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('settings right swipe pops, left and short do not', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final store = await _store();
    await pushSettings(tester, store);
    expect(find.byType(SettingsPage), findsOneWidget);

    final center = tester.getCenter(find.byType(SettingsPage));
    var gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(-120, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(79, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(100, -120));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(80, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);

    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('swipe back disabled on android', (tester) async {
    final store = await _store();
    await pushSettings(tester, store);
    final center = tester.getCenter(find.byType(SettingsPage));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(120, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });

  testWidgets('feed manage right swipe clears search then pops', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final db = AppDb(NativeDatabase.memory());
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    store.minifluxBaseUrl = 'http://fake';
    store.minifluxUsername = 'u';
    store.minifluxPassword = 'p';
    server.addFeed(url: 'https://e.com/a', title: 'A');
    await store.refreshAll(manual: true);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => FeedManagePage(store: store),
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    final searchField = find.descendant(
      of: find.byType(FeedManagePage),
      matching: find.byType(TextField),
    );
    await tester.enterText(searchField, 'A');
    await tester.pump();

    final center = tester.getCenter(find.byType(FeedManagePage));
    var gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(120, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(FeedManagePage), findsOneWidget);
    expect(tester.widget<TextField>(searchField).controller!.text, isEmpty);

    gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomUpdate(center, pan: const Offset(120, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(FeedManagePage), findsNothing);

    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });

  testWidgets('mouse back button pops, other buttons and android do not', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final store = await _store();
    await pushSettings(tester, store);
    final center = tester.getCenter(find.byType(SettingsPage));

    for (final buttons in [
      kPrimaryMouseButton,
      kSecondaryMouseButton,
      kMiddleMouseButton,
      kForwardMouseButton,
    ]) {
      final gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
        buttons: buttons,
      );
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
    }

    var touch = await tester.startGesture(
      center,
      kind: PointerDeviceKind.touch,
      buttons: kBackMouseButton,
    );
    await touch.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    var gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.mouse,
      buttons: kBackMouseButton,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await pushSettings(tester, store);
    gesture = await tester.startGesture(
      tester.getCenter(find.byType(SettingsPage)),
      kind: PointerDeviceKind.mouse,
      buttons: kBackMouseButton,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    debugDefaultTargetPlatformOverride = null;
    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await store.db.close();
  });
}
