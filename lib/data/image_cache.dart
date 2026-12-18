const imageCacheCapDefaultGB = 20;
const imageCacheCapMinGB = 1;
const imageCacheCapMaxGB = 50;
const imageCacheCapBytes = imageCacheCapDefaultGB * 1024 * 1024 * 1024;
const imageCacheConcurrency = 2;
const imageCacheStartGap = Duration(milliseconds: 300);
const imageCacheHeadTimeout = Duration(seconds: 20);
const imageCacheIdleTimeout = Duration(seconds: 30);
const imageCacheCapCheckEvery = 32;

class ImageCacheException implements Exception {
  final String message;
  ImageCacheException(this.message);
  @override
  String toString() => message;
}
