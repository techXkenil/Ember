import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:ember_flutter/services/recommendations/online_ranker.dart';
import 'package:ember_flutter/services/recommendations/retrieval.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:flutter_test/flutter_test.dart';

Song song(String id) =>
    {'videoId': id, 'artist': 'Artist $id', 'title': 'Track $id'};
SongSource source(SourceRole role, String group) =>
    SongSource(role, group, () async => const Success([]));
final x = List<double>.filled(16, 0)..[0] = 1;

void main() {
  test('offline rescue ignores missing files, empty files and stale work',
      () async {
    final dir = await Directory.systemTemp.createTemp('ember-fallback');
    addTearDown(() => dir.delete(recursive: true));
    final media = await File('${dir.path}/media').writeAsBytes([1, 2, 3]);
    final empty = await File('${dir.path}/empty').create();
    final rows = [
      {'filePath': empty.path, 'trackData': song('empty')},
      {'filePath': '${dir.path}/missing', 'trackData': song('missing')},
      {'filePath': media.path, 'trackData': song('saved')},
    ];
    expect(await RecommenderService.playableDownloads(rows), [song('saved')]);
    expect(
        await RecommenderService.playableDownloads(rows, current: () => false),
        isEmpty);
  });
  test('positive and negative one-step updates agree with reference math', () {
    final model = OnlineRanker();
    expect(model.predict(x), .5);
    model.train(x, 1, 0);
    expect(model.predict(x), closeTo(.51249739648, 1e-9));
    final other = OnlineRanker()..train(x, 0, 0);
    expect(other.predict(x), closeTo(.48750260352, 1e-9));
    other.train([double.nan], 1, 0);
    expect(other.count, 1);
  });

  test('replay ignores malformed, expired, incompatible and unlabeled rows',
      () {
    final row = {
      'featureVersion': 1,
      'pickFeatures': jsonEncode(x),
      'endedAt': 100,
      'pickLabel': 1
    };
    final model = OnlineRanker.replay([
      row,
      {...row, 'featureVersion': 2},
      {...row, 'endedAt': 0},
      {...row, 'pickLabel': null},
      {...row, 'pickFeatures': 'bad'},
      {...row, 'pickFeatures': '[1]'},
    ], OnlineRanker.retentionMs + 50);
    expect(model.count, 1);
    expect(model.predict(x), closeTo(.51249739648, 1e-9));
    expect(model.adjustment(.9, .1), 0);
    for (int i = 0; i < 65; i++) {
      model.train(x, i % 2, (i % 8) * Duration.millisecondsPerDay);
    }
    expect(model.ready, isTrue);
    expect(model.adjustment(.9, .1),
        OnlineRanker.trial ? greaterThan(0) : equals(0));
  });

  test('quality labels require explicit choice and reliable playback', () {
    final pick = Pick('slate', 's', 2, 40, .5, x);
    int? label(PlayEnd reason, int ms,
            {int duration = 180000,
            bool direct = true,
            bool retry = false,
            int epoch = 2}) =>
        Listen(
                playId: 'play',
                epoch: epoch,
                startedAt: 0,
                end: reason,
                pick: direct ? pick : null,
                unreliable: retry)
            .label(ms, duration);
    expect(label(PlayEnd.next, 5000), 0);
    expect(label(PlayEnd.replacement, 5000), 0);
    expect(label(PlayEnd.next, 1499), isNull);
    expect(label(PlayEnd.next, 20000), isNull);
    expect(label(PlayEnd.next, 5000, duration: 0), isNull);
    expect(label(PlayEnd.interrupted, 5000), isNull);
    expect(label(PlayEnd.failed, 120000), isNull);
    expect(label(PlayEnd.completed, 120000, retry: true), isNull);
    expect(label(PlayEnd.advance, 120000, direct: false), isNull);
    expect(label(PlayEnd.completed, 120000, epoch: 3), isNull);
    expect(label(PlayEnd.advance, 120000), 1);
    expect(label(PlayEnd.completed, 5000), isNull);
    expect(label(PlayEnd.completed, 9500, duration: 10000), 1);
  });

  test(
      'same seed cannot earn the independent agreement bonus and slot failures preserve weights',
      () {
    final rec = RecommenderService.instance;
    final picks = <String, Pick>{};
    rec.rankAndFilterCandidates(sourceLists: [
      [song('a')],
      [],
      [song('a'), song('b')],
      [song('c')],
    ], sources: [
      source(SourceRole.primary, 'seed:x'),
      source(SourceRole.secondary, 'seed:y'),
      source(SourceRole.related, 'seed:x'),
      source(SourceRole.artist, 'artist:q'),
    ], forHome: true, picks: picks);
    expect(picks['a']!.score, closeTo((1.15 + .90) * 70 / 3 + 12, 1e-6));
    expect(picks['a']!.features.take(5), [1, 0, 1, 0, 1 / 3]);
    expect(picks['c']!.score, closeTo(.9 * 70 / 3 + 12, 1e-6));
    expect(picks['b']!.features[2], .75);
    expect(picks['c']!.features.length, 16);
    final restored = rec.restorePicks(jsonDecode(jsonEncode(picks)));
    expect(restored['c']!.features, picks['c']!.features);
    expect(restored['a']!.decision, isNot(picks['a']!.decision));
  });

  test('collection stops before optional lookups and ignores late replies',
      () async {
    final slow = Completer<Result<SongList>>();
    var calls = 0;
    final result = await SourcePlan.fetch([
      SongSource(SourceRole.primary, 'a', () async => Success([song('ok')])),
      SongSource(SourceRole.secondary, 'b', () => slow.future),
      SongSource(SourceRole.related, 'a', () async {
        calls++;
        return const Success([]);
      }),
    ],
        sufficient: (slots) => slots.first.isNotEmpty,
        grace: Duration.zero,
        budget: const Duration(seconds: 1));
    expect(calls, 0);
    slow.complete(Success([song('late')]));
    await Future<void>.delayed(Duration.zero);
    expect(result.map((list) => list.length), [1, 0, 0]);
  });

  test(
      'failed seed keeps its slot and reserved recordings cannot satisfy the budget',
      () async {
    final reserved = {
      RecommenderService.normalizeTrackKey('Track r', 'Artist r')
    };
    final result = await SourcePlan.fetch([
      SongSource(SourceRole.primary, 'a', () async => const Failure('offline')),
      SongSource(SourceRole.secondary, 'b', () async => Success([song('r')])),
      SongSource(SourceRole.artist, 'c', () async => Success([song('ok')])),
    ],
        sufficient: (slots) => RecommenderService.instance
            .rankAndFilterCandidates(sourceLists: slots, reservedKeys: reserved)
            .isNotEmpty,
        grace: Duration.zero,
        budget: const Duration(seconds: 1));
    expect(result.first, isEmpty);
    expect(result.last.single['videoId'], 'ok');
  });

  test(
      'background requests reserve a foreground slot and timed-out waiters never start',
      () async {
    final tasks = List.generate(4, (_) => Completer<int>());
    final started = <int>[];
    Future<int> load(int i, bool bg, Duration timeout) => HomeRequests.scope(
        () => HomeRequests.submit(() {
              started.add(i);
              return tasks[i].future;
            }, timeout),
        background: bg);
    const budget = Duration(seconds: 2);
    final a = load(0, true, budget), b = load(1, true, budget);
    final waiting = load(2, true, Duration.zero);
    final c = load(3, false, budget);
    await expectLater(waiting, throwsA(isA<TimeoutException>()));
    expect(started, [0, 1, 3]);
    for (final task in tasks) {
      task.complete(1);
    }
    await Future.wait([a, b, c]);
    expect(started, [0, 1, 3]);
  });
}
