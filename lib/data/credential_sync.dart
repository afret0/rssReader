import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'sync_client.dart';

class CredentialSync {
  final AppDb db;
  final Future<void> Function(String sessdata, int updatedAt)? onBiliSessdata;
  static const objectName = 'credentials.json';
  static const biliSessdataKey = 'bili.sessdata';
  static const biliSessdataAtKey = 'bili.sessdataAt';

  CredentialSync(this.db, {this.onBiliSessdata});

  Future<void> sync(
    HistorySyncClient client, {
    required String device,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final local = await db.readSetting(biliSessdataKey) ?? '';
    var localAt =
        int.tryParse(await db.readSetting(biliSessdataAtKey) ?? '') ?? 0;
    if (local.isNotEmpty && localAt == 0) {
      localAt = now;
      await db.writeSetting(biliSessdataAtKey, '$localAt');
      debugPrint('hit, 既有B站登录迁移打时间戳, at: $localAt');
    }

    var remote = '';
    var remoteAt = 0;
    var remotePresent = false;
    final raw = await client.getRootObject(objectName);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        final accounts = decoded is Map<String, dynamic>
            ? decoded['a']
            : null;
        final bili = accounts is Map<String, dynamic> ? accounts['bili'] : null;
        if (bili is Map && bili['s'] is String && bili['t'] is int) {
          remote = bili['s'] as String;
          remoteAt = bili['t'] as int;
          remotePresent = true;
        }
      } on FormatException {
        debugPrint('skip, 云端凭证解析失败, 按无远端处理');
      }
    }

    final tieRemoteWins =
        remotePresent &&
        remoteAt == localAt &&
        remote != local &&
        remote.compareTo(local) > 0;
    if (remoteAt > localAt || tieRemoteWins) {
      await db.writeSetting(biliSessdataKey, remote);
      await db.writeSetting(biliSessdataAtKey, '$remoteAt');
      final callback = onBiliSessdata;
      if (callback != null) await callback(remote, remoteAt);
      debugPrint(
        'done, B站登录态同步自云端, loggedIn: ${remote.isNotEmpty}, '
        'at: $remoteAt, localAt: $localAt',
      );
      return;
    }

    final tieLocalWins =
        remotePresent &&
        remoteAt == localAt &&
        remote != local &&
        local.compareTo(remote) > 0;
    if (localAt > remoteAt || (!remotePresent && localAt > 0) || tieLocalWins) {
      await client.putRootObject(
        objectName,
        jsonEncode({
          'v': 1,
          'a': {
            'bili': {'s': local, 't': localAt},
          },
          'device': device,
        }),
      );
      debugPrint(
        'done, B站登录态上传云端, loggedIn: ${local.isNotEmpty}, '
        'at: $localAt, remoteAt: $remoteAt',
      );
    }
  }
}
