import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../data/fmp4_mux.dart';
import '../data/video_cache.dart';
import '../data/video_cache_engine.dart';
import '../data/video_source.dart';
import '../state/app_store.dart';
import 'video_viewer.dart';

const videoSaveAsDirKey = 'saveAs.videoDir';

Future<Uint8List> Function(List<String> urls, Map<String, String> headers)?
    videoSaveAsFetchOverride;

Future<void> saveVideoAs(
  BuildContext context, {
  required AppStore store,
  required RssVideoRef ref,
  required VideoSession session,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    final stream = await _streamFor(store, ref, session);
    final spec = stream.cache;
    if (spec == null) throw Exception('no cache spec');
    final name = _fileName(ref, stream);
    final lastDir = await store.db.readSetting(videoSaveAsDirKey);
    final initialDir =
        !kIsWeb &&
            lastDir != null &&
            lastDir.isNotEmpty &&
            Directory(lastDir).existsSync()
        ? lastDir
        : null;
    final panelFirst =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    if (panelFirst) {
      await _panelFirst(messenger, store, ref, stream, spec, name, initialDir);
    } else {
      await _bytesFirst(messenger, store, ref, stream, spec, name, initialDir);
    }
  } catch (e) {
    debugPrint('fail, 视频另存为失败, id: ${ref.id}, err: $e');
    messenger.showSnackBar(SnackBar(content: Text('保存失败: $e')));
  }
}

Future<VideoStream> _streamFor(
  AppStore store,
  RssVideoRef ref,
  VideoSession session,
) async {
  final current = session.stream;
  if (current != null && current.cache != null) return current;
  return VideoResolver(store.httpClient).resolve(
    ref,
    quality: current?.quality,
    biliCookie: store.biliSessdata.isEmpty ? null : store.biliSessdata,
    weiboCookie: store.weiboCookie.isEmpty ? null : store.weiboCookie,
  );
}

String _fileName(RssVideoRef ref, VideoStream stream) {
  if (stream.manifestPath != null) {
    return '${ref.provider.name}_${ref.id}.mp4';
  }
  final segment = Uri.tryParse(stream.url)?.pathSegments.lastOrNull ?? '';
  final base = segment.contains('.') ? segment : '${ref.provider.name}_${ref.id}';
  return base.toLowerCase().endsWith('.mp4') ? base : '$base.mp4';
}

Future<Uint8List> _fetchBytes(
  AppStore store,
  List<String> urls,
  Map<String, String> headers,
) async {
  final override = videoSaveAsFetchOverride;
  if (override != null) return override(urls, headers);
  Object? last;
  for (final url in urls) {
    try {
      final resp = await store.httpClient.get(Uri.parse(url), headers: headers);
      if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
      return resp.bodyBytes;
    } catch (e) {
      last = e;
    }
  }
  throw last ?? Exception('no url');
}

Future<Uint8List> _materialize(
  AppStore store,
  RssVideoRef ref,
  VideoStream stream,
  VideoCacheSpec spec,
) async {
  final cached = await _cachedBytes(spec);
  if (cached != null) return cached;
  try {
    return await _downloadAndMerge(store, spec);
  } catch (e) {
    debugPrint(
      'skip, 另存为下载失败重取流一次, id: ${ref.id}, quality: ${spec.quality}, err: $e',
    );
    final fresh = await VideoResolver(store.httpClient).resolve(
      ref,
      quality: stream.quality,
      biliCookie: store.biliSessdata.isEmpty ? null : store.biliSessdata,
      weiboCookie: store.weiboCookie.isEmpty ? null : store.weiboCookie,
    );
    final freshSpec = fresh.cache;
    if (freshSpec == null) rethrow;
    return _downloadAndMerge(store, freshSpec);
  }
}

Future<Uint8List> _downloadAndMerge(AppStore store, VideoCacheSpec spec) async {
  final parts = <Uint8List>[];
  for (final part in spec.parts) {
    parts.add(await _fetchBytes(store, part.urls, spec.headers));
  }
  if (parts.length == 1) return parts.first;
  return muxFmp4(parts);
}

