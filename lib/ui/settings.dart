import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/bg_theme.dart';
import '../data/opml.dart';
import '../state/app_store.dart';
import '../state/bg_state.dart';
import '../update/app_version.dart';
import '../update/update_flow.dart';
import '../update/update_prefs.dart';
import 'feed_manage_page.dart';
import 'miniflux_page.dart';
import 'rss_widgets.dart';
import 'theme.dart';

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
  final _focus = FocusNode();
  late final TextEditingController _minifluxUrl;
  late final TextEditingController _minifluxUser;
  late final TextEditingController _minifluxPass;
  bool _hidePassword = true;
  bool _savingConfig = false;
  String _syncProvider = '';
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

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _scale = store.fontScale;
    _articleSize = store.articleFontSize;
    _minifluxUrl = TextEditingController(text: store.minifluxBaseUrl);
    _minifluxUser = TextEditingController(text: store.minifluxUsername);
    _minifluxPass = TextEditingController(text: store.minifluxPassword);
    final sync = store.sync;
    _syncProvider = sync?.provider ?? '';
    _s3Endpoint = TextEditingController(text: sync?.s3Endpoint ?? '');
    _s3Region = TextEditingController(text: sync?.s3Region ?? '');
    _s3Bucket = TextEditingController(text: sync?.s3Bucket ?? '');
    _s3Access = TextEditingController(text: sync?.s3AccessKey ?? '');
    _s3Secret = TextEditingController(text: sync?.s3SecretKey ?? '');
    _davUrl = TextEditingController(text: sync?.webdavUrl ?? '');
    _davUser = TextEditingController(text: sync?.webdavUser ?? '');
    _davPass = TextEditingController(text: sync?.webdavPass ?? '');
  }

  @override
  void dispose() {
    _focus.dispose();
    _minifluxUrl.dispose();
    _minifluxUser.dispose();
    _minifluxPass.dispose();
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

  @override
  Widget build(BuildContext context) {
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
      _card(context, '数据', [
        _row(
          context,
          'OPML',
          Row(
            children: [
              TextButton(onPressed: _importOpml, child: const Text('导入')),
              const SizedBox(width: RssSpacing.sm),
              TextButton(onPressed: _exportOpml, child: const Text('导出')),
            ],
          ),
        ),
        _row(
          context,
          '保留策略',
          Text(
            '文章保留 90 天（按入库时间）',
            style: TextStyle(fontSize: 13, color: t.inkMuted),
          ),
        ),
      ]),
      _card(context, '订阅管理', [
        _row(
          context,
          '本地订阅',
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
          '管理本 App 的订阅：修改 Feed URL、显示名称、分组，添加或删除订阅。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      _card(context, 'RSSHub 管理', [
        TextField(
          controller: _minifluxUrl,
          decoration: const InputDecoration(
            labelText: 'Miniflux 地址（如 http://121.40.66.234:18080）',
          ),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _minifluxUser,
          decoration: const InputDecoration(labelText: '账号'),
        ),
        const SizedBox(height: RssSpacing.md),
        TextField(
          controller: _minifluxPass,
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
            const SizedBox(width: RssSpacing.md),
            TextButton(
              onPressed: store.minifluxConfigured ? _openMinifluxPage : null,
              child: const Text('打开管理页'),
            ),
          ],
        ),
        const SizedBox(height: RssSpacing.sm),
        Text(
          '管理家里 Miniflux 采集端的订阅：列出全部源、标记 App 未订阅的源、删除后服务器停止抓取。',
          style: TextStyle(fontSize: 12, color: t.inkMuted),
        ),
      ]),
      if (store.sync != null) _syncCard(context),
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

  Widget _syncCard(BuildContext context) {
    final t = inkOf(context);
    final sync = store.sync!;
    return _card(context, '云同步', [
      _row(
        context, '方式',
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
        '订阅与已读状态云同步（不含文章正文）。各设备填同一存储即可，启动与每次刷新后自动同步。',
        style: TextStyle(fontSize: 12, color: t.inkMuted),
      ),
    ]);
  }

  Future<void> _saveSyncConfig() async {
    final sync = store.sync;
    if (sync == null) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _savingSync = true);
    try {
      await sync.saveConfig(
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
            _syncProvider.isEmpty ? '已关闭云同步' : '已连接并保存同步配置',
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
    final sync = store.sync;
    if (sync == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final result = await sync.syncNow();
    if (!mounted) return;
    if (result != null) {
      await store.reloadArticles();
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '同步完成：订阅 +${result.feedsAdded} -${result.feedsRemoved}，'
            '已读应用 ${result.readsApplied} 条',
          ),
        ),
      );
    } else if (sync.syncing) {
      messenger.showSnackBar(const SnackBar(content: Text('同步进行中')));
    } else {
      messenger.showSnackBar(
        SnackBar(
          content: Text(sync.lastError.isEmpty ? '同步未完成' : sync.lastError),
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

  Future<void> _openMinifluxPage() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => MinifluxPage(store: store)),
    );
    if (mounted) _focus.requestFocus();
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
      final outcome = await importOpml(
        store.db,
        utf8.decode(await file.readAsBytes(), allowMalformed: true),
      );
      await store.reloadArticles();
      messenger.showSnackBar(
        SnackBar(
          content: Text('导入 ${outcome.imported} 个订阅，跳过 ${outcome.skipped} 个'),
        ),
      );
    } on OpmlFormatException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _exportOpml() async {
    final messenger = ScaffoldMessenger.of(context);
    final xml = await exportOpml(store.db);
    final target = await FilePicker.saveFile(
      dialogTitle: '导出 OPML',
      fileName: 'rssReader.opml',
      bytes: Uint8List.fromList(utf8.encode(xml)),
    );
    if (target != null) {
      messenger.showSnackBar(const SnackBar(content: Text('已导出 OPML')));
    }
  }
}
