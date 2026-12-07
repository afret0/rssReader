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

Future<void> checkUpdateSilently(UpdatePrefs prefs, BuildContext context,
    {Future<UpdateRelease?> Function()? fetcher}) async {
  if (kIsWeb) return;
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
  final already = SilentUpdateDownload.instance.matches(release);
  developer.log(
      'hit, 启动检查发现新版本, latest: ${release.version}, already: $already');
  SilentUpdateDownload.instance.ensureStarted(release);
  if (already) {
    developer.log('skip, 该版本已提醒过且在途, 不重复弹提醒, version: ${release.version}');
    return;
  }
  final colors = Theme.of(context).colorScheme;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    duration: const Duration(seconds: 12),
    content: Row(
      children: [
        Expanded(child: Text('发现新版本 v${release.version}')),
        TextButton(
          onPressed: () async {
            await prefs.write(updateSkippedVersionKey, release.version);
            final silent = SilentUpdateDownload.instance;
            if (silent.matches(release)) silent.cancel();
            developer.log(
                'done, 启动提醒里跳过版本, version: ${release.version}');
            if (context.mounted) {
              ScaffoldMessenger.of(context).hideCurrentSnackBar();
            }
          },
          child: Text('跳过',
              style: TextStyle(color: colors.onSurfaceVariant)),
        ),
        TextButton(
          onPressed: () {
            ScaffoldMessenger.of(context).hideCurrentSnackBar();
            showUpdateDialog(context, prefs: prefs, release: release);
          },
          child: Text('查看', style: TextStyle(color: colors.primary)),
        ),
      ],
    ),
  ));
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