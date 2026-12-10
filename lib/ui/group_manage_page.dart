import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../data/miniflux_client.dart';
import '../state/app_store.dart';
import 'rss_widgets.dart';
import 'swipe_back_scope.dart';
import 'theme.dart';

class GroupManagePage extends StatefulWidget {
  final AppStore store;
  const GroupManagePage({super.key, required this.store});

  @override
  State<GroupManagePage> createState() => _GroupManagePageState();
}

class _GroupManagePageState extends State<GroupManagePage> {
  final _focus = FocusNode();
  List<MinifluxCategory> _categories = [];
  bool _loading = true;
  String? _loadError;
  String? _feedHoverGroup;
  String? _groupHoverTarget;

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final categories = await store.loadServerCategories();
      if (!mounted) return;
      setState(() {
        _categories = categories;
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  void _close() {
    Navigator.of(context).maybePop();
  }

  String get _defaultTitle =>
      _categories.isEmpty ? '' : _categories.first.title;

  List<String> _orderedTitles() => store.orderGroupTitles(
    _categories.skip(1).map((c) => c.title),
  );

  List<Feed> _feedsIn(String title) {
    if (title.isEmpty || title == _defaultTitle) {
      return store.feeds
          .where((f) => f.groupName.isEmpty || f.groupName == _defaultTitle)
          .toList();
    }
    return store.feeds.where((f) => f.groupName == title).toList();
  }

  bool _sameGroup(Feed feed, String title) {
    final target = title.isEmpty ? _defaultTitle : title;
    final current = feed.groupName.isEmpty ? _defaultTitle : feed.groupName;
    return current == target;
  }

  void _reorder(String dragged, String target) {
    final titles = _orderedTitles();
    final from = titles.indexOf(dragged);
    final to = titles.indexOf(target);
    if (from < 0 || to < 0 || from == to) return;
    final next = [...titles]..removeAt(from);
    next.insert(to, dragged);
    unawaited(store.reorderGroups(next));
  }

  Future<void> _moveFeed(String feedId, String targetGroup) async {
    try {
      await store.editFeed(feedId, groupName: targetGroup);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('移动失败: $e')),
      );
    }
  }

  Future<void> _createDialog() async {
    await showDialog<void>(
      context: context,
      builder: (_) => _GroupNameDialog(store: store),
    );
    if (mounted) await _load();
  }

  Future<void> _renameDialog(String name) async {
    await showGroupRenameDialog(context, store: store, group: name);
    if (mounted) await _load();
  }

