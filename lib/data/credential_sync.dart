import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'sync_client.dart';

class CredentialSync {
  final AppDb db;
  final Future<void> Function(String sessdata, int updatedAt)? onBiliSessdata;
  final Future<void> Function(String cookie, int updatedAt)? onWeiboCookie;
  static const objectName = 'credentials.json';
  static const biliSessdataKey = 'bili.sessdata';
  static const biliSessdataAtKey = 'bili.sessdataAt';
  static const weiboCookieKey = 'weibo.cookie';
  static const weiboCookieAtKey = 'weibo.cookieAt';

  CredentialSync(this.db, {this.onBiliSessdata, this.onWeiboCookie});

  Future<void> sync(
    HistorySyncClient client, {
    required String device,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;

    final remoteAccounts = <String, dynamic>{};
    final raw = await client.getRootObject(objectName);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        final accounts = decoded is Map<String, dynamic> ? decoded['a'] : null;
        if (accounts is Map<String, dynamic>) remoteAccounts.addAll(accounts);
      } on FormatException {
        debugPrint('skip, 云端凭证解析失败, 按无远端处理');
      }
    }

    final specs = [
      (
        name: 'bili',
        label: 'B站',
        key: biliSessdataKey,
        atKey: biliSessdataAtKey,
        apply: onBiliSessdata,
      ),
      (
        name: 'weibo',
        label: '微博',
        key: weiboCookieKey,
        atKey: weiboCookieAtKey,
        apply: onWeiboCookie,
      ),
    ];
    final resolved = <String, Map<String, dynamic>>{};
    final pushed = <String>[];
    for (final spec in specs) {
      final local = await db.readSetting(spec.key) ?? '';
      var localAt = int.tryParse(await db.readSetting(spec.atKey) ?? '') ?? 0;
      if (local.isNotEmpty && localAt == 0) {
        localAt = now;
        await db.writeSetting(spec.atKey, '$localAt');
        debugPrint('done, 既有${spec.label}登录迁移打时间戳, at: $localAt');
      }

      var remote = '';
      var remoteAt = 0;
      var remotePresent = false;
      final entry = remoteAccounts[spec.name];
      if (entry is Map && entry['s'] is String && entry['t'] is int) {
        remote = entry['s'] as String;
        remoteAt = entry['t'] as int;
        remotePresent = true;
      }

      final tieRemoteWins =
          remotePresent &&
          remoteAt == localAt &&
          remote != local &&
          remote.compareTo(local) > 0;
      if (remoteAt > localAt || tieRemoteWins) {
        await db.writeSetting(spec.key, remote);
        await db.writeSetting(spec.atKey, '$remoteAt');
        final callback = spec.apply;
        if (callback != null) await callback(remote, remoteAt);
        resolved[spec.name] = {'s': remote, 't': remoteAt};
        debugPrint(
          'done, ${spec.label}登录态同步自云端, loggedIn: ${remote.isNotEmpty}, '
          'at: $remoteAt, localAt: $localAt',
        );
        continue;
      }

      final tieLocalWins =
          remotePresent &&
          remoteAt == localAt &&
          remote != local &&
          local.compareTo(remote) > 0;
      if (localAt > remoteAt || (!remotePresent && localAt > 0) || tieLocalWins) {
        pushed.add(spec.name);
      }
      if (localAt > 0 || remotePresent) {
        resolved[spec.name] = {'s': local, 't': localAt};
      }
    }

    if (pushed.isNotEmpty) {
      await client.putRootObject(
        objectName,
        jsonEncode({
          'v': 1,
          'a': {...remoteAccounts, ...resolved},
          'device': device,
        }),
      );
      debugPrint('done, 登录凭证上传云端, pushed: ${pushed.join(',')}');
    }
  }
}
