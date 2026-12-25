import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../state/app_store.dart';
import 'reader.dart';
import 'reader_boundary.dart';

class _PagerPhysics extends PageScrollPhysics {
  const _PagerPhysics({super.parent});

  @override
  _PagerPhysics applyTo(ScrollPhysics? ancestor) =>
      _PagerPhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => false;
}

typedef DesktopArticleFlip = Future<bool> Function(int delta);

class DesktopReaderPager extends StatefulWidget {
  final AppStore store;
  final void Function(ScrollController? controller)? onScrollController;
  final void Function(DesktopArticleFlip? flip)? onFlipReady;
  final bool Function() isFlipProtected;
  final VoidCallback onFlipCommitted;
  final Widget? leading;
  const DesktopReaderPager({
    super.key,
    required this.store,
    this.onScrollController,
    this.onFlipReady,
    required this.isFlipProtected,
    required this.onFlipCommitted,
    this.leading,
  });

  @override
  State<DesktopReaderPager> createState() => _DesktopReaderPagerState();
}

class _DesktopReaderPagerState extends State<DesktopReaderPager> {
  static const int _snapFullPageMs = 300;
  static const double _commitFraction = 1 / 6;
  static const double _startSlop = 18;
  static const double _dominance = 2;

  final Map<String, ScrollController> _pageScrolls = {};
  PageController? _page;
  Drag? _hDrag;
  double _hDragStartPixels = 0;
  String? _hOriginId;
  Offset _hPan = Offset.zero;
  Offset _hLastPos = Offset.zero;
  bool _hActive = false;
  bool _hSkip = false;
  PointerPanZoomStartEvent? _hStartEvent;
  bool _snapping = false;
  bool _flipping = false;
  Axis _axis = Axis.horizontal;
  Completer<void>? _frameWait;
  int _hGen = 0;
  late final _DesktopBoundaryHost _boundaryHost = _DesktopBoundaryHost(this);

  AppStore get store => widget.store;

  int get _selectedIdx {
    final id = store.selectedArticleId;
    if (id == null) return -1;
    return store.items.indexWhere((e) => e.article.id == id);
  }

