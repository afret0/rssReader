import 'package:video_player/video_player.dart';

void installVideoKernel() {}

bool get videoGainSupported => false;

Future<void> platformPauseVideo(VideoPlayerController controller) async {
  await controller.pause();
}

Future<void> platformPlayVideo(VideoPlayerController controller) async {
  await controller.play();
}

Future<void> platformSeekVideo(
  VideoPlayerController controller,
  Duration at,
) async {
  await controller.seekTo(at);
}

Future<void> platformSetVideoSpeed(
  VideoPlayerController controller,
  double rate,
) async {
  await controller.setPlaybackSpeed(rate);
}

Future<void> platformSetVideoMute(
  VideoPlayerController controller,
  bool muted,
) async {}

Future<void> platformTuneVideoSeek(VideoPlayerController controller) async {}

Future<double> platformVideoBufferedSeconds(
  VideoPlayerController controller,
) async => double.infinity;

Future<double> platformVideoCacheSpeed(VideoPlayerController controller) async =>
    0;

Future<bool> platformVideoActualPlaying(VideoPlayerController controller) async =>
    controller.value.isPlaying;

Future<void> platformVideoFirstFrame(VideoPlayerController controller) async {}

Future<void> platformApplyVideoGain(
  VideoPlayerController controller,
  double gain,
  double maxGain,
) async {
  if (!controller.value.isInitialized) return;
  await controller.setVolume(gain.clamp(0.0, 1.0));
}
void Function()? videoDisposeUnblocker(VideoPlayerController controller) => null;
