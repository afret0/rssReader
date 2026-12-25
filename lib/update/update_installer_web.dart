import 'dart:js_interop';

@JS('open')
external void _jsOpen(String url, String target);

String get updatePlatform => 'web';

bool get canInstallInApp => false;

Future<String?> existingDownloadPath(String fileName, int expectedSize) async =>
    null;

Future<String> downloadUpdate(String url, String fileName,
    {required void Function(int received, int total) onProgress,
    required bool Function() isCancelled,
    Duration idleTimeout = const Duration(seconds: 30)}) async {
  throw UnsupportedError('web 端不支持应用内安装');
}

Future<void> deleteDownloadedPackage(String fileName) async {}

Future<String> installUpdate(String path) async {
  throw UnsupportedError('web 端不支持应用内安装');
}

Future<void> cleanupOldUpdatePackages() async {}

Future<void> clearSelfQuarantine() async {}

Future<void> openExternalUrl(String url) async {
  _jsOpen(url, '_blank');
}