  @override
  void initState() {
    super.initState();
    store.addListener(_onStore);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _exposeScroll();
    });
  }

  Future<void> _nextFrame() {
    final wait = _frameWait = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!wait.isCompleted) wait.complete();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
    return wait.future;
  }

  @override
  void dispose() {
    store.removeListener(_onStore);
    widget.onFlipReady?.call(null);
    final wait = _frameWait;
    if (wait != null && !wait.isCompleted) wait.complete();
    _hDrag?.cancel();
    _page?.dispose();
    for (final controller in _pageScrolls.values) {
      controller.dispose();
    }
    super.dispose();
  }

  ScrollController _controllerFor(String id) =>
      _pageScrolls.putIfAbsent(id, () => ScrollController());

  void _exposeScroll() {
    final idx = _selectedIdx;
    if (idx < 0) return;
    widget.onScrollController?.call(
      _controllerFor(store.items[idx].article.id),
    );
  }

  void _retirePage(PageController page) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (page.hasClients) {
        _retirePage(page);
      } else {
        page.dispose();
      }
    });
  }

  void _releaseControllers(List<ScrollController> controllers) {
    if (controllers.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final pending = <ScrollController>[];
      for (final controller in controllers) {
        if (controller.hasClients) {
          pending.add(controller);
        } else {
          controller.dispose();
        }
      }
      _releaseControllers(pending);
    });
  }

  void _cancelHorizontal() {
    _hDrag?.cancel();
    _hDrag = null;
    _hOriginId = null;
    _hActive = false;
    _hGen++;
  }

  void _onStore() {
    if (!mounted) return;
    final liveIds = {for (final e in store.items) e.article.id};
    final dropped = <ScrollController>[];
    _pageScrolls.removeWhere((id, controller) {
      if (liveIds.contains(id)) return false;
      dropped.add(controller);
      return true;
    });
    _releaseControllers(dropped);
    if (_hActive && !liveIds.contains(_hOriginId)) {
      _cancelHorizontal();
    }
    final page = _page;
    if (page == null || !page.hasClients) {
      setState(() {});
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _exposeScroll();
      });
      return;
    }
    final idx = _selectedIdx;
    if (idx < 0) {
      _cancelHorizontal();
      setState(() {});
      return;
    }
    if (!_hActive && !_snapping && !_flipping && page.page!.round() != idx) {
      page.jumpToPage(idx);
    }
    setState(() {});
    _exposeScroll();
    if (idx >= store.items.length - 3) unawaited(store.loadMore());
  }

  void _onPageChanged(int index) {
    if (index >= store.items.length - 3) unawaited(store.loadMore());
  }

  Future<void> _snapTo(int target, {bool protect = false}) {
    final page = _page;
    if (page == null || !page.hasClients) return Future.value();
    final position = page.position;
    final viewport = position.viewportDimension;
    if (viewport <= 0) return Future.value();
    final distance = (target * viewport - position.pixels).abs();
    if (distance < 0.5) return Future.value();
    final ms = (distance / viewport * _snapFullPageMs).ceil();
    _snapping = true;
    return page
        .animateToPage(
          target,
          duration: Duration(milliseconds: ms),
          curve: Curves.linear,
        )
        .then((_) {
          _snapping = false;
          if (mounted && protect) widget.onFlipCommitted();
        });
  }

  Future<bool> flipBy(int delta) async {
    final page = _page;
    if (page == null || !page.hasClients || store.items.isEmpty) return false;
    if (_hActive || _snapping || _flipping) return true;
    final viewport = page.position.viewportDimension;
    if (viewport <= 0) return false;
    final origin = (page.position.pixels / viewport).round().clamp(
      0,
      store.items.length - 1,
    );
    final target = origin + delta;
    if (target < 0) return true;
    _flipping = true;
    try {
      if (target >= store.items.length) {
        if (!store.hasMore) return true;
        final before = store.items.length;
        await store.loadMore();
        if (!mounted || store.items.length <= before) return true;
      }
      if (target >= store.items.length) return true;
      final targetId = store.items[target].article.id;
      final gen = _hGen;
      setState(() => _axis = Axis.vertical);
      await _nextFrame();
      if (!mounted || gen != _hGen) return true;
      final live = _page;
      if (live == null || !live.hasClients) return false;
      await _snapTo(target, protect: true);
      if (!mounted || gen != _hGen) return true;
      if (store.items.any((e) => e.article.id == targetId)) {
        await store.openArticle(targetId);
      }
      if (!mounted || gen != _hGen) return true;
      setState(() => _axis = Axis.horizontal);
      await _nextFrame();
      if (!mounted || gen != _hGen) return true;
      final restored = _page;
      final idx = _selectedIdx;
      if (restored != null &&
          restored.hasClients &&
          idx >= 0 &&
          restored.page!.round() != idx) {
        restored.jumpToPage(idx);
      }
      _exposeScroll();
      return true;
    } finally {
      _flipping = false;
      if (mounted && _axis != Axis.horizontal) {
        setState(() => _axis = Axis.horizontal);
      }
    }
  }

  void _onPanStart(PointerPanZoomStartEvent event) {
    _hPan = Offset.zero;
    _hStartEvent = event;
    _hSkip = readerPointerConsumed(event);
  }

  void _onPanUpdate(PointerPanZoomUpdateEvent event) {
    final start = _hStartEvent;
    if (!_hSkip && start != null && readerPointerConsumed(start)) _hSkip = true;
    if (_hSkip) return;
    _hPan += event.panDelta;
    _hLastPos = event.position;
    final page = _page;
    if (!_hActive) {
      if (_snapping ||
          _flipping ||
          page == null ||
          !page.hasClients ||
          store.items.isEmpty) {
        return;
      }
      final dx = _hPan.dx;
      if (dx.abs() <= _startSlop || dx.abs() < _dominance * _hPan.dy.abs()) {
        return;
      }
      _beginHorizontal(event.position);
      _drive(dx);
      return;
    }
    _drive(event.panDelta.dx);
  }

  void _drive(double dx) {
    if (dx == 0) return;
    _hDrag?.update(
      DragUpdateDetails(
        delta: Offset(dx, 0),
        primaryDelta: dx,
        globalPosition: _hLastPos,
        localPosition: _hLastPos,
      ),
    );
  }

  void _onPanEnd(PointerPanZoomEndEvent event) {
    final start = _hStartEvent;
    _hStartEvent = null;
    if (!_hSkip && start != null && readerPointerConsumed(start)) _hSkip = true;
    if (_hSkip || !_hActive) {
      _hPan = Offset.zero;
      return;
    }
    _hPan = Offset.zero;
    _finishHorizontal();
  }

  void _finishHorizontal() {
    final drag = _hDrag;
    final page = _page;
    _hActive = false;
    if (drag == null || page == null || !page.hasClients) {
      setState(() {});
      return;
    }
    final gen = _hGen;
    final position = page.position;
    final viewport = position.viewportDimension;
    final offset = position.pixels - _hDragStartPixels;
    drag.end(DragEndDetails(velocity: Velocity.zero, primaryVelocity: 0));
    _hDrag = null;
    _hOriginId = null;
    setState(() {});
    if (viewport <= 0 || store.items.isEmpty) return;
    final dragged = offset.abs() >= viewport * _commitFraction;
    final origin = (_hDragStartPixels / viewport).round().clamp(
      0,
      store.items.length - 1,
    );
    var target = origin;
    if (dragged && !widget.isFlipProtected()) {
      target = (origin + (offset > 0 ? 1 : -1)).clamp(
        0,
        store.items.length - 1,
      );
    }
    unawaited(
      _snapTo(target, protect: target != origin).then((_) async {
        if (!mounted || gen != _hGen) return;
        if (target != origin && target < store.items.length) {
          await store.openArticle(store.items[target].article.id);
        }
        if (mounted && gen == _hGen) _exposeScroll();
      }),
    );
  }

  void _beginHorizontal(Offset globalPosition) {
    final page = _page;
    if (_snapping ||
        _flipping ||
        page == null ||
        !page.hasClients ||
        store.items.isEmpty) {
      return;
    }
    _hActive = true;
    _hLastPos = globalPosition;
    _hDragStartPixels = page.position.pixels;
    final origin = (_hDragStartPixels / page.position.viewportDimension)
        .round()
        .clamp(0, store.items.length - 1);
    _hOriginId = store.items[origin].article.id;
    _hDrag = page.position.drag(
      DragStartDetails(globalPosition: globalPosition),
      () {
        _hDrag = null;
      },
    );
    setState(() {});
  }

  void panFlip(int delta) {
    if (widget.isFlipProtected()) return;
    unawaited(flipBy(delta));
  }

  void boundaryStart(DragStartDetails details) =>
      _beginHorizontal(details.globalPosition);

  void boundaryUpdate(DragUpdateDetails details) {
    if (!_hActive) return;
    _hLastPos = details.globalPosition;
    _drive(details.delta.dx);
  }

  void boundaryEnd(DragEndDetails details) {
    if (!_hActive) return;
    _finishHorizontal();
  }

  void boundaryCancel() {
    if (!_hActive) return;
    final page = _page;
    _hDrag?.cancel();
    _hDrag = null;
    _hActive = false;
    _hOriginId = null;
    setState(() {});
    if (page == null || !page.hasClients || store.items.isEmpty) return;
    final viewport = page.position.viewportDimension;
    if (viewport <= 0) return;
    final origin = (_hDragStartPixels / viewport).round().clamp(
      0,
      store.items.length - 1,
    );
    unawaited(_snapTo(origin));
  }

  @override
  Widget build(BuildContext context) {
    final idx = _selectedIdx;
    if (store.selected == null || idx < 0 || store.items.isEmpty) {
      final old = _page;
      _page = null;
      if (old != null) {
        _cancelHorizontal();
        _retirePage(old);
      }
      widget.onFlipReady?.call(null);
      return ReaderPane(
        store: store,
        leading: widget.leading,
        onScrollController: (c) => widget.onScrollController?.call(c),
      );
    }
    final page = _page ??= PageController(initialPage: idx);
    widget.onFlipReady?.call(flipBy);
    return Listener(
      onPointerPanZoomStart: _onPanStart,
      onPointerPanZoomUpdate: _onPanUpdate,
      onPointerPanZoomEnd: _onPanEnd,
      child: ReaderBoundaryScope(
        host: _boundaryHost,
        child: PageView.builder(
          controller: page,
          scrollDirection: _axis,
          physics: const _PagerPhysics(),
          allowImplicitScrolling: true,
          itemCount: store.items.length,
          onPageChanged: _onPageChanged,
          itemBuilder: (context, index) {
            final item = store.items[index];
            return ReaderPane(
              key: ValueKey(item.article.id),
              store: store,
              item: item,
              leading: widget.leading,
              scrollable: !_hActive && !_flipping,
              scrollController: _controllerFor(item.article.id),
            );
          },
        ),
      ),
    );
  }
}

class _DesktopBoundaryHost implements ReaderBoundaryHost {
  _DesktopBoundaryHost(this._state);

  final _DesktopReaderPagerState _state;

  @override
  void boundaryStart(DragStartDetails details) => _state.boundaryStart(details);

  @override
  void boundaryUpdate(DragUpdateDetails details) =>
      _state.boundaryUpdate(details);

  @override
  void boundaryEnd(DragEndDetails details) => _state.boundaryEnd(details);

  @override
  void boundaryCancel() => _state.boundaryCancel();

  @override
  void boundaryPanFlip(int delta) => _state.panFlip(delta);
}
