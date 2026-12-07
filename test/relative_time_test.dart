import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/ui/rss_widgets.dart';

void main() {
  final now = DateTime(2026, 12, 7, 16, 30).millisecondsSinceEpoch;

  test('past timestamps keep relative buckets', () {
    expect(relativeTime(now - 30 * 1000, now), '刚刚');
    expect(relativeTime(now - 12 * 60 * 1000, now), '12 分钟前');
    expect(relativeTime(now - 12 * 3600 * 1000, now), '12 小时前');
    expect(relativeTime(now - 3 * 24 * 3600 * 1000, now), '3 天前');
    expect(relativeTime(now - 10 * 24 * 3600 * 1000, now), '2026-11-27');
  });

  test('future timestamps show absolute date, not 刚刚', () {
    expect(relativeTime(now + 60 * 1000, now), '2026-12-07');
    expect(relativeTime(now + 5 * 24 * 3600 * 1000, now), '2026-12-12');
    expect(
      relativeTime(DateTime(2027, 1, 2).millisecondsSinceEpoch, now),
      '2027-01-02',
    );
  });
}