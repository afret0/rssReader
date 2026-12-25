import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

final Expando<int> _commandTokens = Expando<int>('videoCommandToken');
int _nextCommandToken = 0;

bool videoCommandIsCurrent(VideoPlayerController controller, int token) =>
    _commandTokens[controller] == token;

Future<void> runVideoCommand({
  required VideoPlayerController controller,
  required String action,
  required Future<void> Function(bool Function() isCurrent)? native,
  required Future<void> Function() syncController,
}) async {
  final token = ++_nextCommandToken;
  _commandTokens[controller] = token;
  bool isCurrent() => videoCommandIsCurrent(controller, token);
  if (native != null) unawaited(native(isCurrent));
  await syncController();
  if (native == null) return;
  if (!isCurrent()) {
    debugPrint('skip, 丢弃过期播放指令尾部重断言, action: $action');
    return;
  }
  unawaited(native(isCurrent));
}