import 'dart:io';

import 'package:http/http.dart' as http;

import 'video_cache.dart';

class VideoPartialCache {
  static const windowBytes = 4 * 1024 * 1024;
  static const chunkBytes = 256 * 1024;
  static const upstreamTimeout = Duration(seconds: 20);
  static const rangeAttempts = 3;
  static const rangeRetryGap = Duration(milliseconds: 250);

  Future<bool> Function()? meteredProbe;
  void Function(String hash, bool complete)? onPersist;

  set client(http.Client? client) {}

  void useDir(Directory dir) {}

  static String dataName(String hash) => 'vc_$hash.mp4';

  static String indexName(String hash) => 'vc_$hash.json';

  Future<Map<String, Object?>?> readIndex(String hash) async => null;

  static List<List<int>> rangesOf(Map<String, Object?> index) => const [];

  static int cachedBytesOf(Map<String, Object?> index) => 0;

  Future<int> cachedBytes(String hash) async => 0;

  Future<bool> rememberQualities(
    String hash,
    List<VideoCacheQuality> qualities,
  ) async => false;

  Future<int> downloadHead(VideoCacheSpec spec, String hash) async =>
      throw UnsupportedError('partial video cache requires dart:io');

  Future<String> streamUrl(VideoCacheSpec spec, String hash) async =>
      throw UnsupportedError('partial video cache requires dart:io');

  bool servedOf(String hash) => false;

  bool servingOf(String hash) => false;

  Future<void> forget(String hash) async {}

  Future<void> close() async {}
}

final videoPartial = VideoPartialCache();
