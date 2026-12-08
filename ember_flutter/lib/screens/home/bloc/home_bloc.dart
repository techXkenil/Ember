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
  List<Map<String, dynamic>>? _cachedRemoteSections;
  bool _isColdStart = false;
  int _requestGeneration = 0;
  int _lastTasteVersion = -1;
  bool _isSoftRefreshing = false;

  HomeBloc() : super(HomeLoading()) {
    on<HomeLoadRequested>(_onLoadRequested);
    on<HomeSoftRefreshRequested>(_onSoftRefreshRequested);
  }

  Future<void> _onSoftRefreshRequested(
    HomeSoftRefreshRequested event,
    Emitter<HomeState> emit,
  ) async {
    if (_isSoftRefreshing) return;
    final current = state;
    if (current is! HomeLoaded || current.activeMood != null) return;
    final recommender = RecommenderService.instance;
    if (recommender.tasteVersion == _lastTasteVersion) return;

    _isSoftRefreshing = true;
    final gen = _requestGeneration;
    try {
      final baseRemote = _cachedRemoteSections ?? const <Map<String, dynamic>>[];
      final built = await _buildPersonalizedHomeSections(
        remoteSections: baseRemote,
        gen: gen,
      );
      if (gen != _requestGeneration || built == null) return;
      _cachedBaseSections = built;
      _lastTasteVersion = recommender.tasteVersion;
      emit(HomeLoaded(built, activeMood: null, isColdStart: _isColdStart));
    } catch (_) {
      // Non-fatal soft refresh failure keeps existing feed intact
    } finally {
      _isSoftRefreshing = false;
    }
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
      final recommender = RecommenderService.instance;
      if (event.forceRefresh || _lastTasteVersion < 0) {
        await recommender.initializeAffinities();
      }

      if (event.mood != null) {
        final mood = event.mood!;
        final aiResult = await AiRecommendationService.getAiMix(
          mood,
          forceRefresh: event.forceRefresh,
        );
        if (gen != _requestGeneration) return;
        final sections = <Map<String, dynamic>>[];

        if (aiResult.songs.isNotEmpty) {
          sections.add({
            'title': 'Your $mood Mix',
            'eyebrow': 'PERSONALIZED FOR YOU',
            'subtitle': aiResult.reason,
            'layout': 'mood_hero',
            'mood': mood,
            'tracks': aiResult.songs.take(16).toList(),
          });
        }

        if (aiResult.discoverySongs.length >= 4) {
          sections.add({
            'title': 'More $mood picks',
            'eyebrow': 'EXPLORE THE VIBE',
            'layout': 'quick_picks',
            'tracks': aiResult.discoverySongs.take(16).toList(),
          });
        } else {
          final result =
              await PythonService.search('$mood hits', filterType: 'songs');
          if (gen != _requestGeneration) return;
          if (result is Success<List<Map<String, String>>> &&
              result.data.isNotEmpty) {
            final primaryIds = aiResult.songs
                .map((s) => s['videoId'] ?? '')
                .where((id) => id.isNotEmpty)
                .toSet();
            final filtered = recommender.rankAndFilterCandidates(
              sourceLists: [result.data],
              excludeIds: primaryIds,
              limit: 16,
              forHome: true,
            );
            if (filtered.isNotEmpty) {
              sections.add({
                'title': 'Top $mood Hits',
                'eyebrow': 'TRENDING IN $mood',
                'layout': 'quick_picks',
                'tracks': filtered,
              });
            }
          }
        }

        if (sections.isEmpty) {
          if (isPullToRefreshOnSameTab) {
            emit(
              HomeLoaded(
                previousLoaded.sections,
                activeMood: previousLoaded.activeMood,
                isColdStart: previousLoaded.isColdStart,
                refreshError: 'Could not refresh $mood mix.',
              ),
            );
          } else {
            emit(const HomeError('No tracks found for this mood.'));
          }
          return;
        }

        emit(HomeLoaded(sections, activeMood: mood));
      } else {
        if (!event.forceRefresh &&
            _cachedBaseSections != null &&
            recommender.tasteVersion == _lastTasteVersion) {
          emit(
            HomeLoaded(
              _cachedBaseSections!,
              activeMood: null,
              isColdStart: _isColdStart,
            ),
          );
          return;
        }
        if (event.forceRefresh) {
          _cachedBaseSections = null;
          _cachedRemoteSections = null;
        }

        final smartSeeds = await recommender.selectSmartSeeds(maxSeeds: 4);
        final favorites = await DatabaseService.instance.getFavorites();
        _isColdStart = smartSeeds.isEmpty &&
            favorites.isEmpty &&
            recommender.getTopArtistNames(limit: 1).isEmpty;

        final result = await PythonService.getHome(
          forceRefresh: event.forceRefresh,
          recentIds: smartSeeds,
        );
        if (gen != _requestGeneration) return;

        switch (result) {
          case Success():
            final remoteSections = List<Map<String, dynamic>>.from(result.data);
            _cachedRemoteSections = remoteSections;

            final sections = await _buildPersonalizedHomeSections(
              remoteSections: remoteSections,
              gen: gen,
              preselectedSeeds: smartSeeds,
            );
            if (gen != _requestGeneration || sections == null) return;

            if (sections.isEmpty) {
              if (isPullToRefreshOnSameTab) {
                emit(
                  HomeLoaded(
                    previousLoaded.sections,
                    activeMood: null,
                    isColdStart: _isColdStart,
                    refreshError:
                        'Home feed returned empty; showing previous tracks.',
                  ),
                );
              } else {
                emit(const HomeError('Home feed is empty.'));
              }
            } else {
              _cachedBaseSections = sections;
              _lastTasteVersion = recommender.tasteVersion;
              emit(
                HomeLoaded(
                  sections,
                  activeMood: null,
                  isColdStart: _isColdStart,
                ),
              );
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
              // Offline fallback using local personalized shelves if available
              final localSections = await _buildPersonalizedHomeSections(
                remoteSections: const [],
                gen: gen,
                preselectedSeeds: smartSeeds,
              );
              if (gen != _requestGeneration) return;
              if (localSections != null && localSections.isNotEmpty) {
                _cachedBaseSections = localSections;
                _lastTasteVersion = recommender.tasteVersion;
                emit(
                  HomeLoaded(
                    localSections,
                    activeMood: null,
                    isColdStart: _isColdStart,
                  ),
                );
              } else {
                emit(HomeError(result.message));
              }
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
            refreshError: 'Refresh failed. Check your connection.',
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

  Future<List<Map<String, dynamic>>?> _buildPersonalizedHomeSections({
    required List<Map<String, dynamic>> remoteSections,
    required int gen,
    List<String>? preselectedSeeds,
  }) async {
    final recommender = RecommenderService.instance;
    final db = DatabaseService.instance;
    final recentPlays = await db.getPlayHistory();
    final smartSeeds =
        preselectedSeeds ?? await recommender.selectSmartSeeds(maxSeeds: 4);
    if (gen != _requestGeneration) return null;

    final Set<String> shownIds = {};
    final List<Map<String, dynamic>> personalized = [];

    // 1. Listen Again (2-row compact YTMusic grid of favorites + replayed hits)
    try {
      final listenAgain = await recommender.getListenAgainTracks(limit: 16);
      if (gen != _requestGeneration) return null;
      if (listenAgain.isNotEmpty) {
        for (final t in listenAgain) {
          final id = t['videoId'] ?? '';
          if (id.isNotEmpty) shownIds.add(id);
        }
        personalized.add({
          'title': 'Listen again',
          'eyebrow': 'YOUR FAVORITES & REPLAYS',
          'layout': 'listen_again',
          'tracks': listenAgain,
        });
      }
    } catch (_) {}

    // 2. Quick Picks (4-row swipeable radio starter from diverse smart seeds)
    List<Map<String, String>> recs = [];
    try {
      final seedIds = smartSeeds.isNotEmpty ? smartSeeds : ['default'];
      final String? latestArtist =
          recentPlays.isNotEmpty ? recentPlays.first['artist'] : null;
      recs = await recommender.getRecommendations(
        seedIds,
        currentArtist: latestArtist,
        limit: 24,
        forHome: true,
      );
      if (gen != _requestGeneration) return null;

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
        personalized.add({
          'title': 'Quick picks',
          'eyebrow': 'START RADIO FROM A SONG',
          'layout': 'quick_picks',
          'tracks': finalPicks,
        });
      }
    } catch (_) {}

    // 3. Mixed for You (YTMusic-style horizontal Mix cards from taste clusters)
    try {
      final mixShelves = await recommender.getDailyMixShelves(
        excludeIds: shownIds,
        maxMixes: 3,
      );
      if (gen != _requestGeneration) return null;
      if (mixShelves.isNotEmpty) {
        for (final mix in mixShelves) {
          final tracks = (mix['tracks'] as List<Map<String, String>>?) ?? [];
          for (final t in tracks) {
            final id = t['videoId'] ?? '';
            if (id.isNotEmpty) shownIds.add(id);
          }
        }
        personalized.add({
          'title': 'Mixed for you',
          'eyebrow': 'TAILORED PLAYLISTS',
          'layout': 'mix_carousel',
          'mixes': mixShelves,
          'tracks': const <Map<String, String>>[],
        });
      }
    } catch (_) {}

    // 4. Your Top Artists (circular artist cards, SQLite 7d cache)
    try {
      final List<String> topArtistNames = recommender.getTopArtistNames(limit: 6);
      if (topArtistNames.length < 4 && recs.isNotEmpty) {
        for (final rec in recs) {
          for (final name in RecommenderService.splitArtists(rec['artist'])) {
            if (!topArtistNames
                .any((a) => a.toLowerCase() == name.toLowerCase())) {
              topArtistNames.add(name);
            }
            if (topArtistNames.length >= 6) break;
          }
          if (topArtistNames.length >= 6) break;
        }
      }

      if (topArtistNames.isNotEmpty) {
        final validArtists = <Map<String, dynamic>>[];
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final missingNames = <String>[];

        for (final name in topArtistNames.take(6)) {
          final cacheKey = 'artist_card_${name.toLowerCase()}';
          final cachedStr = await db.getCache(cacheKey);
          bool hit = false;
          if (cachedStr != null) {
            try {
              final decoded = jsonDecode(cachedStr) as Map<String, dynamic>;
              final ts = (decoded['timestamp'] as int?) ?? 0;
              if (nowMs - ts < 604800000 && decoded['data'] is Map) {
                validArtists
                    .add(Map<String, dynamic>.from(decoded['data'] as Map));
                hit = true;
              }
            } catch (_) {}
          }
          if (!hit) missingNames.add(name);
        }

        if (missingNames.isNotEmpty) {
          final artistResults = await Future.wait(
            missingNames.map(
              (n) => PythonService.search(n, filterType: 'artists'),
            ),
          );
          if (gen != _requestGeneration) return null;
          for (int i = 0; i < missingNames.length; i++) {
            final res = artistResults[i];
            if (res is Success<List<Map<String, String>>> &&
                res.data.isNotEmpty) {
              final artistData = Map<String, dynamic>.from(res.data.first);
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
          personalized.add({
            'title': 'Your favorite artists',
            'eyebrow': 'BASED ON YOUR LISTENS',
            'layout': 'artists',
            'type': 'artists',
            'tracks': validArtists,
          });
        }
      }
    } catch (_) {}

    // 5. Inspired by <Recent Enjoyed Artist>
    try {
      final inspired = await recommender.getInspiredByShelf(
        excludeIds: shownIds,
        limit: 12,
      );
      if (gen != _requestGeneration) return null;
      if (inspired != null) {
        final tracks = (inspired['tracks'] as List<Map<String, String>>?) ?? [];
        for (final t in tracks) {
          final id = t['videoId'] ?? '';
          if (id.isNotEmpty) shownIds.add(id);
        }
        personalized.add({
          'title': inspired['title'],
          'eyebrow': inspired['subtitle'],
          'layout': 'carousel',
          'tracks': tracks,
        });
      }
    } catch (_) {}

    // 6. Forgotten Favorites
    try {
      final forgotten = await recommender.getForgottenFavoritesTracks(
        excludeIds: shownIds,
        limit: 12,
      );
      if (gen != _requestGeneration) return null;
      if (forgotten.length >= 4) {
        for (final t in forgotten) {
          final id = t['videoId'] ?? '';
          if (id.isNotEmpty) shownIds.add(id);
        }
        personalized.add({
          'title': 'Forgotten favorites',
          'eyebrow': 'REDISCOVER YOUR LIBRARY',
          'layout': 'carousel',
          'tracks': forgotten,
        });
      }
    } catch (_) {}

    // 7. Curated Global / Charts / New Releases from YTMusic (deduped & filtered)
    final suppressed = await db.getSuppressedVideoIds();
    for (final rawSec in remoteSections) {
      final title = (rawSec['title']?.toString() ?? '').trim();
      final lowerTitle = title.toLowerCase();
      if (title.isEmpty ||
          lowerTitle.contains('quick picks') ||
          lowerTitle.contains('listen again') ||
          lowerTitle.contains('inspired by your recent')) {
        continue;
      }

      final rawTracks = (rawSec['tracks'] as List<dynamic>?) ?? const [];
      final cleanedTracks = <Map<String, String>>[];
      for (final item in rawTracks) {
        if (item is! Map) continue;
        final mapped = item.map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
        );
        final vId = mapped['videoId'] ?? '';
        if (vId.isEmpty || suppressed.contains(vId)) continue;
        if (recommender.isArtistMuted(mapped['artist'] ?? '')) continue;
        // Skip tracks already placed in top personalized shelves if it's a song shelf
        final itemType = mapped['type'] ?? 'song';
        if (itemType == 'song' && shownIds.contains(vId)) continue;
        cleanedTracks.add(mapped);
      }

      if (cleanedTracks.length >= 3) {
        personalized.add({
          'title': title,
          'layout': 'carousel',
          'tracks': cleanedTracks,
        });
      }
    }

    return personalized;
  }
}
