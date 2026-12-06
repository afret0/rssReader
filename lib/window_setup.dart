import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import 'window_metrics.dart';

const windowResizeSaveDelay = Duration(milliseconds: 800);
const windowTitle = 'rssReader';

bool get isDesktopWindow =>
    !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

Future<void> setupWindow({
  required Future<String?> Function(String) read,
  required Future<void> Function(String, String) write,
}) async {
  if (!isDesktopWindow) {
    developer.log('skip, 非桌面原生平台不做窗口记忆');
    return;
  }
  final controller = WindowSizeController(read: read, write: write);
  await controller.init();
}

class WindowSizeController {
  WindowSizeController({required this.read, required this.write});

  final Future<String?> Function(String) read;
  final Future<void> Function(String, String) write;
  Window? _window;
  ListenerId? _listenerId;
  Timer? _saveTimer;
  Size? _lastKnownSize;

  Future<void> init() async {
    final all = WindowManager.instance.getAll();
    final window =
        WindowManager.instance.getCurrent() ?? (all.isEmpty ? null : all.first);
    if (window == null) {
      developer.log('fail, 取不到窗口, windowCount: ${all.length}');
      for (final candidate in all) {
        candidate.show();
        candidate.dispose();
      }
      return;
    }
    _window = window;
    window.title = windowTitle;
    final displays = WidgetsBinding.instance.platformDispatcher.displays;
    if (displays.isEmpty) {
      developer.log('fail, 取不到显示器信息跳过尺寸记忆, displayCount: 0');
      window.show();
      window.focus();
      return;
    }
    final display = displays.first;
    final screen = Size(display.size.width / display.devicePixelRatio,
        display.size.height / display.devicePixelRatio);
    final saved = parseWindowSize(await read(windowSizeSettingKey));
    final target = saved == null
        ? scaledDefaultWindowSize(screen)
        : fitWindowSize(saved, screen);
    final originX = (screen.width - target.width) / 2;
    final originY = (screen.height - target.height) / 2;
    developer.log(
        'hit, 启动窗口尺寸, screen: $screen, saved: $saved, target: $target, originX: $originX, originY: $originY');
    window.bounds =
        Rect.fromLTWH(originX, originY, target.width, target.height).toNative();
    window.show();
    window.focus();
    _lastKnownSize = target;
    _listenerId = window.addListener(_onWindowEvent);
  }

  void dispose() {
    _saveTimer?.cancel();
    final window = _window;
    final listenerId = _listenerId;
    if (window != null && listenerId != null) {
      window.removeListener(listenerId);
    }
    window?.dispose();
  }

  void _onWindowEvent(WindowEvent event) {
    if (event is WindowResizedEvent ||
        event is WindowRestoredEvent ||
        event is WindowExitedFullScreenEvent) {
      _scheduleSave();
    } else if (event is WindowMaximizedEvent ||
        event is WindowMinimizedEvent ||
        event is WindowEnteredFullScreenEvent) {
      _saveTimer?.cancel();
    }
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(windowResizeSaveDelay, _saveSize);
  }

  Future<void> _saveSize() async {
    final window = _window;
    if (window == null) return;
    final maximized = window.isMaximized;
    final minimized = window.isMinimized;
    final fullScreen = window.isFullScreen;
    if (maximized || minimized || fullScreen) {
      developer.log(
          'skip, 特殊窗口状态不记尺寸, maximized: $maximized, minimized: $minimized, fullScreen: $fullScreen');
      return;
    }
    final size = window.size.toSize();
    if (size == _lastKnownSize) {
      developer.log('skip, 窗口尺寸未变化不落库, size: $size');
      return;
    }
    _lastKnownSize = size;
    await write(windowSizeSettingKey, formatWindowSize(size));
    developer.log('done, 记录窗口尺寸, size: $size');
  }
}