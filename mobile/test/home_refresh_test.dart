import 'dart:async';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/main.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

class _IdleAudio extends Fake implements AudioBloc {
  @override
  AudioState get state => const AudioState();
  @override
  Stream<AudioState> get stream => const Stream.empty();
}

class _Home extends Fake implements HomeBloc {
  final changes = StreamController<HomeState>.broadcast();
  final requests = <HomeLoadRequested>[];
  @override
  HomeLoaded state = const HomeLoaded([
    {'title': 'Popular', 'tracks': []},
  ], isColdStart: true);
  @override
  Stream<HomeState> get stream => changes.stream;

  @override
  void add(HomeEvent event) {
    if (event is! HomeLoadRequested) return;
    requests.add(event);
    changes.add(state =
        HomeLoaded(state.sections, isRefreshing: true, isColdStart: true));
  }

  void finish() {
    changes.add(state = HomeLoaded(state.sections, isColdStart: true));
    requests.last.completer?.complete();
  }
}

void main() {
  testWidgets(
      'Home shows one indicator below the toolbar and keeps the list mounted',
      (tester) async {
    final home = _Home();
    addTearDown(home.changes.close);
    await tester.pumpWidget(MultiBlocProvider(providers: [
      BlocProvider(create: (_) => ThemeCubit()),
      BlocProvider(create: (_) => StorageBloc()),
      BlocProvider<HomeBloc>.value(value: home),
      BlocProvider<AudioBloc>.value(value: _IdleAudio()),
    ], child: const MaterialApp(home: MainLayout())));
    await tester.pumpAndSettle();

    final chip = find.text('Energize');
    final before = tester.element(chip);
    final indicator = find.byType(RefreshProgressIndicator);
    expect(indicator, findsNothing);
    final pull = await tester
        .startGesture(tester.getCenter(find.byType(RefreshIndicator)));
    await pull.moveBy(const Offset(0, 40));
    await pull.moveBy(const Offset(0, 110));
    await tester.pump();
    expect(indicator, findsOneWidget);
    expect(home.requests, isEmpty);
    await pull.moveBy(const Offset(0, 180));
    await pull.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(home.requests.single.forceRefresh, isTrue);
    expect(indicator, findsOneWidget);
    expect(tester.getTopLeft(indicator).dy,
        greaterThan(tester.getBottomLeft(find.byTooltip('Refresh')).dy));
    expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();
    expect(home.requests, hasLength(1));
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.element(chip), same(before));
    home.finish();
    await tester.pumpAndSettle();
    expect(indicator, findsNothing);

    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(home.requests, hasLength(2));
    expect(indicator, findsOneWidget);
    expect(tester.element(chip), same(before));
    home.finish();
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Search').first);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.testTextInput.isVisible, isTrue);
  });
}
