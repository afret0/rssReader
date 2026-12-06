import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/miniflux_client.dart';
import '../state/app_store.dart';
import 'rss_widgets.dart';
import 'theme.dart';

class MinifluxPage extends StatefulWidget {
  final AppStore store;
  final MinifluxClient? client;
  const MinifluxPage({super.key, required this.store, this.client});

  @override
  State<MinifluxPage> createState() => _MinifluxPageState();
}

class _MinifluxPageState extends State<MinifluxPage> {
  final _focus = FocusNode();
  late final MinifluxClient _client;
  List<MinifluxFeed>? _feeds;
  String? _error;
  bool _loading = false;
  final Set<int> _deleting = {};

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _client = widget.client ?? store.minifluxClient();
    if (store.minifluxConfigured) _load();
  }

  @override
  void dispose() {
    _client.client.close();
    _focus.dispose();
    super.dispose();
  }

  Set<String> get _localKeys =>
      store.feeds.map((f) => feedMatchKey(f.url)).toSet();

  bool _notInApp(MinifluxFeed feed) =>
      !_localKeys.contains(feedMatchKey(feed.feedUrl));

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final feeds = await _client.listFeeds();
      if (!mounted) return;
      setState(() {
        _feeds = feeds;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _delete(MinifluxFeed feed) async {
    if (_deleting.contains(feed.id)) return;
    final t = inkOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: t.surface,
        title: Text('删除服务器订阅', style: TextStyle(fontSize: 16, color: t.ink)),
        content: Text(
          '将从 Miniflux 删除「${feed.title}」及其全部文章，服务器停止抓取；'
          'App 内已入库的文章不受影响。确定删除？',
          style: TextStyle(fontSize: 13, color: t.inkMuted),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: t.danger),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _deleting.add(feed.id));
    try {
      await _client.deleteFeed(feed.id);
      if (!mounted) return;
      setState(() {
        _feeds = _feeds?.where((f) => f.id != feed.id).toList();
        _deleting.remove(feed.id);
      });
      messenger.showSnackBar(SnackBar(content: Text('已删除「${feed.title}」')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _deleting.remove(feed.id));
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  void _close() {
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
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
                        'RSSHub 管理',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: t.ink,
                        ),
                      ),
                      const SizedBox(width: RssSpacing.md),
                      Expanded(child: _summary(t)),
                      RssIconButton(
                        icon: Icons.refresh,
                        label: '刷新列表',
                        onPressed: _loading ? null : _load,
                      ),
                    ],
                  ),
                ),
                Expanded(child: _body(t)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _summary(RssTokens t) {
    final feeds = _feeds;
    if (feeds == null) return const SizedBox.shrink();
    final missing = feeds.where(_notInApp).length;
    return Text(
      '共 ${feeds.length} 个 · App 未订阅 $missing 个',
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 12, color: t.inkMuted),
    );
  }

  Widget _body(RssTokens t) {
    if (!store.minifluxConfigured) {
      return _centerText(t, '先在设置里保存 Miniflux 地址与账号');
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, style: TextStyle(fontSize: 13, color: t.danger)),
            const SizedBox(height: RssSpacing.md),
            TextButton(onPressed: _load, child: const Text('重试')),
          ],
        ),
      );
    }
    final feeds = _feeds;
    if (feeds == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (feeds.isEmpty) return _centerText(t, '服务器上没有订阅');
    return ListView.builder(
      padding: const EdgeInsets.all(RssSpacing.lg),
      itemCount: feeds.length,
      itemBuilder: (context, index) => _row(t, feeds[index]),
    );
  }

  Widget _centerText(RssTokens t, String text) {
    return Center(
      child: Text(text, style: TextStyle(fontSize: 13, color: t.inkMuted)),
    );
  }

  Widget _row(RssTokens t, MinifluxFeed feed) {
    final notInApp = _notInApp(feed);
    final busy = _deleting.contains(feed.id);
    return Padding(
      key: ValueKey('miniflux-feed-${feed.id}'),
      padding: const EdgeInsets.only(bottom: RssSpacing.sm),
      child: GestureDetector(
        onSecondaryTapUp: (d) => _rowMenu(d.globalPosition, feed),
        onLongPressStart: (d) => _rowMenu(d.globalPosition, feed),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: RssSpacing.md,
            vertical: RssSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: RssRadius.card,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      feed.title.isEmpty ? feed.feedUrl : feed.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: t.ink,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      feed.feedUrl,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: t.inkFaint),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: RssSpacing.sm,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          [
                            if (feed.categoryTitle.isNotEmpty)
                              feed.categoryTitle,
                            feed.checkedAtMs > 0
                                ? '抓取于 ${relativeTime(feed.checkedAtMs, DateTime.now().millisecondsSinceEpoch)}'
                                : '未抓取',
                          ].join(' · '),
                          style: TextStyle(fontSize: 11, color: t.inkMuted),
                        ),
                        if (notInApp)
                          _chip(t, 'App 未订阅', t.accentSoft, t.accentText),
                        if (feed.parsingError.isNotEmpty)
                          _chip(
                            t,
                            '抓取失败 ${feed.parsingErrorCount} 次',
                            t.danger.withValues(alpha: 0.14),
                            t.danger,
                          ),
                      ],
                    ),
                    if (feed.parsingError.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        feed.parsingError,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: t.danger),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: RssSpacing.sm),
              busy
                  ? const SizedBox(
                      width: 32,
                      height: 32,
                      child: Center(
                        child: SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  : RssIconButton(
                      icon: Icons.delete_outline,
                      label: '删除订阅',
                      onPressed: () => _delete(feed),
                    ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(RssTokens t, String text, Color background, Color foreground) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(RssRadius.sm - 2),
      ),
      child: Text(text, style: TextStyle(fontSize: 10, color: foreground)),
    );
  }

  Future<void> _rowMenu(Offset globalPosition, MinifluxFeed feed) async {
    final action = await showRowMenu<String>(context, globalPosition, [
      rowMenuItem('delete', '从服务器删除', danger: true),
    ]);
    if (action == 'delete' && mounted) await _delete(feed);
  }
}
