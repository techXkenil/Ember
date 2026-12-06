import 'dart:convert';

import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/services/ai_recommendation_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';

class HomeBloc extends Bloc<HomeEvent, HomeState> {
  List<Map<String, dynamic>>? _cachedBaseSections;
  bool _isColdStart = false;
  int _requestGeneration = 0;

  HomeBloc() : super(HomeLoading()) {
    on<HomeLoadRequested>(_onLoadRequested);
  }

  Future<void> _onLoadRequested(
    HomeLoadRequested event,
    Emitter<HomeState> emit,
  ) async {
    final gen = ++_requestGeneration;
    final previousState = state;
    final previousLoaded = previousState is HomeLoaded ? previousState : null;

    // Keep currently rendered content visible while pull-to-refresh runs.
    final isPullToRefreshOnSameTab = event.forceRefresh &&
        previousLoaded != null &&
        previousLoaded.activeMood == event.mood;

    if (!isPullToRefreshOnSameTab) {
      if (event.mood != null) {
        emit(HomeAILoading(event.mood!));
      } else if (previousState is! HomeLoaded || event.forceRefresh) {
        emit(HomeLoading());
      }
    } else if (previousLoaded.refreshError != null) {
      emit(
        HomeLoaded(
          previousLoaded.sections,
          activeMood: previousLoaded.activeMood,
          isColdStart: previousLoaded.isColdStart,
          refreshError: null,
        ),
      );
    }

    try {
      if (event.forceRefresh) {
        await RecommenderService.instance.initializeAffinities();
      }

      if (event.mood != null) {
        // Query AI for the ultimate mood mix
        final aiResult = await AiRecommendationService.getAiMix(
          event.mood!,
          forceRefresh: event.forceRefresh,
        );
        if (gen != _requestGeneration) return;
        final sections = <Map<String, dynamic>>[];

        if (aiResult.songs.isNotEmpty) {
          sections.add({
            "title": "DJ AI: ${event.mood} Mix",
            "subtitle": "\u2728 ${aiResult.reason}",
            "tracks": aiResult.songs.take(16).toList(),
          });
        }

        // Backup plan: fetch standard hits as well
        final result = await PythonService.search("${event.mood} hits", filterType: "songs");
        if (gen != _requestGeneration) return;
        if (result.isSuccess && result.data != null && (result.data as List).isNotEmpty) {
           sections.add({
             "title": "Top ${event.mood} Hits",
             "tracks": (result.data as List).take(16).toList(),
           });
        }

        if (sections.isEmpty) {
          if (isPullToRefreshOnSameTab) {
            emit(
              HomeLoaded(
                previousLoaded.sections,
                activeMood: previousLoaded.activeMood,
                isColdStart: previousLoaded.isColdStart,
                refreshError: "Could not refresh ${event.mood} mix.",
              ),
            );
          } else {
            emit(const HomeError("No tracks found for this mood."));
          }
          return;
        }

        emit(HomeLoaded(sections, activeMood: event.mood));
      } else {
        if (!event.forceRefresh && _cachedBaseSections != null) {
          // Instantly restore base feed if available in memory
          emit(HomeLoaded(_cachedBaseSections!, activeMood: null, isColdStart: _isColdStart));
          return;
        }
        if (event.forceRefresh) {
          _cachedBaseSections = null;
        }

        final recentPlays = await DatabaseService.instance.getPlayHistory();
        final recentIds = recentPlays
            .take(3)
            .map((e) => e['videoId'] ?? '')
            .where((id) => id.isNotEmpty)
            .toList();

        _isColdStart = recentIds.isEmpty;

        final result = await PythonService.getHome(
          forceRefresh: event.forceRefresh,
          recentIds: recentIds,
        );
        if (gen != _requestGeneration) return;

        switch (result) {
          case Success():
            if (result.data.isEmpty) {
              if (isPullToRefreshOnSameTab) {
                emit(
                  HomeLoaded(
                    previousLoaded.sections,
                    activeMood: null,
                    isColdStart: _isColdStart,
                    refreshError: "Home feed returned empty; showing previous tracks.",
                  ),
                );
              } else {
                emit(const HomeError("Home feed is empty."));
              }
            } else {
              final sections = List<Map<String, dynamic>>.from(result.data);
              final recommender = RecommenderService.instance;

              // Replace unauthenticated generic Quick Picks / Listen Again with personalized V2 shelves
              sections.removeWhere((sec) {
                final title = (sec['title'] as String).toLowerCase();
                return title.contains('quick picks') ||
                    title.contains('listen again');
              });

              final Set<String> shownIds = {};

              // 1. Listen Again (proven favorites + completed replays cooled down)
              try {
                final listenAgain = await recommender.getListenAgainTracks(limit: 16);
                if (gen != _requestGeneration) return;
                if (listenAgain.isNotEmpty) {
                  for (final t in listenAgain) {
                    final id = t['videoId'] ?? '';
                    if (id.isNotEmpty) shownIds.add(id);
                  }
                  sections.insert(0, {
                    'title': 'Listen Again',
                    'tracks': listenAgain,
                  });
                }
              } catch (_) {}

              // 2. Quick Picks (multi-seed personalized discovery + diversity re-ranked)
              List<Map<String, String>> recs = [];
              try {
                final List<String> seedIds =
                    recentIds.isNotEmpty ? recentIds : ['default'];
                final String? latestArtist = recentPlays.isNotEmpty
                    ? recentPlays.first['artist']
                    : null;
                recs = await recommender.getRecommendations(
                  seedIds,
                  currentArtist: latestArtist,
                  limit: 20,
                  forHome: true,
                );
                if (gen != _requestGeneration) return;

                final quickPicks = recs
                    .where((t) => !shownIds.contains(t['videoId'] ?? ''))
                    .take(16)
                    .toList();
                final finalPicks =
                    quickPicks.length >= 8 ? quickPicks : recs.take(16).toList();
                if (finalPicks.isNotEmpty) {
                  for (final t in finalPicks) {
                    final id = t['videoId'] ?? '';
                    if (id.isNotEmpty) shownIds.add(id);
                  }
                  sections.insert(0, {
                    'title': 'Quick Picks',
                    'tracks': finalPicks, // 4 pages of 4 items
                  });
                }
              } catch (_) {}

              // 3. Mixed for You (Python taste-cluster Daily Mixes)
              try {
                final mixShelves = await recommender.getDailyMixShelves(maxMixes: 2);
                if (gen != _requestGeneration) return;
                for (final mix in mixShelves) {
                  final rawTracks = (mix['tracks'] as List<Map<String, String>>?) ?? [];
                  final filtered = rawTracks
                      .where((t) => shownIds.add(t['videoId'] ?? ''))
                      .toList();
                  if (filtered.length >= 4) {
                    sections.add({
                      'title': mix['title'],
                      'tracks': filtered,
                    });
                  }
                }
              } catch (_) {}

              // 4. Your Top Artists (true taste profile first, SQLite-cached 7d cards)
              try {
                final List<String> topArtistNames =
                    recommender.getTopArtistNames(limit: 6);
                if (topArtistNames.length < 4 && recs.isNotEmpty) {
                  for (final rec in recs) {
                    for (final name
                        in RecommenderService.splitArtists(rec['artist'])) {
                      if (!topArtistNames.contains(name)) {
                        topArtistNames.add(name);
                      }
                      if (topArtistNames.length >= 6) break;
                    }
                    if (topArtistNames.length >= 6) break;
                  }
                }

                if (topArtistNames.isNotEmpty) {
                  final validArtists = <Map<String, dynamic>>[];
                  final db = DatabaseService.instance;
                  final nowMs = DateTime.now().millisecondsSinceEpoch;
                  final missingNames = <String>[];

                  for (final name in topArtistNames.take(6)) {
                    final cacheKey = 'artist_card_${name.toLowerCase()}';
                    final cachedStr = await db.getCache(cacheKey);
                    bool hit = false;
                    if (cachedStr != null) {
                      try {
                        final decoded =
                            jsonDecode(cachedStr) as Map<String, dynamic>;
                        final ts = (decoded['timestamp'] as int?) ?? 0;
                        // 7-day artist card cache
                        if (nowMs - ts < 604800000 && decoded['data'] is Map) {
                          validArtists.add(Map<String, dynamic>.from(
                              decoded['data'] as Map));
                          hit = true;
                        }
                      } catch (_) {}
                    }
                    if (!hit) missingNames.add(name);
                  }

                  if (missingNames.isNotEmpty) {
                    final artistResults = await Future.wait(
                      missingNames
                          .map((n) => PythonService.search(n, filterType: 'artists')),
                    );
                    if (gen != _requestGeneration) return;
                    for (int i = 0; i < missingNames.length; i++) {
                      final res = artistResults[i];
                      if (res.isSuccess &&
                          res.data is List &&
                          (res.data as List).isNotEmpty) {
                        final artistData = Map<String, dynamic>.from(
                            (res.data as List).first as Map);
                        artistData['type'] = 'artist';
                        validArtists.add(artistData);
                        await db.setCache(
                          'artist_card_${missingNames[i].toLowerCase()}',
                          jsonEncode({'timestamp': nowMs, 'data': artistData}),
                        );
                      }
                    }
                  }

                  if (validArtists.isNotEmpty) {
                    sections.insert(0, {
                      'title': 'Your Top Artists',
                      'type': 'artists',
                      'tracks': validArtists,
                    });
                  }
                }
              } catch (_) {}

              _cachedBaseSections = sections;
              emit(HomeLoaded(sections, activeMood: null, isColdStart: _isColdStart));
            }
          case Failure():
            if (isPullToRefreshOnSameTab) {
              emit(
                HomeLoaded(
                  previousLoaded.sections,
                  activeMood: null,
                  isColdStart: _isColdStart,
                  refreshError: result.message,
                ),
              );
            } else {
              emit(HomeError(result.message));
            }
        }
      }
    } catch (e) {
      if (gen != _requestGeneration) return;
      if (isPullToRefreshOnSameTab) {
        emit(
          HomeLoaded(
            previousLoaded.sections,
            activeMood: previousLoaded.activeMood,
            isColdStart: previousLoaded.isColdStart,
            refreshError: "Refresh failed. Check your connection.",
          ),
        );
      } else {
        emit(HomeError(e.toString()));
      }
    } finally {
      if (event.completer != null && !event.completer!.isCompleted) {
        event.completer!.complete();
      }
    }
  }
}
