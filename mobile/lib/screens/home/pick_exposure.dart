import 'dart:async';
import 'package:flutter/material.dart';

import '../../services/database_service.dart';
import '../../services/recommendations/online_ranker.dart';

/// Prebuilt PageView neighbors and rows hidden by the player are not views.
class PickExposure extends StatefulWidget {
  const PickExposure(
      {super.key,
      required this.pick,
      required this.index,
      required this.child});
  final Pick pick;
  final int index;
  final Widget child;

  static void record(Pick pick, int index) {
    unawaited(DatabaseService.instance
        .recordImpression(pick, index)
        .catchError((Object e) => debugPrint('Could not save impression: $e')));
  }

  @override
  State<PickExposure> createState() => _PickExposureState();
}

class _PickExposureState extends State<PickExposure>
    with WidgetsBindingObserver {
  final _scrolls = <ScrollPosition>{};
  Timer? _timer;
  bool _scheduled = false;
  bool _seen = false;
  bool _current = false;
  double _bottom = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _current = ModalRoute.isCurrentOf(context) ?? true;
    _bottom = MediaQuery.paddingOf(context).bottom;
    _detach();
    context.visitAncestorElements((node) {
      if (node is StatefulElement && node.state is ScrollableState) {
        _scrolls.add((node.state as ScrollableState).position);
      }
      return true;
    });
    for (final scroll in _scrolls) {
      scroll.addListener(_schedule);
    }
    _schedule();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _cancel();
    } else {
      _schedule();
    }
  }

  bool _visible() {
    if (!mounted ||
        !_current ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return false;
    }
    final box = context.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        box.size.isEmpty) {
      return false;
    }
    final row = box.localToGlobal(Offset.zero) & box.size;
    var visible = row;
    for (final scroll in _scrolls) {
      final viewport = scroll.context.notificationContext?.findRenderObject();
      if (viewport is! RenderBox || !viewport.attached || !viewport.hasSize) {
        return false;
      }
      final bounds = viewport.localToGlobal(Offset.zero) & viewport.size;
      visible = visible.intersect(scroll.axis == Axis.vertical
          ? Rect.fromLTRB(
              bounds.left, bounds.top, bounds.right, bounds.bottom - _bottom)
          : bounds);
    }
    return !visible.isEmpty &&
        visible.width * visible.height >= row.width * row.height * .5;
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
  }

  void _schedule() {
    if (_scheduled || _seen) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!_visible()) return _cancel();
      _timer ??= Timer(const Duration(milliseconds: 500), () {
        _timer = null;
        if (!_visible()) return;
        _seen = true;
        _detach();
        PickExposure.record(widget.pick, widget.index);
      });
    });
  }

  void _detach() {
    for (final scroll in _scrolls) {
      scroll.removeListener(_schedule);
    }
    _scrolls.clear();
  }

  @override
  void dispose() {
    _cancel();
    _detach();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
