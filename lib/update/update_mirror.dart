import 'dart:developer' as developer;

import 'package:http/http.dart' as http;

import 'update_checker.dart';

const updateMirrorBase = 'https://webdav.kekeyuyin.com/updates';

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