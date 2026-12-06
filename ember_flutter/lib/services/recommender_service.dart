import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/utils/result.dart';

class RecommenderService {
  static final RecommenderService instance = RecommenderService._init();
  RecommenderService._init();

  static final RegExp _topicRegex = RegExp(r'\s*-\s*Topic$', caseSensitive: false);
  static final RegExp _splitRegex = RegExp(
    r'\s*(?:,|&|\bfeat\.?|\bft\.?|\bwith\b|\bx\b)\s*',
    caseSensitive: false,
  );
  static const Set<String> _ignoredArtists = {
    '',
    'unknown',
    'unknown artist',
    'various artists',
  };

  final Map<String, double> _artistAffinityCache = {};
  Map<String, Map<String, double>> _affinityGraph = {};
  Map<String, Map<String, double>> _timeBucketAffinities = {};
  List<List<String>> _tasteClusters = [];
  Map<String, Map<String, dynamic>> _trackStatsCache = {};
  Set<String> _suppressedIds = {};
  Set<String> _mutedArtists = {};
  final Map<String, DateTime> _sessionCooldownArtists = {};
  bool _isInitialized = false;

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

  /// Rebuild local artist affinities, engagement stats, and taste graph.
  Future<void> initializeAffinities() async {
    final db = DatabaseService.instance;
    _artistAffinityCache.clear();

    final now = DateTime.now().millisecondsSinceEpoch;

    // 1. Load persisted cold-start onboarding picks (with gentle baseline boost)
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
              _artistAffinityCache[artist] =
                  (_artistAffinityCache[artist] ?? 0.0) + 6.0;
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
        final delta = skipped ? (-0.6 * decay) : (decay * (0.5 + ratio));
        final artistRaw = ev['artistNormalized']?.toString();
        for (final artist in splitArtists(artistRaw)) {
          final updated = (_artistAffinityCache[artist] ?? 0.0) + delta;
          if (updated > 0) {
            _artistAffinityCache[artist] = updated;
          }
        }
      }
    } else {
      for (final track in history) {
        final tsStr = track['timestamp'];
        final ts =
            (tsStr != null) ? (int.tryParse(tsStr) ?? now) : now;
        final daysOld = math.max(0.0, (now - ts) / 86400000.0);
        final decay = math.exp(-daysOld / 21.0);
        for (final artist in splitArtists(track['artist'])) {
          _artistAffinityCache[artist] =
              (_artistAffinityCache[artist] ?? 0.0) + decay;
        }
      }
    }

    // 3. Favorites & Playlists
    final favorites = await db.getFavorites();
    for (final track in favorites) {
      for (final artist in splitArtists(track['artist'])) {
        _artistAffinityCache[artist] =
            (_artistAffinityCache[artist] ?? 0.0) + 4.0;
      }
    }

    final playlists = await db.getAllPlaylists();
    for (final pList in playlists.values) {
      for (final track in pList) {
        for (final artist in splitArtists(track['artist'])) {
          _artistAffinityCache[artist] =
              (_artistAffinityCache[artist] ?? 0.0) + 2.5;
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
              final edges = <String, double>{};
              v.forEach((k2, v2) {
                if (v2 is num) edges[k2.toString()] = v2.toDouble();
              });
              parsedGraph[k.toString()] = edges;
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
                if (s is num) map[a.toString()] = s.toDouble();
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
        _artistAffinityCache[a] = (_artistAffinityCache[a] ?? 0.0) + 8.0;
      }
    }
    if (saved.isNotEmpty) {
      await DatabaseService.instance.setCache(
        'onboarding_artists',
        jsonEncode(saved),
      );
    }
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

    if (playedMs >= 5000 || (durationMs > 0 && playedMs / durationMs >= 0.20)) {
      await DatabaseService.instance.addPlayHistory(track);
    }

    final ratio = durationMs > 0 ? (playedMs / durationMs) : 1.0;
    final skippedEarly = playedMs < 20000 && ratio < 0.25;

    for (final artist in splitArtists(track['artist'])) {
      if (skippedEarly) {
        _sessionCooldownArtists[artist.toLowerCase()] = DateTime.now();
        final next = (_artistAffinityCache[artist] ?? 0.0) - 0.6;
        if (next > 0) {
          _artistAffinityCache[artist] = next;
        }
      } else {
        _artistAffinityCache[artist] =
            (_artistAffinityCache[artist] ?? 0.0) + (0.5 + ratio.clamp(0.2, 1.5));
      }
    }

    _trackStatsCache = await DatabaseService.instance.getTrackStatsMap();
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
    }
  }

  List<String> getTopArtistNames({int limit = 6}) {
    final entries = _artistAffinityCache.entries
        .where((e) =>
            e.value > 0 && !_mutedArtists.contains(e.key.toLowerCase()))
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.take(limit).map((e) => e.key).toList();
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
    final cooldownMs = forHome ? (30 * 60 * 1000) : (2 * 60 * 60 * 1000);
    final recentCooldownIds = <String>{};
    for (int i = 0; i < playHistory.length; i++) {
      final t = playHistory[i];
      final vId = t['videoId'];
      if (vId == null || vId.isEmpty) continue;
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
    final cleanSeeds = seedIds.where((s) => s.isNotEmpty && s != 'default').toList();

    try {
      if (cleanSeeds.isEmpty) {
        final fallbackFutures = <Future<Result<List<Map<String, String>>>>>[
          PythonService.moodMix('Energize', limit: 20),
          PythonService.search("top hits songs", filterType: "songs"),
        ];
        final topArtists = getTopArtistNames(limit: 2);
        for (final a in topArtists) {
          fallbackFutures.add(PythonService.search(a, filterType: "songs"));
        }
        final results = await Future.wait(fallbackFutures);
        for (final res in results) {
          if (res is Success<List<Map<String, String>>> && res.data.isNotEmpty) {
            sourceLists.add(res.data);
          }
        }
      } else {
        final futures = <Future<Result<List<Map<String, String>>>>>[
          ...cleanSeeds.take(3).map((id) => PythonService.similar(id)),
          if (includeRelatedGraph)
            PythonService.relatedTracks(cleanSeeds.first, limit: 20),
        ];
        final results = await Future.wait(futures);
        for (final res in results) {
          if (res is Success<List<Map<String, String>>> && res.data.isNotEmpty) {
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

    // Stage 2: Candidate Fusion & Normalized Scoring
    final Map<String, Map<String, String>> candidateById = {};
    final Map<String, double> baseScores = {};
    final Map<String, int> appearances = {};
    final String bucket = DatabaseService.currentTimeBucket();
    final Map<String, double> bucketWeights =
        _timeBucketAffinities[bucket] ?? const {};
    final List<String> currentArtistsNormalized = splitArtists(currentArtist);
    final DateTime sessionCutoff =
        DateTime.now().subtract(const Duration(minutes: 25));

    for (int sIdx = 0; sIdx < sourceLists.length; sIdx++) {
      final list = sourceLists[sIdx];
      final double seedWeight = sIdx == 0 ? 1.15 : (sIdx == 1 ? 1.0 : 0.9);
      for (int rank = 0; rank < list.length; rank++) {
        final track = list[rank];
        final videoId = track['videoId'];
        if (videoId == null ||
            videoId.isEmpty ||
            hardExcluded.contains(videoId) ||
            cleanSeeds.contains(videoId)) {
          continue;
        }
        final trackArtists = splitArtists(track['artist']);
        if (trackArtists.isNotEmpty &&
            trackArtists.every((a) => _mutedArtists.contains(a.toLowerCase()))) {
          continue;
        }

        candidateById.putIfAbsent(videoId, () => track);
        appearances[videoId] = (appearances[videoId] ?? 0) + 1;
        // Normalized rank contribution independent of flat concatenation position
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
        score += 22.0 * (count - 1); // Multi-seed consensus
      }

      final trackArtists = splitArtists(track['artist']);
      double maxAffinityBonus = 0.0;
      double maxGraphBonus = 0.0;
      double maxTimeBonus = 0.0;
      bool isDiscoveryArtist = true;
      bool recentlySkippedArtist = false;

      for (final artist in trackArtists) {
        final rawAff = _artistAffinityCache[artist] ?? 0.0;
        if (rawAff > 0) {
          isDiscoveryArtist = false;
          final bonus = math.log(1.0 + rawAff) * 8.0;
          if (bonus > maxAffinityBonus) maxAffinityBonus = bonus;
        }

        final tWeight = bucketWeights[artist] ?? 0.0;
        if (tWeight > 0) {
          final bonus = math.log(1.0 + tWeight) * 5.0;
          if (bonus > maxTimeBonus) maxTimeBonus = bonus;
        }

        for (final currA in currentArtistsNormalized) {
          final edge = _affinityGraph[currA]?[artist] ?? 0.0;
          if (edge > 0) {
            final bonus = edge * 0.25;
            if (bonus > maxGraphBonus) maxGraphBonus = bonus;
          }
        }

        final skipAt = _sessionCooldownArtists[artist.toLowerCase()];
        if (skipAt != null && skipAt.isAfter(sessionCutoff)) {
          recentlySkippedArtist = true;
        }
      }

      score += maxAffinityBonus + maxGraphBonus + maxTimeBonus;
      if (isDiscoveryArtist) {
        score += 4.5; // Exploration nudge for fresh artists
      }
      if (recentlySkippedArtist) {
        score -= 24.0;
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
        score -= 40.0;
      }

      finalScores[videoId] = score;
    });

    final sorted = candidateById.values.toList()
      ..sort((a, b) => (finalScores[b['videoId']] ?? 0.0)
          .compareTo(finalScores[a['videoId']] ?? 0.0));

    // Stage 3: MMR-style Artist Diversity Re-Ranker
    final int maxPerArtist = forHome ? 2 : 3;
    final List<Map<String, String>> diversified = [];
    final Map<String, int> artistCounts = {};
    final List<String> recentArtistsWindow = [];
    final List<Map<String, String>> deferred = [];

    for (final track in sorted) {
      final primaryArtist = splitArtists(track['artist']).firstOrNull?.toLowerCase() ??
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
      diversified.add(track);
    }

    return diversified.take(limit).toList();
  }

  /// Proven favorites + high-completion tracks cooled down since last listen.
  Future<List<Map<String, String>>> getListenAgainTracks({int limit = 16}) async {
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
        final track = Map<String, String>.from(jsonDecode(row['trackData'] as String));
        pool.putIfAbsent(id, () => track);
        final lastAt = (row['lastPlayedAt'] as int?) ?? 0;
        final hoursSince = (nowMs - lastAt) / 3600000.0;
        final cooldownBoost = hoursSince > 24 ? 6.0 : (hoursSince < 2 ? -10.0 : 1.0);
        scores[id] = (scores[id] ?? 0.0) + (completes * 4.0) + plays + cooldownBoost - (skips * 5.0);
      } catch (_) {}
    });

    if (pool.isEmpty) {
      for (final track in history.take(limit)) {
        final id = track['videoId'];
        if (id != null && id.isNotEmpty && !_suppressedIds.contains(id)) {
          pool[id] = track;
          scores[id] = 1.0;
        }
      }
    }

    final ranked = pool.values.toList()
      ..sort((a, b) => (scores[b['videoId']] ?? 0.0).compareTo(scores[a['videoId']] ?? 0.0));
    return ranked.take(limit).toList();
  }

  /// Builds themed "Mixed for You" playlists from Python taste clusters.
  Future<List<Map<String, dynamic>>> getDailyMixShelves({
    int maxMixes = 2,
  }) async {
    if (!_isInitialized) await initializeAffinities();
    if (_tasteClusters.isEmpty) return [];

    final db = DatabaseService.instance;
    final history = await db.getPlayHistory();
    final favorites = await db.getFavorites();
    final combinedLocal = <Map<String, String>>[...favorites, ...history];
    final shelves = <Map<String, dynamic>>[];

    for (int i = 0; i < math.min(maxMixes, _tasteClusters.length); i++) {
      final cluster = _tasteClusters[i];
      if (cluster.isEmpty) continue;
      final clusterLower = cluster.map((a) => a.toLowerCase()).toSet();

      final seedTrack = combinedLocal.firstWhere(
        (t) => splitArtists(t['artist']).any((a) => clusterLower.contains(a.toLowerCase())),
        orElse: () => <String, String>{},
      );
      final seedId = seedTrack['videoId'];
      if (seedId == null || seedId.isEmpty) continue;

      final recs = await getRecommendations(
        [seedId],
        currentArtist: cluster.first,
        limit: 12,
        includeRelatedGraph: false,
        forHome: true,
      );
      if (recs.length < 4) continue;

      final label = cluster.take(2).join(' & ');
      shelves.add({
        'title': 'Mix ${i + 1}: $label',
        'tracks': recs,
      });
    }

    return shelves;
  }
}
