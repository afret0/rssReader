import 'dart:developer' as developer;
import 'dart:io';

String writeBiliManifest(String name, String content) {
  final file = File('${Directory.systemTemp.path}/$name');
  file.writeAsStringSync(content);
  return file.path;
}

void deleteBiliManifest(String? path) {
  if (path == null || path.isEmpty) return;
  try {
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  } catch (_) {}
}

Future<void> cleanupStaleBiliManifests({
  Duration maxAge = const Duration(hours: 24),
  String? dirPath,
}) async {
  try {
    final dir = Directory(dirPath ?? Directory.systemTemp.path);
    if (!dir.existsSync()) return;
    final now = DateTime.now();
    final deleted = <String>[];
    var failed = 0;
    for (final f in dir.listSync().whereType<File>()) {
      final name = f.uri.pathSegments.last;
      if (!name.startsWith('rss_bili_') || !name.endsWith('.mp4')) continue;
      try {
        if (now.difference(f.statSync().modified) <= maxAge) continue;
        f.deleteSync();
        deleted.add(name);
      } catch (_) {
        failed++;
      }
    }
    if (deleted.isNotEmpty || failed > 0) {
      developer.log(
          'done, 启动清理孤儿bili清单, 门槛: ${maxAge.inHours}h, deleted: ${deleted.length}, failed: $failed, names: $deleted');
    }
  } catch (err) {
    developer.log('fail, 清理孤儿bili清单失败, err: $err');
  }
}