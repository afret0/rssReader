import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/bili_manifest_io.dart';

void main() {
  group('cleanupStaleBiliManifests', () {
    test('deletes only stale rss_bili manifests', () async {
      final dir = Directory.systemTemp.createTempSync('rss_bili_cleanup_test_');
      File aged(String name, Duration age) {
        final f = File('${dir.path}/$name')..writeAsStringSync('<MPD/>');
        f.setLastModifiedSync(DateTime.now().subtract(age));
        return f;
      }

      final stale = aged('rss_bili_a_1_64_1.mp4', const Duration(hours: 25));
      final fresh = aged('rss_bili_b_2_64_2.mp4', const Duration(hours: 23));
      final unrelatedTxt =
          aged('rss_bili_notes.txt', const Duration(hours: 48));
      final unrelatedMp4 = aged('other_video.mp4', const Duration(hours: 48));

      await cleanupStaleBiliManifests(dirPath: dir.path);

      expect(stale.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
      expect(unrelatedTxt.existsSync(), isTrue);
      expect(unrelatedMp4.existsSync(), isTrue);
      dir.deleteSync(recursive: true);
    });

    test('missing directory is a no-op', () async {
      final missing =
          '${Directory.systemTemp.path}/rss_bili_missing_${DateTime.now().microsecondsSinceEpoch}';
      await cleanupStaleBiliManifests(dirPath: missing);
      expect(Directory(missing).existsSync(), isFalse);
    });
  });
}