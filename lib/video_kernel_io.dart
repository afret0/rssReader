import 'dart:io';

import 'package:video_player_media_kit/video_player_media_kit.dart';

void installVideoKernel() {
  if (Platform.isMacOS || Platform.isAndroid) {
    VideoPlayerMediaKit.ensureInitialized(android: true, macOS: true);
  }
}