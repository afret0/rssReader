import 'package:video_player/video_player.dart';

void installVideoKernel() {}

bool get videoGainSupported => false;

Future<void> platformPauseVideo(VideoPlayerController controller) async {
  await controller.pause();
}

Future<void> platformApplyVideoGain(
  VideoPlayerController controller,
  double gain,
  double maxGain,
) async {
  if (!controller.value.isInitialized) return;
  await controller.setVolume(gain.clamp(0.0, 1.0));
}