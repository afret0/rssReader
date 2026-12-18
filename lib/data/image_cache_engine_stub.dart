import 'package:crypto/crypto.dart';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'image_cache.dart';

class ImageDiskCache {
  String? dirOverride;
  bool allowCellular = false;
  Future<bool> Function()? meteredProbe;
  int maxConcurrent = imageCacheConcurrency;
  Duration startGap = imageCacheStartGap;
  int capBytes = imageCacheCapBytes;

  bool get ready => false;

  set client(http.Client? client) {}

  static String hashOf(String url) =>
      sha1.convert(utf8.encode(url)).toString();

  String? filePathFor(String url) => null;
  Future<void> init() async {}
  void enqueue(
    String url, {
    Map<String, String>? headers,
    String trigger = 'view',
    bool allowMetered = false,
  }) {}
  Future<void> idle() async {}
  void touch(String url) {}
  Future<void> evict(String url) async {}
  Future<void> enforceCap() async {}
  Future<int> bytes() async => 0;
  Future<void> clear() async {}
}

ImageDiskCache? imageDiskCacheOverride;
ImageDiskCache _default = ImageDiskCache();
ImageDiskCache get imageDiskCache => imageDiskCacheOverride ?? _default;

@visibleForTesting
void resetImageDiskCache() {
  _default = ImageDiskCache();
}
