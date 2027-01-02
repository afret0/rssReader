import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../data/app_db.dart';
import '../data/article_filter.dart';
import '../data/author_volume_sync.dart';
import '../data/credential_sync.dart';
import '../data/filter_sync.dart';
import '../data/image_cache.dart';
import '../data/image_cache_engine.dart';
import '../data/miniflux_client.dart';
import '../data/miniflux_puller.dart';
import '../data/sync_client.dart';
import '../data/traffic_log.dart';
import '../data/video_cache.dart';
import '../data/video_cache_engine.dart';
import '../data/video_progress_sync.dart';
import '../ui/image_fallback.dart';
import '../ui/video_volume.dart';
import '../window_metrics.dart';
import 'media_net.dart';
import '../video_gain.dart';
import 'history_sync_state.dart';
import 'media_prefetch.dart';

enum ScopeKind { all, unread, starred, history, feed, group }

enum LinkOpenMode { app, browser, inApp }

const int unreadStayDefaultLimit = 3;
const int unreadStayMinLimit = 0;
const int unreadStayMaxLimit = 20;

class ViewScope {
  final ScopeKind kind;
  final String? feedId;
  final String? groupName;
  const ViewScope(this.kind, {this.feedId, this.groupName});
  static const all = ViewScope(ScopeKind.all);
  static const unread = ViewScope(ScopeKind.unread);
  static const starred = ViewScope(ScopeKind.starred);
  static const history = ViewScope(ScopeKind.history);

  @override
  bool operator ==(Object other) =>
      other is ViewScope &&
      other.kind == kind &&
      other.feedId == feedId &&
      other.groupName == groupName;

  @override
  int get hashCode => Object.hash(kind, feedId, groupName);
}

class AppStore extends ChangeNotifier {
  final AppDb db;
  final MinifluxPuller puller;
  final http.Client httpClient;
  late final HistorySyncState historySync;
  static const refreshInterval = Duration(minutes: 30);
  static const foregroundPollInterval = Duration(seconds: 30);
  static const foregroundPullMinGap = Duration(seconds: 5);

  static const darkKey = 'theme.dark';
  static const fontScaleKey = 'ui.fontScale';
  static const articleFontSizeKey = 'ui.articleFontSize';
  static const sansKey = 'ui.sans';
  static const linkOpenModeKey = 'ui.linkOpenMode';
  static const importedFontsKey = 'ui.importedFonts';
  static const sidebarWidthKey = 'pane.sidebar';
  static const sidebarHiddenKey = 'pane.sidebarHidden';
  static const listHiddenKey = 'pane.listHidden';
  static const collapsedGroupsKey = 'pane.collapsedGroups';
  static const groupOrderKey = 'pane.groupOrder';
  static const listWidthKey = 'pane.list';
  static const readerPagerKey = 'pager.reader';
  static const verticalPagerKey = 'pager.vertical';
  static const pagerEnabledKey = 'pager.enabled';
  static const videoAutoplayKey = 'video.autoplay';
  static const videoShortLoopKey = 'video.shortLoop';
  static const videoPreloadKey = 'video.preload';
  static const videoPreloadLimitKey = 'video.preloadLimit';
  static const imagePrefetchKey = 'image.prefetch';
  static const imagePreloadKey = 'image.preload';
  static const imageFullPrefetchKey = 'image.fullPrefetch';
  static const videoPrefetchKey = 'video.prefetch';
  static const videoCacheCapKey = 'video.cacheCapGB';
  static const imageCacheCapKey = 'image.cacheCapGB';
  static const videoWidthsKey = 'video.widths';
  static const videoGoneKey = 'video.gone';
  static const videoVolumeKey = 'video.volume';
  static const videoWindowSizeKey = 'video.windowSize';
  static const videoAuthorVolumesKey = AuthorVolumeSync.volumesKey;
  static const videoAuthorVolumesAtKey = AuthorVolumeSync.stampsKey;
  static const videoFeedVolumesKey = AuthorVolumeSync.feedVolumesKey;
  static const videoFeedVolumesAtKey = AuthorVolumeSync.feedStampsKey;
  static const videoProgressKey = VideoProgressSync.progressKey;
  static const biliSessdataKey = 'bili.sessdata';
  static const biliSessdataAtKey = 'bili.sessdataAt';
  static const weiboCookieKey = 'weibo.cookie';
  static const weiboCookieAtKey = 'weibo.cookieAt';
  static const imageProxyEnabledKey = 'image.proxyEnabled';
  static const imageLoadModeKey = 'image.loadMode';
  static const imageHedgeSecondsKey = 'image.hedgeSeconds';
  static const unreadStayLimitKey = 'unread.stayLimit';
  static const starRetentionDaysKey = MinifluxPuller.starRetentionDaysKey;
  static const lossProtectKey = MinifluxPuller.lossProtectKey;
  static const dedupEnabledKey = 'dedup.enabled';
  static const listAscendingKey = 'list.ascending';
  static const filterKeywordsKey = FilterSync.keywordsKey;
  static const filterKeywordsAtKey = FilterSync.keywordsAtKey;
  static const filterFeedKeywordsKey = FilterSync.feedKeywordsKey;
  static const filterFeedKeywordsAtKey = FilterSync.feedKeywordsAtKey;
  static const scopeKindKey = 'scope.kind';
  static const scopeFeedKey = 'scope.feedId';
  static const scopeGroupKey = 'scope.group';
  static const scopeArticleKey = 'scope.article';
  static const skippedVersionKey = 'update.skippedVersion';
  static const minifluxBaseUrlKey = 'miniflux.baseUrl';
  static const minifluxUsernameKey = 'miniflux.username';
  static const minifluxPasswordKey = 'miniflux.password';
  static const minifluxConfigAtKey = 'miniflux.configAt';

  bool dark = true;
  double fontScale = 1.0;
  double articleFontSize = 18;
  String sans = 'MiSans';
  LinkOpenMode linkOpenMode = LinkOpenMode.app;
  List<String> importedFonts = [];
  double sidebarWidth = 248;
  bool sidebarHidden = false;
  bool listHidden = false;
  Set<String> collapsedGroups = {};
  List<String> groupOrder = [];
  double listWidth = 380;
  double readerPagerX = 1;
  double readerPagerY = 1;
  double verticalPagerX = 1;
  double verticalPagerY = 1;
  bool pagerEnabled = true;
  bool videoAutoplay = false;
  bool videoShortLoop = true;
  MediaNet videoPreloadNet = MediaNet.wifi;
  int videoPreloadLimit = videoPreloadDefaultLimit;
  MediaNet imagePrefetchNet = MediaNet.wifi;
  MediaNet imagePreloadNet = MediaNet.wifi;
  MediaNet imageFullPrefetchNet = MediaNet.wifi;
  MediaNet videoPrefetchNet = MediaNet.wifi;
  int videoCacheCapGB = videoCacheCapDefaultGB;
  int imageCacheCapGB = imageCacheCapDefaultGB;

  bool get videoPreload => videoPreloadNet.enabled;
  set videoPreload(bool value) =>
      videoPreloadNet = value ? MediaNet.wifi : MediaNet.off;
  bool get videoPreloadCellular => videoPreloadNet.cellular;

  bool get imagePrefetch => imagePrefetchNet.enabled;
  set imagePrefetch(bool value) =>
      imagePrefetchNet = value ? MediaNet.wifi : MediaNet.off;
  bool get imagePrefetchCellular => imagePrefetchNet.cellular;

  bool get imagePreload => imagePreloadNet.enabled;
  set imagePreload(bool value) =>
      imagePreloadNet = value ? MediaNet.wifi : MediaNet.off;
  bool get imagePreloadCellular => imagePreloadNet.cellular;

  bool get imageFullPrefetch => imageFullPrefetchNet.enabled;
  set imageFullPrefetch(bool value) =>
      imageFullPrefetchNet = value ? MediaNet.wifi : MediaNet.off;
  bool get imageFullPrefetchCellular => imageFullPrefetchNet.cellular;

  bool get videoPrefetch => videoPrefetchNet.enabled;
  set videoPrefetch(bool value) =>
      videoPrefetchNet = value ? MediaNet.wifi : MediaNet.off;
  bool get videoPrefetchCellular => videoPrefetchNet.cellular;
  Map<String, double> videoWidths = {};
  Set<String> videoGone = {};
  Size? videoWindowSize;
  double videoVolume = 1;
  Map<String, double> authorVolumes = {};
  Map<String, int> authorVolumesAt = {};
  Map<String, double> feedVolumes = {};
  Map<String, int> feedVolumesAt = {};
  Map<String, VideoProgressEntry> videoProgress = {};
  String biliSessdata = '';
  String weiboCookie = '';
  ImageLoadMode imageLoadMode = ImageLoadMode.race;
  int imageHedgeSeconds = imageHedgeDefaultSeconds;
  bool lossProtect = true;
  bool dedupEnabled = true;
  bool _dupSweeping = false;
  bool _dupSweepPending = false;
  List<String> filterKeywords = [];
  Map<String, List<String>> feedFilterKeywords = {};
  int filterKeywordsAt = 0;
  Map<String, int> feedFilterKeywordsAt = {};
  final Set<String> sweptArticleIds = {};
  int starRetentionDays = starRetentionDefaultDays;
  int unreadStayLimit = unreadStayDefaultLimit;
  int historyRetentionDays = AppDb.historyRetentionDefaultDays;
  String minifluxBaseUrl = '';
  String minifluxUsername = '';
  String minifluxPassword = '';

  List<Feed> feeds = [];
  Map<String, int> unreadByFeed = {};
  int starredCount = 0;
  ViewScope scope = ViewScope.all;
  final List<ViewScope> _scopeBack = [];
  bool get canGoBackScope => _scopeBack.any((s) => s != scope);
  bool listAscending = true;
  String query = '';
  List<ArticleWithFeed> items = [];
  final Set<String> _unreadReadStay = {};
  int? _unreadQueryCursor;
  Map<String, int> historyViewedAt = {};
  Set<String> historyOrphans = {};
  bool hasMore = false;
  bool loadingPage = false;
  bool refreshing = false;
  String? selectedArticleId;
  ArticleWithFeed? selected;
  bool _selectedFromRestore = false;
  bool get selectedFromRestore => _selectedFromRestore;
  PullSummary? lastRefresh;
  String lastRefreshError = '';

