import 'dart:async';
import '../../utils/result.dart';

typedef Song = Map<String, String>;
typedef SongList = List<Song>;

enum SourceRole { primary, secondary, related, artist, broad }

/// A missing response must never promote another source to the primary slot.
class SongSource {
  const SongSource(this.role, this.group, this.fetch);
  final SourceRole role;
  final String group;
  final Future<Result<SongList>> Function() fetch;

  double get homeWeight => switch (role) {
        SourceRole.primary => 1.15,
        SourceRole.secondary => 1,
        _ => .9,
      };
}

class SourcePlan {
  /// Keep source positions stable. Start expensive secondary lookups only
  /// after a primary slot opens and the usable pool is still too small.
  static Future<List<SongList>> fetch(
    List<SongSource> sources, {
    required bool Function(List<SongList>) sufficient,
    required Duration budget,
    required Duration grace,
    int parallel = 2,
    bool Function()? current,
  }) async {
    final slots = List<SongList>.filled(sources.length, const []);
    final done = Completer<void>();
    int next = 0, pending = 0;
    Timer? hold;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    final deadline = Timer(budget, finish);
    void schedule() {
      if (done.isCompleted) return;
      if (current?.call() == false) return finish();
      if (next > 0 && sufficient(slots)) {
        if (pending == 0) return finish();
        hold ??= Timer(grace, finish);
        return;
      }
      while (pending < parallel && next < sources.length) {
        final index = next++;
        pending++;
        unawaited(Future.sync(sources[index].fetch).then<void>((result) {
          if (!done.isCompleted) slots[index] = result.data ?? const [];
        }, onError: (Object _) {
          // A failing provider doesn't invalidate the other slots.
        }).whenComplete(() {
          pending--;
          if (!done.isCompleted) schedule();
        }));
      }
      if (pending == 0) finish();
    }

    schedule();
    await done.future;
    deadline.cancel();
    hold?.cancel();
    return slots;
  }
}

/// Limit general Home calls before they reach the Android executor. Only
/// catalog misses enter this queue. Timeouts wrap the client, never the slot.
class HomeRequests {
  static final _key = Object();
  static final _queue = <({bool background, void Function() start})>[];
  static int _active = 0;
  static int _background = 0;

  static T scope<T>(T Function() work, {bool background = false}) =>
      runZoned(work, zoneValues: {_key: background});

  static Future<T> submit<T>(Future<T> Function() request, Duration budget) {
    final background = Zone.current[_key] as bool?;
    if (background == null) return request().timeout(budget);
    final result = Completer<T>();
    void start() {
      _active++;
      if (background) _background++;
      unawaited(Future.sync(request)
          .then<void>(result.complete, onError: result.completeError)
          .whenComplete(() {
        _active--;
        if (background) _background--;
        _pump();
      }));
    }

    _queue.add((background: background, start: start));
    _pump();
    return result.future.timeout(budget, onTimeout: () {
      _queue.removeWhere((job) => identical(job.start, start));
      throw TimeoutException('Home catalog deadline', budget);
    });
  }

  static void _pump() {
    while (_active < 3 && _queue.isNotEmpty) {
      var index = _queue.indexWhere((job) => !job.background);
      if (index < 0) {
        if (_background >= 2) return;
        index = 0;
      }
      _queue.removeAt(index).start();
    }
  }
}