Future<Uint8List?> _cachedBytes(VideoCacheSpec spec) async {
  if (kIsWeb) return null;
  try {
    final hit = await videoCache.lookup(spec.videoKey, quality: spec.quality);
    if (hit == null) return null;
    final dir = File(Uri.parse(hit.url).toFilePath()).parent.path;
    final hash = VideoCache.hashOf(spec.videoKey, spec.quality);
    final files = <File>[
      for (final part in spec.parts) File('$dir/${_partFileName(hash, part.role)}'),
    ];
    for (final f in files) {
      if (!f.existsSync()) return null;
    }
    if (files.length == 1) return files.first.readAsBytesSync();
    return muxFmp4([for (final f in files) f.readAsBytesSync()]);
  } catch (e) {
    debugPrint('skip, 另存为查缓存失败回落下载, key: ${spec.videoKey}, err: $e');
    return null;
  }
}

String _partFileName(String hash, String role) => switch (role) {
  videoCacheRoleVideo => 'vc_${hash}_v.m4s',
  videoCacheRoleAudio => 'vc_${hash}_a.m4s',
  _ => 'vc_$hash.mp4',
};

Future<void> _panelFirst(
  ScaffoldMessengerState messenger,
  AppStore store,
  RssVideoRef ref,
  VideoStream stream,
  VideoCacheSpec spec,
  String name,
  String? initialDir,
) async {
  final download = _materialize(store, ref, stream, spec);
  Uri? target;
  try {
    target = await FilePicker.saveFile(
      dialogTitle: '保存视频',
      fileName: name,
      bytes: Uint8List(0),
      initialDirectory: initialDir,
    );
  } catch (e) {
    unawaited(download.then((_) {}, onError: (_) {}));
    debugPrint('fail, 另存为保存面板打开失败, id: ${ref.id}, err: $e');
    messenger.showSnackBar(SnackBar(content: Text('保存失败: $e')));
    return;
  }
  if (target == null) {
    unawaited(download.then((_) {}, onError: (_) {}));
    debugPrint('skip, 另存为已取消, 在途下载作废, id: ${ref.id}');
    return;
  }
  final path = target.toFilePath();
  try {
    final bytes = await download;
    await File(path).writeAsBytes(bytes);
    await _rememberDir(store, path);
    messenger.showSnackBar(const SnackBar(content: Text('已保存')));
  } catch (e) {
    debugPrint('fail, 视频另存为失败, id: ${ref.id}, path: $path, err: $e');
    _deleteEmptyPlaceholder(path);
    messenger.showSnackBar(SnackBar(content: Text('保存失败: $e')));
  }
}

Future<void> _bytesFirst(
  ScaffoldMessengerState messenger,
  AppStore store,
  RssVideoRef ref,
  VideoStream stream,
  VideoCacheSpec spec,
  String name,
  String? initialDir,
) async {
  final bytes = await _materialize(store, ref, stream, spec);
  final target = await FilePicker.saveFile(
    dialogTitle: '保存视频',
    fileName: name,
    bytes: bytes,
    initialDirectory: initialDir,
  );
  if (target == null) {
    debugPrint('skip, 另存为已取消, id: ${ref.id}');
    return;
  }
  await _rememberDir(store, target.toFilePath());
  messenger.showSnackBar(const SnackBar(content: Text('已保存')));
}

Future<void> _rememberDir(AppStore store, String path) async {
  final dir = File(path).parent.path;
  await store.db.writeSetting(videoSaveAsDirKey, dir);
}

void _deleteEmptyPlaceholder(String path) {
  try {
    final file = File(path);
    if (file.existsSync() && file.lengthSync() == 0) file.deleteSync();
  } catch (e) {
    debugPrint('skip, 另存为空占位文件清理失败, path: $path, err: $e');
  }
}