import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:clock/clock.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../data/bg_theme.dart';
import '../state/app_store.dart';
import '../state/bg_state.dart';
import '../update/update_prefs.dart';
import '../window_setup.dart';
import 'article_list.dart';
import 'desktop_reader_pager.dart';
import 'feed_manage_page.dart';
import 'floating_pager.dart';
import 'group_manage_page.dart';
import 'reader.dart';
import 'rss_widgets.dart';
import 'settings.dart';
import 'shell_background.dart';
import 'sidebar.dart';
import 'theme.dart';
import 'vertical_reader.dart';
import 'video_viewer.dart';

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
  static const int _flipProtectMs = 300;
  static const int _wheelBurstGapMs = 150;
  static const double _wheelFlipAccumPx = 160;

  final _globalFocus = FocusNode(debugLabel: 'home');
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _queryController = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'query');
  final _sidebarQueryController = TextEditingController();
  final _sidebarQueryFocus = FocusNode(debugLabel: 'sidebar-query');
  final _listScroll = ScrollController();
  ScrollController? _readerScroll;
  DesktopArticleFlip? _readerFlip;
  DateTime _flipProtectUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _panEdgeDown = false;
  bool _panEdgeUp = false;
  double _panDy = 0;
  double _panDx = 0;
  bool _panActive = false;
  PointerPanZoomStartEvent? _panStartEvent;
  DateTime? _lastWheelTs;
  bool _wheelBurstEdgeDown = false;
  bool _wheelBurstEdgeUp = false;
  double _wheelEdgeAccum = 0;
  int _wheelAccumSign = 0;

  AppStore get store => widget.store;

  int get _selectedIdx {
    final id = store.selectedArticleId;
    if (id == null) return -1;
    return store.items.indexWhere((e) => e.article.id == id);
  }

  @override
  void initState() {
    super.initState();
    _listScroll.addListener(_maybeLoadMore);
  }

  bool get _flipProtected => clock.now().isBefore(_flipProtectUntil);

  @override
  void dispose() {
    _listScroll.removeListener(_maybeLoadMore);
    _listScroll.dispose();
    _queryController.dispose();
    _queryFocus.dispose();
    _sidebarQueryController.dispose();
    _sidebarQueryFocus.dispose();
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
    if (store.historyOrphans.contains(id)) {
      final link = store.items
          .where((e) => e.article.id == id)
          .firstOrNull
          ?.article
          .link;
      if (link != null && link.isNotEmpty) {
        unawaited(openRssLink(store, link));
      }
      return;
    }
    store.openArticle(id);
    if (MediaQuery.sizeOf(context).width < RssLayout.wideBreakpoint) {
      Navigator.of(context)
          .push(
            MaterialPageRoute(
              builder: (_) =>
                  VerticalReaderPage(store: store, initialArticleId: id),
            ),
          )
          .then((_) {
            if (!mounted) return;
            _globalFocus.requestFocus();
            unawaited(_revealNextUnreadAfterReader());
          });
    }
  }

  Future<void> _revealNextUnreadAfterReader() async {
    final id = store.selectedArticleId;
    if (id == null) return;
    final idx = store.items.indexWhere((e) => e.article.id == id);
    if (idx < 0) {
      debugPrint(
          'skip, 竖版返回列表定位无当前文, id: $id, items: ${store.items.length}');
      return;
    }
    var target = -1;
    for (var i = idx + 1; i < store.items.length; i++) {
      if (!store.items[i].article.isRead) {
        target = i;
        break;
      }
    }
    if (target < 0) {
      debugPrint(
          'skip, 竖版返回列表其后无未读, id: $id, idx: $idx, items: ${store.items.length}');
      return;
    }
    final nextId = store.items[target].article.id;
    store.selectArticle(nextId);
    await _nextListFrame();
    for (var attempt = 0; attempt < 60; attempt++) {
      if (!mounted || !_listScroll.hasClients) return;
      final card = _listCardContext(nextId);
      if (card != null) {
        if (!card.mounted) return;
        await Scrollable.ensureVisible(card, alignment: 0.1);
        return;
      }
      final pos = _listScroll.position;
      if (pos.pixels >= pos.maxScrollExtent) break;
      _listScroll.jumpTo(
        (pos.pixels + pos.viewportDimension).clamp(
          pos.minScrollExtent,
          pos.maxScrollExtent,
        ),
      );
      await _nextListFrame();
    }
    debugPrint('skip, 竖版返回列表未找到目标行, id: $nextId, index: $target');
  }

  BuildContext? _listCardContext(String id) {
    if (!_listScroll.hasClients) return null;
    final root = _listScroll.position.context.notificationContext;
    if (root == null) return null;
    BuildContext? found;
    void visit(Element element) {
      if (found != null) return;
      if (element.widget.key == ValueKey(id)) {
        found = element;
        return;
      }
      element.visitChildren(visit);
    }

    (root as Element).visitChildren(visit);
    return found;
  }

  Future<void> _nextListFrame() {
    final completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) completer.complete();
    });
    WidgetsBinding.instance.scheduleFrame();
    return completer.future;
  }

  KeyEventResult _onHomeKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.space) {
      if (event is KeyRepeatEvent) return KeyEventResult.ignored;
      if (!isDesktopWindow) return KeyEventResult.ignored;
      if (_queryFocus.hasFocus || _sidebarQueryFocus.hasFocus) {
        return KeyEventResult.ignored;
      }
      if (FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<EditableText>() !=
          null) {
        return KeyEventResult.ignored;
      }
      final hw = HardwareKeyboard.instance;
      if (hw.isMetaPressed ||
          hw.isControlPressed ||
          hw.isAltPressed ||
          hw.isShiftPressed) {
        return KeyEventResult.ignored;
      }
      if (VideoSession.toggleGlobal()) return KeyEventResult.handled;
      return KeyEventResult.ignored;
    }
    if (key != LogicalKeyboardKey.arrowUp &&
        key != LogicalKeyboardKey.arrowDown) {
      return KeyEventResult.ignored;
    }
    if (!isDesktopWindow) return KeyEventResult.ignored;
    if (MediaQuery.sizeOf(context).width < RssLayout.wideBreakpoint) {
      return KeyEventResult.ignored;
    }
    if (_queryFocus.hasFocus || _sidebarQueryFocus.hasFocus) {
      return KeyEventResult.ignored;
    }
    final hw = HardwareKeyboard.instance;
    if (hw.isMetaPressed ||
        hw.isControlPressed ||
        hw.isAltPressed ||
        hw.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final down = key == LogicalKeyboardKey.arrowDown;
    final scroll = _readerScroll;
    if (scroll != null && scroll.hasClients) {
      final pos = scroll.position;
      final canScroll = down
          ? pos.pixels < pos.maxScrollExtent - 1
          : pos.pixels > pos.minScrollExtent + 1;
      if (canScroll) {
        final step = pos.viewportDimension * 0.85;
        final target = (pos.pixels + (down ? step : -step)).clamp(
          pos.minScrollExtent,
          pos.maxScrollExtent,
        );
        scroll.animateTo(
          target,
          duration: RssMotion.base,
          curve: RssMotion.curve,
        );
        return KeyEventResult.handled;
      }
    }
    if (down) {
      if (store.items.isEmpty) return KeyEventResult.ignored;
      if (_selectedIdx == store.items.length - 1 && !store.hasMore) {
        return KeyEventResult.ignored;
      }
      unawaited(_nextArticle());
    } else {
      if (_selectedIdx <= 0) return KeyEventResult.ignored;
      _prevArticle();
    }
    return KeyEventResult.handled;
  }

  void _readerEdgeFlip(int delta) {
    if (_flipProtected) return;
    final idx = _selectedIdx;
    if (delta > 0) {
      if (store.items.isEmpty) return;
      if (idx == store.items.length - 1 && !store.hasMore) return;
    } else if (idx <= 0) {
      return;
    }
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    final flip = _readerFlip;
    if (flip == null) {
      _commitEdgeFlip(delta);
      return;
    }
    unawaited(
      flip(delta).then((handled) {
        if (!mounted || handled) return;
        _commitEdgeFlip(delta);
      }),
    );
  }

  void _commitEdgeFlip(int delta) {
    _flipProtectUntil = clock.now().add(
      const Duration(milliseconds: _flipProtectMs),
    );
    if (delta > 0) {
      unawaited(_nextArticle());
    } else {
      _prevArticle();
    }
  }

  void _onReaderPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (readerPointerConsumed(event)) return;
    final dy = event.scrollDelta.dy;
    if (dy == 0 || _panActive) return;
    final scroll = _readerScroll;
    if (scroll == null || !scroll.hasClients) return;
    final pos = scroll.position;
    final now = clock.now();
    final newBurst =
        _lastWheelTs == null ||
        now.difference(_lastWheelTs!) >
            const Duration(milliseconds: _wheelBurstGapMs);
    _lastWheelTs = now;
    if (newBurst) {
      _wheelBurstEdgeDown = pos.pixels >= pos.maxScrollExtent - 1;
      _wheelBurstEdgeUp = pos.pixels <= pos.minScrollExtent + 1;
      _wheelEdgeAccum = 0;
      _wheelAccumSign = 0;
    }
    final down = dy > 0;
    final atEdge = down
        ? pos.pixels >= pos.maxScrollExtent - 1
        : pos.pixels <= pos.minScrollExtent + 1;
    final burstEdge = down ? _wheelBurstEdgeDown : _wheelBurstEdgeUp;
    if (!atEdge || !burstEdge) return;
    final sign = down ? 1 : -1;
    if (sign != _wheelAccumSign) {
      _wheelAccumSign = sign;
      _wheelEdgeAccum = 0;
    }
    _wheelEdgeAccum += dy.abs();
    if (_wheelEdgeAccum < _wheelFlipAccumPx) return;
    _wheelEdgeAccum = 0;
    _readerEdgeFlip(down ? 1 : -1);
  }

  void _onReaderPanStart(PointerPanZoomStartEvent event) {
    _panActive = true;
    _panStartEvent = event;
    _panDy = 0;
    _panDx = 0;
    final scroll = _readerScroll;
    if (scroll == null || !scroll.hasClients) {
      _panEdgeDown = false;
      _panEdgeUp = false;
      return;
    }
    final pos = scroll.position;
    _panEdgeDown = pos.pixels >= pos.maxScrollExtent - 1;
    _panEdgeUp = pos.pixels <= pos.minScrollExtent + 1;
  }

  void _onReaderPanUpdate(PointerPanZoomUpdateEvent event) {
    _panDy += event.panDelta.dy;
    _panDx += event.panDelta.dx;
  }

  void _onReaderPanEnd(PointerPanZoomEndEvent event) {
    _panActive = false;
    final start = _panStartEvent;
    _panStartEvent = null;
    final consumed = start != null && readerPointerConsumed(start);
    _lastWheelTs = clock.now();
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    final scroll = _readerScroll;
    var down = false;
    var up = false;
    final horizontalDominant = _panDx.abs() >= 2 * _panDy.abs();
    if (!consumed && !horizontalDominant && scroll != null && scroll.hasClients) {
      final pos = scroll.position;
      down =
          _panEdgeDown && _panDy < 0 && pos.pixels >= pos.maxScrollExtent - 1;
      up = _panEdgeUp && _panDy > 0 && pos.pixels <= pos.minScrollExtent + 1;
    }
    _panEdgeDown = false;
    _panEdgeUp = false;
    _panDy = 0;
    _panDx = 0;
    if (down) {
      _readerEdgeFlip(1);
    } else if (up) {
      _readerEdgeFlip(-1);
    }
  }

  void _onHorizontalCommitted() {
    _flipProtectUntil = clock.now().add(
      const Duration(milliseconds: _flipProtectMs),
    );
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
  }

  void _prevArticle() {
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    final id = store.selectedArticleId;
    if (id == null) return;
    final i = store.items.indexWhere((e) => e.article.id == id);
    if (i > 0) store.openArticle(store.items[i - 1].article.id);
  }

  Future<void> _nextArticle() async {
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    final items = store.items;
    if (items.isEmpty) return;
    final id = store.selectedArticleId;
    final i = id == null ? -1 : items.indexWhere((e) => e.article.id == id);
    if (i < 0) {
      await store.openArticle(items.first.article.id);
      return;
    }
    if (i < items.length - 1) {
      await store.openArticle(items[i + 1].article.id);
      return;
    }
    if (!store.hasMore) return;
    await store.loadMore();
    if (store.items.length > items.length) {
      await store.openArticle(store.items[i + 1].article.id);
    }
  }

  void _onEscape() {
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
      _globalFocus.requestFocus();
      return;
    }
    if (_sidebarQueryController.text.isNotEmpty) {
      _sidebarQueryController.clear();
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
      final hidden = store.sidebarHidden;
      final listHidden = store.listHidden;
      var sidebar = store.sidebarWidth;
      var list = store.listWidth;
      final overflow =
          RssLayout.readerMin -
          (width - (hidden ? 0 : sidebar) - (listHidden ? 0 : list));
      if (overflow > 0) {
        final cutList = overflow.clamp(0.0, list - RssLayout.listMin);
        list -= cutList;
        final cutSide = (overflow - cutList).clamp(
          0.0,
          sidebar - RssLayout.sidebarMin,
        );
        sidebar -= cutSide;
      }
      body = Scaffold(
        backgroundColor: bgTheme == null ? t.paper : Colors.transparent,
        body: SafeArea(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!hidden) ...[
                SizedBox(
                  width: sidebar,
                  child: _sidebar(onHide: _toggleSidebar),
                ),
                _PaneHandle(
                  onDelta: (dx) => setState(
                    () => store.sidebarWidth = (store.sidebarWidth + dx).clamp(
                      RssLayout.sidebarMin,
                      RssLayout.sidebarMax,
                    ),
                  ),
                  onEnd: store.persistPaneWidths,
                ),
              ],
              if (!listHidden) ...[
                SizedBox(
                  width: list,
                  child: _articleList(
                    leading: hidden
                        ? RssIconButton(
                            icon: Icons.menu,
                            label: '显示订阅栏',
                            onPressed: _toggleSidebar,
                          )
                        : null,
                    onHide: _toggleList,
                  ),
                ),
                _PaneHandle(
                  onDelta: (dx) => setState(
                    () => store.listWidth = (store.listWidth + dx).clamp(
                      RssLayout.listMin,
                      RssLayout.listMax,
                    ),
                  ),
                  onEnd: store.persistPaneWidths,
                ),
              ],
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Listener(
                        onPointerSignal: _onReaderPointerSignal,
                        onPointerPanZoomStart: _onReaderPanStart,
                        onPointerPanZoomUpdate: _onReaderPanUpdate,
                        onPointerPanZoomEnd: _onReaderPanEnd,
                        child: DesktopReaderPager(
                          store: store,
                          leading: listHidden
                              ? RssIconButton(
                                  key: const Key('reader-show-panes'),
                                  icon: Icons.menu,
                                  label: '显示订阅栏与文章列表',
                                  onPressed: _showPanes,
                                )
                              : null,
                          onScrollController: (c) => _readerScroll = c,
                          onFlipReady: (f) => _readerFlip = f,
                          isFlipProtected: () => _flipProtected,
                          onFlipCommitted: _onHorizontalCommitted,
                        ),
                      ),
                    ),
                    if (store.pagerEnabled)
                      FloatingPager(
                        readX: () => store.readerPagerX,
                        readY: () => store.readerPagerY,
                        write: (x, y) {
                          store.readerPagerX = x;
                          store.readerPagerY = y;
                        },
                        persist: store.persistReaderPagerPos,
                        onPrev: _selectedIdx > 0 ? _prevArticle : null,
                        onNext:
                            store.items.isEmpty ||
                                (_selectedIdx == store.items.length - 1 &&
                                    !store.hasMore)
                            ? null
                            : _nextArticle,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      body = PopScope(
        canPop: !store.canGoBackScope,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          final scaffold = _scaffoldKey.currentState;
          if (scaffold != null && scaffold.isDrawerOpen) {
            Navigator.of(context).pop();
            return;
          }
          if (store.canGoBackScope) {
            unawaited(store.backScope());
          } else {
            SystemNavigator.pop();
          }
        },
        child: Scaffold(
          key: _scaffoldKey,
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
        ),
      );
    }
    return CallbackShortcuts(
      bindings: bindings,
      child: Focus(
        focusNode: _globalFocus,
        autofocus: true,
        onKeyEvent: _onHomeKey,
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

  Widget _sidebar({VoidCallback? onNavigated, VoidCallback? onHide}) {
    return SidebarPane(
      store: store,
      queryController: _sidebarQueryController,
      queryFocus: _sidebarQueryFocus,
      onAddFeed: () => _feedDialog(),
      onOpenSettings: _openSettings,
      onEditFeed: (feed) => _feedDialog(feed: feed),
      onDeleteFeed: _deleteFeed,
      onRenameGroup: _renameGroup,
      onManageGroups: _openGroupManage,
      onNavigated: onNavigated,
      onHide: onHide,
    );
  }

  Future<void> _openGroupManage() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => GroupManagePage(store: store)),
    );
  }

  Widget _articleList({Widget? leading, VoidCallback? onHide}) {
    return ArticleListPane(
      store: store,
      queryController: _queryController,
      queryFocus: _queryFocus,
      scrollController: _listScroll,
      onOpen: _openArticle,
      leading: leading,
      onHide: onHide,
    );
  }

  void _toggleSidebar() {
    if (_queryFocus.hasFocus || _sidebarQueryFocus.hasFocus) {
      _globalFocus.requestFocus();
    }
    unawaited(store.setSidebarHidden(!store.sidebarHidden));
  }

  void _toggleList() {
    if (_queryFocus.hasFocus) _globalFocus.requestFocus();
    unawaited(store.setListHidden(!store.listHidden));
  }

  void _showPanes() {
    if (store.sidebarHidden) unawaited(store.setSidebarHidden(false));
    if (store.listHidden) unawaited(store.setListHidden(false));
  }

  Future<void> _feedDialog({Feed? feed}) {
    return showFeedEditDialog(
      context,
      store: store,
      feed: feed,
      urlEditable: feed == null,
    );
  }

  Future<void> _deleteFeed(Feed feed) async {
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
