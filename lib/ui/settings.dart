import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../data/bg_theme.dart';
import '../state/app_store.dart';
import '../state/bg_state.dart';
import '../update/app_version.dart';
import '../update/update_flow.dart';
import '../update/update_prefs.dart';
import 'feed_manage_page.dart';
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
  late double _starDays;
  final _focus = FocusNode();
  late final TextEditingController _minifluxUrl;
  late final TextEditingController _minifluxUser;
  late final TextEditingController _minifluxPass;
  bool _hidePassword = true;
  bool _savingConfig = false;

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _scale = store.fontScale;
    _articleSize = store.articleFontSize;
    _starDays = store.starRetentionDays.toDouble();
    _minifluxUrl = TextEditingController(text: store.minifluxBaseUrl);
    _minifluxUser = TextEditingController(text: store.minifluxUsername);
    _minifluxPass = TextEditingController(text: store.minifluxPassword);
  }

  @override
  void dispose() {
    _focus.dispose();
    _minifluxUrl.dispose();
    _minifluxUser.dispose();
    _minifluxPass.dispose();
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
        SwitchListTile(
          title: Text(
            '图片走服务器缓存',
            style: TextStyle(fontSize: 13, color: t.ink),
          ),
          subtitle: Text(
            '关闭后直接从源站图床加载，不经家里服务器',
            style: TextStyle(fontSize: 12, color: t.inkMuted),
          ),
          value: store.imageProxyEnabled,
          onChanged: store.setImageProxyEnabled,
          contentPadding: EdgeInsets.zero,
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
      ]),
      _card(context, '服务器', [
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
