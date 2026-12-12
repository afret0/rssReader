import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/weibo_post.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/reader.dart';
import 'package:rss_reader/ui/theme.dart';

const _weiboLink = 'https://weibo.com/3486415705/Rv2VVwNQ9';

const _chainHtml =
    '//<a href="https://weibo.com/n/老赵">@老赵</a>:要比歧视亚裔，民主党首当其冲。'
    '<br/><blockquote> - 转发 <a href="https://weibo.com/n/纪春生在美国">@纪春生在美国</a>'
    ':民主党才是真正的歧视者。<br/><br/>看看这几年的政策就知道了。</blockquote>';

List<String> _plain(List<RssBlock> blocks) => [
  for (final b in blocks)
    b.kind == BlockKind.quoteAuthor
        ? b.plainText
        : b.spans.map((s) => s.toPlainText()).join(),
];

Future<AppStore> _readerStore(String title, String html, String link) async {
  final db = AppDb(NativeDatabase.memory());
  final store = AppStore(db);
  await store.init();
  await store.db.insertFeed(
    FeedsCompanion.insert(
      id: 'mf-185',
      url: 'https://rsshub.example/weibo/user/3486415705',
      title: const Value('工程师日常'),
      createAt: 1,
    ),
  );
  await store.db.insertArticlesBatch([
    ArticlesCompanion.insert(
      id: 'mf-5569',
      feedId: 'mf-185',
      title: title,
      link: Value(link),
      contentHtml: Value(html),
      publishedAt: 1,
      fetchedAt: 1,
    ),
  ]);
  await store.reloadArticles();
  await store.openArticle('mf-5569');
  return store;
}

Future<void> _close(WidgetTester tester, AppStore store) async {
  store.dispose();
  await tester.pump(const Duration(milliseconds: 20));
  await store.db.close();
}

void main() {
  group('weibo reader title', () {
    const cases = <({String name, String title, String link, String want})>[
      (
        name: 'own comment wins over chain',
        title: '要比歧视亚裔，民主党首当其冲。 - 转发 @纪春生在美国:民主党才是真正的歧视者。',
        link: _weiboLink,
        want: '要比歧视亚裔，民主党首当其冲。',
      ),
      (
        name: 'leading chain marker peeled',
        title: '//@老赵:要比歧视亚裔，民主党首当其冲。 - 转发 @纪春生在美国:民主党才是真正的歧视者。',
        link: _weiboLink,
        want: '要比歧视亚裔，民主党首当其冲。',
      ),
      (
        name: 'filler comment falls back to quoted text',
        title: '转发微博 - 转发 @纪春生在美国:民主党才是真正的歧视者。',
        link: _weiboLink,
        want: '民主党才是真正的歧视者。',
      ),
      (
        name: 'filler chain peels to first real layer',
        title: '转发微博//@老赵:转发 - 转发 @纪春生在美国:民主党才是真正的歧视者。',
        link: _weiboLink,
        want: '民主党才是真正的歧视者。',
      ),
      (
        name: 'plain title untouched',
        title: '今天天气不错',
        link: _weiboLink,
        want: '今天天气不错',
      ),
      (
        name: 'all filler keeps raw title',
        title: '转发微博 - 转发 @纪春生在美国:转发',
        link: _weiboLink,
        want: '转发微博 - 转发 @纪春生在美国:转发',
      ),
      (
        name: 'non weibo link untouched',
        title: '转发微博 - 转发 @纪春生在美国:民主党才是真正的歧视者。',
        link: 'https://sspai.com/post/1234',
        want: '转发微博 - 转发 @纪春生在美国:民主党才是真正的歧视者。',
      ),
    ];
    for (final c in cases) {
      test(c.name, () {
        expect(weiboReaderTitle(c.title, c.link), c.want);
      });
    }
  });

  group('weibo chain body', () {
    test('chain markers become author layers with depth', () {
      final blocks = parseHtmlBlocks(
        _chainHtml,
        LinkCursorHolder(),
        articleLink: _weiboLink,
      );
      final authors = blocks.where((b) => b.kind == BlockKind.quoteAuthor);
      expect(authors.map((b) => b.plainText), ['老赵', '纪春生在美国']);
      expect(authors.map((b) => b.depth), [0, 1]);
      final text = _plain(blocks).join('\n');
      expect(text, contains('要比歧视亚裔，民主党首当其冲。'));
      expect(text, contains('民主党才是真正的歧视者。'));
      expect(text, contains('看看这几年的政策就知道了。'));
      expect(text.contains('//'), false);
      expect(text.contains('- 转发'), false);
      expect(text.contains('@老赵'), false);
      expect(
        blocks
            .where((b) => b.kind == BlockKind.paragraph && b.depth == 1)
            .length,
        2,
      );
    });

    test('non weibo html keeps quote markers verbatim', () {
      final blocks = parseHtmlBlocks(
        _chainHtml,
        LinkCursorHolder(),
        articleLink: 'https://sspai.com/post/1234',
      );
      expect(blocks.where((b) => b.kind == BlockKind.quoteAuthor), isEmpty);
      final text = _plain(blocks).join('\n');
      expect(text, contains('//@老赵:'));
      expect(text, contains('- 转发 @纪春生在美国:'));
    });
  });

  testWidgets('reader title drops chain noise for weibo articles', (
    tester,
  ) async {
    final store = await _readerStore(
      '//@老赵:标题自己的评论 - 转发 @纪春生在美国:被转发的原文',
      _chainHtml,
      _weiboLink,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    expect(find.text('老赵'), findsOneWidget);
    expect(find.text('纪春生在美国'), findsOneWidget);
    expect(
      find.text('标题自己的评论', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('//@', findRichText: true), findsNothing);
    expect(find.textContaining('- 转发', findRichText: true), findsNothing);
    await _close(tester, store);
  });

  testWidgets('short paragraph and quote share the same left edge', (
    tester,
  ) async {
    final store = await _readerStore(
      '对齐',
      '<p>短段落。</p><blockquote><p>短引用。</p></blockquote>',
      'https://sspai.com/post/1234',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildRssTheme(Brightness.dark),
        home: Scaffold(body: ReaderPane(store: store)),
      ),
    );
    await tester.pump();
    final para = tester.getTopLeft(find.text('短段落。', findRichText: true));
    final quote = tester.getTopLeft(find.text('短引用。', findRichText: true));
    expect(para.dx, quote.dx - RssSpacing.lg - RssSpacing.md - 3);
    await _close(tester, store);
  });
}