  Future<void> _deleteDialog(String name) async {
    final targets = _orderedTitles().where((g) => g != name).toList();
    await showDialog<void>(
      context: context,
      builder: (_) => _GroupDeleteDialog(
        store: store,
        name: name,
        targets: targets,
        memberCount: _feedsIn(name).length,
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    return SwipeBackScope(onBack: _close, child: _buildPage(context));
  }

  Widget _buildPage(BuildContext context) {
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
                        '分组管理',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: t.ink,
                        ),
                      ),
                      const SizedBox(width: RssSpacing.md),
                      Expanded(
                        child: Text(
                          _loading
                              ? ''
                              : '共 ${_categories.isEmpty ? 0 : _categories.length - 1} 个分组',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: t.inkMuted),
                        ),
                      ),
                      RssIconButton(
                        icon: Icons.add,
                        label: '新增分组',
                        onPressed: _loading || _loadError != null
                            ? null
                            : _createDialog,
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: RssSpacing.lg,
                  ),
                  child: Text(
                    '长按拖动源到其它分组=换组（写服务器，所有设备生效）；拖 ≡ 调整分组顺序（仅本机）',
                    style: TextStyle(fontSize: 11, color: t.inkFaint),
                  ),
                ),
                const SizedBox(height: RssSpacing.sm),
                Expanded(child: _body(t)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(RssTokens t) {
    if (_loading) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_loadError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '加载分组失败: $_loadError',
              style: TextStyle(fontSize: 13, color: t.danger),
            ),
            const SizedBox(height: RssSpacing.sm),
            TextButton(
              onPressed: () {
                setState(() => _loading = true);
                unawaited(_load());
              },
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final titles = _orderedTitles();
        return ListView(
          padding: const EdgeInsets.all(RssSpacing.lg),
          children: [
            for (final title in titles) _groupBlock(t, title),
            _groupBlock(t, ''),
          ],
        );
      },
    );
  }

  Widget _groupBlock(RssTokens t, String title) {
    final isDefault = title.isEmpty || title == _defaultTitle;
    final label = isDefault ? '未分组' : title;
    final feeds = _feedsIn(title);
    final unread = feeds.fold<int>(
      0,
      (sum, f) => sum + (store.unreadByFeed[f.id] ?? 0),
    );
    final feedTargeted = _feedHoverGroup == title;
    final groupTargeted = _groupHoverTarget == title;
    final headerKey = ValueKey('group-manage-header-$title');
    return Padding(
      key: ValueKey('group-manage-block-$title'),
      padding: const EdgeInsets.only(bottom: RssSpacing.md),
      child: DragTarget<String>(
        onWillAcceptWithDetails: (d) {
          final feed = store.feeds.where((f) => f.id == d.data).firstOrNull;
          return feed != null && !_sameGroup(feed, title);
        },
        onMove: (_) {
          if (_feedHoverGroup != title) {
            setState(() => _feedHoverGroup = title);
          }
        },
        onLeave: (_) {
          if (_feedHoverGroup == title) {
            setState(() => _feedHoverGroup = null);
          }
        },
        onAcceptWithDetails: (d) {
          setState(() => _feedHoverGroup = null);
          unawaited(_moveFeed(d.data, isDefault ? '' : title));
        },
        builder: (context, _, _) {
          return Container(
            decoration: BoxDecoration(
              borderRadius: RssRadius.card,
              border: Border.all(
                color: feedTargeted || groupTargeted
                    ? t.accent
                    : Colors.transparent,
                width: 1.4,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _groupHeader(
                  t,
                  title,
                  label,
                  isDefault: isDefault,
                  feedCount: feeds.length,
                  unread: unread,
                  headerKey: headerKey,
                ),
                if (feeds.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(
                      left: RssSpacing.xl,
                      top: RssSpacing.xs,
                      bottom: RssSpacing.sm,
                    ),
                    child: Text(
                      '空分组，可把源拖到这里',
                      style: TextStyle(fontSize: 11, color: t.inkFaint),
                    ),
                  )
                else
                  for (final feed in feeds) _feedRow(t, feed),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _groupHeader(
    RssTokens t,
    String title,
    String label, {
    required bool isDefault,
    required int feedCount,
    required int unread,
    required Key headerKey,
  }) {
    final index = _orderedTitles().indexOf(title);
    final handle = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: LongPressDraggable<int>(
        data: index,
        maxSimultaneousDrags: 1,
        feedback: Material(
          color: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: RssSpacing.md,
              vertical: RssSpacing.sm,
            ),
            decoration: BoxDecoration(
              color: t.surfaceAlt,
              borderRadius: RssRadius.card,
              border: Border.all(color: t.accent, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.folder_outlined, size: 14, color: t.accentText),
                const SizedBox(width: RssSpacing.xs),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.ink,
                  ),
                ),
              ],
            ),
          ),
        ),
        child: Icon(Icons.drag_indicator, size: 16, color: t.inkFaint),
      ),
    );
    return DragTarget<int>(
      onWillAcceptWithDetails: (d) => !isDefault && d.data != index,
      onMove: (_) {
        if (_groupHoverTarget != title) {
          setState(() => _groupHoverTarget = title);
        }
      },
      onLeave: (_) {
        if (_groupHoverTarget == title) {
          setState(() => _groupHoverTarget = null);
        }
      },
      onAcceptWithDetails: (d) {
        setState(() => _groupHoverTarget = null);
        final titles = _orderedTitles();
        if (d.data >= 0 && d.data < titles.length) {
          _reorder(titles[d.data], title);
        }
      },
      builder: (context, _, _) {
        return Container(
          key: headerKey,
          padding: const EdgeInsets.symmetric(
            horizontal: RssSpacing.sm,
            vertical: RssSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: RssRadius.card,
          ),
          child: Row(
            children: [
              if (!isDefault) ...[
                handle,
                const SizedBox(width: RssSpacing.xs),
              ],
              Icon(Icons.folder_outlined, size: 14, color: t.inkFaint),
              const SizedBox(width: RssSpacing.xs),
              Expanded(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: t.ink,
                  ),
                ),
              ),
              Text(
                unread > 0 ? '$feedCount 源 · 未读 $unread' : '$feedCount 源',
                style: TextStyle(fontSize: 11, color: t.inkFaint),
              ),
              if (!isDefault) ...[
                const SizedBox(width: RssSpacing.xs),
                RssIconButton(
                  icon: Icons.edit_outlined,
                  label: '重命名分组',
                  size: 16,
                  onPressed: () => _renameDialog(title),
                ),
                RssIconButton(
                  icon: Icons.delete_outline,
                  label: '删除分组',
                  size: 16,
                  onPressed: () => _deleteDialog(title),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _feedRow(RssTokens t, Feed feed) {
    final title = store.feedDisplayTitle(feed);
    final unread = store.unreadByFeed[feed.id] ?? 0;
    final row = Container(
      key: ValueKey('group-manage-feed-${feed.id}'),
      constraints: const BoxConstraints(minHeight: RssLayout.rowMinHeight),
      margin: const EdgeInsets.only(
        left: RssSpacing.lg,
        top: RssSpacing.xs,
      ),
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
          Icon(Icons.drag_indicator, size: 14, color: t.inkFaint),
          const SizedBox(width: RssSpacing.sm),
          FeedAvatar(feed: feed, title: title, size: 20),
          const SizedBox(width: RssSpacing.sm),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: t.ink),
            ),
          ),
          if (unread > 0)
            Text(
              '$unread',
              style: TextStyle(fontSize: 12, color: t.inkMuted),
            ),
        ],
      ),
    );
    return MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: LongPressDraggable<String>(
        data: feed.id,
        maxSimultaneousDrags: 1,
        feedback: Material(
          color: Colors.transparent,
          child: SizedBox(width: 260, child: Opacity(opacity: 0.9, child: row)),
        ),
        childWhenDragging: Opacity(opacity: 0.35, child: row),
        child: row,
      ),
    );
  }
}

