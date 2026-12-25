import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_media_kit/video_player_media_kit.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'video_command_gate.dart';

void installVideoKernel() {
  if (Platform.isMacOS || Platform.isAndroid) {
    VideoPlayerMediaKit.ensureInitialized(android: true, macOS: true);
  }
}

bool get videoGainSupported => Platform.isMacOS || Platform.isAndroid;

Future<void> platformPauseVideo(VideoPlayerController controller) async {
  NativePlayer? native;
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) native = platform;
  }
  await runVideoCommand(
    controller: controller,
    action: 'pause',
    native: native == null
        ? null
        : (isCurrent) => _nativeCommand(native!, false, isCurrent),
    syncController: controller.pause,
  );
}

Future<void> platformPlayVideo(VideoPlayerController controller) async {
  NativePlayer? native;
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) native = platform;
  }
  await runVideoCommand(
    controller: controller,
    action: 'play',
    native: native == null
        ? null
        : (isCurrent) => _nativeCommand(native!, true, isCurrent),
    syncController: controller.play,
  );
}

Future<void> _nativeCommand(
  NativePlayer native,
  bool play,
  bool Function() isCurrent,
) async {
  await native.waitForPlayerInitialization;
  await native.waitForVideoControllerInitializationIfAttached;
  if (!isCurrent()) {
    debugPrint('skip, 丢弃过期播放指令, action: ${play ? 'play' : 'pause'}');
    return;
  }
  if (play) {
    await native.setProperty('mute', 'no');
    unawaited(native.play(synchronized: false));
  } else {
    unawaited(native.pause(synchronized: false));
  }
}

Future<void> platformSeekVideo(
  VideoPlayerController controller,
  Duration at,
) async {
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) {
      unawaited(platform.seek(at, synchronized: false));
    }
  }
  await controller.seekTo(at);
}

Future<void> platformSetVideoMute(
  VideoPlayerController controller,
  bool muted,
) async {
  if (!(Platform.isMacOS || Platform.isAndroid)) return;
  final platform = _mediaKitPlayer(controller)?.platform;
  if (platform is! NativePlayer) return;
  await platform.setProperty('mute', muted ? 'yes' : 'no');
}

Future<void> platformSetVideoSpeed(
  VideoPlayerController controller,
  double rate,
) async {
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) {
      unawaited(platform.setRate(rate, synchronized: false));
    }
  }
  await controller.setPlaybackSpeed(rate);
}

final _seekFramedropReady = Expando<bool>();

Future<void> platformTuneVideoSeek(VideoPlayerController controller) async {
  if (!Platform.isMacOS && !Platform.isAndroid) return;
  final platform = _mediaKitPlayer(controller)?.platform;
  if (platform is! NativePlayer) {
    debugPrint(
      'skip, 快进跳帧设置不可用, platform: ${platform.runtimeType}',
    );
    return;
  }
  if (_seekFramedropReady[platform] == true) return;
  await platform.setProperty('hr-seek-framedrop', 'yes');
  await platform.setProperty('audio-buffer', '0.5');
  await platform.setProperty('cache-secs', '60');
  await platform.setProperty('cache-pause-wait', '3');
  _seekFramedropReady[platform] = true;
}

Future<bool> platformVideoActualPlaying(
  VideoPlayerController controller,
) async {
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) {
      try {
        final v = await platform.getProperty(
          'pause',
          waitForInitialization: false,
        );
        if (v == 'yes') return false;
        if (v == 'no') return true;
      } catch (_) {}
    }
  }
  return controller.value.isPlaying;
}

Future<double> platformVideoCacheSpeed(VideoPlayerController controller) async {
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) {
      try {
        final v = await platform.getProperty('cache-speed');
        return double.tryParse(v) ?? 0;
      } catch (_) {
        return 0;
      }
    }
  }
  return 0;
}

Future<double> platformVideoBufferedSeconds(
  VideoPlayerController controller,
) async {
  if (Platform.isMacOS || Platform.isAndroid) {
    final platform = _mediaKitPlayer(controller)?.platform;
    if (platform is NativePlayer) {
      try {
        final v = await platform.getProperty('demuxer-cache-time');
        return double.tryParse(v) ?? double.infinity;
      } catch (_) {
        return double.infinity;
      }
    }
  }
  return double.infinity;
}

final _volumeMaxReady = Expando<bool>();

VideoController? _mediaKitVideoController(VideoPlayerController controller) {
  try {
    final view = VideoPlayerPlatform.instance.buildViewWithOptions(
      // ignore: invalid_use_of_visible_for_testing_member
      VideoViewOptions(playerId: controller.playerId),
    );
    if (view is Video) return view.controller;
  } catch (e) {
    debugPrint('skip, 取 media_kit player 失败, err: $e');
  }
  return null;
}

Player? _mediaKitPlayer(VideoPlayerController controller) =>
    _mediaKitVideoController(controller)?.player;

Future<void> platformVideoFirstFrame(VideoPlayerController controller) async {
  if (!Platform.isMacOS && !Platform.isAndroid) return;
  final vc = _mediaKitVideoController(controller);
  if (vc == null) return;
  await vc.waitUntilFirstFrameRendered;
}

Future<void> platformApplyVideoGain(
  VideoPlayerController controller,
  double gain,
  double maxGain,
) async {
  if (!controller.value.isInitialized) return;
  if (videoGainSupported) {
    final player = _mediaKitPlayer(controller);
    final platform = player?.platform;
    if (player != null && platform is NativePlayer) {
      if (_volumeMaxReady[player] != true) {
        await platform.setProperty('volume-max', '${maxGain * 100}');
        _volumeMaxReady[player] = true;
      }
      await platform.setProperty('volume', '${gain * 100}');
      return;
    }
    debugPrint(
      'skip, 音量放大不可用回落 100% 封顶, gain: $gain, max: $maxGain, '
      'player: ${player != null}, native: ${platform is NativePlayer}',
    );
  }
  await controller.setVolume(gain.clamp(0.0, 1.0));
}
void Function()? videoDisposeUnblocker(VideoPlayerController controller) {
  if (!(Platform.isMacOS || Platform.isAndroid)) return null;
  final platform = _mediaKitPlayer(controller)?.platform;
  if (platform is! NativePlayer) return null;
  return () {
    if (!platform.videoControllerCompleter.isCompleted) {
      platform.videoControllerCompleter.complete();
    }
  };
}
