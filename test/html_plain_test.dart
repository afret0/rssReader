import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/html_plain.dart';

void main() {
  test('strips tags and decodes entities', () {
    expect(htmlToPlain('<p>Hello &amp; <b>world</b></p>'), 'Hello & world');
  });
  test('script and style excluded', () {
    expect(
      htmlToPlain(
          '<p>keep</p><script>evil()</script><style>.x{color:red}</style>'),
      'keep',
    );
  });
  test('block boundaries become spaces, whitespace collapsed', () {
    expect(htmlToPlain('<h1>Title</h1><p>a</p><p>b<br/>c</p>'),
        'Title a b c');
  });
  test('empty input', () {
    expect(htmlToPlain(''), '');
    expect(htmlToPlain('   '), '');
  });
  test('makePlainLower lowercases latin, keeps cjk and literals', () {
    final lower = makePlainLower('ABC 标题', '<p>DEF 100% _x</p>');
    expect(lower, contains('abc 标题'));
    expect(lower, contains('def 100% _x'));
    expect(lower.contains('ABC'), isFalse);
  });
  test('截断标记词判定：命中中英文标记，全文不误判', () {
    expect(
      hasTruncationMarker(makePlainLower('文', '<a href="x">查看全文</a>')),
      true,
    );
    expect(hasTruncationMarker('正文 阅读原文'), true);
    expect(hasTruncationMarker('正文 阅读全文'), true);
    expect(
      hasTruncationMarker(makePlainLower('Post', '<a>Read More</a>')),
      true,
    );
    expect(hasTruncationMarker('continue reading here'), true);
    expect(
      hasTruncationMarker(makePlainLower(
          '测评', '<p>正文开头 [&#8230;]</p><p><a>标题</a>最先出现在<a>某站</a>。</p>')),
      true,
    );
    expect(hasTruncationMarker('正文自然省略… 并非截断'), false);
    expect(hasTruncationMarker('完整正文第一段 第二段'), false);
    expect(hasTruncationMarker(''), false);
  });
}