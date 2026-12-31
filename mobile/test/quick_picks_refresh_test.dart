import 'dart:async';
import 'dart:convert';

import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

Map<String, String> song(String id) =>
    {'title': id, 'videoId': id, 'artist': 'Band $id'};
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  databaseFactory = databaseFactorySqflitePlugin;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const python = MethodChannel('com.example.ember/python');
  const db = MethodChannel('com.tekartik.sqflite');
  setUp(() {
    messenger.setMockMethodCallHandler(db, (call) async {
      if (call.method == 'getDatabasesPath') return '/test';
      if (call.method == 'openDatabase') return {'id': 1};
      if (call.method == 'query') {
        if (call.arguments['sql'].toString().contains('user_version')) {
          return [
            {'user_version': 3}
          ];
        }
        return [];
      }
      if (call.method == 'insert') return 1;
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(python, null);
    messenger.setMockMethodCallHandler(db, null);
  });
  test(
      'fresh picks finish a pull before the lower catalog and preserve previous shelves',
      () async {
    final pending = Completer<String>();
    var homes = 0;
    String remote(String title) => jsonEncode([
          {
            'title': title,
            'tracks': [
              for (var n = 0; n < 4; n++) song('remote-$n'),
            ]
          }
        ]);
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_home') {
        return ++homes == 1 ? remote('Before') : pending.future;
      }
      if (call.method == 'search' && call.arguments['filter'] == 'songs') {
        return jsonEncode([for (var i = 0; i < 12; i++) song('test-slate-$i')]);
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    final home = HomeBloc();
    try {
      final first = Completer<void>();
      home.add(HomeLoadRequested(forceRefresh: true, completer: first));
      await first.future.timeout(const Duration(seconds: 2));
      final done = Completer<void>();
      home.add(HomeLoadRequested(forceRefresh: true, completer: done));
      await done.future.timeout(const Duration(seconds: 2));
      final foreground = home.state as HomeLoaded;
      expect(foreground.sections.first['layout'], 'quick_picks');
      expect(foreground.sections.last['title'], 'Before');
      expect(foreground.isRefreshing, isFalse);
      expect(pending.isCompleted, isFalse);
      final finished = home.stream.firstWhere(
          (s) => s is HomeLoaded && s.sections.last['title'] == 'After');
      pending.complete(remote('After'));
      final after =
          await finished.timeout(const Duration(seconds: 2)) as HomeLoaded;
      expect(
          after.sections.first['tracks'], foreground.sections.first['tracks']);
    } finally {
      if (!pending.isCompleted) pending.complete('[]');
      await home.close();
    }
  });
}
