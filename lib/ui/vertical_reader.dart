import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:clock/clock.dart';

import '../data/app_db.dart';
import '../state/app_store.dart';
import 'floating_pager.dart';
import 'reader.dart';
import 'theme.dart';

class _PagerPhysics extends PageScrollPhysics {
  const _PagerPhysics({super.parent});

  @override
  _PagerPhysics applyTo(ScrollPhysics? ancestor) =>
      _PagerPhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => false;
}

class _SnapCurve extends Curve {
  const _SnapCurve();

  static const double _linearPart = 0.8;
  static const double rate = 2 / (_linearPart + 1);

  @override
  double transformInternal(double t) {
    if (t <= _linearPart) return rate * t;
    final u = (t - _linearPart) / (1 - _linearPart);
    const linearDone = rate * _linearPart;
    return linearDone + (1 - linearDone) * (1 - (1 - u) * (1 - u));
  }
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
  static const double _snapMinVelocity = 1600;
  static const double _snapMaxVelocity = 3600;
  static const double _snapRestVelocity = 2400;
  static const int _snapMinMs = 200;
  static const int _snapMaxMs = 360;
  static const double _flingVelocity = 1200;
  static const double _commitFraction = 0.25;
  static const int _protectMs = 500;
  static const int _wheelBurstGapMs = 150;
  static const double _wheelFlipAccumPx = 160;

  final List<ArticleWithFeed> _items = [];
  final Set<String> _seenIds = {};
  final Map<String, ScrollController> _pageScrolls = {};
  late final PageController _page;
  late int _index;
  Drag? _drag;
  ScrollPosition? _dragPosition;
  bool _dragOnPage = false;
  double _pageDragStart = 0;
  int _pageDragDir = 0;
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
  }

  @override
  void dispose() {
    store.removeListener(_onStore);
    _drag?.cancel();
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
      if (!liveFeeds.contains(item.feed.id)) {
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
    if (!store.hasMore) _noMore = true;
    if (kept.length != _items.length) {
      _drag?.cancel();
      _drag = null;
      _dragPosition = null;
      _dragOnPage = false;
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
    if (_extending || _noMore || _items.isEmpty) return;
    _extending = true;
    final before = _items.length;
    try {
      await store.loadMore();
      if (!mounted) return;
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
      if (!store.hasMore || _items.length == before) _noMore = true;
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

  void _snapTo(int target, {bool protect = false, double velocity = 0}) {
    final position = _page.position;
    final distance = (target * position.viewportDimension - position.pixels)
        .abs();
    if (distance < 0.5) return;
    final peak = velocity.abs() > 0
        ? velocity.abs().clamp(_snapMinVelocity, _snapMaxVelocity)
        : _snapRestVelocity;
    final ms = (1000 * _SnapCurve.rate * distance / peak).ceil().clamp(
      _snapMinMs,
      _snapMaxMs,
    );
    unawaited(
      _page
          .animateToPage(
            target,
            duration: Duration(milliseconds: ms),
            curve: const _SnapCurve(),
          )
          .then((_) {
            if (mounted && protect) {
              _protectUntil = clock.now().add(
                const Duration(milliseconds: _protectMs),
              );
            }
          }),
    );
  }

  void _go(int delta) {
    _wheelBurstEdgeDown = false;
    _wheelBurstEdgeUp = false;
    _wheelEdgeAccum = 0;
    _wheelAccumSign = 0;
    final target = _index + delta;
    if (target < 0 || target >= _items.length || !_page.hasClients) return;
    _snapTo(target, protect: true);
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
    if (!_page.hasClients) return;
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
    _snapTo(
      target,
      protect: target != origin,
      velocity: flung && target != origin ? velocity : 0,
    );
  }

  void _onDragCancel() {
    _drag?.cancel();
    _drag = null;
    _dragPosition = null;
    _dragOnPage = false;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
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
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  supportedDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.trackpad,
                  },
                  onVerticalDragStart: _onDragStart,
                  onVerticalDragUpdate: _onDragUpdate,
                  onVerticalDragEnd: _onDragEnd,
                  onVerticalDragCancel: _onDragCancel,
                  child: PageView.builder(
                    controller: _page,
                    scrollDirection: Axis.vertical,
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
                      scrollController: _controllerFor(
                        _items[index].article.id,
                      ),
                      readActive: index == _index,
                      onReadThreshold: () =>
                          unawaited(store.markRead(_items[index].article.id)),
                    ),
                  ),
                ),
              ),
            ),
            if (store.pagerEnabled)
              FloatingPager(
                stacked: true,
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
