import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../state/app_store.dart';
import 'rss_widgets.dart';
import 'theme.dart';

class SidebarPane extends StatefulWidget {
  final AppStore store;
  final TextEditingController queryController;
  final FocusNode queryFocus;
  final VoidCallback onAddFeed;
  final VoidCallback onOpenSettings;
  final void Function(Feed feed) onEditFeed;
  final void Function(Feed feed) onDeleteFeed;
  final void Function(String group) onRenameGroup;
  final VoidCallback onManageGroups;
  final VoidCallback? onNavigated;
  final VoidCallback? onHide;

  const SidebarPane({
    super.key,
    required this.store,
    required this.queryController,
    required this.queryFocus,
    required this.onAddFeed,
    required this.onOpenSettings,
    required this.onEditFeed,
    required this.onDeleteFeed,
    required this.onRenameGroup,
    required this.onManageGroups,
    this.onNavigated,
    this.onHide,
  });

  @override
  State<SidebarPane> createState() => _SidebarPaneState();
}

class _SidebarPaneState extends State<SidebarPane> {
  AppStore get store => widget.store;
  VoidCallback get onAddFeed => widget.onAddFeed;
  VoidCallback get onOpenSettings => widget.onOpenSettings;
  void Function(Feed feed) get onEditFeed => widget.onEditFeed;
  void Function(Feed feed) get onDeleteFeed => widget.onDeleteFeed;
  void Function(String group) get onRenameGroup => widget.onRenameGroup;
  VoidCallback get onManageGroups => widget.onManageGroups;
  VoidCallback? get onNavigated => widget.onNavigated;
  VoidCallback? get onHide => widget.onHide;

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return Container(
      color: Colors.transparent,
      child: SafeArea(
        top: true,
        bottom: true,
        left: false,
        right: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                RssSpacing.lg,
                RssSpacing.lg,
                RssSpacing.sm,
                RssSpacing.sm,
              ),
              child: Row(
                children: [
                  Image.asset('assets/logo.png', width: 22, height: 22),
                  const SizedBox(width: RssSpacing.sm),
                  Expanded(
                    child: Text(
                      'rssReader',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: t.ink,
                      ),
                    ),
                  ),
                  if (store.groupNames.isNotEmpty)
                    RssIconButton(
                      icon: store.sidebarGroupsCollapsed
                          ? Icons.unfold_more
                          : Icons.unfold_less,
                      label: store.sidebarGroupsCollapsed
                          ? '展开全部分组'
                          : '折叠全部分组',
                      onPressed: store.toggleSidebarGroupsCollapsed,
                    ),
                  RssIconButton(
                    icon: Icons.add,
                    label: '添加订阅',
                    onPressed: onAddFeed,
                  ),
                  if (onHide != null)
                    RssIconButton(
                      icon: Icons.menu_open,
                      label: '隐藏订阅栏',
                      onPressed: onHide,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                RssSpacing.lg,
                0,
                RssSpacing.lg,
                RssSpacing.sm,
              ),
              child: TextField(
                key: const Key('sidebar-search'),
                controller: widget.queryController,
                focusNode: widget.queryFocus,
                textInputAction: TextInputAction.search,
                onEditingComplete: () =>
                    widget.queryController.clearComposing(),
                style: TextStyle(fontSize: 13, color: t.ink),
                decoration: InputDecoration(
                  hintText: '搜索订阅…',
                  prefixIcon: Icon(Icons.search, size: 16, color: t.inkFaint),
                  prefixIconConstraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  suffixIcon: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: widget.queryController,
                    builder: (context, value, _) {
                      final hasText = value.text.isNotEmpty;
                      return RssIconButton(
                        icon: Icons.close,
                        label: '清除搜索',
                        size: 14,
                        onPressed: hasText
                            ? () => widget.queryController.clear()
                            : null,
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
            Expanded(
              child: ValueListenableBuilder<TextEditingValue>(
                valueListenable: widget.queryController,
                builder: (context, value, _) =>
                    _list(context, value.text.trim().toLowerCase()),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(RssSpacing.sm),
              child: _rowCard(
                context,
                selected: false,
                onTap: onOpenSettings,
                child: Row(
                  children: [
                    Icon(Icons.settings_outlined, size: 18, color: t.inkMuted),
                    const SizedBox(width: RssSpacing.sm),
                    Text(
                      '设置',
                      style: TextStyle(fontSize: 13, color: t.inkMuted),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(BuildContext context, String query) {
    final t = inkOf(context);
    final searching = query.isNotEmpty;
    final groups = store.groupNames;
    bool feedMatch(Feed f) =>
        store.feedDisplayTitle(f).toLowerCase().contains(query) ||
        f.url.toLowerCase().contains(query);
    final ungroupedAll = store.feeds
        .where((f) => f.groupName.isEmpty)
        .toList();
    final ungroupedLabelMatch = searching && '未分组'.contains(query);
    final ungrouped = searching
        ? ungroupedAll
              .where((f) => ungroupedLabelMatch || feedMatch(f))
              .toList()
        : ungroupedAll;
    final groupShown = <String, List<Feed>>{};
    var hits = ungrouped.length;
    for (final group in groups) {
      final members = store.feeds
          .where((f) => f.groupName == group)
          .toList();
      final groupMatch = searching && group.toLowerCase().contains(query);
      final shown = searching && !groupMatch
          ? members.where(feedMatch).toList()
          : members;
      if (searching && shown.isEmpty) continue;
      groupShown[group] = shown;
      hits += shown.length;
    }
    return ListView(
      padding: const EdgeInsets.symmetric(
        horizontal: RssSpacing.sm,
        vertical: RssSpacing.xs,
      ),
      children: [
        _viewTile(
          context,
          ViewScope.all,
          Icons.article_outlined,
          '全部文章',
          store.totalUnread,
        ),
        _viewTile(
          context,
          ViewScope.unread,
          Icons.markunread_outlined,
          '未读',
          store.totalUnread,
        ),
        _viewTile(
          context,
          ViewScope.starred,
          Icons.star_outline,
          '收藏',
          store.starredCount,
        ),
        _viewTile(
          context,
          ViewScope.history,
          Icons.history,
          '浏览记录',
          0,
        ),
        const SizedBox(height: RssSpacing.sm),
        if (searching)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              RssSpacing.sm,
              0,
              RssSpacing.sm,
              RssSpacing.xs,
            ),
            child: Text(
              '命中 $hits / 共 ${store.feeds.length}',
              key: const Key('sidebar-search-count'),
              style: TextStyle(fontSize: 11, color: t.inkFaint),
            ),
          ),
        for (final group in groups)
          if (groupShown.containsKey(group)) ...[
            _groupHeader(context, group),
            if (searching || !store.collapsedGroups.contains(group))
              for (final feed in groupShown[group]!)
                _feedTile(context, feed, indent: true),
          ],
        if (ungrouped.isNotEmpty && groups.isNotEmpty)
          _groupHeader(context, '', label: '未分组'),
        if (ungrouped.isNotEmpty &&
            (groups.isEmpty ||
                searching ||
                !store.collapsedGroups.contains('')))
          for (final feed in ungrouped)
            _feedTile(context, feed, indent: groups.isNotEmpty),
        if (searching && hits == 0)
          Padding(
            padding: const EdgeInsets.all(RssSpacing.md),
            child: Center(
              child: Text(
                '没有匹配的订阅',
                key: const Key('sidebar-search-empty'),
                style: TextStyle(fontSize: 12, color: t.inkFaint),
              ),
            ),
          ),
      ],
    );
  }

  Widget _viewTile(
    BuildContext context,
    ViewScope scope,
    IconData icon,
    String label,
    int unread,
  ) {
    final t = inkOf(context);
    final selected = store.scope == scope;
    return _rowCard(
      context,
      selected: selected,
      onTap: () {
        store.setScope(scope);
        onNavigated?.call();
      },
      child: Row(
        children: [
          Icon(icon, size: 18, color: selected ? t.accentText : t.inkMuted),
          const SizedBox(width: RssSpacing.sm),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? t.accentText : t.ink,
              ),
            ),
          ),
          if (unread > 0)
            Text('$unread', style: TextStyle(fontSize: 12, color: t.inkMuted)),
        ],
      ),
    );
  }

  Widget _groupHeader(BuildContext context, String group, {String? label}) {
    final t = inkOf(context);
    final title = label ?? group;
    final collapsed = store.collapsedGroups.contains(group);
    return Padding(
      padding: const EdgeInsets.only(
        left: RssSpacing.sm,
        top: RssSpacing.sm,
        bottom: RssSpacing.xs,
      ),
      child: GestureDetector(
        onLongPressStart: group.isEmpty
            ? null
            : (d) => _groupMenu(context, group, d.globalPosition),
        child: InkWell(
          borderRadius: RssRadius.field,
          mouseCursor: WidgetStateMouseCursor.clickable,
          onSecondaryTapUp: group.isEmpty
              ? null
              : (d) => _groupMenu(context, group, d.globalPosition),
          onTap: () async {
            if (collapsed) {
              await store.expandGroup(group);
            } else {
              await store.collapseGroup(group);
            }
            if (group.isEmpty) return;
            store.setScope(ViewScope(ScopeKind.group, groupName: group));
            onNavigated?.call();
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: RssSpacing.xs,
              vertical: RssSpacing.xs,
            ),
            child: Row(
              children: [
                Icon(Icons.folder_outlined, size: 14, color: t.inkFaint),
                const SizedBox(width: RssSpacing.xs),
                Icon(
                  collapsed ? Icons.chevron_right : Icons.keyboard_arrow_down,
                  size: 14,
                  color: t.inkFaint,
                ),
                const SizedBox(width: RssSpacing.xs),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color:
                          store.scope.kind == ScopeKind.group &&
                              store.scope.groupName == group
                          ? t.accentText
                          : t.inkFaint,
                    ),
                  ),
                ),
                if (group.isNotEmpty)
                  Text(
                    '${store.unreadInScope(ViewScope(ScopeKind.group, groupName: group))}',
                    style: TextStyle(fontSize: 11, color: t.inkFaint),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _groupMenu(
    BuildContext context,
    String group,
    Offset pos,
  ) async {
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('rename', '重命名分组'),
      rowMenuItem('manage', '分组管理'),
    ]);
    if (action == 'rename') onRenameGroup(group);
    if (action == 'manage') onManageGroups();
  }

  Widget _feedTile(BuildContext context, Feed feed, {bool indent = false}) {
    final t = inkOf(context);
    final selected =
        store.scope.kind == ScopeKind.feed && store.scope.feedId == feed.id;
    final title = store.feedDisplayTitle(feed);
    final unread = store.unreadByFeed[feed.id] ?? 0;
    return Padding(
      padding: EdgeInsets.only(left: indent ? RssSpacing.md : 0),
      child: _rowCard(
        context,
        selected: selected,
        onTap: () {
          store.setScope(ViewScope(ScopeKind.feed, feedId: feed.id));
          onNavigated?.call();
        },
        onSecondaryTapUp: (d) => _feedMenu(context, feed, d.globalPosition),
        onLongPressStart: (d) => _feedMenu(context, feed, d.globalPosition),
        child: Row(
          children: [
            FeedAvatar(feed: feed, title: title, size: 22),
            const SizedBox(width: RssSpacing.sm),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? t.accentText : t.ink,
                ),
              ),
            ),
            if (feed.lastError != null)
              Padding(
                padding: const EdgeInsets.only(right: RssSpacing.xs),
                child: Icon(Icons.error_outline, size: 14, color: t.danger),
              ),
            if (unread > 0)
              Text(
                '$unread',
                style: TextStyle(fontSize: 12, color: t.inkMuted),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _feedMenu(BuildContext context, Feed feed, Offset pos) async {
    final action = await showRowMenu<String>(context, pos, [
      rowMenuItem('refresh', '刷新此源'),
      rowMenuItem('edit', '编辑订阅'),
      rowMenuItem('copy', '复制链接'),
      rowMenuItem('delete', '删除订阅', danger: true),
    ]);
    switch (action) {
      case 'refresh':
        await store.refreshSingle(feed.id);
      case 'edit':
        onEditFeed(feed);
      case 'copy':
        await copyText(feed.url);
      case 'delete':
        onDeleteFeed(feed);
    }
  }

  Widget _rowCard(
    BuildContext context, {
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
    void Function(TapUpDetails)? onSecondaryTapUp,
    void Function(LongPressStartDetails)? onLongPressStart,
  }) {
    final t = inkOf(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: RssSpacing.xs),
      child: Material(
        color: selected ? t.accentSoft : t.surface,
        borderRadius: RssRadius.card,
        child: GestureDetector(
          onLongPressStart: onLongPressStart,
          child: InkWell(
            borderRadius: RssRadius.card,
            mouseCursor: WidgetStateMouseCursor.clickable,
            onTap: onTap,
            onSecondaryTapUp: onSecondaryTapUp,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: RssLayout.rowMinHeight,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: RssSpacing.md,
                  vertical: RssSpacing.sm,
                ),
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> copyText(String text) async {
  await Clipboard.setData(ClipboardData(text: text));
}
