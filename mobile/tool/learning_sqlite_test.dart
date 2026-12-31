// Run with flutter test --no-pub --dart-define=START=2 tool/learning_sqlite_test.dart.
// Only synthetic data is used. Python supplies a real in-memory SQLite engine.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommendations/online_ranker.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  databaseFactory = databaseFactorySqflitePlugin;
  const version = int.fromEnvironment('START', defaultValue: 2);
  test('SQLite v$version to v3, atomic updates, impression dedup and reset',
      () async {
    final process = await Process.start(
        Platform.isWindows ? 'python' : 'python3',
        ['-u', 'tool/sqlite_fixture.py', '$version']);
    final replies = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()));
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('com.tekartik.sqflite');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getDatabasesPath') return '/test';
      if (call.method == 'openDatabase') return {'id': 1};
      if (call.method == 'closeDatabase') return null;
      final sql = call.arguments['sql'] as String;
      process.stdin
          .writeln(jsonEncode([call.method, sql, call.arguments['arguments']]));
      if (!await replies.moveNext()) throw StateError('SQLite driver stopped');
      final answer = jsonDecode(replies.current);
      if (answer is Map) throw StateError('$sql: $answer');
      return answer;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await process.stdin.close();
      await replies.cancel();
      await process.exitCode;
    });
    final db = DatabaseService.instance;
    final conn = await db.database;
    expect(await conn.getVersion(), 3);
    if (version == 2) {
      expect((await db.getPlayEvents()).single['pickLabel'], isNull);
    }
    final pick = Pick('d', 'a', db.epoch, 42, .5, List.filled(16, .5));
    await db.recordImpression(pick, 2);
    await db.recordImpression(pick, 2);
    expect(await db.getImpressionCounts(DateTime.now().millisecondsSinceEpoch),
        {'a': 1});
    final now = DateTime.now().millisecondsSinceEpoch;
    Future<bool> record(String id, PlayEnd end, int heard) =>
        RecommenderService.instance.recordPlaybackTelemetry(
            track: const {'videoId': 'a', 'title': 'A', 'artist': 'Band'},
            playedMs: heard,
            durationMs: 180000,
            source: 'quick_picks',
            listen: Listen(
                playId: id,
                epoch: pick.epoch,
                startedAt: now - heard,
                pick: pick,
                position: 2,
                end: end));
    await record('a1', PlayEnd.completed, 120000);
    await record('a1', PlayEnd.completed, 120000);
    await record('a2', PlayEnd.interrupted, 4000);
    await record('a3', PlayEnd.failed, 4000);
    await record('a4', PlayEnd.next, 4000);
    final rows = await conn.query('play_events',
        where: 'videoId=?', whereArgs: ['a'], orderBy: 'id');
    expect(rows.map((r) => r['pickLabel']), [1, 0]);
    expect(rows.first['pickPosition'], 2);
    expect(OnlineRanker.replay(rows, now + 60000).count, 2);
    final stats = (await conn.query('track_stats')).single;
    expect(stats['playCount'], 2);
    expect(stats['earlySkipCount'], 1);
    await db.expireLearningData(now + OnlineRanker.retentionMs + 60000);
    expect((await db.getPlayEvents()).every((e) => e['pickFeatures'] == null),
        isTrue);
    await RecommenderService.instance.resetAllTasteData();
    await record('late', PlayEnd.next, 4000);
    await db.recordImpression(pick, 2);
    expect(await db.getPlayEvents(), isEmpty);
    expect(await conn.query('track_stats'), isEmpty);
    expect(await conn.query('pick_impressions'), isEmpty);
    if (version > 0) {
      expect((await conn.query('favorites')).single['videoId'], 'saved');
      expect((await conn.query('cache')).single['key'], 'unrelated');
    }
  });
}
