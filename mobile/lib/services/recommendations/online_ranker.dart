import 'dart:convert';
import 'dart:math' as math;

enum PlayEnd { next, replacement, completed, advance, interrupted, failed }

/// A snapshot from the moment the slate was ranked. Never derive the inputs
/// from the history after the target song has been played.
class Pick {
  final String decision;
  final String videoId;
  final int epoch;
  final double score;
  final double prediction;
  final List<double> features;

  Pick(this.decision, this.videoId, this.epoch, this.score, this.prediction,
      List<double> values)
      : features = List.unmodifiable(values);

  // The Home cache holds the original inputs, never an old exposure ID.
  Map<String, Object> toJson() =>
      {'v': OnlineRanker.version, 'x': features, 'base': score};
}

class Listen {
  final String playId;
  final int epoch;
  final int startedAt;
  final PlayEnd end;
  final Pick? pick;
  final int? position;
  final bool unreliable;

  const Listen(
      {required this.playId,
      required this.epoch,
      required this.startedAt,
      required this.end,
      this.pick,
      this.position,
      this.unreliable = false});

  bool get interrupted =>
      unreliable || end == PlayEnd.interrupted || end == PlayEnd.failed;
  bool get deliberate => end == PlayEnd.next || end == PlayEnd.replacement;

  int? label(int heard, int duration) {
    if (pick == null ||
        pick!.epoch != epoch ||
        interrupted ||
        heard < 1500 ||
        duration <= 0) {
      return null;
    }
    final ratio = heard / duration;
    if (deliberate && heard < 20000 && ratio < .25) return 0;
    if (duration < 25000 ? ratio >= .8 : heard >= 20000 && ratio >= .6) {
      return 1;
    }
    return null;
  }
}

/// Tiny per-device logistic model. SQLite events are the durable training
/// journal, so crashes do not require reconciling a separate weights file.
class OnlineRanker {
  static const enabled =
      bool.fromEnvironment('EMBER_PICK_LEARNING', defaultValue: true);
  static const trial = bool.fromEnvironment('EMBER_PICK_TRIAL');
  static const version = 1;
  static const size = 16;
  static const retentionMs = 30 * Duration.millisecondsPerDay;
  static int _serial = 0;
  static String id() => '${DateTime.now().microsecondsSinceEpoch}-${_serial++}';

  final _weights = List<double>.filled(size, 0);
  double _bias = 0;
  int positives = 0, negatives = 0;
  final _days = <int>{};
  int get count => positives + negatives;
  bool get ready =>
      count >= 60 && positives >= 10 && negatives >= 10 && _days.length >= 7;

  static List<double>? decode(Object? raw) {
    if (raw is! List ||
        raw.length != size ||
        raw.any((e) => e is! num || !e.isFinite || e < 0 || e > 1)) {
      return null;
    }
    return raw.cast<num>().map((v) => v.toDouble()).toList();
  }

  double predict(List<double> x) {
    var z = _bias;
    for (int i = 0; i < size; i++) {
      z += x[i] * _weights[i];
    }
    return 1 / (1 + math.exp(-z.clamp(-12, 12)));
  }

  void train(List<double> x, int label, int at) {
    if ((label != 0 && label != 1) || decode(x) == null) return;
    final eta = .05 / math.sqrt(1 + count / 100);
    final error = label - predict(x);
    _bias = (_bias + eta * error).clamp(-5, 5);
    for (int i = 0; i < size; i++) {
      _weights[i] = (_weights[i] + eta * (error * x[i] - .001 * _weights[i]))
          .clamp(-3, 3);
    }
    if (label == 1) {
      positives++;
    } else {
      negatives++;
    }
    _days.add(at ~/ Duration.millisecondsPerDay);
  }

  double adjustment(double prediction, double mean) {
    if (!enabled || !trial || !ready) return 0;
    return 6 * math.min(1.0, count / 300) * (prediction - mean);
  }

  static OnlineRanker replay(Iterable<Map<String, dynamic>> rows, int now) {
    final model = OnlineRanker();
    for (final row in rows) {
      final label = row['pickLabel'];
      final ended = row['endedAt'];
      final raw = row['pickFeatures'];
      if (row['featureVersion'] != version ||
          label is! int ||
          ended is! int ||
          ended < now - retentionMs ||
          ended > now ||
          raw is! String) {
        continue;
      }
      try {
        final x = decode(jsonDecode(raw));
        if (x != null) model.train(x, label, ended);
      } on FormatException {
        // Corrupt samples do not prevent startup or loading valid rows.
      }
    }
    return model;
  }
}