  Timer? _refreshTimer;
  Timer? _pollTimer;
  AppLifecycleListener? _lifecycleListener;
  int _lastPullStartMs = 0;
  bool _appActive = true;
  bool _probing = false;
  bool _pendingForegroundPull = false;
  String? _lastCounterSig;
  Timer? _searchDebounce;
  int _pageSeq = 0;
  StreamSubscription? _feedsSub;
  StreamSubscription? _unreadSub;
  StreamSubscription? _starredSub;
  bool _disposed = false;
  bool _sweeping = false;
  bool _sweepPending = false;
  Future<void> _serverLane = Future.value();

  AppStore(this.db, {MinifluxPuller? puller, http.Client? httpClient})
    : puller = puller ?? MinifluxPuller(db),
      httpClient = httpClient ?? http.Client() {
    historySync = HistorySyncState(db);
    historySync.onBiliSessdata = applySyncedBiliSessdata;
    historySync.onWeiboCookie = applySyncedWeiboCookie;
    historySync.onMinifluxConfig = applySyncedMinifluxConfig;
    historySync.onAuthorVolumes = applySyncedAuthorVolumes;
    historySync.onFeedVolumes = applySyncedFeedVolumes;
    historySync.onVideoProgress = applySyncedVideoProgress;
    historySync.onFilters = applySyncedFilters;
  }

  Future<T> _serialized<T>(Future<T> Function() op) {
    final run = _serverLane.then((_) => op());
    _serverLane = run.then((_) {}, onError: (_) {});
    return run;
  }

  int get totalUnread => unreadByFeed.values.fold(0, (sum, n) => sum + n);

  int unreadInScope(ViewScope s) {
    switch (s.kind) {
      case ScopeKind.all:
      case ScopeKind.unread:
        return totalUnread;
      case ScopeKind.starred:
        return starredCount;
      case ScopeKind.history:
        return 0;
      case ScopeKind.feed:
        return unreadByFeed[s.feedId] ?? 0;
      case ScopeKind.group:
        return feeds
            .where((f) => f.groupName == s.groupName)
            .fold(0, (sum, f) => sum + (unreadByFeed[f.id] ?? 0));
    }
  }

  String feedDisplayTitle(Feed f) => f.title.isNotEmpty ? f.title : f.url;

  String scopeTitle() {
    switch (scope.kind) {
      case ScopeKind.all:
        return '全部文章';
      case ScopeKind.unread:
        return '未读';
      case ScopeKind.starred:
        return '收藏';
      case ScopeKind.history:
        return '浏览记录';
      case ScopeKind.feed:
        final f = feeds.where((f) => f.id == scope.feedId).firstOrNull;
        return f == null ? '订阅' : feedDisplayTitle(f);
      case ScopeKind.group:
        return scope.groupName ?? '';
    }
  }

  Future<void> init() async {
    dark = (await db.readSetting(darkKey)) != 'false';
    fontScale = _clampScale(
      double.tryParse(await db.readSetting(fontScaleKey) ?? ''),
      0.85,
      1.4,
      1.0,
    );
    articleFontSize = _clampScale(
      double.tryParse(await db.readSetting(articleFontSizeKey) ?? ''),
      14,
      24,
      18,
    );
    sans = (await db.readSetting(sansKey)) ?? 'MiSans';
    linkOpenMode = LinkOpenMode.values.asNameMap()[await db.readSetting(
          linkOpenModeKey,
        )] ??
        LinkOpenMode.app;
    importedFonts = _decodeFonts(await db.readSetting(importedFontsKey));
    sidebarWidth = _clampScale(
      double.tryParse(await db.readSetting(sidebarWidthKey) ?? ''),
      180,
      340,
      248,
    );
    sidebarHidden = (await db.readSetting(sidebarHiddenKey)) == 'true';
    listHidden = (await db.readSetting(listHiddenKey)) == 'true';
    collapsedGroups = _decodeGroups(await db.readSetting(collapsedGroupsKey));
    groupOrder = _decodeGroupOrder(await db.readSetting(groupOrderKey));
    listWidth = _clampScale(
      double.tryParse(await db.readSetting(listWidthKey) ?? ''),
      280,
      520,
      380,
    );
    final readerPager = _parsePagerPos(await db.readSetting(readerPagerKey));
    readerPagerX = readerPager.$1;
    readerPagerY = readerPager.$2;
    final verticalPager = _parsePagerPos(await db.readSetting(verticalPagerKey));
    verticalPagerX = verticalPager.$1;
    verticalPagerY = verticalPager.$2;
    pagerEnabled = (await db.readSetting(pagerEnabledKey)) != 'false';
    videoAutoplay = (await db.readSetting(videoAutoplayKey)) == 'true';
    videoShortLoop = (await db.readSetting(videoShortLoopKey)) != 'false';
    videoPreloadNet = MediaNetX.parse(await db.readSetting(videoPreloadKey));
    videoPreloadLimit =
        (int.tryParse(await db.readSetting(videoPreloadLimitKey) ?? '') ??
                videoPreloadDefaultLimit)
            .clamp(videoPreloadMinLimit, videoPreloadMaxLimit);
    imagePrefetchNet = MediaNetX.parse(await db.readSetting(imagePrefetchKey));
    imagePreloadNet = MediaNetX.parse(await db.readSetting(imagePreloadKey));
    imageFullPrefetchNet = MediaNetX.parse(
      await db.readSetting(imageFullPrefetchKey),
    );
    videoPrefetchNet = MediaNetX.parse(await db.readSetting(videoPrefetchKey));
    videoCacheCapGB =
        (int.tryParse(await db.readSetting(videoCacheCapKey) ?? '') ??
                videoCacheCapDefaultGB)
            .clamp(videoCacheCapMinGB, videoCacheCapMaxGB);
    imageCacheCapGB =
        (int.tryParse(await db.readSetting(imageCacheCapKey) ?? '') ??
                imageCacheCapDefaultGB)
            .clamp(imageCacheCapMinGB, imageCacheCapMaxGB);
    videoCache.client = httpClient;
    videoCache.capBytes = videoCacheCapGB * 1024 * 1024 * 1024;
    imageDiskCache.capBytes = imageCacheCapGB * 1024 * 1024 * 1024;
    videoCache.maxConcurrent = videoPreloadLimit;
    imageDiskCache.client = httpClient;
    imageDiskCache.meteredProbe = videoCache.isMetered;
    unawaited(imageDiskCache.init());
    unawaited(trafficLog.init());
    videoWidths = _decodeVideoWidths(await db.readSetting(videoWidthsKey));
    videoGone = _decodeVideoGone(await db.readSetting(videoGoneKey));
    videoWindowSize = parseWindowSize(await db.readSetting(videoWindowSizeKey));
    videoVolume = _clampScale(
      double.tryParse(await db.readSetting(videoVolumeKey) ?? ''),
      0,
      videoVolumeMax,
      1,
    );
    authorVolumes = AuthorVolumeSync.decodeVolumes(
      await db.readSetting(videoAuthorVolumesKey),
    ).map((k, v) => MapEntry(k, v.clamp(0.0, videoVolumeMax)));
    authorVolumesAt = AuthorVolumeSync.decodeStamps(
      await db.readSetting(videoAuthorVolumesAtKey),
    );
    feedVolumes = AuthorVolumeSync.decodeVolumes(
      await db.readSetting(videoFeedVolumesKey),
      label: '源',
    ).map((k, v) => MapEntry(k, v.clamp(0.0, videoVolumeMax)));
    feedVolumesAt = AuthorVolumeSync.decodeStamps(
      await db.readSetting(videoFeedVolumesAtKey),
      label: '源',
    );
    final storedProgress = VideoProgressSync.decodeEntries(
      await db.readSetting(videoProgressKey),
    );
    videoProgress = VideoProgressSync.sweepExpired(
      storedProgress,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (videoProgress.length != storedProgress.length) {
      await db.writeSetting(
        videoProgressKey,
        VideoProgressSync.encodeEntries(videoProgress),
      );
    }
    videoVolumeNotifier.value = videoVolume;
    biliSessdata = (await db.readSetting(biliSessdataKey)) ?? '';
    weiboCookie = (await db.readSetting(weiboCookieKey)) ?? '';
    final storedLoadMode = await db.readSetting(imageLoadModeKey);
    imageLoadMode = ImageLoadMode.values.asNameMap()[storedLoadMode] ??
        ((await db.readSetting(imageProxyEnabledKey)) == 'false'
            ? ImageLoadMode.direct
            : ImageLoadMode.race);
    imageLoadModeNotifier.value = imageLoadMode;
    imageHedgeSeconds =
        (int.tryParse(await db.readSetting(imageHedgeSecondsKey) ?? '') ??
                imageHedgeDefaultSeconds)
            .clamp(imageHedgeMinSeconds, imageHedgeMaxSeconds);
    imageHedgeSecondsNotifier.value = imageHedgeSeconds;
    lossProtect = (await db.readSetting(lossProtectKey)) != 'false';
    dedupEnabled = (await db.readSetting(dedupEnabledKey)) != 'false';
    listAscending = (await db.readSetting(listAscendingKey)) != 'false';
    filterKeywords = decodeKeywords(await db.readSetting(filterKeywordsKey));
    feedFilterKeywords =
        decodeFeedKeywords(await db.readSetting(filterFeedKeywordsKey));
    filterKeywordsAt =
        int.tryParse(await db.readSetting(filterKeywordsAtKey) ?? '') ?? 0;
    feedFilterKeywordsAt = FilterSync.decodeStamps(
      await db.readSetting(filterFeedKeywordsAtKey),
    );
    starRetentionDays =
        (int.tryParse(await db.readSetting(starRetentionDaysKey) ?? '') ??
                starRetentionDefaultDays)
            .clamp(starRetentionMinDays, starRetentionMaxDays);
    unreadStayLimit =
        (int.tryParse(await db.readSetting(unreadStayLimitKey) ?? '') ??
                unreadStayDefaultLimit)
            .clamp(unreadStayMinLimit, unreadStayMaxLimit);
    historyRetentionDays = await db.historyRetentionDays();
    await historySync.init();
    minifluxBaseUrl = (await db.readSetting(minifluxBaseUrlKey)) ?? '';
    minifluxUsername = (await db.readSetting(minifluxUsernameKey)) ?? '';
    minifluxPassword = (await db.readSetting(minifluxPasswordKey)) ?? '';
    await _loadImportedFonts();
    await _restoreScope();
    _feedsSub = db.watchFeeds().listen((rows) {
      feeds = rows;
      _safeNotify();
    });
    _unreadSub = db.watchUnreadByFeed().listen((map) {
      unreadByFeed = map;
      _safeNotify();
    });
    _listenStarredCount();
    await reloadArticles();
    notifyListeners();
    unawaited(refreshAll(manual: false));
    _refreshTimer = Timer.periodic(
      refreshInterval,
      (_) => unawaited(refreshAll(manual: false)),
    );
    _lifecycleListener = AppLifecycleListener(
      onResume: () => unawaited(onAppForeground()),
      onStateChange: _onLifecycleState,
    );
    _startPollTimer();
  }

  static (double, double) _parsePagerPos(String? raw) {
    if (raw == null) return (1, 1);
    final parts = raw.split(',');
    if (parts.length != 2) return (1, 1);
    final x = double.tryParse(parts[0]);
    final y = double.tryParse(parts[1]);
    if (x == null || y == null || x.isNaN || y.isNaN) return (1, 1);
    return (x.clamp(0, 1), y.clamp(0, 1));
  }

  static double _clampScale(
    double? v,
    double min,
    double max,
    double fallback,
  ) {
    if (v == null || v.isNaN) return fallback;
    return v.clamp(min, max);
  }

  static Set<String> _decodeGroups(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final list = jsonDecode(raw);
      return list is List ? list.whereType<String>().toSet() : {};
    } catch (_) {
      return {};
    }
  }

