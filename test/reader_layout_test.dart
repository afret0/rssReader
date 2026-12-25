import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/rss_widgets.dart';
import 'package:rss_reader/ui/theme.dart';

Future<AppStore> _store(String html) async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'mf-7',
      url: 'https://rfi.example/rss',
      title: const Value('法广'),
      createAt: 1,
    ),
  );
  await store.db.insertArticlesBatch([
    ArticlesCompanion.insert(
      id: 'mf-71',
      feedId: 'mf-7',
      title: '中欧关系：峰会期间释放积极信号',
      link: const Value('https://rfi.example/a/71'),
      contentHtml: Value(html),
      publishedAt: 1,
      fetchedAt: 1,
    ),
  ]);
  await store.reloadArticles();
  await store.openArticle('mf-71', markRead: false);
  return store;
}

Future<void> _pump(
  WidgetTester tester,
  AppStore store, {
  bool pager = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: Scaffold(
        body: ReaderPane(store: store, pagerMode: pager, readActive: pager),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _close(WidgetTester tester, AppStore store) async {
  store.dispose();
  await tester.pump(const Duration(milliseconds: 20));
  await store.db.close();
}

void main() {
  testWidgets('wide pane fills the column width with one shared left edge', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store('<p>正文一句话。</p><p>第二段更长的正文内容。</p>');
    await _pump(tester, store);
    final bodyFinder = find.text('正文一句话。', findRichText: true);
    final title = tester.getTopLeft(
      find.text('中欧关系：峰会期间释放积极信号', findRichText: true),
    );
    final meta = tester.getTopLeft(find.text(fullTime(1)));
    final body = tester.getTopLeft(bodyFinder);
    expect(title.dx, body.dx);
    expect(meta.dx, body.dx);
    expect(body.dx, RssLayout.readerDesktopSidePad);
    expect(
      tester.getTopRight(bodyFinder).dx,
      1400 - RssLayout.readerDesktopSidePad,
    );
    await _close(tester, store);
  });

  testWidgets('narrow desktop pane reserves the pager width as side padding', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store('<p>正文一句话。</p>');
    await _pump(tester, store);
    final title = tester.getTopLeft(
      find.text('中欧关系：峰会期间释放积极信号', findRichText: true),
    );
    final body = tester.getTopLeft(find.text('正文一句话。', findRichText: true));
    expect(body.dx, RssLayout.readerDesktopSidePad);
    expect(title.dx, RssLayout.readerDesktopSidePad);
    final chip = tester.getTopLeft(find.byKey(const Key('reader-feed-chip')));
    expect(chip.dx, RssLayout.readerDesktopSidePad);
    await _close(tester, store);
  });

  testWidgets('vertical pager keeps xl side padding', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store('<p>正文一句话。</p>');
    await _pump(tester, store, pager: true);
    final title = tester.getTopLeft(
      find.text('中欧关系：峰会期间释放积极信号', findRichText: true),
    );
    final body = tester.getTopLeft(find.text('正文一句话。', findRichText: true));
    expect(body.dx, RssSpacing.xl);
    expect(title.dx, RssSpacing.xl);
    await _close(tester, store);
  });

  testWidgets('pager end marker aligns with the body column', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = await _store('<p>正文一句话。</p>');
    await _pump(tester, store, pager: true);
    final marker = tester.getTopLeft(
      find.descendant(
        of: find.byKey(const ValueKey('reader-end-marker')),
        matching: find.byType(Container),
      ),
    );
    final body = tester.getTopLeft(find.text('正文一句话。', findRichText: true));
    expect(marker.dx, body.dx);
    await _close(tester, store);
  });
}
