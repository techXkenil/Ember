import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/utils/result.dart';

class RecommenderService {
  static final RecommenderService instance = RecommenderService._init();
  RecommenderService._init();

  static final RegExp _topicRegex =
      RegExp(r'\s*-\s*Topic$', caseSensitive: false);
  static final RegExp _splitRegex = RegExp(
    r'\s*(?:,|&|\bfeat\.?|\bft\.?|\bwith\b|\bx\b)\s*',
    caseSensitive: false,
  );
  static final RegExp _bracketedTagRegex = RegExp(
    r'\s*[\(\[][^\)\]]*(?:official|video|audio|lyric|lyrics|visualizer|hd|4k|hq|remaster|remastered|version|explicit|clean|prod\.?|feat\.?|ft\.?)[^\)\]]*[\)\]]',
    caseSensitive: false,
  );
  static final RegExp _trailingTagRegex = RegExp(
    r'\s*[-–|]\s*(?:official\s+(?:music\s+)?video|official\s+audio|lyric\s+video|lyrics|audio|remastered).*$',
    caseSensitive: false,
  );
  static final RegExp _derivativeRegex = RegExp(
    r'\b(?:slowed|reverb|sped\s*up|nightcore|8d\s*audio|karaoke|instrumental|cover|chipmunk|bass\s*boosted|lo-?fi\s*flip|live\s+(?:at|from|session))\b',
    caseSensitive: false,
  );

  static const Set<String> _ignoredArtists = {
    '',
    'unknown',
    'unknown artist',
    'various artists',
  };

  /// Lowercase artist key -> decayed affinity score.
  final Map<String, double> _artistAffinityCache = {};

  /// Lowercase artist key -> preferred display name.
  final Map<String, String> _artistDisplayNames = {};

  /// Lowercase artist -> { lowercase neighbor -> edge weight }.
  Map<String, Map<String, double>> _affinityGraph = {};

  /// Time bucket -> { lowercase artist -> weight }.
  Map<String, Map<String, double>> _timeBucketAffinities = {};

  List<List<String>> _tasteClusters = [];
  Map<String, Map<String, dynamic>> _trackStatsCache = {};
  Set<String> _suppressedIds = {};
  Set<String> _mutedArtists = {};
  Set<String> _favoriteIds = {};
  final Map<String, DateTime> _sessionCooldownArtists = {};
  bool _isInitialized = false;
  int _tasteVersion = 0;

  int get tasteVersion => _tasteVersion;

  Map<String, double> get artistAffinityCache =>
      Map.unmodifiable(_artistAffinityCache);
  List<List<String>> get tasteClusters => List.unmodifiable(_tasteClusters);

  static String normalizeArtist(String? raw) {
    final cleaned = (raw ?? '').replaceAll(_topicRegex, '').trim();
    if (_ignoredArtists.contains(cleaned.toLowerCase())) return '';
    return cleaned;
  }

  static List<String> splitArtists(String? raw) {
    final base = normalizeArtist(raw);
    if (base.isEmpty) return const [];
    final parts = base.split(_splitRegex);
    final seen = <String>{};
    final out = <String>[];
    for (final part in parts) {
      final clean = normalizeArtist(part);
      final lower = clean.toLowerCase();
      if (clean.isNotEmpty && seen.add(lower)) {
        out.add(clean);
      }
    }
    return out.isNotEmpty ? out : [base];
  }

  /// Canonical key for deduplicating different uploads/versions of the same track.
  static String normalizeTrackKey(String? title, String? artist) {
    var t = (title ?? '').toLowerCase();
    t = t.replaceAll(_bracketedTagRegex, '');
    t = t.replaceAll(_trailingTagRegex, '');
    t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
    final primaryArtist =
        splitArtists(artist).firstOrNull?.toLowerCase() ?? '';
    return '$t|$primaryArtist';
  }

  static bool isDerivativeVariant(String? title) {
    if (title == null || title.isEmpty) return false;
    return _derivativeRegex.hasMatch(title);
  }

  void _addArtistScore(String rawDisplay, double delta) {
    final key = rawDisplay.toLowerCase();
    if (key.isEmpty) return;
    _artistDisplayNames.putIfAbsent(key, () => rawDisplay);
    final updated = (_artistAffinityCache[key] ?? 0.0) + delta;
    if (updated > 0) {
      _artistAffinityCache[key] = updated;
    } else {
      _artistAffinityCache.remove(key);
    }
  }

  void bumpTasteVersion() {
    _tasteVersion++;
  }

