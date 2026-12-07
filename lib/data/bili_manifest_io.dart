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