import 'package:flutter/services.dart' show rootBundle;

const appVersionAssetKey = 'pubspec.yaml';

String parseAppVersion(String pubspecText) {
  final match = RegExp(r'^version:\s*([^\s+]+)', multiLine: true)
      .firstMatch(pubspecText);
  return match == null ? '' : 'v${match.group(1)}';
}

Future<String> Function()? updateCurrentVersionOverride;

Future<String> loadAppVersion() async {
  final override = updateCurrentVersionOverride;
  if (override != null) return override();
  try {
    return parseAppVersion(await rootBundle.loadString(appVersionAssetKey));
  } catch (_) {
    return '';
  }
}