import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/update/update_apply.dart';
import 'package:rss_reader/update/update_checker.dart';
import 'package:rss_reader/update/update_dialog.dart';
import 'package:rss_reader/update/update_download.dart';
import 'package:rss_reader/update/update_prefs.dart';

class _MemPrefs implements UpdatePrefs {
  final _m = <String, String>{};

  @override
  Future<String?> read(String key) async => _m[key];

  @override
  Future<void> write(String key, String value) async {
    _m[key] = value;
  }
}

void main() {
  testWidgets('换包被拒时提示允许 App 管理并可重试, 不退出', (tester) async {
    const release = UpdateRelease(
      version: 'v9.9.9',
      pageUrl: 'https://example.com/release',
      assets: [
        UpdateAsset(
            name: 'rssReader_9.9.9.dmg',
            url: 'https://example.com/rssReader_9.9.9.dmg',
            size: 10),
      ],
    );
    final silent = SilentUpdateDownload(
      installSupported: true,
      existingCheck: (name, size) async => '/tmp/fake.dmg',
    );
    silent.ensureStarted(release);
    SilentUpdateDownload.instance = silent;
    UpdateDialog.installOverride =
        (_) async => throw const UpdateReplaceException('Operation not permitted');
    addTearDown(() {
      UpdateDialog.installOverride = null;
      SilentUpdateDownload.instance = SilentUpdateDownload();
    });

    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: UpdateDialog(prefs: _MemPrefs(), release: release))));
    await tester.pump();
    await tester.tap(find.text('立即更新'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.textContaining('App 管理'), findsOneWidget);
    expect(find.textContaining('Operation not permitted'), findsOneWidget);
    expect(find.text('立即更新'), findsOneWidget);
  });
}