  /// Rebuild local artist affinities, engagement stats, and taste graph.
  Future<void> initializeAffinities() async {
    final db = DatabaseService.instance;
    _artistAffinityCache.clear();
    _artistDisplayNames.clear();

    final now = DateTime.now().millisecondsSinceEpoch;

    // 1. Load persisted cold-start onboarding picks (with strong baseline boost)
    try {
      final onboardingRaw = await db.getCache('onboarding_artists');
      if (onboardingRaw != null && onboardingRaw.isNotEmpty) {
        final decoded = jsonDecode(onboardingRaw);
        if (decoded is List) {
          for (final item in decoded) {
            final name = item is Map
                ? (item['title'] ?? item['artist'])?.toString()
                : item?.toString();
            for (final artist in splitArtists(name)) {
              _addArtistScore(artist, 7.0);
            }
          }
        }
      }
    } catch (_) {}

    // 2. Load granular implicit play telemetry; fall back to legacy play_history timestamps
    final events = await db.getPlayEvents(limit: 500);
    final history = await db.getPlayHistory();

    if (events.isNotEmpty) {
      for (final ev in events) {
        final skipped = (ev['skippedEarly'] as int? ?? 0) == 1;
        final ts = (ev['startedAt'] as int?) ?? now;
        final daysOld = math.max(0.0, (now - ts) / 86400000.0);
        final decay = math.exp(-daysOld / 21.0);
        final ratio = ((ev['completionRatio'] as num?)?.toDouble() ?? 1.0)
            .clamp(0.2, 1.5);
        final delta = skipped ? (-0.75 * decay) : (decay * (0.5 + ratio));
        final artistRaw = ev['artistNormalized']?.toString();
        for (final artist in splitArtists(artistRaw)) {
          _addArtistScore(artist, delta);
        }
      }
    } else {
      for (final track in history) {
        final tsStr = track['timestamp'];
        final ts = (tsStr != null) ? (int.tryParse(tsStr) ?? now) : now;
        final daysOld = math.max(0.0, (now - ts) / 86400000.0);
        final decay = math.exp(-daysOld / 21.0);
        for (final artist in splitArtists(track['artist'])) {
          _addArtistScore(artist, decay);
        }
      }
    }

    // 3. Favorites & Playlists
    final favorites = await db.getFavorites();
    _favoriteIds = favorites
        .map((t) => t['videoId'] ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();
    for (final track in favorites) {
      for (final artist in splitArtists(track['artist'])) {
        _addArtistScore(artist, 4.5);
      }
    }

    final playlists = await db.getAllPlaylists();
    for (final pList in playlists.values) {
      for (final track in pList) {
        for (final artist in splitArtists(track['artist'])) {
          _addArtistScore(artist, 2.5);
        }
      }
    }

    // 4. Stats & explicit suppression sets
    _trackStatsCache = await db.getTrackStatsMap();
    _suppressedIds = await db.getSuppressedVideoIds();
    _mutedArtists = await db.getMutedArtists();

    _isInitialized = true;

    // 5. Build multi-dimensional taste profile in Python background thread
    final profileSource = events.isNotEmpty
        ? events
        : history
            .map((t) => <String, dynamic>{
                  'videoId': t['videoId'] ?? '',
                  'artist': t['artist'] ?? '',
                  'timestamp': t['timestamp'] ?? now.toString(),
                  'completionRatio': 1.0,
                })
            .toList();
    _buildTasteProfileInBackground(profileSource);
  }

  Future<void> _buildTasteProfileInBackground(
    List<Map<String, dynamic>> events,
  ) async {
    if (events.isEmpty) return;
    try {
      final res = await PythonService.analyzeTasteProfile(jsonEncode(events));
      if (res is Success<Map<String, dynamic>>) {
        final data = res.data;

        final rawGraph = data['artist_graph'];
        if (rawGraph is Map) {
          final parsedGraph = <String, Map<String, double>>{};
          rawGraph.forEach((k, v) {
            if (v is Map) {
              final kLower = k.toString().toLowerCase();
              _artistDisplayNames.putIfAbsent(kLower, () => k.toString());
              final edges = <String, double>{};
              v.forEach((k2, v2) {
                if (v2 is num) {
                  final k2Lower = k2.toString().toLowerCase();
                  _artistDisplayNames.putIfAbsent(
                      k2Lower, () => k2.toString());
                  edges[k2Lower] = v2.toDouble();
                }
              });
              parsedGraph[kLower] = edges;
            }
          });
          _affinityGraph = parsedGraph;
        }

        final rawBuckets = data['time_buckets'];
        if (rawBuckets is Map) {
          final parsedBuckets = <String, Map<String, double>>{};
          rawBuckets.forEach((bucket, scores) {
            if (scores is Map) {
              final map = <String, double>{};
              scores.forEach((a, s) {
                if (s is num) {
                  final aLower = a.toString().toLowerCase();
                  _artistDisplayNames.putIfAbsent(aLower, () => a.toString());
                  map[aLower] = s.toDouble();
                }
              });
              parsedBuckets[bucket.toString()] = map;
            }
          });
          _timeBucketAffinities = parsedBuckets;
        }

        final rawClusters = data['clusters'];
        if (rawClusters is List) {
          _tasteClusters = rawClusters
              .whereType<List>()
              .map((c) => c.map((e) => e.toString()).toList())
              .where((c) => c.isNotEmpty)
              .toList();
        }
      }
    } catch (e) {
      debugPrint("Taste profile build silently failed: $e");
    }
  }

  Future<void> saveColdStartArtists(List<Map<String, String>> artists) async {
    final saved = <Map<String, String>>[];
    for (final artist in artists) {
      final name = artist['title'] ?? artist['artist'] ?? '';
      final normList = splitArtists(name);
      if (normList.isEmpty) continue;
      saved.add({'title': normList.first});
      for (final a in normList) {
        _addArtistScore(a, 8.0);
      }
    }
    if (saved.isNotEmpty) {
      await DatabaseService.instance.setCache(
        'onboarding_artists',
        jsonEncode(saved),
      );
      _tasteVersion++;
    }
  }

  Future<void> onTrackFavorited(
    Map<String, String> track,
    bool isFavorited,
  ) async {
    final id = track['videoId'] ?? '';
    if (id.isNotEmpty) {
      if (isFavorited) {
        _favoriteIds.add(id);
        _suppressedIds.remove(id);
        await DatabaseService.instance.setTrackFeedback(track, 'like');
      } else {
        _favoriteIds.remove(id);
        await DatabaseService.instance.setTrackFeedback(track, 'clear');
      }
    }
    for (final artist in splitArtists(track['artist'])) {
      _addArtistScore(artist, isFavorited ? 4.5 : -2.5);
    }
    _tasteVersion++;
  }

  /// Called by AudioBloc when a track finishes, loops, or is skipped.
  /// Returns `true` if the track was skipped early (<20s / <25%) for live queue steering.
  Future<bool> recordPlaybackTelemetry({
    required Map<String, String> track,
    required int playedMs,
    required int durationMs,
    String source = 'queue',
  }) async {
    if (playedMs < 1500) return false;
    await DatabaseService.instance.recordPlayEvent(
      track: track,
      playedMs: playedMs,
      durationMs: durationMs,
      source: source,
    );

    if (playedMs >= 5000 ||
        (durationMs > 0 && playedMs / durationMs >= 0.20)) {
      await DatabaseService.instance.addPlayHistory(track);
    }

    final ratio = durationMs > 0 ? (playedMs / durationMs) : 1.0;
    final skippedEarly = playedMs < 20000 && ratio < 0.25;

    for (final artist in splitArtists(track['artist'])) {
      if (skippedEarly) {
        _sessionCooldownArtists[artist.toLowerCase()] = DateTime.now();
        _addArtistScore(artist, -0.75);
      } else {
        _addArtistScore(artist, 0.5 + ratio.clamp(0.2, 1.5));
      }
    }

    _trackStatsCache = await DatabaseService.instance.getTrackStatsMap();
    if (!skippedEarly && playedMs >= 20000) {
      _tasteVersion++;
    }
    return skippedEarly;
  }

  Future<void> markNotInterested(Map<String, String> track) async {
    await DatabaseService.instance.setTrackFeedback(track, 'not_interested');
    final id = track['videoId'];
    if (id != null && id.isNotEmpty) {
      _suppressedIds.add(id);
    }
    for (final artist in splitArtists(track['artist'])) {
      _sessionCooldownArtists[artist.toLowerCase()] = DateTime.now();
      _addArtistScore(artist, -2.0);
    }
    _tasteVersion++;
  }

  Future<void> muteArtist(String rawArtist, {bool muted = true}) async {
    final primary = splitArtists(rawArtist).firstOrNull ?? normalizeArtist(rawArtist);
    if (primary.isEmpty) return;
    await DatabaseService.instance.setArtistMuted(primary, muted);
    final key = primary.toLowerCase();
    if (muted) {
      _mutedArtists.add(key);
      _artistAffinityCache.remove(key);
    } else {
      _mutedArtists.remove(key);
    }
    _tasteVersion++;
  }

  bool isArtistMuted(String rawArtist) {
    final primary = splitArtists(rawArtist).firstOrNull?.toLowerCase() ?? '';
    return primary.isNotEmpty && _mutedArtists.contains(primary);
  }

  List<MapEntry<String, double>> getTopArtistAffinityEntries({int limit = 5}) {
    final entries = _artistAffinityCache.entries
        .where((e) => e.value > 0 && !_mutedArtists.contains(e.key))
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries
        .take(limit)
        .map((e) => MapEntry(_artistDisplayNames[e.key] ?? e.key, e.value))
        .toList();
  }

  Future<void> resetAllTasteData() async {
    await DatabaseService.instance.clearAllPlaybackData();
    _artistAffinityCache.clear();
    _artistDisplayNames.clear();
    _affinityGraph = {};
    _timeBucketAffinities = {};
    _tasteClusters = [];
    _trackStatsCache = {};
    _sessionCooldownArtists.clear();
    _tasteVersion++;
  }

  List<String> getTopArtistNames({int limit = 6}) {
    final entries = _artistAffinityCache.entries
        .where((e) => e.value > 0 && !_mutedArtists.contains(e.key))
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries
        .take(limit)
        .map((e) => _artistDisplayNames[e.key] ?? e.key)
        .toList();
  }

  /// Picks up to [maxSeeds] artist-diverse seed videoIds balancing recent enjoyed
  /// listens, top replayed tracks, favorites, and time-of-day preferences.
  Future<List<String>> selectSmartSeeds({int maxSeeds = 4}) async {
    if (!_isInitialized) await initializeAffinities();
    final db = DatabaseService.instance;
    final history = await db.getPlayHistory();
    final favorites = await db.getFavorites();
    final statsMap = _trackStatsCache.isNotEmpty
        ? _trackStatsCache
        : await db.getTrackStatsMap();

    final List<String> seeds = [];
    final Set<String> usedIds = {};
    final Set<String> usedArtists = {};

    bool tryAdd(Map<String, String> track, {bool allowEarlySkipped = false}) {
      final id = track['videoId'] ?? '';
      if (id.isEmpty ||
          usedIds.contains(id) ||
          _suppressedIds.contains(id)) {
        return false;
      }
      final primaryArtist =
          splitArtists(track['artist']).firstOrNull?.toLowerCase() ?? '';
      if (primaryArtist.isNotEmpty && _mutedArtists.contains(primaryArtist)) {
        return false;
      }
      if (!allowEarlySkipped) {
        final st = statsMap[id];
        if (st != null) {
          final completes = (st['completeCount'] as int?) ?? 0;
          final skips = (st['earlySkipCount'] as int?) ?? 0;
          if (skips > completes) return false;
        }
      }
      if (primaryArtist.isNotEmpty && usedArtists.contains(primaryArtist)) {
        return false;
      }
      usedIds.add(id);
      if (primaryArtist.isNotEmpty) usedArtists.add(primaryArtist);
      seeds.add(id);
      return true;
    }

    // 1. Most recent enjoyed track (not early-skipped)
    for (final t in history.take(12)) {
      if (tryAdd(t)) break;
    }

    // 2. Highest-affinity replayed track from track_stats
    final rankedStats = statsMap.entries.toList()
      ..sort((a, b) {
        final sA = (a.value['affinityScore'] as num?)?.toDouble() ?? 0.0;
        final sB = (b.value['affinityScore'] as num?)?.toDouble() ?? 0.0;
        return sB.compareTo(sA);
      });
    for (final entry in rankedStats.take(15)) {
      if (seeds.length >= maxSeeds) break;
      try {
        final track = Map<String, String>.from(
          jsonDecode(entry.value['trackData'] as String) as Map,
        );
        if (tryAdd(track)) break;
      } catch (_) {}
    }

    // 3. A favorite track (long-term taste anchor from a distinct artist)
    if (favorites.isNotEmpty && seeds.length < maxSeeds) {
      final favPool = List<Map<String, String>>.from(favorites);
      // Slight daily rotation so Home Quick Picks stays fresh day-to-day
      final daySeed = DateTime.now().day;
      if (favPool.length > 1) {
        final startOffset = daySeed % favPool.length;
        for (int i = 0; i < favPool.length; i++) {
          final t = favPool[(startOffset + i) % favPool.length];
          if (tryAdd(t)) break;
        }
      } else {
        tryAdd(favPool.first);
      }
    }

    // 4. Time-of-day bucket match from history/favorites
    if (seeds.length < maxSeeds) {
      final bucket = DatabaseService.currentTimeBucket();
      final bucketWeights = _timeBucketAffinities[bucket] ?? const {};
      if (bucketWeights.isNotEmpty) {
        for (final t in [...favorites, ...history]) {
          final artists = splitArtists(t['artist']);
          if (artists.any((a) => (bucketWeights[a.toLowerCase()] ?? 0) > 0)) {
            if (tryAdd(t)) break;
          }
        }
      }
    }

    // 5. Fill remaining slot from recent history if needed
    if (seeds.isEmpty) {
      for (final t in history) {
        if (tryAdd(t, allowEarlySkipped: true)) {
          if (seeds.length >= maxSeeds) break;
        }
      }
    }

    return seeds;
  }

  /// YouTube Music-style multi-stage hybrid recommendation pipeline.
  Future<List<Map<String, String>>> getRecommendations(
    List<String> seedIds, {
    String? currentArtist,
    Set<String>? excludeIds,
    int limit = 30,
    bool includeRelatedGraph = true,
    bool forHome = false,
  }) async {
    if (!_isInitialized) await initializeAffinities();

    final db = DatabaseService.instance;
    final playHistory = await db.getPlayHistory();
    _suppressedIds = await db.getSuppressedVideoIds();
    _mutedArtists = await db.getMutedArtists();

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cooldownMs = forHome ? (45 * 60 * 1000) : (2 * 60 * 60 * 1000);
    final recentCooldownIds = <String>{};
    final historyIds = <String>{};
    for (int i = 0; i < playHistory.length; i++) {
      final t = playHistory[i];
      final vId = t['videoId'];
      if (vId == null || vId.isEmpty) continue;
      historyIds.add(vId);
      final ts = int.tryParse(t['timestamp'] ?? '') ?? 0;
      if (i < (forHome ? 4 : 10) || (ts > 0 && (nowMs - ts) < cooldownMs)) {
        recentCooldownIds.add(vId);
      }
    }

    final hardExcluded = <String>{
      ...?excludeIds,
      ..._suppressedIds,
      if (!forHome) ...recentCooldownIds,
    };

    // Stage 1: Multi-source Candidate Generation (each seed keeps its own ranked list)
    final List<List<Map<String, String>>> sourceLists = [];
    final cleanSeeds =
        seedIds.where((s) => s.isNotEmpty && s != 'default').toList();

    try {
      if (cleanSeeds.isEmpty) {
        final topArtists = getTopArtistNames(limit: 4);
        final fallbackFutures = <Future<Result<List<Map<String, String>>>>>[];
        if (topArtists.isNotEmpty) {
          for (final a in topArtists.take(3)) {
            fallbackFutures.add(PythonService.search(a, filterType: "songs"));
          }
          fallbackFutures.add(PythonService.moodMix('Energize', limit: 18));
        } else {
          fallbackFutures.addAll([
            PythonService.moodMix('Energize', limit: 16),
            PythonService.moodMix('Chill', limit: 16),
            PythonService.search("top hits songs", filterType: "songs"),
          ]);
        }
        final results = await Future.wait(fallbackFutures);
        for (final res in results) {
          if (res is Success<List<Map<String, String>>> &&
              res.data.isNotEmpty) {
            sourceLists.add(res.data);
          }
        }
      } else {
        final futures = <Future<Result<List<Map<String, String>>>>>[
          ...cleanSeeds.take(3).map((id) => PythonService.similar(id)),
          if (includeRelatedGraph)
            PythonService.relatedTracks(cleanSeeds.first, limit: 24),
        ];

        // On Home, also anchor with 1-2 top artists so favorite artists never get drowned out
        if (forHome) {
          final topArtists = getTopArtistNames(limit: 2);
          for (final a in topArtists) {
            futures.add(PythonService.search(a, filterType: "songs"));
          }
        }

        final results = await Future.wait(futures);
        for (final res in results) {
          if (res is Success<List<Map<String, String>>> &&
              res.data.isNotEmpty) {
            sourceLists.add(res.data);
          }
        }
      }
    } catch (e) {
      debugPrint("Candidate retrieval failed: $e");
    }

    // Offline fallback if network candidate generation returned empty
    if (sourceLists.isEmpty) {
      final downloads = await db.getAllDownloads();
      final offlineTracks = downloads
          .map((d) => Map<String, String>.from(d['trackData'] as Map))
          .toList();
      final favorites = await db.getFavorites();
      if (offlineTracks.isNotEmpty || favorites.isNotEmpty) {
        sourceLists.add([...offlineTracks, ...favorites]);
      }
    }

    return rankAndFilterCandidates(
      sourceLists: sourceLists,
      excludeIds: {...hardExcluded, ...cleanSeeds},
      recentCooldownIds: recentCooldownIds,
      historyIds: historyIds,
      currentArtist: currentArtist,
      limit: limit,
      forHome: forHome,
    );
  }

  /// Shared Stage 2 + Stage 3 scorer, deduplicator, and artist-diversity re-ranker.
  List<Map<String, String>> rankAndFilterCandidates({
    required List<List<Map<String, String>>> sourceLists,
    Set<String> excludeIds = const {},
    Set<String> recentCooldownIds = const {},
    Set<String> historyIds = const {},
    String? currentArtist,
    String? seedTitle,
    int limit = 30,
    bool forHome = false,
  }) {
    final Map<String, Map<String, String>> candidateById = {};
    final Map<String, double> baseScores = {};
    final Map<String, int> appearances = {};
    final String bucket = DatabaseService.currentTimeBucket();
    final Map<String, double> bucketWeights =
        _timeBucketAffinities[bucket] ?? const {};
    final List<String> currentArtistsLower =
        splitArtists(currentArtist).map((a) => a.toLowerCase()).toList();
    final DateTime sessionCutoff =
        DateTime.now().subtract(const Duration(minutes: 25));
    final bool seedIsDerivative = isDerivativeVariant(seedTitle);

    for (int sIdx = 0; sIdx < sourceLists.length; sIdx++) {
      final list = sourceLists[sIdx];
      final double seedWeight = sIdx == 0 ? 1.15 : (sIdx == 1 ? 1.0 : 0.9);
      for (int rank = 0; rank < list.length; rank++) {
        final track = list[rank];
        final videoId = track['videoId'];
        if (videoId == null ||
            videoId.isEmpty ||
            excludeIds.contains(videoId) ||
            _suppressedIds.contains(videoId)) {
          continue;
        }
        final trackArtists = splitArtists(track['artist']);
        if (trackArtists.isNotEmpty &&
            trackArtists.every((a) => _mutedArtists.contains(a.toLowerCase()))) {
          continue;
        }

        candidateById.putIfAbsent(videoId, () => track);
        appearances[videoId] = (appearances[videoId] ?? 0) + 1;
        final rankScore = seedWeight * (70.0 / (rank + 3.0));
        baseScores[videoId] = (baseScores[videoId] ?? 0.0) + rankScore;
      }
    }

    if (candidateById.isEmpty) return [];

    final Map<String, double> finalScores = {};
    candidateById.forEach((videoId, track) {
      double score = baseScores[videoId] ?? 0.0;
      final count = appearances[videoId] ?? 1;
      if (count > 1) {
        score += 20.0 * (count - 1); // Multi-seed consensus
      }

      final trackArtists = splitArtists(track['artist']);
      double maxAffinityBonus = 0.0;
      double maxGraphBonus = 0.0;
      double maxTimeBonus = 0.0;
      bool isDiscoveryArtist = true;
      bool recentlySkippedArtist = false;

      for (final artist in trackArtists) {
        final artistKey = artist.toLowerCase();
        final rawAff = _artistAffinityCache[artistKey] ?? 0.0;
        if (rawAff > 0) {
          isDiscoveryArtist = false;
          final bonus = math.log(1.0 + rawAff) * 8.5;
          if (bonus > maxAffinityBonus) maxAffinityBonus = bonus;
        }

        final tWeight = bucketWeights[artistKey] ?? 0.0;
        if (tWeight > 0) {
          final bonus = math.log(1.0 + tWeight) * 5.5;
          if (bonus > maxTimeBonus) maxTimeBonus = bonus;
        }

        for (final currA in currentArtistsLower) {
          final edge = _affinityGraph[currA]?[artistKey] ?? 0.0;
          if (edge > 0) {
            final bonus = edge * 0.28;
            if (bonus > maxGraphBonus) maxGraphBonus = bonus;
          }
        }

        final skipAt = _sessionCooldownArtists[artistKey];
        if (skipAt != null && skipAt.isAfter(sessionCutoff)) {
          recentlySkippedArtist = true;
        }
      }

      score += maxAffinityBonus + maxGraphBonus + maxTimeBonus;
      if (isDiscoveryArtist) {
        score += 5.0; // Exploration nudge for fresh artists
      }
      if (forHome && !historyIds.contains(videoId)) {
        score += 7.0; // Keep Home Quick Picks skewed toward fresh discovery
      }
      if (_favoriteIds.contains(videoId)) {
        score += forHome ? 2.0 : 6.0;
      }
      if (recentlySkippedArtist) {
        score -= 26.0;
      }
      if (!seedIsDerivative && isDerivativeVariant(track['title'])) {
        score -= 18.0; // Prefer official studio versions over slowed/live/cover spam
      }

      // Per-track implicit telemetry adjustment
      final stats = _trackStatsCache[videoId];
      if (stats != null) {
        final completes = (stats['completeCount'] as int?) ?? 0;
        final skips = (stats['earlySkipCount'] as int?) ?? 0;
        score += math.min(14.0, completes * 3.5);
        score -= skips * 45.0;
      }

      if (forHome && recentCooldownIds.contains(videoId)) {
        score -= 42.0;
      }

      finalScores[videoId] = score;
    });

    final sorted = candidateById.values.toList()
      ..sort((a, b) => (finalScores[b['videoId']] ?? 0.0)
          .compareTo(finalScores[a['videoId']] ?? 0.0));

    // Deduplicate identical songs uploaded under different videoIds
    final Set<String> seenTrackKeys = {};
    final List<Map<String, String>> deduped = [];
    for (final track in sorted) {
      final key = normalizeTrackKey(track['title'], track['artist']);
      if (key != '|' && !seenTrackKeys.add(key)) {
        continue;
      }
      deduped.add(track);
    }

    // Stage 3: MMR-style Artist Diversity Re-Ranker
    final int maxPerArtist = forHome ? 2 : 3;
    final List<Map<String, String>> diversified = [];
    final Map<String, int> artistCounts = {};
    final List<String> recentArtistsWindow = [];
    final List<Map<String, String>> deferred = [];

    for (final track in deduped) {
      final primaryArtist =
          splitArtists(track['artist']).firstOrNull?.toLowerCase() ??
              (track['artist'] ?? '').toLowerCase();
      final totalForArtist = artistCounts[primaryArtist] ?? 0;
      final inRecentWindow = recentArtistsWindow.contains(primaryArtist);

      if (primaryArtist.isNotEmpty &&
          (inRecentWindow || totalForArtist >= maxPerArtist)) {
        deferred.add(track);
        continue;
      }

      diversified.add(track);
      if (primaryArtist.isNotEmpty) {
        artistCounts[primaryArtist] = totalForArtist + 1;
        recentArtistsWindow.add(primaryArtist);
        if (recentArtistsWindow.length > 3) {
          recentArtistsWindow.removeAt(0);
        }
      }
      if (diversified.length >= limit) break;
    }

    for (final track in deferred) {
      if (diversified.length >= limit) break;
      final primaryArtist =
          splitArtists(track['artist']).firstOrNull?.toLowerCase() ?? '';
      if (primaryArtist.isNotEmpty &&
          (artistCounts[primaryArtist] ?? 0) >= maxPerArtist + 1) {
        continue;
      }
      diversified.add(track);
      if (primaryArtist.isNotEmpty) {
        artistCounts[primaryArtist] = (artistCounts[primaryArtist] ?? 0) + 1;
      }
    }

    return diversified.take(limit).toList();
  }

  /// Proven favorites + high-completion tracks cooled down since last listen, diversified.
  Future<List<Map<String, String>>> getListenAgainTracks({
    int limit = 16,
  }) async {
    if (!_isInitialized) await initializeAffinities();
    final db = DatabaseService.instance;
    final favorites = await db.getFavorites();
    final history = await db.getPlayHistory();
    final statsMap = await db.getTrackStatsMap();

    final Map<String, Map<String, String>> pool = {};
    final Map<String, double> scores = {};
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    for (final fav in favorites) {
      final id = fav['videoId'];
      if (id == null || id.isEmpty || _suppressedIds.contains(id)) continue;
      if (isArtistMuted(fav['artist'] ?? '')) continue;
      pool[id] = fav;
      scores[id] = (scores[id] ?? 0.0) + 12.0;
    }

    statsMap.forEach((id, row) {
      if (_suppressedIds.contains(id)) return;
      final completes = (row['completeCount'] as int?) ?? 0;
      final plays = (row['playCount'] as int?) ?? 0;
      final skips = (row['earlySkipCount'] as int?) ?? 0;
      if (completes == 0 && plays < 2) return;
      if (skips > completes + 1) return;
      try {
        final track =
            Map<String, String>.from(jsonDecode(row['trackData'] as String));
        if (isArtistMuted(track['artist'] ?? '')) return;
        pool.putIfAbsent(id, () => track);
        final lastAt = (row['lastPlayedAt'] as int?) ?? 0;
        final hoursSince = (nowMs - lastAt) / 3600000.0;
        final cooldownBoost =
            hoursSince > 24 ? 6.0 : (hoursSince < 2 ? -10.0 : 1.0);
        scores[id] = (scores[id] ?? 0.0) +
            (completes * 4.0) +
            plays +
            cooldownBoost -
            (skips * 5.0);
      } catch (_) {}
    });

    if (pool.isEmpty) {
      for (final track in history.take(limit)) {
        final id = track['videoId'];
        if (id != null &&
            id.isNotEmpty &&
            !_suppressedIds.contains(id) &&
            !isArtistMuted(track['artist'] ?? '')) {
          pool[id] = track;
          scores[id] = 1.0;
        }
      }
    }

    final ranked = pool.values.toList()
      ..sort((a, b) =>
          (scores[b['videoId']] ?? 0.0).compareTo(scores[a['videoId']] ?? 0.0));

    // Diversify so Listen Again isn't flooded by a single artist
    final out = <Map<String, String>>[];
    final artistCounts = <String, int>{};
    final deferred = <Map<String, String>>[];
    final seenKeys = <String>{};

    for (final track in ranked) {
      final key = normalizeTrackKey(track['title'], track['artist']);
      if (key != '|' && !seenKeys.add(key)) continue;
      final primary =
          splitArtists(track['artist']).firstOrNull?.toLowerCase() ?? '';
      final count = artistCounts[primary] ?? 0;
      if (primary.isNotEmpty && count >= 2) {
        deferred.add(track);
        continue;
      }
      out.add(track);
      if (primary.isNotEmpty) artistCounts[primary] = count + 1;
      if (out.length >= limit) break;
    }
    for (final track in deferred) {
      if (out.length >= limit) break;
      out.add(track);
    }
    return out;
  }

  /// Favorites & loved tracks that haven't been played recently (YouTube Music "Forgotten favorites").
  Future<List<Map<String, String>>> getForgottenFavoritesTracks({
    Set<String>? excludeIds,
    int limit = 12,
  }) async {
    if (!_isInitialized) await initializeAffinities();
    final db = DatabaseService.instance;
    final favorites = await db.getFavorites();
    final statsMap = _trackStatsCache.isNotEmpty
        ? _trackStatsCache
        : await db.getTrackStatsMap();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final threeDaysMs = 3 * 24 * 60 * 60 * 1000;

    final Map<String, Map<String, String>> candidates = {};
    final Map<String, double> scores = {};

    for (final fav in favorites) {
      final id = fav['videoId'] ?? '';
      if (id.isEmpty ||
          _suppressedIds.contains(id) ||
          (excludeIds?.contains(id) ?? false) ||
          isArtistMuted(fav['artist'] ?? '')) {
        continue;
      }
      final st = statsMap[id];
      final lastAt = (st?['lastPlayedAt'] as int?) ?? 0;
      if (lastAt == 0 || (nowMs - lastAt) > threeDaysMs) {
        candidates[id] = fav;
        final daysSince = lastAt == 0 ? 14.0 : (nowMs - lastAt) / 86400000.0;
        scores[id] = 10.0 + math.min(20.0, daysSince);
      }
    }

    statsMap.forEach((id, row) {
      if (_suppressedIds.contains(id) ||
          (excludeIds?.contains(id) ?? false)) {
        return;
      }
      final completes = (row['completeCount'] as int?) ?? 0;
      final lastAt = (row['lastPlayedAt'] as int?) ?? 0;
      if (completes < 1 || lastAt <= 0 || (nowMs - lastAt) <= threeDaysMs) {
        return;
      }
      try {
        final track =
            Map<String, String>.from(jsonDecode(row['trackData'] as String));
        if (isArtistMuted(track['artist'] ?? '')) return;
        candidates.putIfAbsent(id, () => track);
        final daysSince = (nowMs - lastAt) / 86400000.0;
        scores[id] =
            (scores[id] ?? 0.0) + (completes * 3.0) + math.min(20.0, daysSince);
      } catch (_) {}
    });

    if (candidates.length < 4) return [];

    final sorted = candidates.values.toList()
      ..sort((a, b) =>
          (scores[b['videoId']] ?? 0.0).compareTo(scores[a['videoId']] ?? 0.0));
    return sorted.take(limit).toList();
  }

  /// Builds a YouTube Music-style "Similar to [track]" / "Inspired by [artist]" shelf.
  Future<Map<String, dynamic>?> getInspiredByShelf({
    Set<String>? excludeIds,
    int limit = 12,
  }) async {
    if (!_isInitialized) await initializeAffinities();
    final db = DatabaseService.instance;
    final history = await db.getPlayHistory();
    final favorites = await db.getFavorites();

    Map<String, String>? anchor;
    for (final t in [...history.take(8), ...favorites.take(5)]) {
      final id = t['videoId'] ?? '';
      if (id.isEmpty || _suppressedIds.contains(id)) continue;
      final st = _trackStatsCache[id];
      final skips = (st?['earlySkipCount'] as int?) ?? 0;
      final completes = (st?['completeCount'] as int?) ?? 0;
      if (skips > completes) continue;
      if (isArtistMuted(t['artist'] ?? '')) continue;
      anchor = t;
      break;
    }

    if (anchor == null) return null;
    final anchorId = anchor['videoId']!;
    final anchorTitle = anchor['title'] ?? '';
    final anchorArtist =
        splitArtists(anchor['artist']).firstOrNull ?? anchor['artist'] ?? '';

    final recs = await getRecommendations(
      [anchorId],
      currentArtist: anchor['artist'],
      excludeIds: excludeIds,
      limit: limit,
      includeRelatedGraph: true,
      forHome: true,
    );
    if (recs.length < 4) return null;

    return {
      'title': anchorArtist.isNotEmpty
          ? 'Inspired by $anchorArtist'
          : 'Inspired by your listens',
      'subtitle': anchorTitle.isNotEmpty
          ? 'SIMILAR TO ${anchorTitle.toUpperCase()}'
          : 'BASED ON YOUR RECENT PLAYS',
      'tracks': recs,
    };
  }

  /// Builds themed "My Mix" playlists from Python taste clusters or top artists.
  Future<List<Map<String, dynamic>>> getDailyMixShelves({
    Set<String>? excludeIds,
    int maxMixes = 3,
  }) async {
    if (!_isInitialized) await initializeAffinities();

    final db = DatabaseService.instance;
    final history = await db.getPlayHistory();
    final favorites = await db.getFavorites();
    final combinedLocal = <Map<String, String>>[...favorites, ...history];

    // Fall back to top-artist singletons if Python clusters aren't ready yet
    final List<List<String>> clusterSource = _tasteClusters.isNotEmpty
        ? _tasteClusters
        : getTopArtistNames(limit: maxMixes).map((a) => [a]).toList();

    if (clusterSource.isEmpty) return [];

    final shelves = <Map<String, dynamic>>[];
    final Set<String> usedAcrossMixes = {...?excludeIds};

    for (int i = 0; i < math.min(maxMixes, clusterSource.length); i++) {
      final cluster = clusterSource[i];
      if (cluster.isEmpty) continue;
      final clusterLower = cluster.map((a) => a.toLowerCase()).toSet();

      final matchingLocal = combinedLocal
          .where((t) => splitArtists(t['artist'])
              .any((a) => clusterLower.contains(a.toLowerCase())))
          .toList();

      final seedIds = <String>[];
      final seenSeedArtists = <String>{};
      for (final t in matchingLocal) {
        final id = t['videoId'] ?? '';
        final primary =
            splitArtists(t['artist']).firstOrNull?.toLowerCase() ?? '';
        if (id.isNotEmpty &&
            !_suppressedIds.contains(id) &&
            seenSeedArtists.add(primary)) {
          seedIds.add(id);
          if (seedIds.length >= 2) break;
        }
      }

      List<Map<String, String>> recs = [];
      if (seedIds.isNotEmpty) {
        recs = await getRecommendations(
          seedIds,
          currentArtist: cluster.first,
          excludeIds: usedAcrossMixes,
          limit: 12,
          includeRelatedGraph: true,
          forHome: true,
        );
      } else {
        final searchRes =
            await PythonService.search(cluster.first, filterType: 'songs');
        if (searchRes is Success<List<Map<String, String>>>) {
          recs = rankAndFilterCandidates(
            sourceLists: [searchRes.data],
            excludeIds: usedAcrossMixes,
            currentArtist: cluster.first,
            limit: 12,
            forHome: true,
          );
        }
      }

      if (recs.length < 4) continue;
      for (final t in recs) {
        final id = t['videoId'] ?? '';
        if (id.isNotEmpty) usedAcrossMixes.add(id);
      }

      final subtitleArtists = cluster.take(3).join(', ');
      shelves.add({
        'title': 'My Mix ${i + 1}',
        'subtitle': subtitleArtists,
        'type': 'mix',
        'tracks': recs,
      });
    }

    return shelves;
  }
}
