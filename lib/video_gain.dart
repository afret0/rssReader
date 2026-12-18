import 'package:video_player/video_player.dart';

import 'video_kernel.dart';

export 'video_kernel.dart' show videoGainSupported;

const videoVolumeMax = 3.0;
const videoVolumeDefault = 1.0;

typedef VideoGainApplier =
    Future<void> Function(VideoPlayerController controller, double gain);

VideoGainApplier? videoGainApplierOverride;

Future<void> applyVideoGain(VideoPlayerController controller, double gain) {
  final override = videoGainApplierOverride;
  if (override != null) return override(controller, gain);
  return platformApplyVideoGain(controller, gain, videoVolumeMax);
}

typedef VideoPauseRunner =
    Future<void> Function(VideoPlayerController controller);

VideoPauseRunner? videoPauseOverride;

Future<void> pauseVideoNow(VideoPlayerController controller) {
  final override = videoPauseOverride;
  if (override != null) return override(controller);
  return platformPauseVideo(controller);
}
