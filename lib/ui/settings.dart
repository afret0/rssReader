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

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _scale = store.fontScale;
    _articleSize = store.articleFontSize;
  }

  @override
  void dispose() {
    _focus.dispose();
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
