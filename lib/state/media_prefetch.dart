import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../data/bili_manifest.dart';
import '../data/image_cache_engine.dart';
import '../data/video_cache_engine.dart';
import '../data/video_source.dart';
import '../ui/image_fallback.dart';
import '../ui/reader.dart';
import 'app_store.dart';

const prefetchVideoGap = Duration(seconds: 3);
const prefetchVideoJitter = Duration(seconds: 2);
const prefetchFailStreakLimit = 3;
const prefetchFailCooldown = Duration(seconds: 120);

class MediaPrefetch {
  Duration videoGap = prefetchVideoGap;
  Duration videoJitter = prefetchVideoJitter;
  Duration failCooldown = prefetchFailCooldown;
  final Random _random = Random();
  final Set<String> _videoAttempted = {};
  bool _running = false;
  bool _pending = false;
  int _failStreak = 0;
  bool _articleRunning = false;
  String? _articlePending;

  void kick(AppStore store) {
    if (kIsWeb || !store.mediaPrefetchEnabled) return;
    _pending = true;
    if (_running) return;
    _running = true;
    unawaited(_runLoop(store));
  }

  Future<void> run(AppStore store) async {
    if (_running) {
      _pending = true;
      return;
    }
    _pending = true;
    _running = true;
    await _runLoop(store);
  }

  /// 视频只预取当前正在读的这篇（用户 2026-12-18 拍板），图片仍全量未读。
  void kickArticle(AppStore store, String id) {
    if (kIsWeb || !store.mediaPrefetchEnabled) return;
    _articlePending = id;
    if (_articleRunning) return;
    _articleRunning = true;
    unawaited(_articleLoop(store));
  }

  Future<void> runArticle(AppStore store, String id) async {
    if (_articleRunning) {
      _articlePending = id;
      return;
    }
    _articlePending = id;
    _articleRunning = true;
    await _articleLoop(store);
  }

  Future<void> _articleLoop(AppStore store) async {
    try {
      await imageDiskCache.init();
      while (_articlePending != null) {
        final id = _articlePending!;
        _articlePending = null;
        if (!store.mediaPrefetchEnabled) break;
        if (!imageDiskCache.ready) break;
        await _articleRound(store, id);
      }
    } catch (e) {
      debugPrint('fail, 当前文章媒体预取失败, err: $e');
    } finally {
      _articleRunning = false;
    }
  }

  Future<void> _articleRound(AppStore store, String id) async {
    if (!videoCache.allowCellular && await videoCache.isMetered()) {
      debugPrint('skip, 蜂窝网络跳过当前文章预取, id: $id');
      return;
    }
    final a = await store.db.articleById(id);
    if (a == null) return;
    final holder = LinkCursorHolder();
    final videos = <RssVideoRef>[];
    final seen = <String>{};
    try {
      final blocks = parseHtmlBlocks(
        a.contentHtml,
        holder,
        articleLink: a.link,
      );
      for (final b in blocks) {
        if (b.kind == BlockKind.image && b.imageUrl.isNotEmpty) {
          _enqueueImage(b.imageUrl);
        } else if (b.kind == BlockKind.video && b.video != null) {
          final ref = b.video!;
          if (ref.posterUrl.isNotEmpty) _enqueueImage(ref.posterUrl);
          if (!ref.playable) continue;
          if (seen.add('${ref.provider.name}:${ref.id}')) videos.add(ref);
        }
      }
      for (final ref in videos) {
        if (!store.mediaPrefetchEnabled) break;
        if (_articlePending != null) break;
        await _fetchVideo(store, ref);
      }
    } finally {
      holder.dispose();
    }
  }

  Future<void> _runLoop(AppStore store) async {
    try {
      await imageDiskCache.init();
      while (_pending) {
        _pending = false;
        if (!store.mediaPrefetchEnabled) break;
        if (!imageDiskCache.ready) {
          debugPrint('skip, 图片磁盘缓存不可用, 跳过媒体预取');
          break;
        }
        await _scanRound(store);
      }
    } catch (e) {
      debugPrint('fail, 媒体预取失败, err: $e');
    } finally {
      _running = false;
    }
  }

