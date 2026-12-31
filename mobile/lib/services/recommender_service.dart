import 'dart:async';
import 'dart:io';
import 'recommendations/retrieval.dart';
import 'recommendations/online_ranker.dart';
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
  static final _spaces = RegExp(r'\s+');
  static final _artistParts = <String, List<String>>{};
  static final RegExp _splitRegex = RegExp(
    r'\s*(?:,|&|\bfeat\.?|\bft\.?|\bwith\b|\bx\b)\s*',
    caseSensitive: false,
  );
  static final RegExp _bracketedTagRegex = RegExp(
    r'\s*[\(\[][^\)\]]*(?:official|video|audio|lyric|lyrics|visualizer|hd|4k|hq|remaster|remastered|explicit|clean|prod\.?|feat\.?|ft\.?)[^\)\]]*[\)\]]',
    caseSensitive: false,
  );
  static final RegExp _trailingTagRegex = RegExp(
    r'\s*[-–|]\s*(?:official\s+(?:music\s+)?video|official\s+audio|lyric\s+video|lyrics|audio|remastered).*$',
    caseSensitive: false,
  );
  static final _recordingTag = RegExp(
      r'\b(live|remix|acoustic|instrumental|cover|demo|unplugged|slowed|sped up)\b');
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
  final Map<String, int> _sessionSkipCounts = {};
  OnlineRanker _model = OnlineRanker();
  final _favoriteArtists = <String>{};
  final _recentEnjoyed = <({int at, Set<String> artists})>[];
  final _impressions = <String, int>{};
  int _lastPrune = 0;
  double _sessionMatch(Set<String> artists, int now) {
    double total = 0, matched = 0;
    for (final played in _recentEnjoyed) {
      final age = now - played.at;
      if (age < 0 || age > 1800000) continue;
      final weight = math.exp(-age / 600000);
      total += weight;
      if (played.artists.any(artists.contains)) matched += weight;
    }
    return total == 0 ? 0 : matched / total;
  }

  Map<String, Pick> restorePicks(Map raw) {
    final result = <String, Pick>{};
    final decision = OnlineRanker.id();
    if (!OnlineRanker.enabled) return result;
    raw.forEach((id, item) {
      if (id is! String ||
          item is! Map ||
          item['v'] != OnlineRanker.version ||
          item['base'] is! num) {
        return;
      }
      final vector = OnlineRanker.decode(item['x']);
      if (vector != null) {
        result[id] = Pick(decision, id, DatabaseService.instance.epoch,
            (item['base'] as num).toDouble(), _model.predict(vector), vector);
      }
    });
    return result;
  }

  int _seedRotation = 0;
  bool _isInitialized = false;
  Future<void>? _initialization;
  int _profileRevision = 0;
  int _tasteVersion = 0;
  int _loadedTasteVersion = -1;
  DateTime? _affinitiesLoadedAt;
  int _lastProfiledEventCount = -1;
  int _lastProfiledLatestTs = -1;

  // Home listens only for explicit changes. Normal playback should never
  // rearrange a feed while someone is browsing it.
  final feedbackChanges = ValueNotifier<int>(0);

  Future<void> loadFeedback() async {
    final db = DatabaseService.instance;
    final revision = feedbackChanges.value;
    final (hidden, muted) =
        await (db.getSuppressedVideoIds(), db.getMutedArtists()).wait;
    if (revision != feedbackChanges.value) return;
    _suppressedIds = hidden;
    _mutedArtists = muted;
  }

  int get tasteVersion => _tasteVersion;
  Set<String> get suppressedIds => Set.unmodifiable(_suppressedIds);

  Map<String, double> get artistAffinityCache =>
      Map.unmodifiable(_artistAffinityCache);
  List<List<String>> get tasteClusters => List.unmodifiable(_tasteClusters);

  static String normalizeArtist(String? raw) {
    final cleaned = (raw ?? '').replaceAll(_topicRegex, '').trim();
    if (_ignoredArtists.contains(cleaned.toLowerCase())) return '';
    return cleaned;
  }

  static List<String> splitArtists(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    final cached = _artistParts[raw];
    if (cached != null) return cached;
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
    if (_artistParts.length >= 512) {
      _artistParts.remove(_artistParts.keys.first);
    }
    return _artistParts[raw] = List.unmodifiable(out.isNotEmpty ? out : [base]);
  }

  /// Canonical key for deduplicating different uploads/versions of the same track.
  static String normalizeTrackKey(String? title, String? artist) {
    var t = (title ?? '').toLowerCase();
    t = t.replaceAllMapped(_bracketedTagRegex, (match) {
      final tag = match[0]!;
      return _recordingTag.hasMatch(tag) ? tag : '';
    });
    t = t.replaceAll(_trailingTagRegex, '');
    t = t.replaceAll(_spaces, ' ').trim();
    final primaryArtist = splitArtists(artist).firstOrNull?.toLowerCase() ?? '';
    return '$t|$primaryArtist';
  }

  static String featuredArtists(Iterable<Map<String, String>> tracks) => tracks
      .map((t) => splitArtists(t['artist']).firstOrNull)
      .whereType<String>()
      .toSet()
      .take(3)
      .join(', ');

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

  bool sharesArtistOrCluster(String? artistA, String? artistB) {
    final listA = splitArtists(artistA).map((a) => a.toLowerCase()).toList();
    final listB = splitArtists(artistB).map((a) => a.toLowerCase()).toList();
    if (listA.isEmpty || listB.isEmpty) return false;
    final setB = listB.toSet();
    if (listA.any(setB.contains)) return true;
    for (final a in listA) {
      final neighbors = _affinityGraph[a];
      if (neighbors != null && listB.any((b) => (neighbors[b] ?? 0) > 5.0)) {
        return true;
      }
    }
    for (final cluster in _tasteClusters) {
      final lower = cluster.map((c) => c.toLowerCase()).toSet();
      if (listA.any(lower.contains) && listB.any(lower.contains)) {
        return true;
      }
    }
    return false;
  }

  /// Rebuild local artist affinities, engagement stats, and taste graph.
  Future<void> initializeAffinities() {
    final pending = _initialization;
    if (pending != null) return pending;
    final loadedAt = _affinitiesLoadedAt;
    if (_loadedTasteVersion == _tasteVersion &&
        loadedAt != null &&
        DateTime.now().difference(loadedAt) < const Duration(minutes: 15)) {
      return Future.value();
    }
    return _initialization =
        _loadAffinities().whenComplete(() => _initialization = null);
  }

  Future<void> _loadAffinities() async {
    final db = DatabaseService.instance;
    final version = _tasteVersion;
    final now = DateTime.now().millisecondsSinceEpoch;

    // Online updates already incorporate subsequent plays. Rebuild on startup
    // and once a day to discard old samples, not on every taste change.
    final restore = OnlineRanker.enabled &&
        (_lastPrune == 0 || now - _lastPrune >= Duration.millisecondsPerDay);
    // Load the small feedback snapshot independently from the taste profile.
    final results = await Future.wait<dynamic>([
      db.getCache('onboarding_artists'),
      db.getPlayEvents(limit: restore ? 1500 : 500),
      db.getPlayHistory(),
      db.getFavorites(),
      db.getAllPlaylists(),
      db.getTrackStatsMap(),
      loadFeedback(),
      if (OnlineRanker.enabled) db.getImpressionCounts(now),
    ]);

    _artistAffinityCache.clear();
    _artistDisplayNames.clear();
    final onboardingRaw = results[0] as String?;
    final journal = results[1] as List<Map<String, dynamic>>;
    final events = journal.take(500).toList();
    if (OnlineRanker.enabled) {
      _impressions
        ..clear()
        ..addAll(results[7] as Map<String, int>);
      if (restore) {
        final samples = journal.where((e) => e['pickLabel'] != null).toList()
          ..sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
        _model = OnlineRanker.replay(samples, now);
        _lastPrune = now;
        unawaited(db
            .expireLearningData(now)
            .catchError((Object e) => debugPrint('Pick retention: $e')));
      }
    }
    _recentEnjoyed.clear();
    for (final event in events) {
      final ended = event['endedAt'] as int? ?? 0;
      if (now - ended > 1800000 ||
          event['skippedEarly'] == 1 ||
          (event['playedMs'] as int? ?? 0) < 20000) {
        continue;
      }
      final names = splitArtists(event['artistNormalized'] as String?)
          .map((a) => a.toLowerCase())
          .toSet();
      if (names.isNotEmpty) _recentEnjoyed.add((at: ended, artists: names));
      if (_recentEnjoyed.length == 5) break;
    }
    final history = results[2] as List<Map<String, String>>;
    final favorites = results[3] as List<Map<String, String>>;
    final playlists = results[4] as Map<String, List<Map<String, String>>>;
    _trackStatsCache = results[5] as Map<String, Map<String, dynamic>>;

    // 1. Load persisted cold-start onboarding picks (with strong baseline boost)
    try {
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
    if (events.isNotEmpty) {
      for (final ev in events.reversed) {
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
    _favoriteIds = favorites
        .map((t) => t['videoId'] ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();
    _favoriteArtists.clear();
    for (final track in favorites) {
      for (final artist in splitArtists(track['artist'])) {
        _favoriteArtists.add(artist.toLowerCase());
        _addArtistScore(artist, 4.5);
      }
    }

    for (final pList in playlists.values) {
      for (final track in pList) {
        for (final artist in splitArtists(track['artist'])) {
          _addArtistScore(artist, 2.5);
        }
      }
    }

    _isInitialized = true;
    _loadedTasteVersion = version;
    _affinitiesLoadedAt = DateTime.now();

    // 4. Build multi-dimensional taste profile in Python background thread only when events changed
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
    final latestTs = profileSource.isNotEmpty
        ? (int.tryParse((profileSource.first['startedAt'] ??
                    profileSource.first['timestamp'] ??
                    '0')
                .toString()) ??
            0)
        : 0;
    if (profileSource.isNotEmpty &&
        (profileSource.length != _lastProfiledEventCount ||
            latestTs != _lastProfiledLatestTs)) {
      _lastProfiledEventCount = profileSource.length;
      _lastProfiledLatestTs = latestTs;
      unawaited(
          _buildTasteProfileInBackground(profileSource, ++_profileRevision));
    }
  }

  Future<void> _buildTasteProfileInBackground(
    List<Map<String, dynamic>> events,
    int revision,
  ) async {
    if (events.isEmpty) return;
    try {
      // The Python profiler needs listening context, never learner snapshots.
      final res = await PythonService.analyzeTasteProfile(jsonEncode([
        for (final event in events)
          {
            for (final key in const [
              'artistNormalized',
              'artist',
              'startedAt',
              'timestamp',
              'timeBucket',
              'completionRatio',
              'skippedEarly'
            ])
              if (event.containsKey(key)) key: event[key],
          }
      ]));
      if (revision != _profileRevision) return;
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
                  _artistDisplayNames.putIfAbsent(k2Lower, () => k2.toString());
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
  /// Returns true for an early skip using the same thresholds as saved stats.
  Future<bool> recordPlaybackTelemetry({
    required Map<String, String> track,
    required int playedMs,
    required int durationMs,
    String source = 'queue',
    Listen? listen,
  }) async {
    if (playedMs < 1500 ||
        listen?.unreliable == true ||
        listen?.end == PlayEnd.failed) {
      return false;
    }
    final short = DatabaseService.skippedEarly(playedMs, durationMs);
    if (listen != null && short && (!listen.deliberate || durationMs <= 0)) {
      return false;
    }
    final updated = await DatabaseService.instance.recordPlayEvent(
      track: track,
      playedMs: playedMs,
      durationMs: durationMs,
      source: source,
      listen: listen,
    );
    if (updated == null) return false;
    final pick = listen?.pick;
    final label = listen?.label(playedMs, durationMs);
    if (pick != null &&
        label != null &&
        pick.videoId == track['videoId'] &&
        OnlineRanker.enabled) {
      _model.train(pick.features, label, updated['lastPlayedAt'] as int);
    }

    final ratio = playedMs / (durationMs > 0 ? durationMs : 180000);
    final skippedEarly = DatabaseService.skippedEarly(playedMs, durationMs);
    _trackStatsCache[updated['videoId'] as String] = updated;

    for (final artist in splitArtists(track['artist'])) {
      final key = artist.toLowerCase();
      if (skippedEarly) {
        _sessionCooldownArtists[key] = DateTime.now();
        _sessionSkipCounts[key] = (_sessionSkipCounts[key] ?? 0) + 1;
        _addArtistScore(artist, -0.75);
      } else {
        _sessionSkipCounts.remove(key);
        _addArtistScore(artist, 0.5 + ratio.clamp(0.2, 1.5));
      }
    }

    _tasteVersion++;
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
    feedbackChanges.value++;
  }

  Future<void> muteArtist(String rawArtist, {bool muted = true}) async {
    final primary =
        splitArtists(rawArtist).firstOrNull ?? normalizeArtist(rawArtist);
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
    feedbackChanges.value++;
  }

  bool isArtistMuted(String rawArtist) {
    return _mutedArtists.isNotEmpty &&
        splitArtists(rawArtist)
            .any((a) => _mutedArtists.contains(a.toLowerCase()));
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
    await _initialization;
    _profileRevision++;
    _lastProfiledEventCount = -1;
    _lastProfiledLatestTs = -1;
    await DatabaseService.instance.clearAllPlaybackData();
    _artistAffinityCache.clear();
    _artistDisplayNames.clear();
    _affinityGraph = {};
    _timeBucketAffinities = {};
    _tasteClusters = [];
    _trackStatsCache = {};
    _sessionCooldownArtists.clear();
    _sessionSkipCounts.clear();
    _model = OnlineRanker();
    _lastPrune = 0;
    _favoriteArtists.clear();
    _recentEnjoyed.clear();
    _impressions.clear();
    _isInitialized = false;
    _seedRotation = 0;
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
  Future<List<String>> selectSmartSeeds({
    int maxSeeds = 4,
    bool rotate = false,
  }) async {
    if (maxSeeds <= 0) return [];
    if (!_isInitialized) await initializeAffinities();
    final db = DatabaseService.instance;
    final meta = await Future.wait<dynamic>([
      db.getPlayHistory(),
      db.getFavorites(),
      if (_trackStatsCache.isEmpty) db.getTrackStatsMap(),
    ]);
    final history = meta[0] as List<Map<String, String>>;
    final favorites = meta[1] as List<Map<String, String>>;
    final statsMap = _trackStatsCache.isNotEmpty
        ? _trackStatsCache
        : (meta[2] as Map<String, Map<String, dynamic>>);

    if (rotate) _seedRotation++;
    final rotation = rotate ? _seedRotation : 0;

    final List<String> seeds = [];
    final Set<String> usedIds = {};
    final Set<String> usedArtists = {};

    bool tryAdd(Map<String, String> track) {
      final id = track['videoId'] ?? '';
      if (id.isEmpty || usedIds.contains(id) || _suppressedIds.contains(id)) {
        return false;
      }
      final primaryArtist =
          splitArtists(track['artist']).firstOrNull?.toLowerCase() ?? '';
      if (isArtistMuted(track['artist'] ?? '')) {
        return false;
      }
      if (_unsuitableAnchor(id)) return false;
      if (primaryArtist.isNotEmpty && usedArtists.contains(primaryArtist)) {
        return false;
      }
      usedIds.add(id);
      if (primaryArtist.isNotEmpty) usedArtists.add(primaryArtist);
      seeds.add(id);
      return true;
    }

    // 1. Prefer recent listening without anchoring on a lone accidental play.
    final recentPool = history.take(12).toList();
    if (recentPool.isNotEmpty) {
      final start = rotation % recentPool.length;
      for (int i = 0; i < recentPool.length; i++) {
        if (tryAdd(recentPool[(start + i) % recentPool.length])) break;
      }
    }

    // 2. Highest-affinity replayed track from track_stats
    final rankedStats = statsMap.entries.toList()
      ..sort((a, b) {
        final sA = (a.value['affinityScore'] as num?)?.toDouble() ?? 0.0;
        final sB = (b.value['affinityScore'] as num?)?.toDouble() ?? 0.0;
        return sB.compareTo(sA);
      });
    final topStatPool = rankedStats.take(15).toList();
    if (topStatPool.isNotEmpty) {
      final start = rotation % topStatPool.length;
      for (int i = 0; i < topStatPool.length && seeds.length < maxSeeds; i++) {
        final entry = topStatPool[(start + i) % topStatPool.length];
        try {
          final track = Map<String, String>.from(
            jsonDecode(entry.value['trackData'] as String) as Map,
          );
          if (tryAdd(track)) break;
        } catch (_) {}
      }
    }

    // 3. A favorite track (long-term taste anchor from a distinct artist)
    if (favorites.isNotEmpty && seeds.length < maxSeeds) {
      final favPool = List<Map<String, String>>.from(favorites);
      // Slight daily + refresh rotation so Home Quick Picks stays fresh
      final daySeed = DateTime.now().day + rotation;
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

    for (final t in history.followedBy(favorites)) {
      if (seeds.length >= maxSeeds) break;
      tryAdd(t);
    }
    return rotate ? rotateHomeSeeds(seeds, rotation) : seeds;
  }

  /// Quick picks queries two seeds. Keep the recent anchor first and give
  /// replay, favorite and time-of-day candidates turns in the second slot.
  /// Retain the rest so the ranker can exclude every seed from the results.
  static List<String> rotateHomeSeeds(List<String> seeds, int rotation) {
    if (seeds.length < 3) return seeds;
    final index = 1 + rotation % (seeds.length - 1);
    return [
      seeds.first,
      seeds[index],
      ...seeds.getRange(1, index),
      ...seeds.skip(index + 1),
    ];
  }

  // Skip-only history is not evidence for a replay or a seed. These songs
  // remain eligible as discovery candidates with a recoverable penalty.
  bool _unsuitableAnchor(String id) {
    final stats = _trackStatsCache[id];
    if (stats == null || _favoriteIds.contains(id)) return false;
    final plays = stats['playCount'] as int? ?? 0;
    if (plays > 0 && (stats['earlySkipCount'] as int? ?? 0) >= plays) {
      return true;
    }
    return skipPenalty(stats, DateTime.now().millisecondsSinceEpoch) >= 20;
  }

  /// The counters are cumulative, with only a last-play timestamp. Use it as
  /// a proxy for evidence age. Two recent skips and no completions cost one
  /// strong source vote. No amount of implicit feedback is a permanent ban.
  static double skipPenalty(Map<String, dynamic> stats, int nowMs) {
    final skips = (stats['earlySkipCount'] as int?) ?? 0;
    if (skips <= 0) return 0;
    final completes = (stats['completeCount'] as int?) ?? 0;
    final last = (stats['lastPlayedAt'] as int?) ?? 0;
    final days = last <= 0
        ? 0.0
        : math.max(0, nowMs - last) / Duration.millisecondsPerDay;
    final strength = skips / (skips + 2 * completes + 2);
    return 48 * strength * math.pow(0.5, days / 45);
  }

  /// Preserve source order for ranking. Give other sources a short grace
  /// period once there is a useful pool, then use whatever has arrived.
  static Future<List<List<Map<String, String>>>> collectSources(
    List<Future<Result<List<Map<String, String>>>>> requests, {
    int minimum = 12,
    Duration grace = const Duration(milliseconds: 350),
    Duration budget = const Duration(seconds: 5),
  }) async {
    if (requests.isEmpty) return [];
    final slots =
        List<List<Map<String, String>>?>.filled(requests.length, null);
    final done = Completer<void>();
    final ids = <String>{};
    var remaining = requests.length;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    final deadline = Timer(budget, finish);
    Timer? graceTimer;
    for (var i = 0; i < requests.length; i++) {
      final index = i;
      unawaited(requests[index].then<void>((result) {
        if (done.isCompleted) return;
        final tracks = result.data;
        if (tracks == null || tracks.isEmpty) return;
        slots[index] = tracks;
        ids.addAll(
            tracks.map((t) => t['videoId'] ?? '').where((id) => id.isNotEmpty));
        if (ids.length >= minimum) graceTimer ??= Timer(grace, finish);
      }, onError: (Object e) {
        debugPrint('Recommendation source unavailable: $e');
      }).whenComplete(() {
        if (--remaining == 0) finish();
      }));
    }
    await done.future;
    deadline.cancel();
    graceTimer?.cancel();
    return slots.whereType<List<Map<String, String>>>().toList();
  }

  /// YouTube Music-style multi-stage hybrid recommendation pipeline.
  Future<List<Map<String, String>>> getRecommendations(
    List<String> seedIds, {
    String? currentArtist,
    String? seedTitle,
    Set<String>? excludeIds,
    int limit = 30,
    bool includeRelatedGraph = true,
    String? anchorArtist,
    Set<String> previousPicks = const {},
    bool forHome = false,
    Map<String, Pick>? picks,
    Set<String> reservedKeys = const {},
    bool Function()? current,
  }) async {
    if (!_isInitialized) await initializeAffinities();

    final db = DatabaseService.instance;
    final playHistory = await db.getPlayHistory();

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

    final cleanSeeds = seedIds
        .where((s) =>
            s.isNotEmpty && s != 'default' && !_suppressedIds.contains(s))
        .toSet()
        .toList();
    final sources = <SongSource>[];
    void artistSearch(String name) {
      sources.add(SongSource(SourceRole.artist, 'artist:${name.toLowerCase()}',
          () => PythonService.search(name, filterType: 'songs')));
    }

    if (cleanSeeds.isEmpty) {
      final artists = getTopArtistNames(limit: 3);
      for (final artist in artists) {
        artistSearch(artist);
      }
      sources.add(SongSource(
          SourceRole.broad,
          'energize',
          () => PythonService.moodMix('Energize',
              limit: artists.isEmpty ? 16 : 18)));
      if (artists.isEmpty) {
        sources.add(SongSource(SourceRole.broad, 'hits',
            () => PythonService.search('top hits songs', filterType: 'songs')));
        sources.add(SongSource(SourceRole.broad, 'chill',
            () => PythonService.moodMix('Chill', limit: 16)));
      }
    } else {
      for (final seed in cleanSeeds.take(forHome ? 2 : 3)) {
        sources.add(SongSource(
            seed == cleanSeeds.first
                ? SourceRole.primary
                : SourceRole.secondary,
            'seed:$seed',
            () => PythonService.similar(seed)));
      }
      if (includeRelatedGraph) {
        sources.add(SongSource(SourceRole.related, 'seed:${cleanSeeds.first}',
            () => PythonService.relatedTracks(cleanSeeds.first, limit: 24)));
      }
      if (forHome) {
        final name = anchorArtist ?? getTopArtistNames(limit: 1).firstOrNull;
        if (name != null) artistSearch(name);
      }
    }

    SongList rank(List<SongList> lists,
            {bool local = false, bool preview = false}) =>
        rankAndFilterCandidates(
          sourceLists: lists,
          sources: local ? null : sources,
          reservedKeys: reservedKeys,
          picks: preview ? null : picks,
          excludeIds: {...hardExcluded, ...seedIds},
          recentCooldownIds: recentCooldownIds,
          previousPicks: previousPicks,
          historyIds: historyIds,
          currentArtist: currentArtist,
          seedTitle: seedTitle,
          limit: limit,
          forHome: forHome,
        );

    final quick = picks != null;
    final needed = math.min(limit, quick ? 16 : 12);
    final batches = await SourcePlan.fetch(sources,
        current: current,
        parallel: quick ? 2 : sources.length,
        budget: Duration(milliseconds: quick ? 2100 : 5000),
        grace: Duration(milliseconds: quick ? 120 : 350), sufficient: (lists) {
      if (lists.fold<int>(0, (sum, l) => sum + l.length) < needed) return false;
      final eligible = rank(lists, preview: true);
      return eligible.length >= needed &&
          (!quick ||
              eligible
                      .map((t) =>
                          splitArtists(t['artist']).firstOrNull?.toLowerCase())
                      .whereType<String>()
                      .toSet()
                      .length >=
                  4);
    });
    if (current?.call() == false) return [];
    final ranked = rank(batches);
    if (ranked.isNotEmpty) return ranked;

    // Sources can be non-empty yet consist entirely of repeats or muted songs.
    final downloads = await db.getAllDownloads();
    if (quick) {
      final available = await playableDownloads(downloads, current: current);
      if (current?.call() == false) return [];
      final local = rank([available], local: true);
      if (local.isNotEmpty) return local;
      return rank([await db.getFavorites()], local: true);
    }
    return rank([
      downloads
          .map((d) => Map<String, String>.from(d['trackData'] as Map))
          .toList(),
      await db.getFavorites(),
    ], local: true);
  }

  // Bound filesystem work on a failed refresh even for very large libraries.
  @visibleForTesting
  static Future<SongList> playableDownloads(List<Map<String, dynamic>> rows,
      {bool Function()? current}) async {
    final result = <Song>[];
    final limit = math.min(rows.length, 80);
    for (var i = 0; i < limit; i += 8) {
      if (current?.call() == false) return [];
      final block = rows.sublist(i, math.min(i + 8, limit));
      final songs = await Future.wait(block.map((row) async {
        final path = row['filePath'];
        final song = row['trackData'];
        if (path is! String || path.isEmpty || song is! Song) return null;
        try {
          if (await File(path).length() > 0) return song;
        } on FileSystemException {
          // A stale download record is not an offline candidate.
        }
        return null;
      }));
      result.addAll(songs.whereType<Song>());
    }
    return result;
  }

  /// Shared Stage 2 + Stage 3 scorer, deduplicator, and artist-diversity re-ranker.
  List<Map<String, String>> rankAndFilterCandidates({
    required List<List<Map<String, String>>> sourceLists,
    List<SongSource>? sources,
    Set<String> reservedKeys = const {},
    Map<String, Pick>? picks,
    Set<String> excludeIds = const {},
    Set<String> recentCooldownIds = const {},
    Set<String> previousPicks = const {},
    Set<String> historyIds = const {},
    String? currentArtist,
    String? seedTitle,
    int limit = 30,
    bool forHome = false,
  }) {
    if (limit <= 0) return [];
    final Map<String, Map<String, String>> candidateById = {};
    final Map<String, double> baseScores = {};
    final groups = <String, Set<String>>{};
    final ranks = <String, List<double>>{};
    final bestRank = <String, int>{};
    final decision = picks == null ? '' : OnlineRanker.id();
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
      final seenInSource = <String>{};
      final double seedWeight = !forHome
          ? (sIdx == 0 ? 1.25 : (sIdx == 1 ? 1.10 : 0.90))
          : sources?[sIdx].homeWeight ??
              (sIdx == 0 ? 1.15 : (sIdx == 1 ? 1.0 : 0.9));
      for (int rank = 0; rank < list.length; rank++) {
        final track = list[rank];
        final videoId = track['videoId'];
        final type = track['type'] ?? 'song';
        if (videoId == null ||
            videoId.trim().isEmpty ||
            (type != 'song' && type != 'video') ||
            !seenInSource.add(videoId) ||
            excludeIds.contains(videoId) ||
            _suppressedIds.contains(videoId)) {
          continue;
        }
        final trackArtists = splitArtists(track['artist']);
        if (trackArtists.any((a) => _mutedArtists.contains(a.toLowerCase()))) {
          continue;
        }

        candidateById.putIfAbsent(videoId, () => track);
        final source = sources?[sIdx];
        (groups[videoId] ??= {}).add(source?.group ?? 'list:$sIdx');
        bestRank[videoId] = math.min(bestRank[videoId] ?? rank, rank);
        if (picks != null && source != null && source.role.index < 4) {
          final vector = ranks[videoId] ??= List<double>.filled(4, 0);
          vector[source.role.index] =
              math.max(vector[source.role.index], 3 / (3 + rank));
        }
        final rankScore = seedWeight * (70.0 / (rank + 3.0));
        baseScores[videoId] = (baseScores[videoId] ?? 0.0) + rankScore;
      }
    }

    if (candidateById.isEmpty) return [];

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final Map<String, double> finalScores = {};
    candidateById.forEach((videoId, track) {
      double score = baseScores[videoId] ?? 0.0;
      final count = groups[videoId]!.length;
      if (count > 1) {
        score += 20.0 * (count - 1); // Multi-seed consensus
      }

      final trackArtists = splitArtists(track['artist']);
      double maxAffinityBonus = 0.0;
      double maxGraphBonus = 0.0;
      double maxTimeBonus = 0.0;
      bool isDiscoveryArtist = true;
      bool recentlySkippedArtist = false;
      int recentSkipCount = 0;
      bool matchesCurrentArtist = false;

      for (final artist in trackArtists) {
        final artistKey = artist.toLowerCase();
        if (!forHome && currentArtistsLower.contains(artistKey)) {
          matchesCurrentArtist = true;
        }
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
            final bonus = edge * (forHome ? 0.28 : 0.35);
            if (bonus > maxGraphBonus) maxGraphBonus = bonus;
          }
        }

        final skipAt = _sessionCooldownArtists[artistKey];
        if (skipAt != null && skipAt.isAfter(sessionCutoff)) {
          recentlySkippedArtist = true;
          final count = _sessionSkipCounts[artistKey] ?? 1;
          if (count > recentSkipCount) recentSkipCount = count;
        }
      }

      score += maxAffinityBonus + maxGraphBonus + maxTimeBonus;
      if (!forHome && matchesCurrentArtist) {
        score += 5.5; // Keep radio tethered to the playing track's sound
      }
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
        score -= recentSkipCount >= 2 ? 42.0 : 26.0;
      }
      if (!seedIsDerivative && isDerivativeVariant(track['title'])) {
        score -=
            18.0; // Prefer official studio versions over slowed/live/cover spam
      }

      // Per-track implicit telemetry adjustment
      final stats = _trackStatsCache[videoId];
      if (stats != null) {
        final completes = (stats['completeCount'] as int?) ?? 0;
        score += math.min(14.0, completes * 3.5);
        score -= skipPenalty(stats, nowMs);
      }

      if (forHome && recentCooldownIds.contains(videoId)) {
        score -= 42.0;
      }

      if (forHome &&
          previousPicks.isNotEmpty &&
          previousPicks
              .contains(normalizeTrackKey(track['title'], track['artist']))) {
        score -= 28; // Let a new single-source pick compete on manual refresh.
      }
      finalScores[videoId] = score;
      if (picks != null && OnlineRanker.enabled) {
        final artists = trackArtists.map((a) => a.toLowerCase()).toSet();
        double scale(double value) => value <= 0 ? 0 : value / (value + 5);
        final n = stats?['playCount'] as int? ?? 0;
        final c = stats?['completeCount'] as int? ?? 0;
        final x = <double>[
          ...(ranks[videoId] ?? const [0.0, 0.0, 0.0, 0.0]),
          math.min(3, count) / 3,
          scale(maxAffinityBonus),
          scale(maxTimeBonus),
          scale(maxGraphBonus),
          _sessionMatch(artists, nowMs),
          sharesArtistOrCluster(currentArtist, track['artist']) ? 1 : 0,
          historyIds.contains(videoId) || n > 0 ? 0 : 1,
          artists.any(_favoriteArtists.contains) ? 1 : 0,
          isDerivativeVariant(track['title']) ? 1 : 0,
          math.min(4, _impressions[videoId] ?? 0) / 4,
          math.min(2, recentSkipCount) / 2,
          (c + 1) / (n + 2),
        ];
        picks[videoId] = Pick(decision, videoId, DatabaseService.instance.epoch,
            score, _model.predict(x), x);
      }
    });
    if (picks != null &&
        picks.isNotEmpty &&
        OnlineRanker.trial &&
        _model.ready) {
      final mean =
          picks.values.fold<double>(0, (sum, p) => sum + p.prediction) /
              picks.length;
      finalScores.updateAll((id, score) =>
          score + _model.adjustment(picks[id]!.prediction, mean));
    }
    final sorted = candidateById.values.toList()
      ..sort((a, b) {
        final left = a['videoId']!, right = b['videoId']!;
        final byScore = finalScores[right]!.compareTo(finalScores[left]!);
        if (byScore != 0) return byScore;
        final byRank = bestRank[left]!.compareTo(bestRank[right]!);
        return byRank != 0 ? byRank : left.compareTo(right);
      });

    final seenTrackKeys = <String>{
      ...reservedKeys,
      if ((seedTitle ?? '').isNotEmpty)
        normalizeTrackKey(seedTitle, currentArtist),
    };
    final List<Map<String, String>> deduped = [];
    for (final track in sorted) {
      final key = normalizeTrackKey(track['title'], track['artist']);
      if (!key.startsWith('|') &&
          !key.endsWith('|') &&
          !seenTrackKeys.add(key)) {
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
    final meta = await Future.wait<dynamic>([
      db.getFavorites(),
      db.getPlayHistory(),
      db.getTrackStatsMap(),
    ]);
    final favorites = meta[0] as List<Map<String, String>>;
    final history = meta[1] as List<Map<String, String>>;
    final statsMap = meta[2] as Map<String, Map<String, dynamic>>;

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
      if (completes == 0 && plays < 2) return;
      if (_unsuitableAnchor(id)) return;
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
            skipPenalty(row, nowMs) / 3;
      } catch (_) {}
    });

    if (pool.isEmpty) {
      for (final track in history.take(limit)) {
        final id = track['videoId'];
        if (id != null &&
            id.isNotEmpty &&
            !_suppressedIds.contains(id) &&
            !_unsuitableAnchor(id) &&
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
      if (_suppressedIds.contains(id) || (excludeIds?.contains(id) ?? false)) {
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
    bool rotate = false,
  }) async {
    if (!_isInitialized) await initializeAffinities();
    final db = DatabaseService.instance;
    final meta = await Future.wait<dynamic>([
      db.getPlayHistory(),
      db.getFavorites(),
    ]);
    final history = meta[0] as List<Map<String, String>>;
    final favorites = meta[1] as List<Map<String, String>>;

    final eligibleAnchors = <Map<String, String>>[];
    for (final t in [...history.take(8), ...favorites.take(5)]) {
      final id = t['videoId'] ?? '';
      if (id.isEmpty || _suppressedIds.contains(id)) continue;
      if (_unsuitableAnchor(id)) continue;
      if (isArtistMuted(t['artist'] ?? '')) continue;
      eligibleAnchors.add(t);
    }

    if (eligibleAnchors.isEmpty) return null;
    final anchor = rotate
        ? eligibleAnchors[_seedRotation % eligibleAnchors.length]
        : eligibleAnchors.first;
    final anchorId = anchor['videoId']!;
    final anchorTitle = anchor['title'] ?? '';
    final anchorArtist =
        splitArtists(anchor['artist']).firstOrNull ?? anchor['artist'] ?? '';

    final recs = await getRecommendations(
      [anchorId],
      currentArtist: anchor['artist'],
      seedTitle: anchorTitle,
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
  /// Runs all mix candidate fetches in parallel instead of sequentially.
  Future<List<Map<String, dynamic>>> getDailyMixShelves({
    Set<String>? excludeIds,
    int maxMixes = 3,
    bool rotate = false,
  }) async {
    if (!_isInitialized) await initializeAffinities();

    final db = DatabaseService.instance;
    final meta = await Future.wait<dynamic>([
      db.getPlayHistory(),
      db.getFavorites(),
    ]);
    final history = meta[0] as List<Map<String, String>>;
    final favorites = meta[1] as List<Map<String, String>>;
    final combinedLocal = <Map<String, String>>[...favorites, ...history];

    // Fall back to top-artist singletons if Python clusters aren't ready yet
    final List<List<String>> clusterSource = _tasteClusters.isNotEmpty
        ? _tasteClusters
        : getTopArtistNames(limit: maxMixes).map((a) => [a]).toList();

    if (clusterSource.isEmpty) return [];

    final mixCount = math.min(maxMixes, clusterSource.length);
    final rawMixes = await Future.wait(
      List.generate(mixCount, (i) async {
        final cluster =
            clusterSource[i].where((a) => !isArtistMuted(a)).toList();
        if (cluster.isEmpty) return null;
        final clusterLower = cluster.map((a) => a.toLowerCase()).toSet();

        final matchingLocal = combinedLocal
            .where((t) => splitArtists(t['artist'])
                .any((a) => clusterLower.contains(a.toLowerCase())))
            .toList();

        final seedIds = <String>[];
        final seenSeedArtists = <String>{};
        final offset = (rotate && matchingLocal.length > 1)
            ? (_seedRotation + i) % matchingLocal.length
            : 0;
        for (int idx = 0; idx < matchingLocal.length; idx++) {
          final t = matchingLocal[(offset + idx) % matchingLocal.length];
          final id = t['videoId'] ?? '';
          final primary =
              splitArtists(t['artist']).firstOrNull?.toLowerCase() ?? '';
          if (id.isNotEmpty &&
              !_suppressedIds.contains(id) &&
              !_unsuitableAnchor(id) &&
              !isArtistMuted(t['artist'] ?? '') &&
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
            anchorArtist: cluster.first,
            excludeIds: excludeIds,
            limit: 18,
            includeRelatedGraph: false,
            forHome: true,
          );
        } else {
          final searchRes =
              await PythonService.search(cluster.first, filterType: 'songs');
          if (searchRes is Success<List<Map<String, String>>>) {
            recs = rankAndFilterCandidates(
              sourceLists: [searchRes.data],
              excludeIds: excludeIds ?? const {},
              currentArtist: cluster.first,
              limit: 18,
              forHome: true,
            );
          }
        }
        return recs;
      }),
    );

    final shelves = <Map<String, dynamic>>[];
    // Keep the extra candidates until Home knows which tracks were used
    // by Listen again and Quick picks.
    for (final tracks in rawMixes) {
      if (tracks == null || tracks.length < 4) continue;
      shelves.add({
        'title': 'My Mix ${shelves.length + 1}',
        'subtitle': featuredArtists(tracks),
        'type': 'mix',
        'tracks': tracks,
      });
    }

    return shelves;
  }
}