  static List<String> _decodeGroupOrder(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final seen = <String>{};
      return list
          .whereType<String>()
          .where((g) => g.isNotEmpty && seen.add(g))
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Map<String, double> _decodeVideoWidths(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return {};
      return {
        for (final e in map.entries)
          if (e.key is String && e.value is num && e.value > 0)
            e.key as String: (e.value as num).toDouble(),
      };
    } catch (_) {
      return {};
    }
  }

  static Set<String> _decodeVideoGone(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final list = jsonDecode(raw);
      return list is List ? list.whereType<String>().toSet() : {};
    } catch (_) {
      return {};
    }
  }

  static List<String> _decodeFonts(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      return list is List ? list.whereType<String>().toList() : [];
    } catch (_) {
      return [];
    }
  }

  Future<void> _loadImportedFonts() async {
    if (kIsWeb || importedFonts.isEmpty) return;
    final dir = await _fontsDir();
    for (final name in importedFonts) {
      final file = File('${dir.path}/$name.ttf');
      if (!await file.exists()) continue;
      final loader = FontLoader(name)
        ..addFont(file.readAsBytes().then((b) => b.buffer.asByteData()));
      await loader.load();
    }
  }

  Future<Directory> _fontsDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/fonts');
    await dir.create(recursive: true);
    return dir;
  }

  List<String> get availableSans => [
    'MiSans',
    'Inter',
    'CascadiaCodePL',
    ...importedFonts,
  ];

  Future<void> importFont(String fileName, Uint8List bytes) async {
    final name = fileName
        .replaceAll(RegExp(r'\.(ttf|otf)$', caseSensitive: false), '')
        .replaceAll(RegExp(r'[^\w\u4e00-\u9fff-]'), '_');
    if (name.isEmpty) throw Exception('invalid font file name');
    if (kIsWeb) throw Exception('font import is not supported on web');
    final dir = await _fontsDir();
    await File('${dir.path}/$name.ttf').writeAsBytes(bytes);
    final loader = FontLoader(name)
      ..addFont(Future.value(bytes.buffer.asByteData()));
    await loader.load();
    if (!importedFonts.contains(name) && !availableSans.contains(name)) {
      importedFonts = [...importedFonts, name];
      await db.writeSetting(importedFontsKey, jsonEncode(importedFonts));
    }
    _safeNotify();
  }

  Future<void> _restoreScope() async {
    final kind = await db.readSetting(scopeKindKey);
    final feedId = await db.readSetting(scopeFeedKey);
    final group = await db.readSetting(scopeGroupKey);
    final articleId = await db.readSetting(scopeArticleKey);
    switch (kind) {
      case 'unread':
        scope = ViewScope.unread;
      case 'starred':
        scope = ViewScope.starred;
      case 'history':
        scope = ViewScope.history;
      case 'feed':
        if (feedId != null && await db.feedById(feedId) != null) {
          scope = ViewScope(ScopeKind.feed, feedId: feedId);
        }
      case 'group':
        if (group != null && group.isNotEmpty) {
          scope = ViewScope(ScopeKind.group, groupName: group);
        }
    }
    if (articleId != null) {
      final row = await db.articleById(articleId);
      if (row != null) {
        final feed = await db.feedById(row.feedId);
        if (feed != null) {
          selected = ArticleWithFeed(row, feed);
          selectedArticleId = row.id;
          _selectedFromRestore = true;
        }
      }
    }
  }

  Future<void> setScope(ViewScope s, {bool remember = true}) async {
    _selectedFromRestore = false;
    if (scope == s) {
      if (s.kind == ScopeKind.unread) {
        _unreadReadStay.clear();
        await reloadArticles();
        _safeNotify();
      }
      return;
    }
    if (remember) _scopeBack.add(scope);
    scope = s;
    _unreadReadStay.clear();
    _unreadQueryCursor = null;
    selected = null;
    selectedArticleId = null;
    await db.writeSetting(scopeKindKey, s.kind.name);
    await db.writeSetting(scopeFeedKey, s.feedId ?? '');
    await db.writeSetting(scopeGroupKey, s.groupName ?? '');
    await db.writeSetting(scopeArticleKey, '');
    await reloadArticles();
    _safeNotify();
  }

  Future<void> backScope() async {
    while (_scopeBack.isNotEmpty) {
      final s = _scopeBack.removeLast();
      if (s == scope) continue;
      await setScope(s, remember: false);
      return;
    }
  }

  void setQuery(String raw) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 200), () async {
      final normalized = raw.trim().toLowerCase();
      if (normalized == query) return;
      query = normalized;
      await reloadArticles();
      _safeNotify();
    });
  }

  void clearQuery() {
    _searchDebounce?.cancel();
    if (query.isEmpty) return;
    query = '';
    unawaited(reloadArticles().then((_) => _safeNotify()));
  }

  int _cursorOf(ArticleWithFeed e) => scope.kind == ScopeKind.history
      ? (historyViewedAt[e.article.id] ?? e.article.publishedAt)
      : e.article.publishedAt;

  int _compareArticles(ArticleWithFeed a, ArticleWithFeed b) => listAscending
      ? a.article.publishedAt.compareTo(b.article.publishedAt)
      : b.article.publishedAt.compareTo(a.article.publishedAt);

  Future<void> setListAscending(bool ascending) async {
    if (listAscending == ascending) return;
    listAscending = ascending;
    await db.writeSetting(listAscendingKey, '$ascending');
    _unreadQueryCursor = null;
    await reloadArticles();
    _safeNotify();
  }

  void _touchUnreadStay(String id) {
    if (scope.kind != ScopeKind.unread) return;
    _unreadReadStay
      ..remove(id)
      ..add(id);
    _trimUnreadStay();
  }

  void _trimUnreadStay() {
    if (scope.kind != ScopeKind.unread) return;
    final evicted = <String>[];
    while (_unreadReadStay.length > unreadStayLimit) {
      final oldest = _unreadReadStay.firstWhere(
        (id) => id != selectedArticleId,
        orElse: () => '',
      );
      if (oldest.isEmpty) break;
      _unreadReadStay.remove(oldest);
      evicted.add(oldest);
    }
    if (evicted.isEmpty) return;
    final gone = evicted.toSet();
    items = [for (final e in items) if (!gone.contains(e.article.id)) e];
    debugPrint(
        'skip, 未读已读保留超上限移出, limit: $unreadStayLimit, stay: ${_unreadReadStay.length}, evicted: $evicted');
  }

  Future<void> reloadArticles({bool keepSelected = true}) async {
    final seq = ++_pageSeq;
    final pages = (items.length / articlePageLength).ceil().clamp(1, 10);
    final collected = <ArticleWithFeed>[];
    final viewed = <String, int>{};
    final orphans = <String>{};
    int? cursor;
    var more = false;
    for (var p = 0; p < pages; p++) {
      final page = await _fetchPage(
        cursor: cursor,
        viewedOut: viewed,
        orphansOut: orphans,
      );
      if (seq != _pageSeq) return;
      collected.addAll(page);
      more = page.length == articlePageLength;
      if (!more) break;
      cursor = scope.kind == ScopeKind.history
          ? (viewed[page.last.article.id] ?? page.last.article.publishedAt)
          : page.last.article.publishedAt;
    }
    if (scope.kind == ScopeKind.unread) {
      final queryCursor =
          collected.isEmpty ? null : collected.last.article.publishedAt;
      final queryIds = {for (final e in collected) e.article.id};
      final candidates = {..._unreadReadStay};
      if (keepSelected && !_selectedFromRestore && selectedArticleId != null) {
        candidates.add(selectedArticleId!);
      }
      candidates.removeAll(queryIds);
      final kept = <ArticleWithFeed>[];
      final stale = <String>{};
      for (final id in candidates) {
        final row = await db.articleById(id);
        final feed = row == null ? null : await db.feedById(row.feedId);
        if (row == null || feed == null || !row.isRead) {
          stale.add(id);
          continue;
        }
        if (dedupEnabled && await db.isDupLoser(id)) {
          stale.add(id);
          continue;
        }
        if (query.isNotEmpty && !row.plainLower.contains(query)) continue;
        kept.add(ArticleWithFeed(row, feed));
      }
      if (seq != _pageSeq) return;
      _unreadReadStay
        ..removeAll(queryIds)
        ..removeAll(stale);
      if (kept.isNotEmpty) {
        collected
          ..addAll(kept)
          ..sort(_compareArticles);
      }
      _unreadQueryCursor = queryCursor;
    } else {
      _unreadQueryCursor = null;
    }
    items = collected;
    historyViewedAt = viewed;
    historyOrphans = orphans;
    hasMore = more;
    if (selectedArticleId != null) {
      final refreshed = items
          .where((e) => e.article.id == selectedArticleId)
          .firstOrNull;
      if (refreshed != null) {
        selected = refreshed;
      }
    }
  }

  Future<List<ArticleWithFeed>> _fetchPage({
    int? cursor,
    Map<String, int>? viewedOut,
    Set<String>? orphansOut,
  }) {
    if (scope.kind == ScopeKind.history) {
      return _historyPage(
        cursor: cursor,
        viewedOut: viewedOut,
        orphansOut: orphansOut,
      );
    }
    return db.articlesPage(
      feedId: scope.kind == ScopeKind.feed ? scope.feedId : null,
      groupName: scope.kind == ScopeKind.group ? scope.groupName : null,
      unreadOnly: scope.kind == ScopeKind.unread,
      starredOnly: scope.kind == ScopeKind.starred,
      queryLower: query.isEmpty ? null : query,
      before: listAscending ? null : cursor,
      after: listAscending ? cursor : null,
      ascending: listAscending,
      dedup: dedupEnabled,
    );
  }

  Future<List<ArticleWithFeed>> _historyPage({
    int? cursor,
    Map<String, int>? viewedOut,
    Set<String>? orphansOut,
  }) async {
    final rows = await db.historyPage(
      queryLower: query.isEmpty ? null : query,
      before: cursor,
    );
    if (rows.isEmpty) return [];
    final articleRows = await (db.select(db.articles)
          ..where((t) => t.id.isIn(rows.map((r) => r.articleId).toList())))
        .get();
    final articleMap = {for (final a in articleRows) a.id: a};
    final liveFeedIds = feeds.map((f) => f.id).toSet();
    final missingFeedIds = rows
        .map((r) => r.feedId)
        .where((id) => id.isNotEmpty && !liveFeedIds.contains(id))
        .toSet()
        .toList();
    final feedMap = {for (final f in feeds) f.id: f};
    if (missingFeedIds.isNotEmpty) {
      final extra = await (db.select(db.feeds)
            ..where((t) => t.id.isIn(missingFeedIds)))
          .get();
      for (final f in extra) {
        feedMap[f.id] = f;
      }
    }
    final result = <ArticleWithFeed>[];
    for (final r in rows) {
      viewedOut?[r.articleId] = r.viewedAt;
      final article = articleMap[r.articleId];
      final feed = feedMap[r.feedId];
      if (article != null && feed != null) {
        result.add(ArticleWithFeed(article, feed));
        continue;
      }
      orphansOut?.add(r.articleId);
      result.add(
        ArticleWithFeed(
          Article(
            id: r.articleId,
            feedId: r.feedId,
            title: r.title,
            link: r.link,
            author: '',
            contentHtml: '',
            plain: '',
            plainLower: r.plainLower,
            publishedAt: r.viewedAt,
            fetchedAt: r.viewedAt,
            changedAt: 0,
            isRead: article?.isRead ?? true,
            starred: article?.starred ?? false,
            starredAt: article?.starredAt ?? 0,
          ),
          feed ??
              Feed(
                id: r.feedId,
                serverId: 0,
                url: '',
                title: r.feedTitle,
                groupName: '',
                categoryId: 0,
                lastFetchAt: 0,
                errorCount: 0,
                createAt: 0,
              ),
        ),
      );
    }
    return result;
  }

  Future<void> loadMore() async {
    if (loadingPage || !hasMore) return;
    loadingPage = true;
    _safeNotify();
    final seq = _pageSeq;
    final viewed = <String, int>{};
    final orphans = <String>{};
    final page = await _fetchPage(
      cursor: scope.kind == ScopeKind.unread
          ? _unreadQueryCursor
          : (items.isEmpty ? null : _cursorOf(items.last)),
      viewedOut: viewed,
      orphansOut: orphans,
    );
    if (seq == _pageSeq) {
      items = [...items, ...page];
      if (scope.kind == ScopeKind.unread) {
        items.sort(_compareArticles);
        if (page.isNotEmpty) {
          _unreadQueryCursor = page.last.article.publishedAt;
        }
      }
      historyViewedAt = {...historyViewedAt, ...viewed};
      historyOrphans = {...historyOrphans, ...orphans};
      hasMore = page.length == articlePageLength;
    }
    loadingPage = false;
    _safeNotify();
  }

  Future<void> recordView(String id) async {
    final row = await db.articleById(id);
    if (row == null) return;
    final feed = await db.feedById(row.feedId);
    final feedTitle = feed == null ? '' : feedDisplayTitle(feed);
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.mergeHistory([
      HistoryMerge(
        articleId: id,
        feedId: row.feedId,
        title: row.title,
        link: row.link,
        feedTitle: feedTitle,
        plainLower: '${row.title}\n${row.plain}'.toLowerCase(),
        viewedAt: now,
      ),
    ]);
    if (scope.kind == ScopeKind.history) {
      await reloadArticles();
      _safeNotify();
    }
  }

  Future<ArticleWithFeed?> articleWithFeed(String id) async {
    final row = await db.articleById(id);
    if (row == null) return null;
    final feed = await db.feedById(row.feedId);
    if (feed == null) return null;
    return ArticleWithFeed(row, feed);
  }

  void selectArticle(String id) {
    if (selectedArticleId == id) return;
    final item = items.where((e) => e.article.id == id).firstOrNull;
    if (item == null) {
      debugPrint('skip, 选中文章不在当前列表, id: $id, items: ${items.length}');
      return;
    }
    selectedArticleId = id;
    selected = item;
    _safeNotify();
  }

  Future<void> openArticle(String id, {bool markRead = true}) async {
    await recordView(id);
    final row = await db.articleById(id);
    if (row == null) return;
    final feed = await db.feedById(row.feedId);
    if (feed == null) return;
    selected = ArticleWithFeed(row, feed);
    selectedArticleId = id;
    _selectedFromRestore = false;
    await db.writeSetting(scopeArticleKey, id);
    if (markRead && !row.isRead) {
      await db.setRead(id, true);
      await _pushEntryStatus(int.parse(id.substring(3)), 'read');
      await _propagateDedupRead(id, true);
      selected = ArticleWithFeed(row.copyWith(isRead: true), feed);
      _patchItemRead(id, true);
    }
    _touchUnreadStay(id);
    _safeNotify();
    mediaPrefetch.kickArticle(this, id);
  }

  Future<void> _pushEntryStatus(int entryId, String status) async {
    final op = ReadOp.entry(entryId, status);
    await db.appendReadOps([op]);
    unawaited(_serialized(() async {
      try {
        await minifluxClient().setEntriesStatus([entryId], status);
        await db.removeReadOps([op]);
      } catch (e) {
        debugPrint('skip, 已读推送失败留离线队列, entryId: $entryId, err: $e');
      }
    }));
  }

  Future<void> toggleStar(String id) async {
    final item = items.where((e) => e.article.id == id).firstOrNull;
    final row = item?.article ?? await db.articleById(id);
    if (row == null) return;
    final target = !row.starred;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db.setStarred(id, target, nowMs);
    final entryId = int.parse(id.substring(3));
    final op = ReadOp.star(entryId, target ? 'star' : 'unstar');
    await db.appendReadOps([op]);
    unawaited(_serialized(() async {
      try {
        await minifluxClient().setEntriesStarred([entryId], target);
        await db.removeReadOps([op]);
      } catch (e) {
        debugPrint('skip, 收藏推送失败留离线队列, entryId: $entryId, err: $e');
      }
    }));
    await _propagateDedupStar(id, target, nowMs);
    _patchItemStarred(id, target, target ? nowMs : 0);
    if (selectedArticleId == id && selected != null) {
      selected = ArticleWithFeed(
        selected!.article.copyWith(starred: target),
        selected!.feed,
      );
    }
    if (scope.kind == ScopeKind.starred && !target) {
      await reloadArticles();
    }
    _safeNotify();
    debugPrint('done, 收藏切换, entryId: $entryId, starred: $target');
  }

  void _patchItemStarred(String id, bool value, int starredAt) {
    items = [
      for (final e in items)
        e.article.id == id
            ? ArticleWithFeed(
                e.article.copyWith(starred: value, starredAt: starredAt),
                e.feed,
              )
            : e,
    ];
  }

  void _patchItemRead(String id, bool value) {
    items = [
      for (final e in items)
        e.article.id == id
            ? ArticleWithFeed(e.article.copyWith(isRead: value), e.feed)
            : e,
    ];
  }

  Future<void> markRead(String id) async {
    final row = await db.articleById(id);
    if (row == null || row.isRead) return;
    await db.setRead(id, true);
    await _pushEntryStatus(int.parse(id.substring(3)), 'read');
    await _propagateDedupRead(id, true);
    _patchItemRead(id, true);
    _touchUnreadStay(id);
    if (selectedArticleId == id && selected != null) {
      selected = ArticleWithFeed(
        selected!.article.copyWith(isRead: true),
        selected!.feed,
      );
    }
    _safeNotify();
  }

  Future<void> toggleRead(String id) async {
    final item = items.where((e) => e.article.id == id).firstOrNull;
    final row = item?.article ?? await db.articleById(id);
    if (row == null) return;
    final target = !row.isRead;
    await db.setRead(id, target);
    await _pushEntryStatus(int.parse(id.substring(3)), target ? 'read' : 'unread');
    await _propagateDedupRead(id, target);
    _patchItemRead(id, target);
    if (selectedArticleId == id && selected != null) {
      selected = ArticleWithFeed(
        selected!.article.copyWith(isRead: target),
        selected!.feed,
      );
    }
    if (scope.kind == ScopeKind.unread) {
      _unreadReadStay.remove(id);
      if (target) await reloadArticles(keepSelected: false);
    }
    _safeNotify();
  }

  Future<void> fetchFullContent(String id) async {
    final serverId = int.parse(id.substring(3));
    await _serialized(() async {
      try {
        final client = minifluxClient();
        await client.fetchEntryContent(serverId);
        final row = await db.articleById(id);
        if (row == null) {
          debugPrint('skip, 取全文时本地镜像无此文, id: $id');
          return;
        }
        final current = await client.entry(serverId);
        if (current.isRead != row.isRead) {
          debugPrint(
              'hit, 取全文重写以服务器已读为准, entryId: $serverId, serverRead: ${current.isRead}, localRead: ${row.isRead}');
        }
        await client.setEntriesStatus(
          [serverId],
          current.isRead ? 'read' : 'unread',
        );
        final e = await client.entry(serverId);
        await db.upsertArticle(articleCompanionOf(
          e,
          row.feedId,
          starred: e.starred,
          starredAt: e.starred
              ? (row.starred && row.starredAt > 0
                  ? row.starredAt
                  : DateTime.now().millisecondsSinceEpoch)
              : 0,
        ));
        final fresh = await db.articleById(id);
        if (fresh == null) return;
        items = [
          for (final it in items)
            it.article.id == id ? ArticleWithFeed(fresh, it.feed) : it,
        ];
        if (selectedArticleId == id && selected != null) {
          selected = ArticleWithFeed(fresh, selected!.feed);
        }
        debugPrint(
            'done, 取全文写回, entryId: $serverId, chars: ${e.content.length}');
      } catch (e) {
        debugPrint('fail, 取全文失败, entryId: $serverId, err: $e');
        rethrow;
      }
    });
    _safeNotify();
  }

  Future<int> markAllReadInScope() async {
    final feedId = scope.kind == ScopeKind.feed ? scope.feedId : null;
    final groupName = scope.kind == ScopeKind.group ? scope.groupName : null;
    final starredOnly = scope.kind == ScopeKind.starred;
    final queryLower = query.isEmpty ? null : query;
    final changedIds = await db.markAllRead(
      feedId: feedId,
      groupName: groupName,
      starredOnly: starredOnly,
      queryLower: queryLower,
    );
    if (changedIds.isNotEmpty) {
      final entryOps = [
        for (final id in changedIds)
          ReadOp.entry(int.parse(id.substring(3)), 'read'),
      ];
      await db.appendReadOps(entryOps);
      unawaited(_serialized(() async {
        var remaining = entryOps.length;
        try {
          final client = minifluxClient();
          for (
            var i = 0;
            i < entryOps.length;
            i += MinifluxPuller.statusBatchLimit
          ) {
            final chunk =
                entryOps.skip(i).take(MinifluxPuller.statusBatchLimit).toList();
            await client.setEntriesStatus(
              [for (final op in chunk) op.id],
              'read',
            );
            await db.removeReadOps(chunk);
            remaining -= chunk.length;
          }
        } catch (e) {
          debugPrint('skip, 全部已读推送失败留离线队列, count: $remaining, err: $e');
        }
      }));
    }
    if (scope.kind == ScopeKind.unread) _unreadReadStay.clear();
    await reloadArticles(keepSelected: false);
    _safeNotify();
    return changedIds.length;
  }

  void _requireServer() {
    if (!minifluxConfigured) {
      throw MinifluxException('configure the Miniflux server in settings first');
    }
  }

  Future<void> onAppForeground() async {
    if (!minifluxConfigured && !historySync.enabled) {
      debugPrint(
          'skip, 前台拉取未执行, configured: $minifluxConfigured, syncEnabled: ${historySync.enabled}');
      return;
    }
    if (refreshing) {
      _pendingForegroundPull = true;
      debugPrint('skip, 前台拉取撞上在途拉取, 本轮结束后补拉一轮');
      return;
    }
    final sinceLast =
        DateTime.now().millisecondsSinceEpoch - _lastPullStartMs;
    if (sinceLast < foregroundPullMinGap.inMilliseconds) {
      debugPrint(
          'skip, 前台拉取防抖, sinceLast: ${sinceLast}ms, min: ${foregroundPullMinGap.inMilliseconds}ms');
      return;
    }
    await refreshAll(manual: false);
  }

  void _onLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    _appActive = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_appActive) {
      _startPollTimer();
    } else {
      _stopPollTimer();
      unawaited(trafficLog.flush());
    }
  }

  void _startPollTimer() {
    _pollTimer ??= Timer.periodic(
      foregroundPollInterval,
      (_) => unawaited(pollServerChange()),
    );
  }

  void _stopPollTimer() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> pollServerChange() async {
    if (!_appActive || !minifluxConfigured || refreshing || _probing) return;
    _probing = true;
    try {
      final sig = await minifluxClient().counterSignature();
      final pending = (await db.pendingReadOps()).isNotEmpty;
      if (sig == _lastCounterSig && !pending) return;
      debugPrint(
          'done, 前台探测触发拉取, 计数变化: ${sig != _lastCounterSig}, 待推操作: $pending');
      if (await refreshAll(manual: false) != null) _lastCounterSig = sig;
    } catch (e) {
      debugPrint('skip, 前台探测未拿到服务器计数, err: $e');
    } finally {
      _probing = false;
    }
  }

  Future<PullSummary?> refreshAll({required bool manual}) async {
    if (refreshing) return null;
    if (!minifluxConfigured) {
      if (!historySync.enabled) return null;
      _lastPullStartMs = DateTime.now().millisecondsSinceEpoch;
      debugPrint('skip, 未配置 Miniflux 不拉取, 仅云同步');
      await _syncHistory();
      return null;
    }
    refreshing = true;
    _lastPullStartMs = DateTime.now().millisecondsSinceEpoch;
    _safeNotify();
    PullSummary? summary;
    try {
      summary = await _serialized(() => puller.pull(minifluxClient()));
      lastRefresh = summary;
      lastRefreshError = '';
    } catch (e) {
      lastRefreshError = '$e';
      debugPrint('fail, 拉取服务器失败, err: $e');
    }
    await _syncHistory();
    if (summary != null && dedupEnabled) await sweepDuplicateArticles();
    await reloadArticles();
    refreshing = false;
    _safeNotify();
    if (summary != null) mediaPrefetch.kick(this);
    if (_pendingForegroundPull) {
      _pendingForegroundPull = false;
      unawaited(refreshAll(manual: false));
    }
    return summary;
  }

  Future<void> _syncHistory() async {
    try {
      if (historySync.enabled) {
        await historySync.syncNow(httpClient: httpClient);
      } else {
        final days = await db.historyRetentionDays();
        final cutoff =
            DateTime.now().millisecondsSinceEpoch - days * 24 * 3600 * 1000;
        final removed = await db.cleanupHistory(cutoff);
        if (removed > 0) {
          debugPrint('done, 浏览记录本地过期清理, removed: $removed, days: $days');
        }
        await sweepExpiredVideoProgress();
      }
    } catch (e) {
      debugPrint('fail, 浏览记录同步/清理失败, err: $e');
    }
  }

  Future<void> refreshSingle(String feedId) async {
    final feed = await db.feedById(feedId);
    if (feed == null || !minifluxConfigured) return;
    var ok = true;
    try {
      await _serialized(() => puller.pull(minifluxClient(), feedId: feed.serverId));
    } catch (e) {
      ok = false;
      lastRefreshError = '$e';
      debugPrint('fail, 拉取单源失败, serverId: ${feed.serverId}, err: $e');
    }
    if (ok && dedupEnabled) await sweepDuplicateArticles();
    await reloadArticles();
    _safeNotify();
    if (ok) mediaPrefetch.kick(this);
  }

  Future<Feed> addFeed(String url, {String groupName = ''}) async {
    _requireServer();
    final normalized = MinifluxClient.normalizeFeedUrl(url);
    final existing = await db.feedByUrl(normalized);
    if (existing != null) throw Exception('feed already subscribed');
    return _serialized(() async {
      final client = minifluxClient();
      final group = groupName.trim();
      final categories = await client.listCategories();
      final match = categories.where((c) => c.title == group).firstOrNull;
      final categoryId = match?.id ??
          (group.isEmpty
              ? categories.first.id
              : await client.createCategory(group));
      final serverId = await client.createFeed(normalized, categoryId);
      await puller.pull(client);
      if (dedupEnabled) await sweepDuplicateArticles();
      await reloadArticles();
      _safeNotify();
      return (await db.feedById('mf-$serverId'))!;
    });
  }

  Future<void> editFeed(
    String id, {
    String? title,
    String? groupName,
    String? url,
  }) async {
    _requireServer();
    final current = (await db.feedById(id))!;
    String? newUrl;
    if (url != null) {
      final normalized = MinifluxClient.normalizeFeedUrl(url);
      if (normalized != current.url) {
        final existing = await db.feedByUrl(normalized);
        if (existing != null) throw Exception('feed already subscribed');
        newUrl = normalized;
      }
    }
    final newTitle = title?.trim() ?? '';
    final group = groupName?.trim();
    final groupChanged = group != null && group != current.groupName;
    final titleChanged = newTitle.isNotEmpty && newTitle != current.title;
    if (!titleChanged && !groupChanged && newUrl == null) return;
    await _serialized(() async {
      final client = minifluxClient();
      int? categoryId;
      if (groupChanged) {
        final categories = await client.listCategories();
        final match = categories.where((c) => c.title == group).firstOrNull;
        categoryId = match?.id ??
            (group.isEmpty
                ? categories.first.id
                : await client.createCategory(group));
      }
      await client.updateFeed(
        current.serverId,
        title: titleChanged ? newTitle : null,
        categoryId: categoryId,
        feedUrl: newUrl,
      );
      await puller.pull(client);
      if (dedupEnabled) await sweepDuplicateArticles();
      await reloadArticles();
      _safeNotify();
    });
  }

  Future<void> removeFeed(String id) async {
    _requireServer();
    final feed = await db.feedById(id);
    if (feed == null) return;
    await _serialized(() async {
      try {
        await minifluxClient().deleteFeed(feed.serverId);
      } on MinifluxException catch (e) {
        if (e.statusCode != 404) rethrow;
        debugPrint('hit, 服务器上已不存在该源, 仅删本地镜像, serverId: ${feed.serverId}');
      }
      await db.deleteFeed(id);
    });
    _scopeBack.removeWhere(
      (v) => v.kind == ScopeKind.feed && v.feedId == id,
    );
    if (scope.kind == ScopeKind.feed && scope.feedId == id) {
      await setScope(ViewScope.all, remember: false);
    }
    if (selected?.feed.id == id) {
      selected = null;
      selectedArticleId = null;
    }
    await reloadArticles();
    _safeNotify();
  }

  Future<void> renameGroup(String from, String to) async {
    final target = to.trim();
    if (target.isEmpty || target == from) return;
    _requireServer();
    final feed = feeds.where((f) => f.groupName == from).firstOrNull;
    await _serialized(() async {
      final client = minifluxClient();
      var categoryId = feed?.categoryId;
      if (categoryId == null) {
        final categories = await client.listCategories();
        categoryId = categories.where((c) => c.title == from).firstOrNull?.id;
      }
      if (categoryId == null) {
        debugPrint('skip, 服务器上已无该分组, group: $from');
        return;
      }
      await client.renameCategory(categoryId, target);
      await db.renameGroup(from, target);
    });
    if (scope.kind == ScopeKind.group && scope.groupName == from) {
      scope = ViewScope(ScopeKind.group, groupName: target);
      await db.writeSetting(scopeGroupKey, target);
    }
    for (var i = 0; i < _scopeBack.length; i++) {
      final v = _scopeBack[i];
      if (v.kind == ScopeKind.group && v.groupName == from) {
        _scopeBack[i] = ViewScope(ScopeKind.group, groupName: target);
      }
    }
    if (collapsedGroups.remove(from)) {
      collapsedGroups.add(target);
      await db.writeSetting(
        collapsedGroupsKey,
        jsonEncode(collapsedGroups.toList()),
      );
    }
    final orderIdx = groupOrder.indexOf(from);
    if (orderIdx >= 0) {
      groupOrder[orderIdx] = target;
      await db.writeSetting(groupOrderKey, jsonEncode(groupOrder));
    }
    _safeNotify();
  }

  List<String> get groupNames =>
      orderGroupTitles(feeds.map((f) => f.groupName));

  List<String> orderGroupTitles(Iterable<String> titles) {
    final present = titles.where((g) => g.isNotEmpty).toSet();
    final known = groupOrder.where(present.contains).toList();
    final rest = present.where((g) => !groupOrder.contains(g)).toList()..sort();
    return [...known, ...rest];
  }

  Future<void> reorderGroups(List<String> order) async {
    final seen = <String>{};
    groupOrder = order.where((g) => g.isNotEmpty && seen.add(g)).toList();
    debugPrint('done, 分组顺序本机保存, order: $groupOrder');
    await db.writeSetting(groupOrderKey, jsonEncode(groupOrder));
    _safeNotify();
  }

  Future<List<MinifluxCategory>> loadServerCategories() async {
    _requireServer();
    return _serialized(() => minifluxClient().listCategories());
  }

  Future<void> createGroup(String name) async {
    _requireServer();
    final title = name.trim();
    if (title.isEmpty) return;
    await _serialized(() async {
      final client = minifluxClient();
      final categories = await client.listCategories();
      if (categories.any((c) => c.title == title)) {
        throw Exception('group already exists');
      }
      await client.createCategory(title);
    });
    debugPrint('done, 新增分组写服务器, group: $title');
    _safeNotify();
  }

  Future<void> deleteGroup(String name, {required String moveTo}) async {
    _requireServer();
    final target = moveTo.trim();
    if (target == name) throw Exception('cannot move feeds into the same group');
    var moved = 0;
    await _serialized(() async {
      final client = minifluxClient();
      final categories = await client.listCategories();
      final from = categories.where((c) => c.title == name).firstOrNull;
      if (from == null) {
        debugPrint('skip, 服务器上已无该分组仅对账镜像, group: $name');
        await puller.pull(client);
        return;
      }
      final members = (await client.listFeeds())
          .where((f) => f.categoryId == from.id)
          .toList();
      if (members.isNotEmpty) {
        if (target.isNotEmpty && !categories.any((c) => c.title == target)) {
          throw Exception('target group not found on server');
        }
        final toId = target.isEmpty
            ? categories.first.id
            : categories.firstWhere((c) => c.title == target).id;
        if (toId == from.id) {
          throw Exception('cannot move feeds into the same group');
        }
        for (final f in members) {
          await client.updateFeed(f.id, categoryId: toId);
          debugPrint(
              'done, 删组前移源, serverId: ${f.id}, from: $name, to: $target, toId: $toId');
        }
        moved = members.length;
      }
      try {
        await client.deleteCategory(from.id);
      } on MinifluxException catch (e) {
        if (e.statusCode != 404) rethrow;
        debugPrint('hit, 分组服务器上已不存在, group: $name');
      }
      await puller.pull(client);
    });
    debugPrint('done, 删除分组, group: $name, moveTo: $target, movedFeeds: $moved');
    _scopeBack.removeWhere(
      (v) => v.kind == ScopeKind.group && v.groupName == name,
    );
    if (scope.kind == ScopeKind.group && scope.groupName == name) {
      await setScope(ViewScope.all, remember: false);
    }
    if (collapsedGroups.remove(name)) {
      await db.writeSetting(
        collapsedGroupsKey,
        jsonEncode(collapsedGroups.toList()),
      );
    }
    if (groupOrder.remove(name)) {
      await db.writeSetting(groupOrderKey, jsonEncode(groupOrder));
    }
    await reloadArticles();
    _safeNotify();
  }

  bool get sidebarGroupsCollapsed {
    final names = groupNames;
    if (names.isEmpty) return false;
    if (feeds.any((f) => f.groupName.isEmpty) &&
        !collapsedGroups.contains('')) {
      return false;
    }
    return names.every(collapsedGroups.contains);
  }

  Future<void> expandGroup(String group) async {
    if (!collapsedGroups.remove(group)) return;
    await db.writeSetting(
      collapsedGroupsKey,
      jsonEncode(collapsedGroups.toList()),
    );
    _safeNotify();
  }

  Future<void> collapseGroup(String group) async {
    if (!collapsedGroups.add(group)) return;
    await db.writeSetting(
      collapsedGroupsKey,
      jsonEncode(collapsedGroups.toList()),
    );
    _safeNotify();
  }

  Future<void> toggleSidebarGroupsCollapsed() async {
    if (sidebarGroupsCollapsed) {
      collapsedGroups = {};
    } else {
      collapsedGroups = {
        ...groupNames,
        if (feeds.any((f) => f.groupName.isEmpty)) '',
      };
    }
    await db.writeSetting(
      collapsedGroupsKey,
      jsonEncode(collapsedGroups.toList()),
    );
    _safeNotify();
  }

  Future<PullSummary?> importOpml(String xml) async {
    _requireServer();
    await _serialized(() => minifluxClient().importOpml(xml));
    return refreshAll(manual: true);
  }

  Future<String> exportOpml() {
    _requireServer();
    return _serialized(() => minifluxClient().exportOpml());
  }

  Future<void> setDark(bool value) async {
    dark = value;
    await db.writeSetting(darkKey, value ? 'true' : 'false');
    _safeNotify();
  }

  Future<void> setFontScale(double value) async {
    fontScale = _clampScale(value, 0.85, 1.4, 1.0);
    await db.writeSetting(fontScaleKey, fontScale.toString());
    _safeNotify();
  }

  Future<void> setArticleFontSize(double value) async {
    articleFontSize = _clampScale(value, 14, 24, 18);
    await db.writeSetting(articleFontSizeKey, articleFontSize.toString());
    _safeNotify();
  }

  Future<void> setSans(String family) async {
    if (!availableSans.contains(family)) return;
    sans = family;
    await db.writeSetting(sansKey, family);
    _safeNotify();
  }

  Future<void> setLinkOpenMode(LinkOpenMode mode) async {
    linkOpenMode = mode;
    await db.writeSetting(linkOpenModeKey, mode.name);
    _safeNotify();
  }

  bool get minifluxConfigured =>
      minifluxBaseUrl.isNotEmpty &&
      minifluxUsername.isNotEmpty &&
      minifluxPassword.isNotEmpty;

  MinifluxClient minifluxClient({http.Client? httpClient}) => MinifluxClient(
    baseUrl: minifluxBaseUrl,
    username: minifluxUsername,
    password: minifluxPassword,
    client: httpClient ?? this.httpClient,
  );

  Future<void> saveMinifluxConfig({
    required String baseUrl,
    required String username,
    required String password,
    http.Client? httpClient,
  }) async {
    final normalized = MinifluxClient.normalizeBaseUrl(baseUrl);
    final user = username.trim();
    if (user.isEmpty) throw MinifluxException('username is empty');
    if (password.isEmpty) throw MinifluxException('password is empty');
    final client = MinifluxClient(
      baseUrl: normalized,
      username: user,
      password: password,
      client: httpClient,
    );
    try {
      await client.verify();
    } finally {
      if (httpClient == null) client.client.close();
    }
    final serverChanged = normalized != minifluxBaseUrl ||
        user != minifluxUsername ||
        password != minifluxPassword;
    minifluxBaseUrl = normalized;
    minifluxUsername = user;
    minifluxPassword = password;
    await db.writeSetting(minifluxBaseUrlKey, normalized);
    await db.writeSetting(minifluxUsernameKey, user);
    await db.writeSetting(minifluxPasswordKey, password);
    if (serverChanged) {
      await db.writeSetting(
        minifluxConfigAtKey,
        '${DateTime.now().millisecondsSinceEpoch}',
      );
      await db.wipeMirror();
      _scopeBack.clear();
      await setScope(ViewScope.all, remember: false);
      unawaited(refreshAll(manual: false));
    }
    _safeNotify();
  }

  Future<void> setSidebarHidden(bool hidden) async {
    sidebarHidden = hidden;
    await db.writeSetting(sidebarHiddenKey, '$hidden');
    _safeNotify();
  }

  Future<void> setListHidden(bool hidden) async {
    listHidden = hidden;
    await db.writeSetting(listHiddenKey, '$hidden');
    _safeNotify();
  }

  Future<void> persistPaneWidths() async {
    await db.writeSetting(sidebarWidthKey, sidebarWidth.toString());
    await db.writeSetting(listWidthKey, listWidth.toString());
  }

  Future<void> setPagerEnabled(bool enabled) async {
    pagerEnabled = enabled;
    await db.writeSetting(pagerEnabledKey, '$enabled');
    _safeNotify();
  }

  Future<void> setVideoAutoplay(bool enabled) async {
    videoAutoplay = enabled;
    await db.writeSetting(videoAutoplayKey, '$enabled');
    _safeNotify();
  }

  Future<void> setVideoShortLoop(bool enabled) async {
    videoShortLoop = enabled;
    await db.writeSetting(videoShortLoopKey, '$enabled');
    _safeNotify();
  }

  Future<void> setVideoWindowSize(Size size) async {
    if (videoWindowSize == size) return;
    videoWindowSize = size;
    await db.writeSetting(videoWindowSizeKey, formatWindowSize(size));
  }

  Future<void> setVideoPreloadNet(MediaNet mode) async {
    if (videoPreloadNet == mode) return;
    videoPreloadNet = mode;
    await db.writeSetting(videoPreloadKey, mode.id);
    _safeNotify();
  }

  Future<void> setVideoPreloadLimit(int limit) async {
    final n = limit.clamp(videoPreloadMinLimit, videoPreloadMaxLimit);
    videoPreloadLimit = n;
    videoCache.maxConcurrent = n;
    await db.writeSetting(videoPreloadLimitKey, '$n');
    _safeNotify();
  }

  Future<void> setImagePrefetchNet(MediaNet mode) async {
    if (imagePrefetchNet == mode) return;
    imagePrefetchNet = mode;
    await db.writeSetting(imagePrefetchKey, mode.id);
    if (mode.enabled) mediaPrefetch.kick(this);
    _safeNotify();
  }

  Future<void> setImagePreloadNet(MediaNet mode) async {
    if (imagePreloadNet == mode) return;
    imagePreloadNet = mode;
    await db.writeSetting(imagePreloadKey, mode.id);
    final id = selectedArticleId;
    if (mode.enabled && id != null) mediaPrefetch.kickArticle(this, id);
    _safeNotify();
  }

  Future<void> setImageFullPrefetchNet(MediaNet mode) async {
    if (imageFullPrefetchNet == mode) return;
    imageFullPrefetchNet = mode;
    await db.writeSetting(imageFullPrefetchKey, mode.id);
    final id = selectedArticleId;
    if (mode.enabled && id != null) mediaPrefetch.kickArticle(this, id);
    _safeNotify();
  }

  Future<void> setVideoPrefetchNet(MediaNet mode) async {
    if (videoPrefetchNet == mode) return;
    videoPrefetchNet = mode;
    await db.writeSetting(videoPrefetchKey, mode.id);
    final id = selectedArticleId;
    if (mode.enabled && id != null) mediaPrefetch.kickArticle(this, id);
    _safeNotify();
  }

  Future<void> setVideoCacheCapGB(int gb) async {
    final n = gb.clamp(videoCacheCapMinGB, videoCacheCapMaxGB);
    if (n == videoCacheCapGB) return;
    videoCacheCapGB = n;
    videoCache.capBytes = n * 1024 * 1024 * 1024;
    await db.writeSetting(videoCacheCapKey, '$n');
    unawaited(videoCache.enforceCap());
    _safeNotify();
  }

  Future<void> setImageCacheCapGB(int gb) async {
    final n = gb.clamp(imageCacheCapMinGB, imageCacheCapMaxGB);
    if (n == imageCacheCapGB) return;
    imageCacheCapGB = n;
    imageDiskCache.capBytes = n * 1024 * 1024 * 1024;
    await db.writeSetting(imageCacheCapKey, '$n');
    unawaited(imageDiskCache.enforceCap());
    _safeNotify();
  }

  Future<void> setVideoWidth(String videoKey, double width) async {
    videoWidths[videoKey] = width;
    await db.writeSetting(videoWidthsKey, jsonEncode(videoWidths));
    _safeNotify();
  }

  bool isVideoGone(String videoKey) => videoGone.contains(videoKey);

  Future<void> markVideoGone(String videoKey) async {
    if (!videoGone.add(videoKey)) return;
    await db.writeSetting(videoGoneKey, jsonEncode(videoGone.toList()));
    _safeNotify();
  }

  Future<void> clearVideoGone(String videoKey) async {
    if (!videoGone.remove(videoKey)) return;
    await db.writeSetting(videoGoneKey, jsonEncode(videoGone.toList()));
    _safeNotify();
  }

  double? authorVolume(String author) =>
      author.isEmpty ? null : authorVolumes[author];

  double? feedVolume(int serverId) =>
      serverId <= 0 ? null : feedVolumes['$serverId'];

  double? rememberedVolume({String author = '', int feedServerId = 0}) =>
      authorVolume(author) ?? feedVolume(feedServerId);

  Future<void> setVideoVolume(
    double volume, {
    String? author,
    int? feedServerId,
  }) async {
    final v = volume.isNaN ? 1.0 : volume.clamp(0.0, videoVolumeMax);
    videoVolume = v;
    videoVolumeNotifier.value = v;
    await db.writeSetting(videoVolumeKey, '$v');
    final at = DateTime.now().millisecondsSinceEpoch;
    if (author != null && author.isNotEmpty && v > 0) {
      authorVolumes[author] = v;
      authorVolumesAt[author] = at;
      await db.writeSetting(videoAuthorVolumesKey, jsonEncode(authorVolumes));
      await db.writeSetting(videoAuthorVolumesAtKey, jsonEncode(authorVolumesAt));
    } else if (feedServerId != null && feedServerId > 0 && v > 0) {
      feedVolumes['$feedServerId'] = v;
      feedVolumesAt['$feedServerId'] = at;
      await db.writeSetting(videoFeedVolumesKey, jsonEncode(feedVolumes));
      await db.writeSetting(videoFeedVolumesAtKey, jsonEncode(feedVolumesAt));
    }
  }

  Future<void> applySyncedAuthorVolumes(
    Map<String, double> volumes,
    Map<String, int> stamps,
  ) async {
    authorVolumes = volumes.map(
      (k, v) => MapEntry(k, v.clamp(0.0, videoVolumeMax)),
    );
    authorVolumesAt = stamps;
  }

  Future<void> applySyncedFeedVolumes(
    Map<String, double> volumes,
    Map<String, int> stamps,
  ) async {
    feedVolumes = volumes.map(
      (k, v) => MapEntry(k, v.clamp(0.0, videoVolumeMax)),
    );
    feedVolumesAt = stamps;
  }

  int? videoResumePositionMs(String videoKey) {
    final e = videoProgress[videoKey];
    if (e == null || e.positionMs <= 0) return null;
    if (DateTime.now().millisecondsSinceEpoch - e.updatedAt >
        VideoProgressSync.retentionMs) {
      return null;
    }
    return e.positionMs;
  }

  Future<void> rememberVideoProgress(
    String videoKey, {
    required int positionMs,
    required int durationMs,
  }) async {
    if (_disposed) return;
    if (durationMs <= VideoProgressSync.localMinDurationMs) return;
    final p = positionMs.clamp(0, durationMs);
    videoProgress[videoKey] = VideoProgressEntry(
      p,
      durationMs,
      DateTime.now().millisecondsSinceEpoch,
    );
    await db.writeSetting(
      videoProgressKey,
      VideoProgressSync.encodeEntries(videoProgress),
    );
  }

  Future<void> resetVideoProgress(
    String videoKey, {
    required int durationMs,
  }) async {
    if (_disposed) return;
    if (!videoProgress.containsKey(videoKey) &&
        durationMs <= VideoProgressSync.localMinDurationMs) {
      return;
    }
    videoProgress[videoKey] = VideoProgressEntry(
      0,
      durationMs,
      DateTime.now().millisecondsSinceEpoch,
    );
    await db.writeSetting(
      videoProgressKey,
      VideoProgressSync.encodeEntries(videoProgress),
    );
  }

  Future<void> applySyncedVideoProgress(
    Map<String, VideoProgressEntry> entries,
  ) async {
    videoProgress = entries;
  }

  Future<void> sweepExpiredVideoProgress() async {
    final fresh = VideoProgressSync.sweepExpired(
      videoProgress,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (fresh.length == videoProgress.length) return;
    videoProgress = fresh;
    await db.writeSetting(
      videoProgressKey,
      VideoProgressSync.encodeEntries(fresh),
    );
  }

  Future<void> setBiliSessdata(String sessdata) async {
    biliSessdata = sessdata;
    await db.writeSetting(biliSessdataKey, sessdata);
    await db.writeSetting(
      biliSessdataAtKey,
      '${DateTime.now().millisecondsSinceEpoch}',
    );
    _safeNotify();
  }

  Future<void> applySyncedBiliSessdata(String sessdata, int updatedAt) async {
    biliSessdata = sessdata;
    await db.writeSetting(biliSessdataKey, sessdata);
    await db.writeSetting(biliSessdataAtKey, '$updatedAt');
    _safeNotify();
  }

  Future<void> setWeiboCookie(String cookie) async {
    weiboCookie = cookie;
    await db.writeSetting(weiboCookieKey, cookie);
    await db.writeSetting(
      weiboCookieAtKey,
      '${DateTime.now().millisecondsSinceEpoch}',
    );
    _safeNotify();
  }

  Future<void> applySyncedWeiboCookie(String cookie, int updatedAt) async {
    weiboCookie = cookie;
    await db.writeSetting(weiboCookieKey, cookie);
    await db.writeSetting(weiboCookieAtKey, '$updatedAt');
    _safeNotify();
  }

  Future<void> applySyncedMinifluxConfig(String config, int updatedAt) async {
    if (!CredentialSync.validMinifluxConfig(config)) return;
    final m = jsonDecode(config) as Map<String, dynamic>;
    final baseUrl = m['b'] as String;
    final username = m['u'] as String;
    final password = m['p'] as String;
    final changed = baseUrl != minifluxBaseUrl ||
        username != minifluxUsername ||
        password != minifluxPassword;
    minifluxBaseUrl = baseUrl;
    minifluxUsername = username;
    minifluxPassword = password;
    await db.writeSetting(minifluxBaseUrlKey, baseUrl);
    await db.writeSetting(minifluxUsernameKey, username);
    await db.writeSetting(minifluxPasswordKey, password);
    await db.writeSetting(minifluxConfigAtKey, '$updatedAt');
    if (changed) {
      await db.wipeMirror();
      _scopeBack.clear();
      await setScope(ViewScope.all, remember: false);
      unawaited(refreshAll(manual: false));
    }
    _safeNotify();
  }

  Future<void> setImageLoadMode(ImageLoadMode mode) async {
    imageLoadMode = mode;
    imageLoadModeNotifier.value = mode;
    await db.writeSetting(imageLoadModeKey, mode.name);
    _safeNotify();
  }

  Future<void> setImageHedgeSeconds(int seconds) async {
    final clamped = seconds.clamp(imageHedgeMinSeconds, imageHedgeMaxSeconds);
    imageHedgeSeconds = clamped;
    imageHedgeSecondsNotifier.value = clamped;
    await db.writeSetting(imageHedgeSecondsKey, '$clamped');
    _safeNotify();
  }

  Future<void> setLossProtect(bool enabled) async {
    lossProtect = enabled;
    await db.writeSetting(lossProtectKey, '$enabled');
    _safeNotify();
    debugPrint('done, 远端丢失保护更新, lossProtect: $enabled');
  }

  List<String> feedKeywords(int serverId) =>
      feedFilterKeywords['$serverId'] ?? const [];

  Future<void> setFilterKeywords(String raw) async {
    final keywords = parseKeywords(raw);
    if (listEquals(keywords, filterKeywords)) return;
    final at = DateTime.now().millisecondsSinceEpoch;
    filterKeywords = keywords;
    filterKeywordsAt = at;
    await db.writeSetting(filterKeywordsKey, jsonEncode(keywords));
    await db.writeSetting(filterKeywordsAtKey, '$at');
    _safeNotify();
    debugPrint('done, 全局标题黑名单更新, count: ${keywords.length}, at: $at');
    unawaited(sweepFilteredArticles());
  }

  Future<void> setFeedKeywords(int serverId, String raw) async {
    final keywords = parseKeywords(raw);
    final key = '$serverId';
    if (listEquals(keywords, feedKeywords(serverId))) return;
    final at = DateTime.now().millisecondsSinceEpoch;
    feedFilterKeywords[key] = keywords;
    feedFilterKeywordsAt[key] = at;
    await db.writeSetting(
      filterFeedKeywordsKey,
      jsonEncode(feedFilterKeywords),
    );
    await db.writeSetting(
      filterFeedKeywordsAtKey,
      jsonEncode(feedFilterKeywordsAt),
    );
    _safeNotify();
    debugPrint(
        'done, 订阅标题黑名单更新, serverId: $serverId, count: ${keywords.length}, at: $at');
    unawaited(sweepFilteredArticles());
  }

  Future<void> applySyncedFilters(
    List<String> global,
    Map<String, List<String>> byFeed,
  ) async {
    filterKeywords = global;
    feedFilterKeywords = byFeed;
    filterKeywordsAt =
        int.tryParse(await db.readSetting(filterKeywordsAtKey) ?? '') ?? 0;
    feedFilterKeywordsAt = FilterSync.decodeStamps(
      await db.readSetting(filterFeedKeywordsAtKey),
    );
    _safeNotify();
    unawaited(sweepFilteredArticles());
  }

  Future<int> sweepFilteredArticles() async {
    if (_sweeping) {
      _sweepPending = true;
      debugPrint('skip, 黑名单本地清理已在进行中, 排队本轮结束后再跑');
      return 0;
    }
    _sweeping = true;
    var removed = 0;
    try {
      final filter = await ArticleFilter.load(db);
      if (filter.isEmpty) {
        debugPrint('skip, 黑名单为空不做本地清理');
      } else {
        final doomed = <String>[];
        int? cursor;
        var pages = 0;
        while (true) {
          final page = await db.articlesPage(before: cursor);
          if (page.isEmpty) break;
          for (final row in page) {
            if (row.article.starred) continue;
            if (filter.hit(row.article.title, row.feed.serverId) != null) {
              doomed.add(row.article.id);
            }
          }
          if (page.length < articlePageLength) break;
          cursor = page.last.article.publishedAt;
          pages++;
          if (pages >= MinifluxPuller.maxScopePages) {
            debugPrint(
                'skip, 黑名单本地清理翻页超上限, 剩余下次名单变更再清, pages: $pages');
            break;
          }
        }
        if (doomed.isNotEmpty) {
          removed = await db.deleteArticles(doomed);
          sweptArticleIds.addAll(doomed);
          _unreadReadStay.removeAll(doomed);
          if (selectedArticleId != null &&
              doomed.contains(selectedArticleId)) {
            selected = null;
            selectedArticleId = null;
          }
          await reloadArticles();
          _safeNotify();
        }
        debugPrint(
            'done, 黑名单本地清理完成, removed: $removed, 判定: 标题命中关键字, 收藏豁免');
      }
    } catch (e) {
      debugPrint('fail, 黑名单本地清理失败, err: $e');
    } finally {
      _sweeping = false;
    }
    if (_sweepPending) {
      _sweepPending = false;
      return sweepFilteredArticles();
    }
    return removed;
  }

  void _listenStarredCount() {
    _starredSub?.cancel();
    _starredSub = db.watchStarredCount(dedup: dedupEnabled).listen((n) {
      starredCount = n;
      _safeNotify();
      if (scope.kind == ScopeKind.starred) {
        unawaited(reloadArticles().then((_) => _safeNotify()));
      }
    });
  }

  Future<void> setDedupEnabled(bool enabled) async {
    if (dedupEnabled == enabled) return;
    dedupEnabled = enabled;
    await db.writeSetting(dedupEnabledKey, '$enabled');
    _listenStarredCount();
    if (enabled) await sweepDuplicateArticles();
    await reloadArticles();
    _safeNotify();
    debugPrint('done, 相同文章去重更新, dedup: $enabled');
  }

  Future<int> sweepDuplicateArticles() async {
    if (!dedupEnabled) return 0;
    if (_dupSweeping) {
      _dupSweepPending = true;
      debugPrint('skip, 去重清理已在进行中, 排队本轮结束后再跑');
      return 0;
    }
    _dupSweeping = true;
    var marked = 0;
    try {
      final ids = await db.duplicateUnreadIds();
      if (ids.isNotEmpty) {
        await db.setReadBulk(ids, true);
        marked = ids.length;
        _unreadReadStay.removeAll(ids);
        await _pushEntriesStatus(
          [for (final id in ids) int.parse(id.substring(3))],
          'read',
        );
        debugPrint(
            'done, 去重清理标记已读, count: $marked, 判定: 同标题留最早入库、收藏副本优先且豁免');
      }
    } catch (e) {
      debugPrint('fail, 去重清理失败, err: $e');
    } finally {
      _dupSweeping = false;
    }
    if (_dupSweepPending) {
      _dupSweepPending = false;
      return sweepDuplicateArticles();
    }
    return marked;
  }

  Future<void> _pushEntriesStatus(List<int> entryIds, String status) async {
    if (entryIds.isEmpty) return;
    final ops = [for (final id in entryIds) ReadOp.entry(id, status)];
    await db.appendReadOps(ops);
    unawaited(_serialized(() async {
      var remaining = ops.length;
      try {
        final client = minifluxClient();
        for (var i = 0; i < ops.length; i += MinifluxPuller.statusBatchLimit) {
          final chunk =
              ops.skip(i).take(MinifluxPuller.statusBatchLimit).toList();
          await client.setEntriesStatus(
            [for (final op in chunk) op.id],
            status,
          );
          await db.removeReadOps(chunk);
          remaining -= chunk.length;
        }
      } catch (e) {
        debugPrint(
            'skip, 已读批量推送失败留离线队列, status: $status, count: $remaining, err: $e');
      }
    }));
  }

  Future<void> _propagateDedupRead(String id, bool target) async {
    if (!dedupEnabled) return;
    final states = await db.sameTitleStates(id);
    final changed = [
      for (final s in states)
        if (s.isRead != target) s.id,
    ];
    if (changed.isEmpty) return;
    await db.setReadBulk(changed, target);
    for (final cid in changed) {
      _patchItemRead(cid, target);
    }
    await _pushEntriesStatus(
      [for (final cid in changed) int.parse(cid.substring(3))],
      target ? 'read' : 'unread',
    );
    debugPrint('done, 去重联动已读, count: ${changed.length}, target: $target');
  }

  Future<void> _propagateDedupStar(String id, bool target, int nowMs) async {
    if (!dedupEnabled) return;
    final states = await db.sameTitleStates(id);
    final changed = [
      for (final s in states)
        if (s.starred != target) s.id,
    ];
    if (changed.isEmpty) return;
    await db.setStarredBulk(changed, target, nowMs);
    for (final cid in changed) {
      _patchItemStarred(cid, target, target ? nowMs : 0);
    }
    final ops = [
      for (final cid in changed)
        ReadOp.star(int.parse(cid.substring(3)), target ? 'star' : 'unstar'),
    ];
    await db.appendReadOps(ops);
    unawaited(_serialized(() async {
      var remaining = ops.length;
      try {
        final client = minifluxClient();
        for (var i = 0; i < ops.length; i += MinifluxPuller.statusBatchLimit) {
          final chunk =
              ops.skip(i).take(MinifluxPuller.statusBatchLimit).toList();
          await client.setEntriesStarred(
            [for (final op in chunk) op.id],
            target,
          );
          await db.removeReadOps(chunk);
          remaining -= chunk.length;
        }
      } catch (e) {
        debugPrint('skip, 收藏联动推送失败留离线队列, count: $remaining, err: $e');
      }
    }));
    debugPrint('done, 去重联动收藏, count: ${changed.length}, target: $target');
  }

  Future<void> setStarRetentionDays(int days) async {
    final clamped = days.clamp(starRetentionMinDays, starRetentionMaxDays);
    if (clamped == starRetentionDays) return;
    starRetentionDays = clamped;
    await db.writeSetting(starRetentionDaysKey, '$clamped');
    _safeNotify();
    debugPrint('done, 收藏保存时长更新, days: $clamped');
  }

  Future<void> setUnreadStayLimit(int limit) async {
    final clamped = limit.clamp(unreadStayMinLimit, unreadStayMaxLimit);
    if (clamped == unreadStayLimit) return;
    unreadStayLimit = clamped;
    await db.writeSetting(unreadStayLimitKey, '$clamped');
    _trimUnreadStay();
    _safeNotify();
    debugPrint('done, 未读已读保留上限更新, limit: $clamped');
  }

  Future<void> setHistoryRetentionDays(int days) async {
    if (days < 1 || days > AppDb.historyRetentionMaxDays) {
      throw SyncFeedException(
        'history retention days must be 1..${AppDb.historyRetentionMaxDays}',
      );
    }
    historyRetentionDays = days;
    await db.writeSetting(AppDb.historyRetentionDaysKey, '$days');
    _safeNotify();
  }

  Future<void> persistReaderPagerPos() async {
    await db.writeSetting(readerPagerKey, '$readerPagerX,$readerPagerY');
  }

  Future<void> persistVerticalPagerPos() async {
    await db.writeSetting(verticalPagerKey, '$verticalPagerX,$verticalPagerY');
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _refreshTimer?.cancel();
    _pollTimer?.cancel();
    _lifecycleListener?.dispose();
    _searchDebounce?.cancel();
    _feedsSub?.cancel();
    _unreadSub?.cancel();
    _starredSub?.cancel();
    historySync.dispose();
    unawaited(trafficLog.close());
    httpClient.close();
    super.dispose();
  }
}
