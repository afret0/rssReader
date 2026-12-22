import 'package:flutter/material.dart';

import '../state/app_store.dart';
import 'rss_widgets.dart';
import 'theme.dart';

class ArticleListPane extends StatelessWidget {
  final AppStore store;
  final TextEditingController queryController;
  final FocusNode queryFocus;
  final ScrollController scrollController;
  final void Function(String articleId) onOpen;
  final Widget? leading;
  final VoidCallback? onHide;

  const ArticleListPane({
    super.key,
    required this.store,
    required this.queryController,
    required this.queryFocus,
    required this.scrollController,
    required this.onOpen,
    this.leading,
    this.onHide,
  });

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return Container(
      color: Colors.transparent,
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
                if (leading != null) ...[
                  leading!,
                  const SizedBox(width: RssSpacing.sm),
                ],
                Expanded(
                  child: Text(
                    store.scopeTitle(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: t.ink,
                    ),
                  ),
                ),
                if (store.scope.kind != ScopeKind.history)
                  RssIconButton(
                    key: const Key('article-list-sort'),
                    icon: store.listAscending
                        ? Icons.arrow_upward
                        : Icons.arrow_downward,
                    label: store.listAscending
                        ? '排序：早的在前，点击改为新的在前'
                        : '排序：新的在前，点击改为早的在前',
                    onPressed: () async {
                      await store.setListAscending(!store.listAscending);
                      if (scrollController.hasClients) {
                        scrollController.jumpTo(0);
                      }
                    },
                  ),
                if (store.refreshing)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: RssSpacing.sm),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  RssIconButton(
                    icon: Icons.refresh,
                    label: '刷新全部',
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      if (!store.minifluxConfigured) {
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text('先在设置 → 服务器里配置 Miniflux'),
                          ),
                        );
                        return;
                      }
                      final s = await store.refreshAll(manual: true);
                      final text = s != null
                          ? '刷新完成，新增 ${s.newArticles} 篇'
                                '${s.failedFeeds > 0 ? '，${s.failedFeeds} 个源抓取失败' : ''}'
                          : store.lastRefreshError.isEmpty
                          ? '刷新未完成'
                          : store.lastRefreshError;
                      messenger.showSnackBar(SnackBar(content: Text(text)));
                    },
                  ),
                if (store.scope.kind != ScopeKind.history)
                  RssIconButton(
                    icon: Icons.done_all,
                    label: '全部标为已读',
                    onPressed: store.items.isEmpty
                        ? null
                        : () async {
                            final messenger = ScaffoldMessenger.of(context);
                            final n = await store.markAllReadInScope();
                            messenger.showSnackBar(
                              SnackBar(content: Text('已标记 $n 篇为已读')),
                            );
                          },
                  ),
                if (onHide != null)
                  RssIconButton(
                    key: const Key('article-list-hide'),
                    icon: Icons.menu_open,
                    label: '收起文章列表',
                    onPressed: onHide,
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: RssSpacing.lg),
            child: TextField(
              controller: queryController,
              focusNode: queryFocus,
              onChanged: store.setQuery,
              textInputAction: TextInputAction.search,
              onEditingComplete: () => queryController.clearComposing(),
              style: TextStyle(fontSize: 13, color: t.ink),
              decoration: InputDecoration(
                hintText: '搜索文章…',
                prefixIcon: Icon(Icons.search, size: 16, color: t.inkFaint),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 32,
                  minHeight: 32,
                ),
                suffixIcon: ValueListenableBuilder<TextEditingValue>(
                  valueListenable: queryController,
                  builder: (context, value, _) {
                    final hasText = value.text.isNotEmpty;
                    return RssIconButton(
                      icon: Icons.close,
                      label: '清除搜索',
                      size: 14,
                      onPressed: hasText
                          ? () {
                              queryController.clear();
                              store.clearQuery();
                            }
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
          const SizedBox(height: RssSpacing.sm),
          Expanded(
            child: store.items.isEmpty
                ? Center(
                    child: Text(
                      store.refreshing
                          ? '正在刷新…'
                          : store.query.isNotEmpty
                          ? '没有匹配的文章'
                          : !store.minifluxConfigured
                          ? '先在设置 → 服务器里配置 Miniflux'
                          : '暂无文章',
                      style: TextStyle(fontSize: 13, color: t.inkFaint),
                    ),
                  )
                : ListView.builder(
                    controller: scrollController,
                    padding: const EdgeInsets.symmetric(
                      horizontal: RssSpacing.sm,
                      vertical: RssSpacing.xs,
                    ),
                    itemCount: store.items.length + 1,
                    itemBuilder: (context, index) {
                      if (index >= store.items.length) {
                        return Padding(
                          padding: const EdgeInsets.all(RssSpacing.md),
                          child: Center(
                            child: !store.hasMore
                                ? Text(
                                    '没有更多文章了',
                                    key: const ValueKey('article-list-end'),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: t.inkFaint,
                                    ),
                                  )
                                : store.loadingPage
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : TextButton(
                                    onPressed: store.loadMore,
                                    child: const Text('加载更多'),
                                  ),
                          ),
                        );
                      }
                      final item = store.items[index];
                      return _ArticleCard(
                        key: ValueKey(item.article.id),
                        store: store,
                        item: item,
                        onOpen: onOpen,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _ArticleCard extends StatelessWidget {
  final AppStore store;
  final dynamic item;
  final void Function(String articleId) onOpen;
  const _ArticleCard({
    super.key,
    required this.store,
    required this.item,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    final article = item.article;
    final feed = item.feed;
    final selected = store.selectedArticleId == article.id;
    final now = DateTime.now().millisecondsSinceEpoch;
    final titleStyle = TextStyle(
      fontSize: 13.5,
      height: 1.5,
      fontWeight: article.isRead ? FontWeight.w400 : FontWeight.w600,
      color: article.isRead ? t.inkMuted : t.ink,
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: RssSpacing.sm),
      child: Material(
        color: t.surface,
        borderRadius: RssRadius.card,
        child: GestureDetector(
          onLongPressStart: (d) => _menu(context, d.globalPosition),
          child: InkWell(
            borderRadius: RssRadius.card,
            mouseCursor: WidgetStateMouseCursor.clickable,
            onTap: () => onOpen(article.id as String),
            onSecondaryTapUp: (d) => _menu(context, d.globalPosition),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: RssRadius.card,
                border: Border.all(
                  color: selected ? t.accent : Colors.transparent,
                  width: 1.4,
                ),
              ),
              padding: const EdgeInsets.all(RssSpacing.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: article.isRead as bool
                                ? Colors.transparent
                                : t.accent,
                          ),
                        ),
                      ),
                      const SizedBox(width: RssSpacing.sm),
                      Expanded(
                        child: Text.rich(
                          TextSpan(
                            children: highlightSpans(
                              article.title as String,
                              store.query,
                              titleStyle,
                              t.searchHit,
                            ),
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: RssSpacing.sm),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          store.feedDisplayTitle(feed),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: t.inkFaint),
                        ),
                      ),
                      Text(
                        relativeTime(
                          store.scope.kind == ScopeKind.history
                              ? (store.historyViewedAt[article.id] ??
                                    article.publishedAt as int)
                              : article.publishedAt as int,
                          now,
                        ),
                        style: TextStyle(fontSize: 11, color: t.inkFaint),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _menu(BuildContext context, Offset pos) async {
    final article = item.article;
    final orphan = store.historyOrphans.contains(article.id);
    final action = await showRowMenu<String>(context, pos, [
      if (!orphan)
        rowMenuItem('toggleRead', article.isRead as bool ? '标为未读' : '标为已读'),
      if ((article.link as String).isNotEmpty) rowMenuItem('open', '打开原文'),
      if ((article.link as String).isNotEmpty) rowMenuItem('copy', '复制链接'),
    ]);
    if (!context.mounted) return;
    switch (action) {
      case 'toggleRead':
        await store.toggleRead(article.id as String);
      case 'open':
        await openRssLink(store, article.link as String);
      case 'copy':
        await copyText(context, article.link as String);
    }
  }
}
