import 'dart:async';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/main.dart';
import 'package:ember_flutter/services/recommendations/online_ranker.dart';
import 'package:ember_flutter/screens/home/pick_exposure.dart';
import 'package:ember_flutter/widgets/mini_player.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/screens/home/home_screen.dart';
import 'package:ember_flutter/screens/home/home_shelf.dart';
import 'package:ember_flutter/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

class TestAudio extends Fake implements AudioBloc {
  final queues = <AudioPlayQueue>[];
  @override
  AudioState get state => const AudioState();
  @override
  Stream<AudioState> get stream => const Stream.empty();
  @override
  void add(AudioEvent event) {
    if (event is AudioPlayQueue) queues.add(event);
  }

  @override
  Future<void> prepareTrack(Map<String, String> track,
      {bool speculative = false}) async {}
}

class _Player extends Fake implements AudioPlayer {
  @override
  int? get currentIndex => 0;
  @override
  AudioSource? get audioSource => null;
  @override
  Stream<Duration> get positionStream =>
      Stream.value(const Duration(seconds: 70));
  @override
  Stream<Duration?> get durationStream =>
      Stream.value(const Duration(seconds: 210));
}

class PlayingAudio extends TestAudio {
  final _player = _Player();
  @override
  AudioPlayer get player => _player;
  @override
  AudioState get state => AudioState(
        queue: songs,
        currentTrack: songs.first,
        dominantColor: const Color(0xff216759),
        playerState: PlayerState(true, ProcessingState.ready),
      );
  final events = <AudioEvent>[];
  @override
  void add(AudioEvent event) => events.add(event);
}

class TestHome extends Fake implements HomeBloc {
  TestHome(this.state);
  final changes = StreamController<HomeState>.broadcast();
  final loads = <HomeLoadRequested>[];
  @override
  HomeState state;
  @override
  Stream<HomeState> get stream => changes.stream;
  @override
  void add(HomeEvent event) {
    if (event is HomeLoadRequested) loads.add(event);
  }
}

final songs = [
  for (final (index, title) in [
    'Summer Glass',
    'Nightfall',
    'After Hours',
    'Midnight Sky',
    'On the Coast',
    'Daylight',
    'Crossroads',
    'Ocean Drive',
    'Pines',
    'Blue Hour',
    'Lost in Motion',
    'First Light'
  ].indexed)
    {
      'videoId': 's$index',
      'title': title,
      'type': 'song',
      'artist': [
        'June Park',
        'The Clovers',
        'Sienna Vale',
        'Palo',
        'River & Co',
        'Laurel'
      ][index % 6],
      'duration': '3:27'
    },
];

final samples = <Map<String, dynamic>>[
  {
    'layout': 'listen_again',
    'title': 'Listen again',
    'tracks': songs.take(4).toList()
  },
  {
    'layout': 'quick_picks',
    'title': 'Quick picks',
    'tracks': songs.skip(4).toList()
  },
  {
    'layout': 'mix_carousel',
    'title': 'Mixed for you',
    'mixes': [
      for (int i = 0; i < 2; i++)
        {
          'title': 'My Mix ${i + 1}',
          'subtitle': 'The Clovers, Sienna Vale, Palo',
          'tracks': songs.skip(4 * i).take(4).toList()
        },
    ]
  },
  {
    'layout': 'artists',
    'title': 'Artists to explore',
    'tracks': [
      for (final t in songs.take(4))
        {
          'title': t['artist']!,
          'videoId': 'art${t['videoId']}',
          'type': 'artist'
        },
    ]
  },
  {
    'layout': 'mood_hero',
    'title': 'Your Focus Mix',
    'subtitle': 'The Clovers, Sienna Vale, Palo',
    'mood': 'Focus',
    'tracks': songs
  },
];

Widget homeApp(TestHome home, PlayingAudio audio,
    {double scale = 1, String? fontFamily}) {
  return MultiBlocProvider(
      providers: [
        BlocProvider(create: (_) => ThemeCubit()),
        BlocProvider(create: (_) => StorageBloc()),
        BlocProvider<HomeBloc>.value(value: home),
        BlocProvider<AudioBloc>.value(value: audio),
      ],
      child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(brightness: Brightness.dark, fontFamily: fontFamily),
          builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
          home: const MainLayout()));
}

