import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:clock/clock.dart';

import '../data/app_db.dart';
import '../state/app_store.dart';
import 'floating_pager.dart';
import 'reader.dart';
import 'reader_boundary.dart';
import 'theme.dart';

class _PagerPhysics extends PageScrollPhysics {
  const _PagerPhysics({super.parent});

  @override
  _PagerPhysics applyTo(ScrollPhysics? ancestor) =>
      _PagerPhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => false;
}

class VerticalReaderPage extends StatefulWidget {
  final AppStore store;
  final String initialArticleId;
  const VerticalReaderPage({
    super.key,
    required this.store,
    required this.initialArticleId,
  });

  @override
  State<VerticalReaderPage> createState() => _VerticalReaderPageState();
}

class _VerticalReaderPageState extends State<VerticalReaderPage> {
  static const int _snapFullPageMs = 300;
  static const double _flingVelocity = 600;
  static const double _commitFraction = 1 / 12;
  static const int _protectMs = 100;
  static const int _wheelBurstGapMs = 150;
  static const double _wheelFlipAccumPx = 480;

  final List<ArticleWithFeed> _items = [];
  final Set<String> _seenIds = {};
  final Map<String, ScrollController> _pageScrolls = {};
  late final PageController _page;
  late int _index;
  Axis _axis = Axis.vertical;
  Drag? _drag;
  ScrollPosition? _dragPosition;
  bool _dragOnPage = false;
  double _pageDragStart = 0;
  int _pageDragDir = 0;
  double _hDragDx = 0;
  Drag? _hDrag;
  double _hDragStartPixels = 0;
  bool _hStarting = false;
  bool _hCancelled = false;
  DragStartDetails? _hStartDetails;
  DragUpdateDetails? _hLastUpdate;
  DragEndDetails? _hPendingEnd;
  int _hFlipGen = 0;
  bool _startEdgeDown = false;
  bool _startEdgeUp = false;
  double _wheelEdgeAccum = 0;
  int _wheelAccumSign = 0;
  DateTime _protectUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _lastWheelTs;
  bool _wheelBurstEdgeDown = false;
  bool _wheelBurstEdgeUp = false;

  bool _extending = false;
  bool _noMore = false;
  Object? _lastSyncedRefresh;
  int _readSyncGen = 0;
  late final _VerticalBoundaryHost _boundaryHost = _VerticalBoundaryHost(this);

  AppStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    for (final item in store.items) {
      _items.add(item);
      _seenIds.add(item.article.id);
    }
    var start = _items.indexWhere(
      (e) => e.article.id == widget.initialArticleId,
    );
    if (start < 0) {
      final selected = store.selected;
      if (selected != null) {
        _items.insert(0, selected);
        _seenIds.add(selected.article.id);
      }
      start = 0;
    }
    _index = start;
    _page = PageController(initialPage: start);
    _noMore = !store.hasMore;
    store.addListener(_onStore);
    if (_items.isNotEmpty &&
        store.selectedArticleId != _items[start].article.id) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(
            store.openArticle(_items[start].article.id, markRead: false),
          );
        }
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _maybeExtend(_index);
    });
  }

  @override
  void dispose() {
    store.removeListener(_onStore);
    _readSyncGen++;
    _drag?.cancel();
    _hDrag?.cancel();
    _page.dispose();
    for (final controller in _pageScrolls.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _onStore() {
    final liveFeeds = {for (final f in store.feeds) f.id};
    final byId = {for (final e in store.items) e.article.id: e};
    final currentId = _index < _items.length ? _items[_index].article.id : null;
    final kept = <ArticleWithFeed>[];
    final dropped = <ScrollController>[];
    var changed = false;
    for (final item in _items) {
      if (!liveFeeds.contains(item.feed.id) ||
          store.sweptArticleIds.contains(item.article.id)) {
        _seenIds.remove(item.article.id);
        final controller = _pageScrolls.remove(item.article.id);
        if (controller != null) dropped.add(controller);
        changed = true;
        continue;
      }
      final fresh = byId[item.article.id];
      if (fresh != null &&
          (fresh.article.isRead != item.article.isRead ||
              fresh.article.starred != item.article.starred)) {
        kept.add(fresh);
        changed = true;
      } else {
        kept.add(item);
      }
    }
    final noMore = !store.hasMore;
    if (noMore != _noMore) {
      _noMore = noMore;
      changed = true;
    }
    if (kept.length != _items.length) {
      _drag?.cancel();
      _drag = null;
      _dragPosition = null;
      _dragOnPage = false;
      _hDrag?.cancel();
      _hDrag = null;
      _hStarting = false;
      _hPendingEnd = null;
      _hFlipGen++;
      _axis = Axis.vertical;
      _items
        ..clear()
        ..addAll(kept);
      if (_items.isEmpty) {
        _index = 0;
      } else {
        var next = currentId == null
            ? -1
            : _items.indexWhere((e) => e.article.id == currentId);
        if (next < 0) next = _index.clamp(0, _items.length - 1);
        _index = next;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          if (_items.isEmpty) {
            final route = ModalRoute.of(context);
            if (route != null) Navigator.of(context).removeRoute(route);
          } else if (_page.hasClients &&
              (_page.page?.round() ?? _index) != _index) {
            _page.jumpToPage(_index);
          } else {
            _onPageChanged(_index);
          }
        }
        _releaseControllers(dropped);
      });
    }
    final refresh = store.lastRefresh;
    if (!identical(refresh, _lastSyncedRefresh)) {
      _lastSyncedRefresh = refresh;
      unawaited(_syncDroppedReadState());
    }
    if (changed && mounted) setState(() {});
    if (mounted &&
        !_extending &&
        _items.isNotEmpty &&
        _index >= _items.length - 3 &&
        (!_noMore || store.items.length > _seenIds.length)) {
      unawaited(_extend());
    }
  }

  Future<void> _syncDroppedReadState() async {
    final gen = ++_readSyncGen;
    final live = {for (final e in store.items) e.article.id};
    final targets = [
      for (final item in _items)
        if (!live.contains(item.article.id)) item.article.id,
    ];
    var changed = false;
    for (final id in targets) {
      final fresh = await store.articleWithFeed(id);
      if (!mounted || gen != _readSyncGen) return;
      if (fresh == null) continue;
      final idx = _items.indexWhere((e) => e.article.id == id);
      if (idx < 0) continue;
      final current = _items[idx].article;
      if (current.isRead == fresh.article.isRead &&
          current.starred == fresh.article.starred) {
        continue;
      }
      _items[idx] = fresh;
      changed = true;
    }
    if (changed && mounted) setState(() {});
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

  ScrollController _controllerFor(String id) =>
      _pageScrolls.putIfAbsent(id, () => ScrollController());

  Future<void> _extend() async {
    if (_extending || _items.isEmpty) return;
    _extending = true;
    try {
      while (mounted) {
        final storeBefore = store.items.length;
        if (store.hasMore) {
          await store.loadMore();
          if (!mounted) return;
        }
        final known = {..._seenIds};
        final liveFeeds = {for (final f in store.feeds) f.id};
        final added = <ArticleWithFeed>[];
        for (final item in store.items) {
          if (!liveFeeds.contains(item.feed.id)) continue;
          if (known.add(item.article.id)) added.add(item);
        }
        if (added.isNotEmpty) {
          setState(() {
            _items.addAll(added);
            _seenIds.addAll(known);
          });
        }
        final wasNoMore = _noMore;
        _noMore = !store.hasMore;
        if (_noMore != wasNoMore && added.isEmpty && mounted) setState(() {});
        if (_noMore || _index < _items.length - 3) break;
        if (store.items.length == storeBefore && added.isEmpty) {
          debugPrint(
              'skip, 竖版补页无进展, hasMore: ${store.hasMore}, loadingPage: ${store.loadingPage}, store: ${store.items.length}, snapshot: ${_items.length}');
          break;
        }
      }
    } finally {
      _extending = false;
    }
  }

  void _maybeExtend(int index) {
    if (index >= _items.length - 3) unawaited(_extend());
  }

  void _onPageChanged(int index) {
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    setState(() => _index = index);
    if (index < _items.length) {
      unawaited(store.openArticle(_items[index].article.id, markRead: false));
    }
    _maybeExtend(index);
  }

  bool get _protected => clock.now().isBefore(_protectUntil);

  Future<void> _snapTo(int target, {bool protect = false}) {
    final position = _page.position;
    final viewport = position.viewportDimension;
    if (viewport <= 0) return Future.value();
    final distance = (target * viewport - position.pixels).abs();
    if (distance < 0.5) return Future.value();
    final ms = (distance / viewport * _snapFullPageMs).ceil();
    return _page
        .animateToPage(
          target,
          duration: Duration(milliseconds: ms),
          curve: Curves.linear,
        )
        .then((_) {
          if (mounted && protect) {
            _protectUntil = clock.now().add(
              const Duration(milliseconds: _protectMs),
            );
          }
        });
  }

  void _go(int delta) {
    if (_axis != Axis.vertical) return;
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    final target = _index + delta;
    if (target >= _items.length) {
      if (!_noMore) unawaited(_extend());
      return;
    }
    if (target < 0 || !_page.hasClients) return;
    unawaited(_snapTo(target, protect: true));
  }

  Future<void> _finishHorizontalDrag(DragEndDetails details, int gen) async {
    final position = _page.position;
    final viewport = position.viewportDimension;
    final offset = position.pixels - _hDragStartPixels;
    _hDrag?.end(DragEndDetails(velocity: Velocity.zero, primaryVelocity: 0));
    _hDrag = null;
    if (viewport <= 0 || _items.isEmpty) {
      if (mounted && gen == _hFlipGen) {
        setState(() => _axis = Axis.vertical);
      }
      return;
    }
    final velocity = details.primaryVelocity ?? 0;
    final flung = velocity.abs() >= _flingVelocity;
    final dragged = offset.abs() >= viewport * _commitFraction;
    final origin = (_hDragStartPixels / viewport).round().clamp(
      0,
      _items.length - 1,
    );
    var target = origin;
    if ((flung || dragged) && !_protected) {
      final dir = flung ? (velocity < 0 ? 1 : -1) : (offset > 0 ? 1 : -1);
      target = (origin + dir).clamp(0, _items.length - 1);
    }
    if (target != origin) {
      unawaited(store.markRead(_items[origin].article.id));
    }
    await _snapTo(target, protect: target != origin);
    if (!mounted || gen != _hFlipGen) return;
    setState(() => _axis = Axis.vertical);
  }

  void _restoreHorizontalAxis(int gen) {
    if (!mounted || gen != _hFlipGen || _axis != Axis.horizontal) return;
    setState(() => _axis = Axis.vertical);
  }

  ScrollPosition? get _innerPosition {
    if (_index >= _items.length) return null;
    final controller = _pageScrolls[_items[_index].article.id];
    if (controller == null || !controller.hasClients) return null;
    return controller.position;
  }

  void _startDrag(ScrollPosition position, DragStartDetails details) {
    _dragPosition = position;
    _dragOnPage = identical(position, _page.position);
    if (_dragOnPage) {
      _pageDragStart = position.pixels;
      _pageDragDir = 0;
    }
    _drag = position.drag(details, () {
      _drag = null;
      _dragPosition = null;
      _dragOnPage = false;
    });
  }

  void _onDragStart(DragStartDetails details) {
    if (!_page.hasClients || _axis != Axis.vertical) return;
    final inner = _innerPosition;
    _startEdgeDown = inner == null || inner.pixels >= inner.maxScrollExtent - 1;
    _startEdgeUp = inner == null || inner.pixels <= inner.minScrollExtent + 1;
    _startDrag(inner ?? _page.position, details);
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final drag = _drag;
    final position = _dragPosition;
    if (drag == null || position == null) return;
    final dy = details.delta.dy;
    if (_dragOnPage && dy != 0) {
      final off = position.pixels - _pageDragStart;
      if (off > 0.5) _pageDragDir = 1;
      if (off < -0.5) _pageDragDir = -1;
      final atOrigin = off.abs() <= 0.5;
      final inward = dy > 0 ? _pageDragDir == 1 : _pageDragDir == -1;
      final inner = _innerPosition;
      if (atOrigin && inward && inner != null) {
        drag.end(DragEndDetails(primaryVelocity: 0));
        _startDrag(
          inner,
          DragStartDetails(
            globalPosition: details.globalPosition,
            localPosition: details.localPosition,
            sourceTimeStamp: details.sourceTimeStamp,
          ),
        );
        _drag?.update(
          DragUpdateDetails(
            delta: details.delta,
            primaryDelta: details.delta.dy,
            globalPosition: details.globalPosition,
            localPosition: details.localPosition,
            sourceTimeStamp: details.sourceTimeStamp,
          ),
        );
        return;
      }
    }
    if (!_dragOnPage && dy != 0) {
      final outward = dy < 0
          ? position.pixels >= position.maxScrollExtent
          : position.pixels <= position.minScrollExtent;
      if (outward && _page.hasClients) {
        drag.end(DragEndDetails(primaryVelocity: 0));
        _startDrag(
          _page.position,
          DragStartDetails(
            globalPosition: details.globalPosition,
            localPosition: details.localPosition,
            sourceTimeStamp: details.sourceTimeStamp,
          ),
        );
        _drag?.update(
          DragUpdateDetails(
            delta: details.delta,
            primaryDelta: details.delta.dy,
            globalPosition: details.globalPosition,
            localPosition: details.localPosition,
            sourceTimeStamp: details.sourceTimeStamp,
          ),
        );
        return;
      }
    }
    drag.update(details);
  }

  void _onDragEnd(DragEndDetails details) {
    if (!_dragOnPage) {
      _drag?.end(details);
      _drag = null;
      _dragPosition = null;
      return;
    }
    final velocity = details.primaryVelocity ?? 0;
    final position = _page.position;
    final offset = position.pixels - _pageDragStart;
    final viewport = position.viewportDimension;
    _drag?.end(DragEndDetails(velocity: Velocity.zero, primaryVelocity: 0));
    _drag = null;
    _dragPosition = null;
    _dragOnPage = false;
    final flung =
        velocity.abs() >= _flingVelocity &&
        (velocity < 0 ? _startEdgeDown : _startEdgeUp);
    final dragged = offset.abs() >= viewport * _commitFraction;
    final origin = (_pageDragStart / viewport).round();
    var target = origin;
    if ((flung || dragged) && _items.isNotEmpty && !_protected) {
      final dir = flung ? (velocity < 0 ? 1 : -1) : (offset > 0 ? 1 : -1);
      target = (origin + dir).clamp(0, _items.length - 1);
    }
    unawaited(_snapTo(target, protect: target != origin));
  }

  void _onDragCancel() {
    _drag?.cancel();
    _drag = null;
    _dragPosition = null;
    _dragOnPage = false;
  }

  void _onHorizontalStart(DragStartDetails details) {
    _hDragDx = 0;
    _hPendingEnd = null;
    _hCancelled = false;
    _hStartDetails = details;
    if (!_page.hasClients || _items.isEmpty || _axis != Axis.vertical) return;
    _drag?.cancel();
    _drag = null;
    _dragPosition = null;
    _dragOnPage = false;
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    _hStarting = true;
    final gen = ++_hFlipGen;
    setState(() => _axis = Axis.horizontal);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || gen != _hFlipGen || _axis != Axis.horizontal) return;
      _hStarting = false;
      if (_hCancelled) {
        _hCancelled = false;
        setState(() => _axis = Axis.vertical);
        return;
      }
      _hDragStartPixels = _page.position.pixels;
      final buffered = _hDragDx;
      _hDragDx = 0;
      _hDrag = _page.position.drag(_hStartDetails!, () {
        _hDrag = null;
      });
      if (buffered != 0) {
        final last = _hLastUpdate;
        _hDrag?.update(
          DragUpdateDetails(
            delta: Offset(buffered, 0),
            primaryDelta: buffered,
            globalPosition:
                last?.globalPosition ?? _hStartDetails!.globalPosition,
            localPosition: last?.localPosition ?? _hStartDetails!.localPosition,
            sourceTimeStamp: last?.sourceTimeStamp,
          ),
        );
      }
      final end = _hPendingEnd;
      _hPendingEnd = null;
      if (end != null) unawaited(_finishHorizontalDrag(end, gen));
    });
  }

  void _onHorizontalUpdate(DragUpdateDetails details) {
    final dx = details.delta.dx;
    if (dx == 0) return;
    final drag = _hDrag;
    if (drag != null) {
      drag.update(
        DragUpdateDetails(
          delta: Offset(dx, 0),
          primaryDelta: dx,
          globalPosition: details.globalPosition,
          localPosition: details.localPosition,
          sourceTimeStamp: details.sourceTimeStamp,
        ),
      );
      return;
    }
    if (_hStarting) {
      _hDragDx += dx;
      _hLastUpdate = details;
    }
  }

  void _onHorizontalEnd(DragEndDetails details) {
    if (_hDrag != null) {
      unawaited(_finishHorizontalDrag(details, _hFlipGen));
      return;
    }
    if (_hStarting) {
      _hPendingEnd = details;
      return;
    }
    _hDragDx = 0;
  }

  void _onHorizontalCancel() {
    _hDragDx = 0;
    final drag = _hDrag;
    if (drag != null) {
      drag.cancel();
      _hDrag = null;
      final viewport = _page.position.viewportDimension;
      final origin = viewport <= 0
          ? _index
          : (_hDragStartPixels / viewport).round().clamp(0, _items.length - 1);
      final gen = _hFlipGen;
      unawaited(_snapTo(origin).then((_) => _restoreHorizontalAxis(gen)));
      return;
    }
    if (_hStarting) {
      _hCancelled = true;
      _hPendingEnd = null;
    }
  }

  GestureRecognizerFactoryWithHandlers<ReaderHorizontalFlipRecognizer>
  _horizontalFlipFactory() {
    return GestureRecognizerFactoryWithHandlers<ReaderHorizontalFlipRecognizer>(
      () => ReaderHorizontalFlipRecognizer(
        supportedDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.trackpad,
        },
      ),
      (r) => r
        ..dragStartBehavior = DragStartBehavior.down
        ..onStart = _onHorizontalStart
        ..onUpdate = _onHorizontalUpdate
        ..onEnd = _onHorizontalEnd
        ..onCancel = _onHorizontalCancel,
    );
  }

  Widget _wrapPageGestures(Widget child) {
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {ReaderHorizontalFlipRecognizer: _horizontalFlipFactory()},
      child: child,
    );
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (readerPointerConsumed(event)) return;
    final dy = event.scrollDelta.dy;
    if (dy == 0) return;
    final inner = _innerPosition;
    final now = clock.now();
    final newBurst =
        _lastWheelTs == null ||
        now.difference(_lastWheelTs!) >
            const Duration(milliseconds: _wheelBurstGapMs);
    _lastWheelTs = now;
    if (newBurst) {
      _wheelBurstEdgeDown =
          inner == null || inner.pixels >= inner.maxScrollExtent - 1;
      _wheelBurstEdgeUp =
          inner == null || inner.pixels <= inner.minScrollExtent + 1;
      _wheelEdgeAccum = 0;
      _wheelAccumSign = 0;
    }
    if (inner != null) {
      final target = (inner.pixels + dy).clamp(
        inner.minScrollExtent,
        inner.maxScrollExtent,
      );
      if (target != inner.pixels) {
        inner.jumpTo(target);
        return;
      }
    }
    if (_protected) return;
    final down = dy > 0;
    if (down ? !_wheelBurstEdgeDown : !_wheelBurstEdgeUp) return;
    final sign = down ? 1 : -1;
    if (sign != _wheelAccumSign) {
      _wheelAccumSign = sign;
      _wheelEdgeAccum = 0;
    }
    _wheelEdgeAccum += dy.abs();
    if (_wheelEdgeAccum < _wheelFlipAccumPx) return;
    _wheelEdgeAccum = 0;
    _go(down ? 1 : -1);
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return Scaffold(
      backgroundColor: t.paper,
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: Listener(
                onPointerSignal: _onPointerSignal,
                child: RawGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  gestures: {
                    VerticalDragGestureRecognizer:
                        GestureRecognizerFactoryWithHandlers<
                          VerticalDragGestureRecognizer
                        >(
                          () => VerticalDragGestureRecognizer(
                            supportedDevices: const {
                              PointerDeviceKind.touch,
                              PointerDeviceKind.trackpad,
                            },
                          ),
                          (r) => r
                            ..dragStartBehavior = DragStartBehavior.down
                            ..onStart = _onDragStart
                            ..onUpdate = _onDragUpdate
                            ..onEnd = _onDragEnd
                            ..onCancel = _onDragCancel,
                        ),
                    ReaderHorizontalFlipRecognizer: _horizontalFlipFactory(),
                  },
                  child: ReaderBoundaryScope(
                    host: _boundaryHost,
                    child: PageView.builder(
                      controller: _page,
                      scrollDirection: _axis,
                      allowImplicitScrolling: true,
                      physics: const _PagerPhysics(),
                      itemCount: _items.length,
                      onPageChanged: _onPageChanged,
                      itemBuilder: (context, index) => ReaderPane(
                        key: ValueKey(_items[index].article.id),
                        store: store,
                        item: _items[index],
                        showBack: true,
                        pagerMode: true,
                        endOfList: index == _items.length - 1 && _noMore,
                        scrollController: _controllerFor(
                          _items[index].article.id,
                        ),
                        readActive: index == _index,
                        onReadThreshold: () =>
                            unawaited(store.markRead(_items[index].article.id)),
                        contentGestureWrapper: _wrapPageGestures,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (store.pagerEnabled)
              FloatingPager(
                readX: () => store.verticalPagerX,
                readY: () => store.verticalPagerY,
                write: (x, y) {
                  store.verticalPagerX = x;
                  store.verticalPagerY = y;
                },
                persist: store.persistVerticalPagerPos,
                onPrev: _index > 0 ? () => _go(-1) : null,
                onNext: _index < _items.length - 1 || !_noMore
                    ? () => _go(1)
                    : null,
              ),
          ],
        ),
      ),
    );
  }
}

class _VerticalBoundaryHost implements ReaderBoundaryHost {
  _VerticalBoundaryHost(this._state);

  final _VerticalReaderPageState _state;

  @override
  void boundaryStart(DragStartDetails details) =>
      _state._onHorizontalStart(details);

  @override
  void boundaryUpdate(DragUpdateDetails details) =>
      _state._onHorizontalUpdate(details);

  @override
  void boundaryEnd(DragEndDetails details) => _state._onHorizontalEnd(details);

  @override
  void boundaryCancel() => _state._onHorizontalCancel();

  @override
  void boundaryPanFlip(int delta) {}
}
