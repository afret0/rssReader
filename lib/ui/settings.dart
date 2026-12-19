import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../data/article_filter.dart';
import '../data/bg_theme.dart';
import '../data/bili_login.dart';
import '../data/image_cache.dart';
import '../data/image_cache_engine.dart';
import '../data/login_check.dart';
import '../data/video_cache.dart';
import '../data/video_cache_engine.dart';
import '../data/weibo_login.dart';
import '../state/app_store.dart';
import '../state/bg_state.dart';
import '../state/media_net.dart';
import '../update/app_version.dart';
import '../update/update_flow.dart';
import '../update/update_prefs.dart';
import 'bili_login_dialog.dart';
import 'feed_manage_page.dart';
import 'group_manage_page.dart';
import 'image_fallback.dart';
import 'rss_widgets.dart';
import 'swipe_back_scope.dart';
import 'theme.dart';
import 'weibo_login_dialog.dart';

class SettingsPage extends StatefulWidget {
  final AppStore store;
  final UpdatePrefs prefs;
  final BgState? bg;
  const SettingsPage({
    super.key,
    required this.store,
    required this.prefs,
    this.bg,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late double _scale;
  late double _articleSize;
  late double _starDays;
  late double _unreadStay;
  late double _hedgeSecs;
  late double _preloadLimit;
  late double _imageCapGB;
  late double _videoCapGB;
  int _videoCacheBytes = 0;
  bool _clearingCache = false;
  int _imageCacheBytes = 0;
  bool _clearingImageCache = false;
  final _focus = FocusNode();
  late final TextEditingController _minifluxUrl;
  late final TextEditingController _minifluxUser;
  late final TextEditingController _minifluxPass;
  late final FocusNode _minifluxUrlFocus;
  late final FocusNode _minifluxUserFocus;
  late final FocusNode _minifluxPassFocus;
  late String _seenMinifluxUrl;
  late String _seenMinifluxUser;
  late String _seenMinifluxPass;
  bool _hidePassword = true;
  bool _savingConfig = false;
  late final TextEditingController _historyDays;
  late final TextEditingController _filterKeywords;
  late String _syncProvider;
  late final TextEditingController _s3Endpoint;
  late final TextEditingController _s3Region;
  late final TextEditingController _s3Bucket;
  late final TextEditingController _s3Access;
  late final TextEditingController _s3Secret;
  late final TextEditingController _davUrl;
  late final TextEditingController _davUser;
  late final TextEditingController _davPass;
  bool _hideSyncSecret = true;
  bool _savingSync = false;
  LoginCheck? _biliCheck;
  LoginCheck? _weiboCheck;
  bool _biliChecking = false;
  bool _weiboChecking = false;
  int _biliCheckGen = 0;
  int _weiboCheckGen = 0;
  late String _seenBiliSessdata;
  late String _seenWeiboCookie;

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _scale = store.fontScale;
    _articleSize = store.articleFontSize;
    _starDays = store.starRetentionDays.toDouble();
    _unreadStay = store.unreadStayLimit.toDouble();
    _hedgeSecs = store.imageHedgeSeconds.toDouble();
    _preloadLimit = store.videoPreloadLimit.toDouble();
    _imageCapGB = store.imageCacheCapGB.toDouble();
    _videoCapGB = store.videoCacheCapGB.toDouble();
    unawaited(_loadVideoCacheBytes());
    unawaited(_loadImageCacheBytes());
    _minifluxUrl = TextEditingController(text: store.minifluxBaseUrl);
    _minifluxUser = TextEditingController(text: store.minifluxUsername);
    _minifluxPass = TextEditingController(text: store.minifluxPassword);
    _minifluxUrlFocus = FocusNode();
    _minifluxUserFocus = FocusNode();
    _minifluxPassFocus = FocusNode();
    _seenMinifluxUrl = store.minifluxBaseUrl;
    _seenMinifluxUser = store.minifluxUsername;
    _seenMinifluxPass = store.minifluxPassword;
    store.addListener(_syncMinifluxFields);
    _seenBiliSessdata = store.biliSessdata;
    _seenWeiboCookie = store.weiboCookie;
    store.addListener(_syncLoginChecks);
    unawaited(_checkBili());
    unawaited(_checkWeibo());
    _historyDays = TextEditingController(
      text: '${store.historyRetentionDays}',
    );
    _filterKeywords = TextEditingController(
      text: formatKeywords(store.filterKeywords),
    );
    final sync = store.historySync;
    _syncProvider = sync.provider;
    _s3Endpoint = TextEditingController(text: sync.s3Endpoint);
    _s3Region = TextEditingController(text: sync.s3Region);
    _s3Bucket = TextEditingController(text: sync.s3Bucket);
    _s3Access = TextEditingController(text: sync.s3AccessKey);
    _s3Secret = TextEditingController(text: sync.s3SecretKey);
    _davUrl = TextEditingController(text: sync.webdavUrl);
    _davUser = TextEditingController(text: sync.webdavUser);
    _davPass = TextEditingController(text: sync.webdavPass);
  }

  @override
  void dispose() {
    store.removeListener(_syncMinifluxFields);
    store.removeListener(_syncLoginChecks);
    _biliCheckGen++;
    _weiboCheckGen++;
    _focus.dispose();
    _minifluxUrl.dispose();
    _minifluxUser.dispose();
    _minifluxPass.dispose();
    _minifluxUrlFocus.dispose();
    _minifluxUserFocus.dispose();
    _minifluxPassFocus.dispose();
    _historyDays.dispose();
    _filterKeywords.dispose();
    _s3Endpoint.dispose();
    _s3Region.dispose();
    _s3Bucket.dispose();
    _s3Access.dispose();
    _s3Secret.dispose();
    _davUrl.dispose();
    _davUser.dispose();
    _davPass.dispose();
    super.dispose();
  }

  void _close() {
    Navigator.of(context).maybePop();
  }

  Future<void> _loadVideoCacheBytes() async {
    final bytes = await videoCache.bytes();
    if (!mounted) return;
    setState(() => _videoCacheBytes = bytes);
  }

  Future<void> _loadImageCacheBytes() async {
    final bytes = await imageDiskCache.bytes();
    if (!mounted) return;
    setState(() => _imageCacheBytes = bytes);
  }

  Future<void> _checkBili() async {
    final gen = ++_biliCheckGen;
    final sess = store.biliSessdata;
    if (sess.isEmpty) {
      _biliChecking = false;
      _biliCheck = null;
      return;
    }
    _biliChecking = true;
    final r = await BiliLogin(store.httpClient).check(sess);
    if (!mounted || gen != _biliCheckGen) return;
    setState(() {
      _biliChecking = false;
      _biliCheck = r;
    });
  }

  Future<void> _checkWeibo() async {
    final gen = ++_weiboCheckGen;
    final cookie = store.weiboCookie;
    if (cookie.isEmpty) {
      _weiboChecking = false;
      _weiboCheck = null;
      return;
    }
    _weiboChecking = true;
    final r = await WeiboLogin(store.httpClient).check(cookie);
    if (!mounted || gen != _weiboCheckGen) return;
    setState(() {
      _weiboChecking = false;
      _weiboCheck = r;
    });
  }

  void _syncLoginChecks() {
    var changed = false;
    if (store.biliSessdata != _seenBiliSessdata) {
      _seenBiliSessdata = store.biliSessdata;
      unawaited(_checkBili());
      changed = true;
    }
    if (store.weiboCookie != _seenWeiboCookie) {
      _seenWeiboCookie = store.weiboCookie;
      unawaited(_checkWeibo());
      changed = true;
    }
    if (changed && mounted) setState(() {});
  }

  (String, Color) _loginStatus(
    BuildContext context, {
    required bool empty,
    required bool checking,
    required LoginCheck? check,
    required String emptyLabel,
  }) {
    final t = inkOf(context);
    if (empty) return (emptyLabel, t.ink);
    if (checking || check == null) return ('验证中…', t.inkMuted);
    return switch (check) {
      LoginCheck.valid => ('已登录', t.ink),
      LoginCheck.expired => ('已失效，请重新扫码', t.danger),
      LoginCheck.error => ('验证失败（网络错误）', t.inkMuted),
    };
  }

  String _cacheSize(int bytes) => bytes >= 1073741824
      ? '${(bytes / 1073741824).toStringAsFixed(2)} GB'
      : '${(bytes / 1048576).toStringAsFixed(1)} MB';

  Future<void> _clearVideoCache() async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _clearingCache = true);
    await videoCache.clear();
    if (!mounted) return;
    setState(() => _clearingCache = false);
    await _loadVideoCacheBytes();
    messenger.showSnackBar(const SnackBar(content: Text('已清理视频缓存')));
  }

  Future<void> _clearImageCache() async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _clearingImageCache = true);
    await imageDiskCache.clear();
    if (!mounted) return;
    setState(() => _clearingImageCache = false);
    await _loadImageCacheBytes();
    messenger.showSnackBar(const SnackBar(content: Text('已清理图片缓存')));
  }

  void _syncMinifluxFields() {
    void refresh(
      TextEditingController controller,
      FocusNode focus,
      String value,
    ) {
      if (focus.hasFocus || controller.text == value) return;
      controller.value = TextEditingValue(text: value);
    }

    if (store.minifluxBaseUrl != _seenMinifluxUrl) {
      _seenMinifluxUrl = store.minifluxBaseUrl;
      refresh(_minifluxUrl, _minifluxUrlFocus, _seenMinifluxUrl);
    }
    if (store.minifluxUsername != _seenMinifluxUser) {
      _seenMinifluxUser = store.minifluxUsername;
      refresh(_minifluxUser, _minifluxUserFocus, _seenMinifluxUser);
    }
    if (store.minifluxPassword != _seenMinifluxPass) {
      _seenMinifluxPass = store.minifluxPassword;
      refresh(_minifluxPass, _minifluxPassFocus, _seenMinifluxPass);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SwipeBackScope(onBack: _close, child: _buildPage(context));
  }

  Widget _buildPage(BuildContext context) {
    final t = inkOf(context);
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
        SingleActivator(
          LogicalKeyboardKey.comma,
          meta: mac,
          control: !mac,
          includeRepeats: false,
        ): _close,
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: Scaffold(
          backgroundColor: t.paper,
          body: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    RssSpacing.lg,
                    RssSpacing.lg,
                    RssSpacing.lg,
                    RssSpacing.sm,
                  ),
                  child: Row(
                    children: [
                      RssIconButton(
                        icon: Icons.arrow_back,
                        label: '返回',
                        onPressed: _close,
                      ),
                      const SizedBox(width: RssSpacing.sm),
                      Text(
                        '设置',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: t.ink,
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final columns = constraints.maxWidth >= 1400
                          ? 3
                          : constraints.maxWidth >= 900
                          ? 2
                          : 1;
                      final cards = _cards(context);
                      final perColumn = (cards.length / columns).ceil();
                      return SingleChildScrollView(
                        padding: const EdgeInsets.all(RssSpacing.lg),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (var c = 0; c < columns; c++) ...[
                              if (c > 0) const SizedBox(width: RssSpacing.lg),
                              Expanded(
                                child: Column(
                                  children: [
                                    for (
                                      var i = c * perColumn;
                                      i < (c + 1) * perColumn &&
                                          i < cards.length;
                                      i++
                                    ) ...[
                                      if (i > c * perColumn)
                                        const SizedBox(height: RssSpacing.lg),
                                      cards[i],
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _cards(BuildContext context) {
    final t = inkOf(context);
    final bg = widget.bg;
    return [
      _card(context, '外观', [
        SwitchListTile(
          title: Text('深色模式', style: TextStyle(fontSize: 13, color: t.ink)),
          value: store.dark,
          onChanged: store.setDark,
          contentPadding: EdgeInsets.zero,
        ),
        if (bg != null)
          _row(
            context,
            '背景图案',
            ListenableBuilder(
              listenable: bg,
              builder: (context, _) => Row(
                children: [
                  Expanded(
                    child: DropdownButton<String>(
                      value: bg.themeId,
                      isExpanded: true,
                      underline: const SizedBox.shrink(),
                      style: TextStyle(fontSize: 13, color: t.ink),
                      dropdownColor: t.surface,
                      items: [
                        const DropdownMenuItem(
                          value: shellBgRandom,
                          child: Text('随机图案'),
                        ),
                        for (final theme in shellBgThemes)
                          DropdownMenuItem(
                            value: theme.id,
                            child: Text(theme.name),
                          ),
                        const DropdownMenuItem(
                          value: shellBgNone,
                          child: Text('不使用'),
                        ),
                      ],
                      onChanged: (v) {
                        if (v != null) bg.setTheme(v);
                      },
                    ),
                  ),
                  if (bg.themeId == shellBgRandom)
                    TextButton(
                      onPressed: bg.randomize,
                      child: const Text('换一个'),
                    ),
                ],
              ),
            ),
          ),
        _row(
          context,
          '界面字体',
          Row(
            children: [
              Expanded(
                child: DropdownButton<String>(
                  value: store.availableSans.contains(store.sans)
                      ? store.sans
                      : 'MiSans',
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  style: TextStyle(fontSize: 13, color: t.ink),
                  dropdownColor: t.surface,
                  items: [
                    for (final f in store.availableSans)
                      DropdownMenuItem(value: f, child: Text(f)),
                  ],
                  onChanged: (v) {
                    if (v != null) store.setSans(v);
                  },
                ),
              ),
              if (!kIsWeb)
                TextButton(onPressed: _importFont, child: const Text('导入字体')),
            ],
          ),
        ),
        _slider(
          context,
          '界面字号',
          _scale,
          0.85,
          1.4,
          11,
          '${(_scale * 100).round()}%',
          (v) => setState(() => _scale = v),
          (v) => store.setFontScale(v),
        ),
        _slider(
          context,
          '正文字号',
          _articleSize,
          14,
          24,
          10,
          '${_articleSize.round()}px',
          (v) => setState(() => _articleSize = v),
          (v) => store.setArticleFontSize(v),
        ),
      ]),
      _card(context, '阅读', [
        if (!kIsWeb) ...[
          _row(
            context,
            '链接打开方式',
            DropdownButton<String>(
              value: store.linkOpenMode.name,
              isExpanded: true,
              underline: const SizedBox.shrink(),
              style: TextStyle(fontSize: 13, color: t.ink),
              dropdownColor: t.surface,
              items: const [
                DropdownMenuItem(value: 'app', child: Text('跳转 app')),
                DropdownMenuItem(value: 'browser', child: Text('系统浏览器')),
                DropdownMenuItem(value: 'inApp', child: Text('应用内浏览器')),
              ],
              onChanged: (v) {
                final mode = LinkOpenMode.values.asNameMap()[v];
                if (mode != null) store.setLinkOpenMode(mode);
              },
            ),
          ),
          Text(
            '跳转 app：优先用目标应用打开（仅 Android），未安装时回落浏览器；应用内浏览器仅 Android 生效，其余平台走系统浏览器。',
            style: TextStyle(fontSize: 12, color: t.inkMuted),
          ),
        ],
        SwitchListTile(
          title: Text(
            '悬浮翻页按钮',
            style: TextStyle(fontSize: 13, color: t.ink),
          ),
          value: store.pagerEnabled,
          onChanged: store.setPagerEnabled,
          contentPadding: EdgeInsets.zero,
        ),
        _slider(
          context,
          '已读保留',
          _unreadStay,
          unreadStayMinLimit.toDouble(),
          unreadStayMaxLimit.toDouble(),
          unreadStayMaxLimit - unreadStayMinLimit,
          '${_unreadStay.round()} 篇',
          (v) => setState(() => _unreadStay = v),
          (v) => store.setUnreadStayLimit(v.round()),
        ),
        Text(
          '未读列表只保留最近读过的这么多篇已读文章，读新的一篇就把最旧的移出；0 = 不保留。正在读的那篇始终保留，只影响本机列表显示，不改服务器已读状态。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
        _slider(
          context,
          '收藏保留',
          _starDays,
          starRetentionMinDays.toDouble(),
          starRetentionMaxDays.toDouble(),
          starRetentionMaxDays - starRetentionMinDays,
          '${_starDays.round()} 天',
          (v) => setState(() => _starDays = v),
          (v) => store.setStarRetentionDays(v.round()),
        ),
        Text(
          '收藏超过该天数自动取消收藏（写服务器，对所有设备生效），文章本身不删除；清理在每次拉取完成后执行。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      _card(context, '图片', [
        _row(
          context,
          '加载方式',
          DropdownButton<String>(
            value: store.imageLoadMode.name,
            isExpanded: true,
            underline: const SizedBox.shrink(),
            style: TextStyle(fontSize: 13, color: t.ink),
            dropdownColor: t.surface,
            items: const [
              DropdownMenuItem(value: 'direct', child: Text('直连图床')),
              DropdownMenuItem(value: 'proxy', child: Text('走服务器缓存')),
              DropdownMenuItem(value: 'race', child: Text('直连优先，缓存竞速')),
            ],
            onChanged: (v) {
              final mode = ImageLoadMode.values.asNameMap()[v];
              if (mode != null) {
                setState(() {});
                store.setImageLoadMode(mode);
              }
            },
          ),
        ),
        Text(
          '直连优先：先连源站图床，失败立即走服务器缓存；超过等待秒数未出图再并行拉缓存，谁先出图用谁。web 端此档按走缓存加载。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
        if (store.imageLoadMode == ImageLoadMode.race)
          _slider(
            context,
            '竞速等待',
            _hedgeSecs,
            imageHedgeMinSeconds.toDouble(),
            imageHedgeMaxSeconds.toDouble(),
            imageHedgeMaxSeconds - imageHedgeMinSeconds,
            '${_hedgeSecs.round()} 秒',
            (v) => setState(() => _hedgeSecs = v),
            (v) => store.setImageHedgeSeconds(v.round()),
          ),
        if (!kIsWeb) ...[
          _netRow(
            context,
            '正文图预加载',
            '打开文章就把正文里的图下好，看图不再等',
            store.imagePreloadNet,
            store.setImagePreloadNet,
          ),
          _netRow(
            context,
            '未读预下载',
            '每次刷新后，后台把全部未读文章的正文图下好',
            store.imagePrefetchNet,
            store.setImagePrefetchNet,
          ),
          _netRow(
            context,
            '画廊原图',
            '点开大图看原图时提前下好；流量下只提前备下一张',
            store.imageFullPrefetchNet,
            store.setImageFullPrefetchNet,
          ),
          _slider(
            context,
            '缓存上限',
            _imageCapGB,
            imageCacheCapMinGB.toDouble(),
            imageCacheCapMaxGB.toDouble(),
            imageCacheCapMaxGB - imageCacheCapMinGB,
            '${_imageCapGB.round()} GB',
            (v) => setState(() => _imageCapGB = v),
            (v) async {
              await store.setImageCacheCapGB(v.round());
              await _loadImageCacheBytes();
            },
          ),
          _row(
            context,
            '缓存占用',
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_cacheSize(_imageCacheBytes)}（超限删最旧）',
                    style: TextStyle(fontSize: 13, color: t.ink),
                  ),
                ),
                TextButton(
                  onPressed: _clearingImageCache ? null : _clearImageCache,
                  child: const Text('清理'),
                ),
              ],
            ),
          ),
        ],
      ]),
      if (!kIsWeb)
        _card(context, '视频', [
          SwitchListTile(
            title: Text(
              '自动播放',
              style: TextStyle(fontSize: 13, color: t.ink),
            ),
            subtitle: Text(
              '抖音/微博/B站等视频可见过半时自动播放，滚出视口自动暂停、滚回续播；手动暂停的不续播',
              style: TextStyle(fontSize: 12, color: t.inkMuted),
            ),
            value: store.videoAutoplay,
            onChanged: store.setVideoAutoplay,
            contentPadding: EdgeInsets.zero,
          ),
          _netRow(
            context,
            '可见预加载',
            '视频滚进屏幕就提前下；大视频只下前 60 秒，播放时看到哪下到哪并提前 60 秒',
            store.videoPreloadNet,
            store.setVideoPreloadNet,
          ),
          _netRow(
            context,
            '整片预下载',
            '打开文章就把整片下好；超过 2 分钟或 50MB 的大视频只备开头',
            store.videoPrefetchNet,
            store.setVideoPrefetchNet,
          ),
          if (store.videoPreload || store.videoPrefetch)
            _slider(
              context,
              '同时下载数',
              _preloadLimit,
              1,
              5,
              4,
              '每源 ${_preloadLimit.round()} 个',
              (v) => setState(() => _preloadLimit = v),
              (v) => store.setVideoPreloadLimit(v.round()),
            ),
          _slider(
            context,
            '缓存上限',
            _videoCapGB,
            videoCacheCapMinGB.toDouble(),
            videoCacheCapMaxGB.toDouble(),
            videoCacheCapMaxGB - videoCacheCapMinGB,
            '${_videoCapGB.round()} GB',
            (v) => setState(() => _videoCapGB = v),
            (v) async {
              await store.setVideoCacheCapGB(v.round());
              await _loadVideoCacheBytes();
            },
          ),
          _row(
            context,
            '缓存占用',
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_cacheSize(_videoCacheBytes)}（超限删最旧）',
                    style: TextStyle(fontSize: 13, color: t.ink),
                  ),
                ),
                TextButton(
                  onPressed: _clearingCache ? null : _clearVideoCache,
                  child: const Text('清理'),
                ),
              ],
            ),
          ),
        ]),
      _card(context, '数据', [
        _row(
          context,
          'OPML',
          Row(
            children: [
              TextButton(
                onPressed: store.minifluxConfigured ? _importOpml : null,
                child: const Text('导入'),
              ),
              const SizedBox(width: RssSpacing.sm),
              TextButton(
                onPressed: store.minifluxConfigured ? _exportOpml : null,
                child: const Text('导出'),
              ),
            ],
          ),
        ),
        _row(
          context,
          '保留策略',
          Text(
            '本地缓存保留 90 天（按入库时间，收藏中的除外），服务器不受影响',
            style: TextStyle(fontSize: 13, color: t.inkMuted),
          ),
        ),
        SwitchListTile(
          title: Text(
            '远端丢失保护',
            style: TextStyle(fontSize: 13, color: t.ink),
          ),
          subtitle: Text(
            '服务器订阅列表突然为空时绝不清空本地镜像与文章；关闭后按服务器原样同步',
            style: TextStyle(fontSize: 12, color: t.inkMuted),
          ),
          value: store.lossProtect,
          onChanged: store.setLossProtect,
          contentPadding: EdgeInsets.zero,
        ),
      ]),
      _card(context, '内容过滤', [
        TextField(
          controller: _filterKeywords,
          minLines: 2,
          maxLines: 6,
          keyboardType: TextInputType.multiline,
          decoration: const InputDecoration(
            labelText: '标题关键字黑名单（逗号分隔）',
            alignLabelWithHint: true,
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        Row(
          children: [
            TextButton(
              key: const ValueKey('filter-keywords-save'),
              onPressed: _saveFilterKeywords,
              child: const Text('保存'),
            ),
          ],
        ),
        const SizedBox(height: RssSpacing.sm),
        Text(
          '所有订阅通用，逗号分隔（大小写不敏感子串）：新拉取的文章标题含任一关键字就不入库；'
          '保存后立刻异步清理本地已入库的命中文章（含未读，收藏中的除外）。'
          '名单随云同步在各设备生效，服务器文章不动；单个订阅的关键字在订阅管理页的编辑弹窗里配置。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      _card(context, '订阅管理', [
        _row(
          context,
          '服务器订阅',
          Row(
            children: [
              TextButton(
                onPressed: _openFeedManage,
                child: const Text('打开管理页'),
              ),
            ],
          ),
        ),
        Text(
          '管理服务器上的订阅：修改 Feed URL、显示名称、分组，添加或删除订阅，查看抓取失败的源。改动对所有设备生效。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
        _row(
          context,
          '分组管理',
          Row(
            children: [
              TextButton(
                onPressed: _openGroupManage,
                child: const Text('管理分组'),
              ),
            ],
          ),
        ),
        Text(
          '新增、重命名、删除分组，把订阅拖入其它分组（对所有设备生效）；拖动分组顺序仅本机保存。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      _card(context, '浏览记录', [
        _row(
          context,
          '保存时间',
          Row(
            children: [
              SizedBox(
                width: 90,
                child: TextField(
                  controller: _historyDays,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  textAlignVertical: TextAlignVertical.center,
                  decoration: const InputDecoration(
                    isDense: true,
                    suffixText: '天',
                  ),
                  onSubmitted: (_) {
                    _historyDays.clearComposing();
                    _saveHistoryDays();
                  },
                ),
              ),
              const SizedBox(width: RssSpacing.sm),
              TextButton(
                onPressed: _saveHistoryDays,
                child: const Text('保存'),
              ),
            ],
          ),
        ),
        Text(
          '打开文章即记录，同一篇只留最近一次浏览。默认 30 天，可设 1~3650 天；'
          '过期记录每次刷新后清理，本地与云端一并删除。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      _biliCard(context),
      _weiboCard(context),
      _syncCard(context),
      _card(context, '服务器', [
        TextField(
          controller: _minifluxUrl,
          focusNode: _minifluxUrlFocus,
          decoration: const InputDecoration(
            labelText: 'Miniflux 地址（如 http://121.40.66.234:18080）',
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _minifluxUser,
          focusNode: _minifluxUserFocus,
          decoration: const InputDecoration(labelText: '账号'),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _minifluxPass,
          focusNode: _minifluxPassFocus,
          obscureText: _hidePassword,
          decoration: InputDecoration(
            labelText: '密码',
            suffixIcon: RssIconButton(
              icon: _hidePassword
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              label: _hidePassword ? '显示密码' : '隐藏密码',
              onPressed: () => setState(() => _hidePassword = !_hidePassword),
            ),
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        Row(
          children: [
            FilledButton(
              onPressed: _savingConfig ? null : _saveMinifluxConfig,
              child: _savingConfig
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('保存并验证'),
            ),
          ],
        ),
        const SizedBox(height: RssSpacing.sm),
        Text(
          '家里 Miniflux 采集端：负责抓取全部订阅源，App 从它拉取文章与已读状态，多设备自动一致。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      _card(context, '关于', [
        FutureBuilder<String>(
          future: loadAppVersion(),
          builder: (context, snap) => _row(
            context,
            '版本',
            Text(
              snap.data ?? '…',
              style: TextStyle(fontSize: 13, color: t.inkMuted),
            ),
          ),
        ),
        _row(
          context,
          '更新',
          TextButton(
            onPressed: () => checkUpdateManually(context, widget.prefs),
            child: const Text('检查更新'),
          ),
        ),
      ]),
    ];
  }

  Widget _card(BuildContext context, String title, List<Widget> children) {
    final t = inkOf(context);
    return Material(
      color: t.surface,
      borderRadius: RssRadius.card,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(RssSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: t.ink,
              ),
            ),
            const SizedBox(height: RssSpacing.md),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _netRow(
    BuildContext context,
    String label,
    String note,
    MediaNet value,
    ValueChanged<MediaNet> onChanged,
  ) {
    final t = inkOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: RssSpacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(fontSize: 13, color: t.ink)),
                const SizedBox(height: 2),
                Text(
                  note,
                  style: TextStyle(fontSize: 12, color: t.inkMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: RssSpacing.sm),
          DropdownButton<MediaNet>(
            value: value,
            underline: const SizedBox.shrink(),
            style: TextStyle(fontSize: 13, color: t.ink),
            dropdownColor: t.surface,
            items: [
              for (final m in MediaNet.values)
                DropdownMenuItem(value: m, child: Text(m.label)),
            ],
            onChanged: (m) {
              if (m != null) onChanged(m);
            },
          ),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, String label, Widget trailing) {
    final t = inkOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: RssSpacing.sm),
      child: Row(
        children: [
          SizedBox(
            width: 88,
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: t.inkMuted),
            ),
          ),
          Expanded(child: trailing),
        ],
      ),
    );
  }

  Widget _slider(
    BuildContext context,
    String label,
    double value,
    double min,
    double max,
    int divisions,
    String display,
    ValueChanged<double> onChanged,
    ValueChanged<double> onChangeEnd,
  ) {
    final t = inkOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: RssSpacing.sm),
      child: Row(
        children: [
          SizedBox(
            width: 88,
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: t.inkMuted),
            ),
          ),
          Expanded(
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
              onChangeEnd: onChangeEnd,
            ),
          ),
          SizedBox(
            width: 52,
            child: Text(
              display,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 12, color: t.inkMuted),
            ),
          ),
        ],
      ),
    );
  }

  Widget _biliCard(BuildContext context) {
    final t = inkOf(context);
    final sess = store.biliSessdata;
    final (label, labelColor) = _loginStatus(
      context,
      empty: sess.isEmpty,
      checking: _biliChecking,
      check: _biliCheck,
      emptyLabel: '未登录（最高720p）',
    );
    return _card(context, 'B站登录', [
      _row(
        context,
        '状态',
        Text(
          label,
          style: TextStyle(fontSize: 13, color: labelColor),
        ),
      ),
      const SizedBox(height: RssSpacing.sm),
      Align(
        alignment: Alignment.centerLeft,
        child: Wrap(
          spacing: RssSpacing.sm,
          runSpacing: RssSpacing.sm,
          children: [
            if (sess.isEmpty || _biliCheck == LoginCheck.expired)
              FilledButton(
                onPressed: () async {
                  final ok = await showBiliLoginDialog(context, store);
                  if (ok && mounted) setState(() {});
                },
                child: const Text('扫码登录'),
              ),
            if (sess.isNotEmpty)
              TextButton(
                onPressed: _biliChecking
                    ? null
                    : () {
                        unawaited(_checkBili());
                        setState(() {});
                      },
                child: const Text('检测'),
              ),
            if (sess.isNotEmpty)
              TextButton(
                onPressed: () => store.setBiliSessdata(''),
                child: const Text('退出登录'),
              ),
          ],
        ),
      ),
      Text(
        '登录仅用于解锁更高画质；登录态随浏览记录云同步共享到其它设备，'
        '未启用同步则仅本机。',
        style: TextStyle(fontSize: 12, color: t.inkMuted),
      ),
    ]);
  }

  Widget _weiboCard(BuildContext context) {
    final t = inkOf(context);
    final cookie = store.weiboCookie;
    final (label, labelColor) = _loginStatus(
      context,
      empty: cookie.isEmpty,
      checking: _weiboChecking,
      check: _weiboCheck,
      emptyLabel: '未登录（取流易被风控）',
    );
    return _card(context, '微博登录', [
      _row(
        context,
        '状态',
        Text(
          label,
          style: TextStyle(fontSize: 13, color: labelColor),
        ),
      ),
      const SizedBox(height: RssSpacing.sm),
      Align(
        alignment: Alignment.centerLeft,
        child: Wrap(
          spacing: RssSpacing.sm,
          runSpacing: RssSpacing.sm,
          children: [
            if (cookie.isEmpty || _weiboCheck == LoginCheck.expired)
              FilledButton(
                onPressed: () async {
                  final ok = await showWeiboLoginDialog(context, store);
                  if (ok && mounted) setState(() {});
                },
                child: const Text('扫码登录'),
              ),
            if (cookie.isNotEmpty)
              TextButton(
                onPressed: _weiboChecking
                    ? null
                    : () {
                        unawaited(_checkWeibo());
                        setState(() {});
                      },
                child: const Text('检测'),
              ),
            if (cookie.isNotEmpty)
              TextButton(
                onPressed: () => store.setWeiboCookie(''),
                child: const Text('退出登录'),
              ),
          ],
        ),
      ),
      Text(
        '登录用于微博视频取流更稳定；登录态随浏览记录云同步共享到其它设备，'
        '未启用同步则仅本机。',
        style: TextStyle(fontSize: 12, color: t.inkMuted),
      ),
    ]);
  }

  Widget _syncCard(BuildContext context) {
    final t = inkOf(context);
    final sync = store.historySync;
    return _card(context, '浏览记录云同步', [
      _row(
        context,
        '方式',
        DropdownButton<String>(
          value: _syncProvider,
          isExpanded: true,
          underline: const SizedBox.shrink(),
          style: TextStyle(fontSize: 13, color: t.ink),
          dropdownColor: t.surface,
          items: const [
            DropdownMenuItem(value: '', child: Text('不启用')),
            DropdownMenuItem(value: 's3', child: Text('S3 兼容对象存储')),
            DropdownMenuItem(value: 'webdav', child: Text('WebDAV')),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _syncProvider = v);
          },
        ),
      ),
      if (_syncProvider == 's3') ...[
        TextField(
          controller: _s3Endpoint,
          decoration: const InputDecoration(
            labelText: 'Endpoint（如 https://oss-cn-hangzhou.aliyuncs.com）',
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _s3Region,
          decoration: const InputDecoration(
            labelText: 'Region（如 cn-hangzhou，可留空）',
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _s3Bucket,
          decoration: const InputDecoration(labelText: 'Bucket'),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _s3Access,
          decoration: const InputDecoration(labelText: 'AccessKey ID'),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _s3Secret,
          obscureText: _hideSyncSecret,
          decoration: InputDecoration(
            labelText: 'AccessKey Secret',
            suffixIcon: RssIconButton(
              icon: _hideSyncSecret
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              label: _hideSyncSecret ? '显示密钥' : '隐藏密钥',
              onPressed: () =>
                  setState(() => _hideSyncSecret = !_hideSyncSecret),
            ),
          ),
        ),
      ],
      if (_syncProvider == 'webdav') ...[
        TextField(
          controller: _davUrl,
          decoration: const InputDecoration(
            labelText: '服务器目录（如 https://dav.jianguoyun.com/dav/rssReader）',
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _davUser,
          decoration: const InputDecoration(labelText: '账号'),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _davPass,
          obscureText: _hideSyncSecret,
          decoration: InputDecoration(
            labelText: '密码',
            suffixIcon: RssIconButton(
              icon: _hideSyncSecret
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              label: _hideSyncSecret ? '显示密码' : '隐藏密码',
              onPressed: () =>
                  setState(() => _hideSyncSecret = !_hideSyncSecret),
            ),
          ),
        ),
      ],
      const SizedBox(height: RssSpacing.md),
      ListenableBuilder(
        listenable: sync,
        builder: (context, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                FilledButton(
                  onPressed: _savingSync ? null : _saveSyncConfig,
                  child: _savingSync
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('保存并验证'),
                ),
                const SizedBox(width: RssSpacing.md),
                TextButton(
                  onPressed: sync.enabled && !sync.syncing && !_savingSync
                      ? _syncNow
                      : null,
                  child: const Text('立即同步'),
                ),
              ],
            ),
            const SizedBox(height: RssSpacing.sm),
            Text(
              sync.syncing
                  ? '同步中…'
                  : sync.lastError.isNotEmpty
                  ? '上次失败：${sync.lastError}'
                  : sync.lastOkAt > 0
                  ? '上次同步 ${fullTime(sync.lastOkAt)}'
                  : '尚未同步',
              style: TextStyle(
                fontSize: 12,
                color: sync.lastError.isNotEmpty && !sync.syncing
                    ? t.danger
                    : t.inkMuted,
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: RssSpacing.sm),
      Text(
        '只同步浏览记录（不含文章正文），各设备填同一存储即可。'
        '增量同步：只上传本机新浏览、只下载其它设备的新记录；启动与每次刷新后自动同步。',
        style: TextStyle(fontSize: 12, color: t.inkMuted),
      ),
    ]);
  }

  Future<void> _saveHistoryDays() async {
    final messenger = ScaffoldMessenger.of(context);
    final raw = _historyDays.text.trim();
    final days = int.tryParse(raw);
    if (days == null || days < 1 || days > 3650) {
      messenger.showSnackBar(
        const SnackBar(content: Text('保存时间需为 1~3650 的整数天')),
      );
      return;
    }
    await store.setHistoryRetentionDays(days);
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text('浏览记录保存 $days 天，过期记录将在下次刷新后清理')),
    );
  }

  Future<void> _saveFilterKeywords() async {
    final messenger = ScaffoldMessenger.of(context);
    _filterKeywords.clearComposing();
    await store.setFilterKeywords(_filterKeywords.text);
    if (!mounted) return;
    final count = store.filterKeywords.length;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          count == 0 ? '已清空全局标题黑名单' : '全局标题黑名单 $count 个关键字，正在清理本地命中文章',
        ),
      ),
    );
  }

  Future<void> _saveSyncConfig() async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _savingSync = true);
    try {
      await store.historySync.saveConfig(
        provider: _syncProvider,
        endpoint: _s3Endpoint.text,
        region: _s3Region.text,
        bucket: _s3Bucket.text,
        accessKey: _s3Access.text,
        secretKey: _s3Secret.text,
        webdavUrl: _davUrl.text,
        webdavUser: _davUser.text,
        webdavPass: _davPass.text,
      );
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            _syncProvider.isEmpty ? '已关闭浏览记录云同步' : '已连接并保存同步配置',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _savingSync = false);
    }
  }

  Future<void> _syncNow() async {
    final messenger = ScaffoldMessenger.of(context);
    final result = await store.historySync.syncNow();
    if (!mounted) return;
    if (result != null) {
      await store.reloadArticles();
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '同步完成：上传 ${result.uploaded} 条，接收 ${result.merged} 条',
          ),
        ),
      );
    } else {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            store.historySync.lastError.isEmpty
                ? '同步未完成'
                : store.historySync.lastError,
          ),
        ),
      );
    }
  }

  Future<void> _openFeedManage() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => FeedManagePage(store: store)),
    );
    if (mounted) _focus.requestFocus();
  }

  Future<void> _openGroupManage() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => GroupManagePage(store: store)),
    );
    if (mounted) _focus.requestFocus();
  }

  Future<void> _saveMinifluxConfig() async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _savingConfig = true);
    try {
      await store.saveMinifluxConfig(
        baseUrl: _minifluxUrl.text,
        username: _minifluxUser.text,
        password: _minifluxPass.text,
      );
      if (!mounted) return;
      messenger.showSnackBar(
        const SnackBar(content: Text('已连接并保存 Miniflux 配置')),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _savingConfig = false);
    }
  }

  Future<void> _importFont() async {
    final messenger = ScaffoldMessenger.of(context);
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: ['ttf', 'otf'],
    );
    if (file == null) return;
    try {
      await store.importFont(file.name, await file.readAsBytes());
      messenger.showSnackBar(SnackBar(content: Text('已导入字体 ${file.name}')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _importOpml() async {
    final messenger = ScaffoldMessenger.of(context);
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: ['opml', 'xml'],
    );
    if (file == null) return;
    try {
      await store.importOpml(
        utf8.decode(await file.readAsBytes(), allowMalformed: true),
      );
      messenger.showSnackBar(
        const SnackBar(content: Text('已导入服务器（已存在的订阅自动跳过）')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _exportOpml() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final xml = await store.exportOpml();
      final target = await FilePicker.saveFile(
        dialogTitle: '导出 OPML',
        fileName: 'rssReader.opml',
        bytes: Uint8List.fromList(utf8.encode(xml)),
      );
      if (target != null) {
        messenger.showSnackBar(const SnackBar(content: Text('已导出 OPML')));
      }
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
  }
}
