String writeBiliManifest(String name, String content) =>
    throw UnsupportedError('bili manifest requires dart:io');

void deleteBiliManifest(String? path) {}

Future<void> cleanupStaleBiliManifests({
  Duration maxAge = const Duration(hours: 24),
  String? dirPath,
}) async {}