void main() {
  testWidgets('only a direct Quick pick carries its own frozen decision',
      (tester) async {
    final audio = TestAudio();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final picks = {
      for (final t in songs.skip(4))
        t['videoId']!:
            Pick('decision', t['videoId']!, 0, 25, .5, List.filled(16, 0)),
    };
    await tester.pumpWidget(BlocProvider<AudioBloc>.value(
      value: audio,
      child: MaterialApp(
          home: Scaffold(
              body: ListView(children: [
        HomeShelf({...samples[1], 'picks': picks})
      ]))),
    ));
    expect(find.byType(PickExposure), findsWidgets);
    await tester.tap(find.byType(IconButton).first);
    expect(audio.queues.single.pick, isNull);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.drag(find.byType(PageView), const Offset(-350, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pines'));
    expect(audio.queues.last.pick, same(picks['s8']));
    expect(audio.queues.last.startIndex, 4);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'solid dock clears content, supports large type and controls playback',
      (tester) async {
    final home = TestHome(HomeLoaded(samples));
    addTearDown(home.changes.close);
    final audio = PlayingAudio();
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(bottom: 24, top: 24);
    addTearDown(tester.view.reset);
    for (final size in const [
      Size(320, 640),
      Size(844, 390),
      Size(768, 1024),
      Size(390, 844)
    ]) {
      tester.view.physicalSize = size;
      await tester
          .pumpWidget(homeApp(home, audio, scale: size.width == 320 ? 2 : 1));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.getSize(find.byType(MiniPlayer)).width, size.width);
      expect(tester.getBottomLeft(find.text('Home')).dy,
          lessThanOrEqualTo(size.height - 24));
      expect(
          tester
              .widget<LinearProgressIndicator>(
                  find.byType(LinearProgressIndicator))
              .value,
          closeTo(1 / 3, 0.001));
      for (final action in ['Add to favorites', 'Pause', 'Next track']) {
        final button = find.ancestor(
            of: find.byTooltip(action), matching: find.byType(IconButton));
        final hitArea = tester.getSize(button);
        expect(hitArea.shortestSide, greaterThanOrEqualTo(48));
      }
    }
    await tester.tap(find.byTooltip('Pause'));
    await tester.tap(find.byTooltip('Next track'));
    expect(audio.events, [isA<AudioPause>(), isA<AudioSeekToNext>()]);
    await tester.fling(
        find.byType(RefreshIndicator), const Offset(0, -1600), 3000);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.byType(HomeShelf).last).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.byType(MiniPlayer)).dy));
  });

  testWidgets(
      'paged quick picks keep queue positions and labeled Android controls',
      (tester) async {
    final audio = TestAudio();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(BlocProvider<AudioBloc>.value(
        value: audio,
        child: MaterialApp(home: Scaffold(body: HomeShelf(samples[1])))));
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tester.drag(find.byType(PageView), const Offset(-350, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pines'));
    expect(audio.queues.single.startIndex, 4);
    expect(audio.queues.single.tracks, songs.skip(4));
  });

  testWidgets('small phone and double text scale support every Home shelf',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final section in samples) {
      await tester.pumpWidget(BlocProvider<AudioBloc>.value(
          value: TestAudio(),
          child: MaterialApp(
              home: MediaQuery(
                  data: const MediaQueryData(
                      size: Size(320, 640), textScaler: TextScaler.linear(2)),
                  child: Scaffold(
                      body: ListView(children: [HomeShelf(section)]))))));
      expect(find.text(section['title']), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('mixed shelves queue only songs and use their filtered index',
      (tester) async {
    final audio = TestAudio();
    await tester.pumpWidget(BlocProvider<AudioBloc>.value(
        value: audio,
        child: MaterialApp(
            home: Scaffold(
                body: HomeShelf({
          'title': 'Weekend',
          'layout': 'carousel',
          'tracks': [
            songs.first,
            {'videoId': 'page', 'title': 'Album', 'type': 'album'},
            songs[1]
          ],
        })))));
    await tester.tap(find.byTooltip('Play all · Weekend'));
    await tester.tap(find.text('Nightfall'));
    expect(audio.queues.first.tracks, [songs.first, songs[1]]);
    expect(audio.queues.last.startIndex, 1);
  });

  testWidgets(
      'mood controls survive loading and errors and can return to For you',
      (tester) async {
    final home = TestHome(const HomeAILoading('Energize'));
    addTearDown(home.changes.close);
    await tester.pumpWidget(MultiBlocProvider(providers: [
      BlocProvider(create: (_) => ThemeCubit()),
      BlocProvider<HomeBloc>.value(value: home),
      BlocProvider<AudioBloc>.value(value: TestAudio()),
    ], child: const MaterialApp(home: Scaffold(body: HomeScreen()))));
    final before = tester.element(find.text('For you'));
    home.changes
        .add(home.state = const HomeError('Unavailable', mood: 'Energize'));
    await tester.pump();
    await tester.pump();
    expect(tester.element(find.text('For you')), same(before));
    await tester.tap(find.text('Retry'));
    expect(home.loads.single.mood, 'Energize');
    home.loads.single.completer?.complete();
    await tester.tap(find.text('For you'));
    expect(home.loads.last.mood, isNull);
    await tester.pump();
  });
}
