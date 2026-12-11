import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_version.dart';
import 'update_checker.dart';
import 'update_dialog.dart';
import 'update_download.dart';
import 'update_installer.dart';
import 'update_mirror.dart';
import 'update_prefs.dart';

bool _silentCheckRunning = false;

Future<void> checkUpdateSilently(UpdatePrefs prefs, BuildContext context,
    {Future<UpdateRelease?> Function()? fetcher}) async {
  if (kIsWeb) return;
  if (_silentCheckRunning) {
    developer.log('skip, 已有一轮静默检查在途, 不重叠检查');
    return;
  }
  _silentCheckRunning = true;
  try {
    final current = await loadAppVersion();
    final release = await (fetcher ?? fetchLatestRelease)();
    if (release == null || !context.mounted) return;
    final skipped = await prefs.read(updateSkippedVersionKey);
    if (!shouldUpdate(current, release.version, skipped)) {
      developer.log(
          'skip, 启动检查无需提醒, current: $current, latest: ${release.version}, skipped: ${skipped ?? ''}');
      return;
    }
    if (!context.mounted) return;
    developer.log('hit, 检查发现新版本, 先静默下载, latest: ${release.version}');
    final silent = SilentUpdateDownload.instance;
    silent.ensureStarted(release);
    if (!silent.matches(release)) {
      developer.log(
          'skip, 当前平台无应用内更新包, 直接提醒打开下载页, platform: $updatePlatform');
      await _promptOnce(prefs, context, release,
          () => showUpdateDialog(context, prefs: prefs, release: release));
      return;
    }
    try {
      await silent.waitReady();
    } catch (err) {
      developer.log(
          'skip, 更新包未下载完成不提醒, version: ${release.version}, err: $err');
      return;
    }
    if (!context.mounted) return;
    await _promptOnce(prefs, context, release,
        () => showUpdateDialog(context, prefs: prefs, release: release));
  } finally {
    _silentCheckRunning = false;
  }
}

Future<void> _promptOnce(UpdatePrefs prefs, BuildContext context,
    UpdateRelease release, Future<void> Function() show) async {
  final prompted = await prefs.read(updatePromptedVersionKey);
  if (prompted == release.version) {
    developer.log('skip, 该版本已提醒过不重复弹, version: ${release.version}');
    return;
  }
  final skipped = await prefs.read(updateSkippedVersionKey);
  if (skipped != null && compareVersions(release.version, skipped) == 0) {
    developer.log('skip, 该版本已被跳过不提醒, version: ${release.version}');
    return;
  }
  if (!context.mounted) return;
  await prefs.write(updatePromptedVersionKey, release.version);
  developer.log('done, 更新包就绪弹升级提醒, version: ${release.version}');
  await show();
}

Future<void> checkUpdateManually(BuildContext context, UpdatePrefs prefs) async {
  final messenger = ScaffoldMessenger.of(context);
  messenger.showSnackBar(const SnackBar(
    content: Text('正在检查更新…'),
    duration: Duration(seconds: 30),
  ));
  final current = await loadAppVersion();
  final release = await fetchLatestRelease();
  messenger.hideCurrentSnackBar();
  if (!context.mounted) return;
  if (release == null) {
    messenger.showSnackBar(
        const SnackBar(content: Text('检查更新失败，请稍后重试')));
    return;
  }
  if (compareVersions(release.version, current) > 0) {
    if (!canInstallInApp) {
      developer.log(
          'hit, 手动检查发现新版本但当前平台不支持应用内更新, latest: ${release.version}, platform: $updatePlatform');
      messenger.showSnackBar(SnackBar(
          content: Text('发现新版本 v${release.version}，已在浏览器打开下载页')));
      await openExternalUrl(release.pageUrl);
      return;
    }
    SilentUpdateDownload.instance.ensureStarted(release);
    if (!context.mounted) return;
    await showUpdateDialog(context, prefs: prefs, release: release);
  } else {
    developer.log('done, 手动检查已是最新, current: $current');
    messenger.showSnackBar(SnackBar(content: Text('已是最新版本 $current')));
  }
}