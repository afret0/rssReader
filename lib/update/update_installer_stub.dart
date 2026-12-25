String get updatePlatform => 'unknown';

bool get canInstallInApp => false;

Future<String?> existingDownloadPath(String fileName, int expectedSize) async =>
    null;

Future<String> downloadUpdate(String url, String fileName,
    {required void Function(int received, int total) onProgress,
    required bool Function() isCancelled,
    Duration idleTimeout = const Duration(seconds: 30)}) async {
  throw UnsupportedError('当前平台不支持下载更新');
}

Future<void> deleteDownloadedPackage(String fileName) async {}

Future<String> installUpdate(String path) async {
  throw UnsupportedError('当前平台不支持应用内安装');
}

Future<void> cleanupOldUpdatePackages() async {}

Future<void> clearSelfQuarantine() async {}

Future<void> openExternalUrl(String url) async {
  throw UnsupportedError('当前平台不支持打开链接');
}