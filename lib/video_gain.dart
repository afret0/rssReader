import 'dart:async';

import 'package:video_player/video_player.dart';

import 'video_kernel.dart';

export 'video_kernel.dart' show videoGainSupported, videoDisposeUnblocker;

const videoVolumeMax = 1.5;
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

typedef VideoPlayRunner =
    Future<void> Function(VideoPlayerController controller);

VideoPlayRunner? videoPlayOverride;

Future<void> playVideoNow(VideoPlayerController controller) {
  final override = videoPlayOverride;
  if (override != null) return override(controller);
  return platformPlayVideo(controller);
}

typedef VideoSeekRunner =
    Future<void> Function(VideoPlayerController controller, Duration at);

VideoSeekRunner? videoSeekOverride;

Future<void> seekVideoNow(VideoPlayerController controller, Duration at) {
  final override = videoSeekOverride;
  if (override != null) return override(controller, at);
  return platformSeekVideo(controller, at);
}

typedef VideoMuteApplier =
    Future<void> Function(VideoPlayerController controller, bool muted);

VideoMuteApplier? videoMuteOverride;

Future<void> setVideoMuteNow(VideoPlayerController controller, bool muted) {
  final override = videoMuteOverride;
  if (override != null) return override(controller, muted);
  return platformSetVideoMute(controller, muted);
}

typedef VideoSeekTuner =
    Future<void> Function(VideoPlayerController controller);

VideoSeekTuner? videoSeekTuneOverride;

Future<void> tuneVideoSeek(VideoPlayerController controller) {
  final override = videoSeekTuneOverride;
  if (override != null) return override(controller);
  return platformTuneVideoSeek(controller);
}

typedef VideoBufferedReader =
    Future<double> Function(VideoPlayerController controller);

VideoBufferedReader? videoBufferedOverride;

Future<double> videoBufferedSeconds(VideoPlayerController controller) {
  final override = videoBufferedOverride;
  if (override != null) return override(controller);
  return platformVideoBufferedSeconds(controller);
}

typedef VideoCacheSpeedReader =
    Future<double> Function(VideoPlayerController controller);

VideoCacheSpeedReader? videoCacheSpeedOverride;

Future<double> videoCacheSpeed(VideoPlayerController controller) {
  final override = videoCacheSpeedOverride;
  if (override != null) return override(controller);
  return platformVideoCacheSpeed(controller);
}

typedef VideoPlayingProbe =
    Future<bool> Function(VideoPlayerController controller);

VideoPlayingProbe? videoPlayingProbeOverride;

Future<bool> videoActualPlaying(VideoPlayerController controller) {
  final override = videoPlayingProbeOverride;
  if (override != null) return override(controller);
  return platformVideoActualPlaying(controller);
}

typedef VideoFirstFrameWaiter =
    Future<void> Function(VideoPlayerController controller);

VideoFirstFrameWaiter? videoFirstFrameOverride;

Future<void> videoFirstFrame(VideoPlayerController controller) {
  final override = videoFirstFrameOverride;
  if (override != null) return override(controller);
  return platformVideoFirstFrame(controller);
}

typedef VideoSpeedRunner =
    Future<void> Function(VideoPlayerController controller, double rate);

VideoSpeedRunner? videoSpeedOverride;

Future<void> setVideoSpeedNow(
  VideoPlayerController controller,
  double rate,
) {
  final override = videoSpeedOverride;
  if (override != null) return override(controller, rate);
  return platformSetVideoSpeed(controller, rate);
}

Duration videoDisposeUnblockDelay = const Duration(seconds: 3);

Future<void> disposeVideoNow(VideoPlayerController? controller) async {
  if (controller == null) return;
  final unblock = videoDisposeUnblocker(controller);
  unawaited(controller.dispose());
  if (unblock == null) return;
  await Future.delayed(videoDisposeUnblockDelay);
  unblock();
}
