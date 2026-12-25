import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

import 'video_cache.dart';

class VideoCache {
  String? dirOverride;
  bool? meteredOverride;
  int maxConcurrent = videoPreloadDefaultLimit;
  bool allowCellular = true;
  int capBytes = videoCacheCapBytes;
  bool lastMetered = false;

  set client(http.Client? client) {}

  int get pending => 0;

  static String hashOf(String videoKey, int quality) => '$videoKey:$quality';

  Future<VideoCacheHit?> lookup(String videoKey, {int? quality}) async => null;

  void enqueue(VideoCacheSpec spec) {}

  Future<String?> streamUrl(VideoCacheSpec spec) async => null;

  Future<void> idle() async {}

  Future<void> enforceCap() async {}

  Future<void> rememberQualities(
    String videoKey,
    int quality,
    List<VideoCacheQuality> qualities,
  ) async {}

  Future<int> bytes() async => 0;

  Future<void> clear() async {}

  Future<bool> isMetered() async => false;
}

VideoPlayerController videoCacheController(String url) =>
    VideoPlayerController.networkUrl(Uri.parse(url));

VideoCache? videoCacheOverride;
VideoCache _default = VideoCache();
VideoCache get videoCache => videoCacheOverride ?? _default;

void resetVideoCache() {
  _default = VideoCache();
}