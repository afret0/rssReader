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
import 'media_net.dart';
import 'playback_activity.dart';

const prefetchVideoGap = Duration(seconds: 3);
const prefetchVideoJitter = Duration(seconds: 2);
const prefetchFailStreakLimit = 3;
const prefetchFailCooldown = Duration(seconds: 120);
const prefetchLookaheadCount = 2;

class MediaPrefetch {
  Duration videoGap = prefetchVideoGap;
  Duration videoJitter = prefetchVideoJitter;
  Duration failCooldown = prefetchFailCooldown;
  final Random _random = Random();
  final Set<String> _videoAttempted = {};
  bool _running = false;
  bool _pending = false;
  final Map<String, int> _failStreak = {};
  final Map<String, DateTime> _lastResolveAt = {};
  bool _articleRunning = false;
  String? _articlePending;

  bool get playing => playbackActive;

  void kick(AppStore store) {
    if (kIsWeb || !store.imagePrefetch) return;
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

  void kickArticle(AppStore store, String id) {
    if (kIsWeb ||
        (!store.imagePreload &&
            !store.videoPrefetch &&
            !store.imageFullPrefetch)) {
      return;
    }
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
        if (!store.imagePreload &&
            !store.videoPrefetch &&
            !store.imageFullPrefetch) {
          break;
        }
        await _articleRound(store, id);
        if (store.videoPrefetch) {
          for (final next in _nextArticleIds(store, id, prefetchLookaheadCount)) {
            if (_articlePending != null) break;
            if (playing) {
              debugPrint('skip, 播放中暂停下一篇视频预取, id: $next');
              break;
            }
            await _articleRound(store, next, videosOnly: true);
          }
        }
      }
    } catch (e) {
      debugPrint('fail, 当前文章媒体预取失败, err: $e');
    } finally {
      _articleRunning = false;
    }
  }

  List<String> _nextArticleIds(AppStore store, String id, int count) {
    final items = store.items;
    final start = items.indexWhere((e) => e.article.id == id);
    if (start < 0) return const [];
    return [
      for (var j = start + 1; j < items.length && j <= start + count; j++)
        items[j].article.id,
    ];
  }

  Future<void> _articleRound(
    AppStore store,
    String id, {
    bool videosOnly = false,
  }) async {
    final trigger = videosOnly ? 'next' : 'prefetch';
    final metered = await videoCache.isMetered();
    final wantImages =
        !videosOnly &&
        store.imagePreload &&
        (store.imagePreloadCellular || !metered) &&
        imageDiskCache.ready;
    final wantFull =
        !videosOnly && store.imageFullPrefetch && imageDiskCache.ready;
    final wantVideos =
        store.videoPrefetch && (store.videoPrefetchCellular || !metered);
    if (!wantImages && !wantFull && !wantVideos) {
      debugPrint(
        'skip, 当前文章无可预取项, id: $id, metered: $metered, '
        'preload: ${store.imagePreloadNet.id}, full: ${store.imageFullPrefetchNet.id}, '
        'video: ${store.videoPrefetchNet.id}',
      );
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
      final fullUrlL = <String>[];
      for (final b in blocks) {
        if (b.kind == BlockKind.image && b.imageUrl.isNotEmpty) {
          if (wantImages) {
            _enqueueImage(
              b.imageUrl,
              trigger: 'preload',
              allowMetered: store.imagePreloadCellular,
            );
          }
          if (wantFull) fullUrlL.add(b.imageFullUrl);
        } else if (b.kind == BlockKind.video && b.video != null) {
          final ref = b.video!;
          if (wantImages && ref.posterUrl.isNotEmpty) {
            _enqueueImage(
              ref.posterUrl,
              trigger: 'preload',
              allowMetered: store.imagePreloadCellular,
            );
          }
          if (!wantVideos || !ref.playable) continue;
          if (seen.add('${ref.provider.name}:${ref.id}')) videos.add(ref);
        }
      }
      if (fullUrlL.isNotEmpty) {
        final count = metered ? 1 : fullUrlL.length;
        for (final raw in fullUrlL.take(count)) {
          _enqueueFull(raw, allowMetered: store.imageFullPrefetchCellular);
        }
      }
      final bySource = <String, List<RssVideoRef>>{};
      for (final ref in videos) {
        bySource.putIfAbsent(ref.provider.name, () => []).add(ref);
      }
      await Future.wait([
        for (final group in bySource.values)
          () async {
            for (final ref in group) {
              if (!store.videoPrefetch) return;
              if (_articlePending != null) return;
              if (playing) {
                debugPrint(
                  'skip, 播放中暂停视频预取, key: ${ref.provider.name}:${ref.id}',
                );
                return;
              }
              await _fetchVideo(store, ref, trigger);
            }
          }(),
      ]);
    } finally {
      holder.dispose();
    }
  }

  Future<void> _runLoop(AppStore store) async {
    try {
      await imageDiskCache.init();
      while (_pending) {
        _pending = false;
        if (!store.imagePrefetch) break;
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
        if (!store.imagePrefetch) return;
        if (!store.imagePrefetchCellular && await videoCache.isMetered()) {
          debugPrint('skip, 蜂窝网络跳过媒体预取, articles: $articles');
          return;
        }
        final page = await store.db.unreadMediaPage(
          before: cursor,
          dedup: store.dedupEnabled,
        );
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
              if (_enqueueImage(
                b.imageUrl,
                allowMetered: store.imagePrefetchCellular,
              )) {
                images++;
              }
            } else if (b.kind == BlockKind.video && b.video != null) {
              final poster = b.video!.posterUrl;
              if (poster.isNotEmpty &&
                  _enqueueImage(
                    poster,
                    allowMetered: store.imagePrefetchCellular,
                  )) {
                images++;
              }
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

  bool _enqueueImage(
    String rawUrl, {
    String trigger = 'prefetch',
    bool allowMetered = false,
  }) {
    final url = resolveImageTierUrl(rawUrl, RssImageTier.display);
    if (!url.startsWith('http')) return false;
    if (imageDiskCache.filePathFor(url) != null) return false;
    imageDiskCache.enqueue(
      url,
      headers: imageRequestHeaders(url),
      trigger: trigger,
      allowMetered: allowMetered,
    );
    return true;
  }

  bool _enqueueFull(String rawUrl, {bool allowMetered = false}) {
    final url = resolveImageTierUrl(rawUrl, RssImageTier.full);
    if (!url.startsWith('http')) return false;
    if (imageDiskCache.filePathFor(url) != null) return false;
    imageDiskCache.enqueue(
      url,
      headers: imageRequestHeaders(url),
      trigger: 'full',
      allowMetered: allowMetered,
    );
    return true;
  }

  /// 取流间隔按源站各自计时：b站慢不拖累抖音，风控也按站点算。
  Future<void> _pace(String source) async {
    final last = _lastResolveAt[source];
    if (last == null) return;
    final jitter = videoJitter.inMilliseconds <= 0
        ? 0
        : _random.nextInt(videoJitter.inMilliseconds);
    final gap = videoGap + Duration(milliseconds: jitter);
    final wait = gap - DateTime.now().difference(last);
    if (wait > Duration.zero) await Future.delayed(wait);
  }

  Future<bool> _fetchVideo(
    AppStore store,
    RssVideoRef ref,
    String trigger,
  ) async {
    final source = ref.provider.name;
    final key = '${ref.provider.name}:${ref.id}';
    if (_videoAttempted.contains(key) || store.isVideoGone(key)) return false;
    if (await videoCache.lookup(key) != null) {
      _videoAttempted.add(key);
      return false;
    }
    if (!store.videoPrefetchCellular && await videoCache.isMetered()) {
      debugPrint('skip, 蜂窝网络跳过视频取流, key: $key');
      return false;
    }
    if (playing) {
      debugPrint('skip, 播放中让位带宽暂停视频取流, key: $key');
      return false;
    }
    await _pace(ref.provider.name);
    _lastResolveAt[ref.provider.name] = DateTime.now();
    try {
      final stream = await VideoResolver(store.httpClient).resolve(
        ref,
        biliCookie: store.biliSessdata.isEmpty ? null : store.biliSessdata,
        weiboCookie: store.weiboCookie.isEmpty ? null : store.weiboCookie,
      );
      deleteBiliManifest(stream.manifestPath);
      final spec = stream.cache;
      if (spec != null) {
        videoCache.enqueue(
          spec.withTrigger(
            trigger,
            allowMetered: store.videoPrefetchCellular,
          ),
        );
      }
      _videoAttempted.add(key);
      _failStreak.remove(source);
      return true;
    } on VideoResolveException catch (e) {
      if (e.sourceGone) {
        _videoAttempted.add(key);
        await store.markVideoGone(key);
        debugPrint('skip, 预取发现视频已删除, key: $key');
        return false;
      }
      final streak = (_failStreak[source] ?? 0) + 1;
      _failStreak[source] = streak;
      if (streak >= prefetchFailStreakLimit) {
        debugPrint(
          'skip, 取流连续失败冷却, source: $source, streak: $streak, '
          'cooldown: ${failCooldown.inSeconds}s, key: $key, err: $e',
        );
        _failStreak.remove(source);
        await Future.delayed(failCooldown);
      } else {
        _videoAttempted.add(key);
        debugPrint(
          'fail, 预取取流失败, key: $key, streak: $streak, err: $e',
        );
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
