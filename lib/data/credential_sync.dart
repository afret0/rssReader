import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'sync_client.dart';

typedef CredentialApply = Future<void> Function(String value, int updatedAt);

class CredentialSync {
  final AppDb db;
  final CredentialApply? onBiliSessdata;
  final CredentialApply? onWeiboCookie;
  final CredentialApply? onMinifluxConfig;
  static const objectName = 'credentials.json';
  static const biliSessdataKey = 'bili.sessdata';
  static const biliSessdataAtKey = 'bili.sessdataAt';
  static const weiboCookieKey = 'weibo.cookie';
  static const weiboCookieAtKey = 'weibo.cookieAt';
  static const minifluxBaseUrlKey = 'miniflux.baseUrl';
  static const minifluxUsernameKey = 'miniflux.username';
  static const minifluxPasswordKey = 'miniflux.password';
  static const minifluxConfigAtKey = 'miniflux.configAt';

  CredentialSync(
    this.db, {
    this.onBiliSessdata,
    this.onWeiboCookie,
    this.onMinifluxConfig,
  });

  static String encodeMinifluxConfig({
    required String baseUrl,
    required String username,
    required String password,
  }) => jsonEncode({'b': baseUrl, 'u': username, 'p': password});

  static bool validMinifluxConfig(String raw) {
    if (raw.isEmpty) return false;
    try {
      final m = jsonDecode(raw);
      return m is Map<String, dynamic> &&
          m['b'] is String &&
          (m['b'] as String).isNotEmpty &&
          m['u'] is String &&
          (m['u'] as String).isNotEmpty &&
          m['p'] is String &&
          (m['p'] as String).isNotEmpty;
    } on FormatException {
      return false;
    }
  }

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
      _AccountSpec(
        name: 'bili',
        label: 'B站',
        atKey: biliSessdataAtKey,
        read: () async => await db.readSetting(biliSessdataKey) ?? '',
        persist: (v) => db.writeSetting(biliSessdataKey, v),
        apply: onBiliSessdata,
      ),
      _AccountSpec(
        name: 'weibo',
        label: '微博',
        atKey: weiboCookieAtKey,
        read: () async => await db.readSetting(weiboCookieKey) ?? '',
        persist: (v) => db.writeSetting(weiboCookieKey, v),
        apply: onWeiboCookie,
      ),
      _AccountSpec(
        name: 'miniflux',
        label: 'Miniflux',
        atKey: minifluxConfigAtKey,
        read: () async {
          final b = await db.readSetting(minifluxBaseUrlKey) ?? '';
          final u = await db.readSetting(minifluxUsernameKey) ?? '';
          final p = await db.readSetting(minifluxPasswordKey) ?? '';
          if (b.isEmpty || u.isEmpty || p.isEmpty) return '';
          return encodeMinifluxConfig(baseUrl: b, username: u, password: p);
        },
        persist: (v) async {
          final m = jsonDecode(v) as Map<String, dynamic>;
          await db.writeSetting(minifluxBaseUrlKey, m['b'] as String);
          await db.writeSetting(minifluxUsernameKey, m['u'] as String);
          await db.writeSetting(minifluxPasswordKey, m['p'] as String);
        },
        apply: onMinifluxConfig,
        valid: validMinifluxConfig,
      ),
    ];
    final resolved = <String, Map<String, dynamic>>{};
    final pushed = <String>[];
    for (final spec in specs) {
      final local = await spec.read();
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
        final value = entry['s'] as String;
        final valid = spec.valid;
        if (valid != null && !valid(value)) {
          debugPrint('skip, 云端${spec.label}凭证内容非法, 按无远端处理');
        } else {
          remote = value;
          remoteAt = entry['t'] as int;
          remotePresent = true;
        }
      }

      final tieRemoteWins =
          remotePresent &&
          remoteAt == localAt &&
          remote != local &&
          remote.compareTo(local) > 0;
      if (remoteAt > localAt || tieRemoteWins) {
        await spec.persist(remote);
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

class _AccountSpec {
  final String name;
  final String label;
  final String atKey;
  final Future<String> Function() read;
  final Future<void> Function(String value) persist;
  final CredentialApply? apply;
  final bool Function(String value)? valid;

  const _AccountSpec({
    required this.name,
    required this.label,
    required this.atKey,
    required this.read,
    required this.persist,
    required this.apply,
    this.valid,
  });
}