  Future<void> _scanRound(AppStore store) async {
    final sw = Stopwatch()..start();
    final holder = LinkCursorHolder();
    var articles = 0;
    var images = 0;
    int? cursor;
    try {
      while (true) {
        if (!store.mediaPrefetchEnabled) return;
        if (!videoCache.allowCellular && await videoCache.isMetered()) {
          debugPrint('skip, 蜂窝网络跳过媒体预取, articles: $articles');
          return;
        }
        final page = await store.db.unreadMediaPage(before: cursor);
        if (page.isEmpty) break;
        for (final a in page) {
          articles++;
          final blocks = parseHtmlBlocks(
            a.contentHtml,
            holder,
            articleLink: a.link,
          );
          for (final b in blocks) {
            if (b.kind == BlockKind.image && b.imageUrl.isNotEmpty) {
              if (_enqueueImage(b.imageUrl)) images++;
            } else if (b.kind == BlockKind.video && b.video != null) {
              final poster = b.video!.posterUrl;
              if (poster.isNotEmpty && _enqueueImage(poster)) images++;
            }
          }
        }
        cursor = page.last.publishedAt;
        await Future.delayed(Duration.zero);
      }
      debugPrint(
        'done, 图片预取扫描完成, articles: $articles, images: $images, '
        'cost: ${sw.elapsedMilliseconds}ms',
      );
    } finally {
      holder.dispose();
    }
  }

  bool _enqueueImage(String rawUrl) {
    final url = resolveImageTierUrl(rawUrl, RssImageTier.display);
    if (!url.startsWith('http')) return false;
    if (imageDiskCache.filePathFor(url) != null) return false;
    imageDiskCache.enqueue(url, headers: imageRequestHeaders(url));
    return true;
  }

  Future<bool> _fetchVideo(AppStore store, RssVideoRef ref) async {
    final key = '${ref.provider.name}:${ref.id}';
    if (_videoAttempted.contains(key) || store.isVideoGone(key)) return false;
    if (await videoCache.lookup(key) != null) {
      _videoAttempted.add(key);
      return false;
    }
    if (!videoCache.allowCellular && await videoCache.isMetered()) {
      debugPrint('skip, 蜂窝网络跳过视频取流, key: $key');
      return false;
    }
    final jitter = videoJitter.inMilliseconds <= 0
        ? 0
        : _random.nextInt(videoJitter.inMilliseconds);
    await Future.delayed(videoGap + Duration(milliseconds: jitter));
    try {
      final stream = await VideoResolver(store.httpClient).resolve(
        ref,
        biliCookie: store.biliSessdata.isEmpty ? null : store.biliSessdata,
        weiboCookie: store.weiboCookie.isEmpty ? null : store.weiboCookie,
      );
      deleteBiliManifest(stream.manifestPath);
      final spec = stream.cache;
      if (spec != null) videoCache.enqueue(spec);
      _videoAttempted.add(key);
      _failStreak = 0;
      return true;
    } on VideoResolveException catch (e) {
      if (e.sourceGone) {
        _videoAttempted.add(key);
        await store.markVideoGone(key);
        debugPrint('skip, 预取发现视频已删除, key: $key');
        return false;
      }
      _failStreak++;
      if (_failStreak >= prefetchFailStreakLimit) {
        debugPrint(
          'skip, 取流连续失败冷却, streak: $_failStreak, '
          'cooldown: ${failCooldown.inSeconds}s, key: $key, err: $e',
        );
        _failStreak = 0;
        await Future.delayed(failCooldown);
      } else {
        _videoAttempted.add(key);
        debugPrint('fail, 预取取流失败, key: $key, streak: $_failStreak, err: $e');
      }
      return false;
    } catch (e) {
      _videoAttempted.add(key);
      debugPrint('fail, 预取取流异常, key: $key, err: $e');
      return false;
    }
  }
}

MediaPrefetch? mediaPrefetchOverride;
MediaPrefetch _default = MediaPrefetch();
MediaPrefetch get mediaPrefetch => mediaPrefetchOverride ?? _default;

@visibleForTesting
void resetMediaPrefetch() {
  _default = MediaPrefetch();
}
