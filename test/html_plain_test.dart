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
}