Future<void> showGroupRenameDialog(
  BuildContext context, {
  required AppStore store,
  required String group,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _GroupNameDialog(store: store, group: group),
  );
}

class _GroupNameDialog extends StatefulWidget {
  final AppStore store;
  final String? group;
  const _GroupNameDialog({required this.store, this.group});

  @override
  State<_GroupNameDialog> createState() => _GroupNameDialogState();
}

class _GroupNameDialogState extends State<_GroupNameDialog> {
  late final TextEditingController _name;
  bool _busy = false;
  String? _error;

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.group ?? '');
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final value = _name.text.trim();
    if (value.isEmpty) {
      setState(() => _error = '分组名不能为空');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.group == null) {
        await store.createGroup(value);
      } else {
        await store.renameGroup(widget.group!, value);
      }
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return AlertDialog(
      backgroundColor: t.surface,
      title: Text(
        widget.group == null ? '新增分组' : '重命名分组',
        style: TextStyle(fontSize: 16, color: t.ink),
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '分组名',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) {
                _name.clearComposing();
                _submit();
              },
            ),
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
              : Text(widget.group == null ? '添加' : '保存'),
        ),
      ],
    );
  }
}

class _GroupDeleteDialog extends StatefulWidget {
  final AppStore store;
  final String name;
  final List<String> targets;
  final int memberCount;
  const _GroupDeleteDialog({
    required this.store,
    required this.name,
    required this.targets,
    required this.memberCount,
  });

  @override
  State<_GroupDeleteDialog> createState() => _GroupDeleteDialogState();
}

class _GroupDeleteDialogState extends State<_GroupDeleteDialog> {
  String _target = '';
  bool _busy = false;
  String? _error;

  AppStore get store => widget.store;

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await store.deleteGroup(widget.name, moveTo: _target);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return AlertDialog(
      backgroundColor: t.surface,
      title: Text('删除分组', style: TextStyle(fontSize: 16, color: t.ink)),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.memberCount > 0
                  ? '将从服务器删除分组「${widget.name}」。组内 ${widget.memberCount} 个订阅源不会被删除，先移入下面选择的分组（对所有设备生效）。'
                  : '将从服务器删除空分组「${widget.name}」（对所有设备生效）。',
              style: TextStyle(fontSize: 13, color: t.inkMuted),
            ),
            if (widget.memberCount > 0) ...[
              const SizedBox(height: RssSpacing.md),
              DropdownButtonFormField<String>(
                initialValue: _target,
                isDense: true,
                dropdownColor: t.surfaceAlt,
                style: TextStyle(fontSize: 13, color: t.ink),
                decoration: const InputDecoration(
                  labelText: '组内订阅移入',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem(value: '', child: Text('未分组')),
                  for (final g in widget.targets)
                    DropdownMenuItem(value: g, child: Text(g)),
                ],
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _target = v ?? ''),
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
          style: FilledButton.styleFrom(backgroundColor: t.danger),
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('删除'),
        ),
      ],
    );
  }
}