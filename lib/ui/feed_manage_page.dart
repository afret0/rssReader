import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../data/article_filter.dart';
import '../state/app_store.dart';
import 'rss_widgets.dart';
import 'swipe_back_scope.dart';
import 'theme.dart';

class FeedManagePage extends StatefulWidget {
  final AppStore store;
  final String? focusFeedId;
  const FeedManagePage({super.key, required this.store, this.focusFeedId});

  @override
  State<FeedManagePage> createState() => _FeedManagePageState();
}

class _FeedManagePageState extends State<FeedManagePage> {
  final _focus = FocusNode();
  final _focusRowKey = GlobalKey();
  final _queryController = TextEditingController();
  final _queryFocus = FocusNode();
  String _query = '';

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    if (widget.focusFeedId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealFocusRow());
    }
  }

  void _revealFocusRow() {
    if (!mounted) return;
    final ctx = _focusRowKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(ctx, alignment: 0.2);
  }

  @override
  void dispose() {
    _focus.dispose();
    _queryController.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  void _close() {
    Navigator.of(context).maybePop();
  }

  bool _matches(Feed f) {
    if (_query.isEmpty) return true;
    return store.feedDisplayTitle(f).toLowerCase().contains(_query) ||
        f.url.toLowerCase().contains(_query);
  }

  void _setQuery(String raw) {
    setState(() => _query = raw.trim().toLowerCase());
  }

  void _clearQuery() {
    _queryController.clear();
    _setQuery('');
  }

  void _onEscape() {
    if (_queryController.text.isNotEmpty) {
      _clearQuery();
      _focus.requestFocus();
      return;
    }
    _close();
  }

  @override
  Widget build(BuildContext context) {
    return SwipeBackScope(onBack: _onEscape, child: _buildPage(context));
  }

  Widget _buildPage(BuildContext context) {
    final t = inkOf(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _onEscape},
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
                        '订阅管理',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: t.ink,
                        ),
                      ),
                      const SizedBox(width: RssSpacing.md),
                      Expanded(
                        child: ListenableBuilder(
                          listenable: store,
                          builder: (context, _) {
                            final total = store.feeds.length;
                            final label = _query.isEmpty
                                ? '共 $total 个'
                                : '命中 ${store.feeds.where(_matches).length}'
                                      ' / 共 $total 个';
                            return Text(
                              label,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: t.inkMuted,
                              ),
                            );
                          },
                        ),
                      ),
                      RssIconButton(
                        icon: Icons.add,
                        label: '添加订阅',
                        onPressed: () => _feedDialog(),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: RssSpacing.lg,
                  ),
                  child: TextField(
                    controller: _queryController,
                    focusNode: _queryFocus,
                    onChanged: _setQuery,
                    textInputAction: TextInputAction.search,
                    onEditingComplete: () =>
                        _queryController.clearComposing(),
                    style: TextStyle(fontSize: 13, color: t.ink),
                    decoration: InputDecoration(
                      hintText: '搜索订阅…',
                      prefixIcon: Icon(
                        Icons.search,
                        size: 16,
                        color: t.inkFaint,
                      ),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      suffixIcon: ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _queryController,
                        builder: (context, value, _) {
                          final hasText = value.text.isNotEmpty;
                          return RssIconButton(
                            icon: Icons.close,
                            label: '清除搜索',
                            size: 14,
                            onPressed: hasText ? _clearQuery : null,
                          );
                        },
                      ),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: RssSpacing.sm),
                Expanded(
                  child: ListenableBuilder(
                    listenable: store,
                    builder: (context, _) {
                      final all = store.feeds;
                      final feeds = all.where(_matches).toList();
                      if (feeds.isEmpty) {
                        return Center(
                          child: Text(
                            all.isEmpty
                                ? '还没有订阅，点右上角 + 添加'
                                : '没有匹配的订阅',
                            style: TextStyle(fontSize: 13, color: t.inkMuted),
                          ),
                        );
                      }
                      return ListView.builder(
                        padding: const EdgeInsets.all(RssSpacing.lg),
                        scrollCacheExtent: widget.focusFeedId != null
                            ? const ScrollCacheExtent.pixels(1000000)
                            : null,
                        itemCount: feeds.length,
                        itemBuilder: (context, index) {
                          final f = feeds[index];
                          final row = _row(t, f);
                          return f.id == widget.focusFeedId
                              ? KeyedSubtree(key: _focusRowKey, child: row)
                              : row;
                        },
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

  Widget _row(RssTokens t, Feed feed) {
    final unread = store.unreadByFeed[feed.id] ?? 0;
    final error = feed.lastError;
    final focused = feed.id == widget.focusFeedId;
    return Padding(
      key: ValueKey('feed-manage-${feed.id}'),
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
            border: focused ? Border.all(color: t.accent, width: 1.4) : null,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      store.feedDisplayTitle(feed),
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
                      feed.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: t.inkFaint),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      [
                        if (feed.groupName.isNotEmpty) feed.groupName,
                        if (unread > 0) '未读 $unread',
                        if (feed.errorCount > 0) '抓取失败 ${feed.errorCount} 次',
                        feed.lastFetchAt > 0
                            ? '抓取于 ${relativeTime(feed.lastFetchAt, DateTime.now().millisecondsSinceEpoch)}'
                            : '未抓取',
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: feed.errorCount > 0 ? t.danger : t.inkMuted,
                      ),
                    ),
                    if (error != null && error.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        error,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: t.danger),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: RssSpacing.sm),
              RssIconButton(
                icon: Icons.edit_outlined,
                label: '编辑订阅',
                onPressed: () => _feedDialog(feed: feed),
              ),
              RssIconButton(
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

  Future<void> _rowMenu(Offset globalPosition, Feed feed) async {
    final action = await showRowMenu<String>(context, globalPosition, [
      rowMenuItem('edit', '编辑订阅'),
      rowMenuItem('delete', '删除订阅', danger: true),
    ]);
    if (!mounted) return;
    if (action == 'edit') await _feedDialog(feed: feed);
    if (action == 'delete') await _delete(feed);
  }

  Future<void> _feedDialog({Feed? feed}) {
    return showDialog<void>(
      context: context,
      builder: (_) => _FeedDialog(store: store, feed: feed),
    );
  }

  Future<void> _delete(Feed feed) async {
    final t = inkOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: t.surface,
        title: Text('删除订阅', style: TextStyle(fontSize: 16, color: t.ink)),
        content: Text(
          '将从服务器删除「${store.feedDisplayTitle(feed)}」，服务器停止抓取该源，所有设备的订阅与本地文章缓存一并移除，确定删除？',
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
    if (ok == true) {
      await store.removeFeed(feed.id);
    }
  }
}

Future<void> showFeedEditDialog(
  BuildContext context, {
  required AppStore store,
  Feed? feed,
  bool urlEditable = true,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _FeedDialog(
      store: store,
      feed: feed,
      urlEditable: urlEditable,
    ),
  );
}

class _FeedDialog extends StatefulWidget {
  final AppStore store;
  final Feed? feed;
  final bool urlEditable;
  const _FeedDialog({
    required this.store,
    this.feed,
    this.urlEditable = true,
  });

  @override
  State<_FeedDialog> createState() => _FeedDialogState();
}

class _FeedDialogState extends State<_FeedDialog> {
  late final TextEditingController _url;
  late final TextEditingController _title;
  late final TextEditingController _group;
  late final TextEditingController _keywords;
  bool _busy = false;
  String? _error;

  AppStore get store => widget.store;
  Feed? get feed => widget.feed;

  @override
  void initState() {
    super.initState();
    _url = TextEditingController(text: feed?.url ?? '');
    _title = TextEditingController(text: feed?.title ?? '');
    _group = TextEditingController(text: feed?.groupName ?? '');
    _keywords = TextEditingController(
      text: feed == null
          ? ''
          : formatKeywords(store.feedKeywords(feed!.serverId)),
    );
  }

  @override
  void dispose() {
    _url.dispose();
    _title.dispose();
    _group.dispose();
    _keywords.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (feed == null) {
        await store.addFeed(_url.text, groupName: _group.text);
      } else {
        _keywords.clearComposing();
        await store.setFeedKeywords(feed!.serverId, _keywords.text);
        await store.editFeed(
          feed!.id,
          url: _url.text,
          title: _title.text,
          groupName: _group.text,
        );
      }
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    InputDecoration deco(String label) => InputDecoration(
      labelText: label,
      isDense: true,
      border: const OutlineInputBorder(),
    );
    return AlertDialog(
      backgroundColor: t.surface,
      title: Text(
        feed == null ? '添加订阅' : '编辑订阅',
        style: TextStyle(fontSize: 16, color: t.ink),
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _url,
              enabled: widget.urlEditable,
              autofocus: feed == null,
              decoration: deco('Feed URL（RSS / Atom / RSSHub）'),
              onSubmitted: (_) {
                _url.clearComposing();
                _submit();
              },
            ),
            if (feed != null) ...[
              const SizedBox(height: RssSpacing.md),
              TextField(
                controller: _title,
                autofocus: true,
                decoration: deco('标题（保存后写入服务器）'),
                onSubmitted: (_) {
                  _title.clearComposing();
                  _submit();
                },
              ),
            ],
            const SizedBox(height: RssSpacing.md),
            TextField(
              controller: _group,
              decoration: deco('分组（可空）'),
              onSubmitted: (_) {
                _group.clearComposing();
                _submit();
              },
            ),
            if (feed != null) ...[
              const SizedBox(height: RssSpacing.md),
              TextField(
                controller: _keywords,
                minLines: 2,
                maxLines: 5,
                keyboardType: TextInputType.multiline,
                decoration: deco('标题关键字黑名单（逗号分隔，随云同步）')
                    .copyWith(alignLabelWithHint: true),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: RssSpacing.md),
              Text(
                _error!,
                style: TextStyle(fontSize: 12, color: t.danger),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(feed == null ? '添加' : '保存'),
        ),
      ],
    );
  }
}