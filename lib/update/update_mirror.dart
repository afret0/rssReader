import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'update_checker.dart';
import 'update_installer.dart';

const updateMirrorBase = 'https://webdav.kekeyuyin.com/updates/rssreader';
const updateRepoDownloadBase =
    'https://github.com/afret0/rssReader/releases/download';

Future<UpdateRelease?> fetchLatestRelease({
  http.Client? client,
  String? platform,
}) async {
  if (kIsWeb) return fetchLatestGithubRelease(client: client);
  final target = platform ?? updatePlatform;
  final mirror = await fetchLatestMirrorRelease(client: client);
  if (mirror != null && mirror.assetFor(target) != null) return mirror;
  if (mirror != null) {
    developer.log(
        'skip, 镜像最新版缺当前平台完整包回落 GitHub, version: ${mirror.version}, platform: $target');
  }
  return fetchLatestGithubRelease(client: client);
}

Future<UpdateRelease?> fetchLatestMirrorRelease({http.Client? client}) async {
  final c = client ?? http.Client();
  try {
    final root =
        await _mirrorJson(c, '${UpdateMirror.baseUrl}/?json');
    if (root == null) return null;
    String? best;
    for (final p in _mirrorPaths(root)) {
      if (p['path_type'] != 'Dir') continue;
      final name = p['name'];
      if (name is! String || parseVersionParts(name) == null) continue;
      if (best == null || compareVersions(name, best) > 0) best = name;
    }
    if (best == null) {
      developer.log('skip, 镜像无版本目录');
      return null;
    }
    final dir =
        await _mirrorJson(c, '${UpdateMirror.baseUrl}/$best/?json');
    if (dir == null) return null;
    final paths = _mirrorPaths(dir);
    final sidecars = <String>{
      for (final p in paths)
        if (p['path_type'] == 'File' && p['name'] is String)
          (p['name'] as String).endsWith('.sha256') ? p['name'] as String : '',
    }..remove('');
    final assets = <UpdateAsset>[];
    for (final p in paths) {
      if (p['path_type'] != 'File') continue;
      final name = p['name'];
      if (name is! String || !name.startsWith('rssReader_')) continue;
      if (!sidecars.contains('$name.sha256')) continue;
      final size = (p['size'] as num?)?.toInt() ?? 0;
      if (size <= 0) continue;
      assets.add(UpdateAsset(
        name: name,
        url: '$updateRepoDownloadBase/v$best/$name',
        size: size,
      ));
    }
    if (assets.isEmpty) {
      developer.log('skip, 镜像版本目录无完整包, version: $best');
      return null;
    }
    developer.log(
        'hit, 镜像版本检查命中, version: $best, assets: ${assets.length}');
    return UpdateRelease(
      version: best,
      pageUrl: updateRepoReleasePage,
      assets: assets,
    );
  } catch (err) {
    developer.log('skip, 镜像版本检查失败回落 GitHub, err: $err');
    return null;
  } finally {
    if (client == null) c.close();
  }
}

Future<Map<String, dynamic>?> _mirrorJson(http.Client c, String url) async {
  final res =
      await c.get(Uri.parse(url)).timeout(const Duration(seconds: 8));
  if (res.statusCode != 200) {
    developer.log('skip, 镜像目录列举非 200, url: $url, status: ${res.statusCode}');
    return null;
  }
  final json = jsonDecode(utf8.decode(res.bodyBytes));
  return json is Map<String, dynamic> ? json : null;
}

List<Map<String, dynamic>> _mirrorPaths(Map<String, dynamic> json) {
  final raw = json['paths'];
  if (raw is! List) return const [];
  return raw.whereType<Map<String, dynamic>>().toList();
}

class UpdateMirror {
  static String baseUrl = updateMirrorBase;

  static Future<String?> resolve(String version, UpdateAsset asset,
      {http.Client? client}) async {
    final url = '$baseUrl/$version/${asset.name}';
    final c = client ?? http.Client();
    try {
      final sumRes = await c
          .get(Uri.parse('$url.sha256'))
          .timeout(const Duration(seconds: 8));
      if (sumRes.statusCode == 200 &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(sumRes.body.trim())) {
        final head =
            await c.head(Uri.parse(url)).timeout(const Duration(seconds: 8));
        final len = int.tryParse(head.headers['content-length'] ?? '');
        if (head.statusCode == 200 && len != null && len > 0) {
          developer.log(
              'hit, 镜像更新包可用(sha256 副文件自证), version: $version, name: ${asset.name}, bytes: $len');
          return url;
        }
      }
      final res =
          await c.head(Uri.parse(url)).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) {
        developer.log(
            'skip, 镜像无此更新包回落 GitHub, version: $version, name: ${asset.name}, status: ${res.statusCode}');
        return null;
      }
      final len = int.tryParse(res.headers['content-length'] ?? '');
      if (asset.size > 0 && len != asset.size) {
        developer.log(
            'skip, 镜像更新包大小不符回落 GitHub, version: $version, name: ${asset.name}, mirror: ${len ?? -1}, github: ${asset.size}');
        return null;
      }
      developer.log('hit, 镜像更新包可用, version: $version, name: ${asset.name}');
      return url;
    } catch (err) {
      developer.log('skip, 镜像探测失败回落 GitHub, version: $version, err: $err');
      return null;
    } finally {
      if (client == null) c.close();
    }
  }
}