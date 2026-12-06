import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../data/bg_theme.dart';
import '../state/app_store.dart';
import '../state/bg_state.dart';
import '../update/update_prefs.dart';
import '../window_setup.dart';
import 'article_list.dart';
import 'reader.dart';
import 'rss_widgets.dart';
import 'settings.dart';
import 'shell_background.dart';
import 'sidebar.dart';
import 'theme.dart';

class HomeShell extends StatefulWidget {
  final AppStore store;
  final UpdatePrefs prefs;
  final BgState? bg;
  const HomeShell({
    super.key,
    required this.store,
    required this.prefs,
    this.bg,
  });

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  final _globalFocus = FocusNode(debugLabel: 'home');
  final _queryController = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'query');
  final _listScroll = ScrollController();

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _listScroll.addListener(_maybeLoadMore);
  }

  @override
  void dispose() {
    _listScroll.removeListener(_maybeLoadMore);
    _listScroll.dispose();
    _queryController.dispose();
    _queryFocus.dispose();
    _globalFocus.dispose();
    super.dispose();
  }

  void _maybeLoadMore() {
    if (!_listScroll.hasClients) return;
    final pos = _listScroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 400) {
      store.loadMore();
    }
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            SettingsPage(store: store, prefs: widget.prefs, bg: widget.bg),
      ),
    );
    if (mounted) _globalFocus.requestFocus();
  }

  void _openArticle(String id) {
    store.openArticle(id);
    if (MediaQuery.sizeOf(context).width < RssLayout.wideBreakpoint) {
      Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => _ReaderScreen(store: store)))
          .then((_) {
            if (mounted) _globalFocus.requestFocus();
          });
    }
  }

  void _onEscape() {
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
      _globalFocus.requestFocus();
      return;
    }
    if (_queryController.text.isNotEmpty) {
      _queryController.clear();
      store.clearQuery();
      _globalFocus.requestFocus();
      return;
    }
    if (_queryFocus.hasFocus) {
      _globalFocus.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.bg;
    if (bg == null) return _shell(context, null);
    return ListenableBuilder(
      listenable: bg,
      builder: (context, _) => _shell(context, bg.theme),
    );
  }

  Widget _shell(BuildContext context, ShellBgTheme? bgTheme) {
    final t = inkOf(context);
    final mac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= RssLayout.wideBreakpoint;
    final bindings = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.escape): _onEscape,
      if (isDesktopWindow) ...{
        SingleActivator(
          LogicalKeyboardKey.keyF,
          meta: mac,
          control: !mac,
        ): () =>
            _queryFocus.requestFocus(),
        SingleActivator(
          LogicalKeyboardKey.comma,
          meta: mac,
          control: !mac,
          includeRepeats: false,
        ): _openSettings,
      },
    };
    Widget body;
    if (wide) {
      var sidebar = store.sidebarWidth;
      var list = store.listWidth;
      final overflow = RssLayout.readerMin - (width - sidebar - list);
      if (overflow > 0) {
        final cutList = overflow.clamp(0.0, list - RssLayout.listMin);
        list -= cutList;
        final cutSide = (overflow - cutList).clamp(
          0.0,
          sidebar - RssLayout.sidebarMin,
        );
        sidebar -= cutSide;
      }
      body = Material(
        color: bgTheme == null ? t.paper : Colors.transparent,
        child: SafeArea(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(width: sidebar, child: _sidebar()),
              _PaneHandle(
                onDelta: (dx) => setState(
                  () => store.sidebarWidth = (store.sidebarWidth + dx).clamp(
                    RssLayout.sidebarMin,
                    RssLayout.sidebarMax,
                  ),
                ),
                onEnd: store.persistPaneWidths,
              ),
              SizedBox(width: list, child: _articleList()),
              _PaneHandle(
                onDelta: (dx) => setState(
                  () => store.listWidth = (store.listWidth + dx).clamp(
                    RssLayout.listMin,
                    RssLayout.listMax,
                  ),
                ),
                onEnd: store.persistPaneWidths,
              ),
              Expanded(child: ReaderPane(store: store)),
            ],
          ),
        ),
      );
    } else {
      body = Scaffold(
        backgroundColor: bgTheme == null ? t.paper : Colors.transparent,
        drawer: Drawer(
          width: 300,
          backgroundColor: t.paper,
          child: _sidebar(onNavigated: () => Navigator.of(context).pop()),
        ),
        body: SafeArea(
          child: _articleList(
            leading: Builder(
              builder: (inner) => RssIconButton(
                icon: Icons.menu,
                label: '订阅列表',
                onPressed: () => Scaffold.of(inner).openDrawer(),
              ),
            ),
          ),
        ),
      );
    }
    return CallbackShortcuts(
      bindings: bindings,
      child: Focus(
        focusNode: _globalFocus,
        autofocus: true,
        child: ColoredBox(
          color: t.paper,
          child: bgTheme == null
              ? body
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned.fill(child: ShellBackground(theme: bgTheme)),
                    body,
                  ],
                ),
        ),
      ),
    );
  }

  Widget _sidebar({VoidCallback? onNavigated}) {
    return SidebarPane(
      store: store,
      onAddFeed: () => _feedDialog(),
      onOpenSettings: _openSettings,
      onEditFeed: (feed) => _feedDialog(feed: feed),
      onDeleteFeed: _deleteFeed,
      onRenameGroup: _renameGroup,
      onNavigated: onNavigated,
    );
  }

  Widget _articleList({Widget? leading}) {
    return ArticleListPane(
      store: store,
      queryController: _queryController,
      queryFocus: _queryFocus,
      scrollController: _listScroll,
      onOpen: _openArticle,
      leading: leading,
    );
  }

  Future<void> _feedDialog({Feed? feed}) async {
    final url = TextEditingController(text: feed?.url ?? '');
    final title = TextEditingController(text: feed?.customTitle ?? '');
    final group = TextEditingController(text: feed?.groupName ?? '');
    var busy = false;
    String? error;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final t = inkOf(dialogContext);
          Future<void> submit() async {
            if (busy) return;
            setDialogState(() {
              busy = true;
              error = null;
            });
            try {
              if (feed == null) {
                await store.addFeed(url.text, groupName: group.text);
              } else {
                await store.editFeed(
                  feed.id,
                  customTitle: title.text,
                  groupName: group.text,
                );
              }
              if (dialogContext.mounted) Navigator.pop(dialogContext);
            } catch (e) {
              setDialogState(() {
                busy = false;
                error = e.toString().replaceFirst('Exception: ', '');
              });
            }
          }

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
                    controller: url,
                    enabled: feed == null,
                    autofocus: feed == null,
                    decoration: deco('Feed URL（RSS / Atom / RSSHub）'),
                    onSubmitted: (_) {
                      url.clearComposing();
                      submit();
                    },
                  ),
                  const SizedBox(height: RssSpacing.md),
                  TextField(
                    controller: title,
                    autofocus: feed != null,
                    decoration: deco('显示名称（可空，默认用源标题）'),
                    onSubmitted: (_) {
                      title.clearComposing();
                      submit();
                    },
                  ),
                  const SizedBox(height: RssSpacing.md),
                  TextField(
                    controller: group,
                    decoration: deco('分组（可空）'),
                    onSubmitted: (_) {
                      group.clearComposing();
                      submit();
                    },
                  ),
                  if (error != null) ...[
                    const SizedBox(height: RssSpacing.md),
                    Text(
                      error!,
                      style: TextStyle(fontSize: 12, color: t.danger),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: busy ? null : submit,
                child: busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(feed == null ? '添加' : '保存'),
              ),
            ],
          );
        },
      ),
    );
    url.dispose();
    title.dispose();
    group.dispose();
  }

  Future<void> _deleteFeed(Feed feed) async {
    final t = inkOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: t.surface,
        title: Text('删除订阅', style: TextStyle(fontSize: 16, color: t.ink)),
        content: Text(
          '将同时删除「${store.feedDisplayTitle(feed)}」的全部文章，确定删除？',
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

  Future<void> _renameGroup(String group) async {
    final controller = TextEditingController(text: group);
    final t = inkOf(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: t.surface,
        title: Text('重命名分组', style: TextStyle(fontSize: 16, color: t.ink)),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '分组名',
            isDense: true,
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) {
            controller.clearComposing();
            store.renameGroup(group, v);
            Navigator.pop(dialogContext);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              store.renameGroup(group, controller.text);
              Navigator.pop(dialogContext);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
  }
}

class _ReaderScreen extends StatelessWidget {
  final AppStore store;
  const _ReaderScreen({required this.store});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: inkOf(context).paper,
      body: SafeArea(child: ReaderPane(store: store, showBack: true)),
    );
  }
}

class _PaneHandle extends StatelessWidget {
  final ValueChanged<double> onDelta;
  final VoidCallback onEnd;
  const _PaneHandle({required this.onDelta, required this.onEnd});

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => onDelta(d.delta.dx),
        onHorizontalDragEnd: (_) => onEnd(),
        child: SizedBox(
          width: RssLayout.handleHit,
          child: Center(child: Container(width: 1, color: t.hairline)),
        ),
      ),
    );
  }
}
