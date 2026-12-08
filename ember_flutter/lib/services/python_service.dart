import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/utils/result.dart';

class PythonService {
  static const MethodChannel _channel = MethodChannel(
    'com.example.ember/python',
  );
  static const String _homeCacheKey = 'cache_home_data';

  static Future<Result<List<Map<String, String>>>> search(
    String query, {
    String? filterType,
  }) async {
    try {
      final List<dynamic> result = await _channel.invokeMethod('search', {
        'query': query,
        'filter': filterType,
      });
      final data = result.map((e) {
        final map = e as Map<dynamic, dynamic>;
        return map.map(
          (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
        );
      }).toList();
      return Success(data);
    } catch (e) {
      debugPrint("Error in search: $e");
      return Failure("Failed to search. Check internet or try again later.", e);
    }
  }

  static Future<Result<List<Map<String, String>>>> similar(
    String seedId,
  ) async {
    try {
      final List<dynamic> result = await _channel.invokeMethod('similar', {
        'seedId': seedId,
      });
      final data = result.map((e) {
        final map = e as Map<dynamic, dynamic>;
        return map.map(
          (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
        );
      }).toList();
      return Success(data);
    } catch (e) {
      debugPrint("Error in similar: $e");
      return Failure("Failed to find similar tracks.", e);
    }
  }

  static Future<Result<List<Map<String, String>>>> topArtists() async {
    try {
      final List<dynamic> result = await _channel.invokeMethod('top_artists');
      final data = result.map((e) {
        final map = e as Map<dynamic, dynamic>;
        return map.map(
          (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
        );
      }).toList();
      return Success(data);
    } catch (e) {
      debugPrint("Error in topArtists: $e");
      return Failure("Failed to find top artists.", e);
    }
  }

  static Future<void> invalidateStreamUrl(String videoId) async {
    await DatabaseService.instance.deleteCache('stream_url_$videoId');
  }

  static Future<void> setPlaybackWakeLock(bool enabled) async {
    try {
      await _channel.invokeMethod('set_playback_wakelock', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  static Future<Result<Map<String, String?>>> getStreamUrl(
    String videoId, {
    bool forceRefresh = false,
  }) async {
    try {
      final db = DatabaseService.instance;
      final cacheKey = 'stream_url_$videoId';

      if (!forceRefresh) {
        final cachedString = await db.getCache(cacheKey);
        if (cachedString != null) {
          try {
            final decoded = jsonDecode(cachedString);
            final timestamp = decoded['timestamp'] ?? 0;
            // 45 minute expiration for signed streaming links (matches STREAM_CACHE_TTL_S)
            if (DateTime.now().millisecondsSinceEpoch - timestamp < 2700000) {
              final data = (decoded['data'] as Map).cast<String, String?>();
              return Success(data);
            }
          } catch (_) {}
        }
      }

      final Map<dynamic, dynamic> result = await _channel.invokeMethod(
        'get_stream_url',
        {'videoId': videoId, 'forceRefresh': forceRefresh},
      );
      final data = result.map(
        (key, value) => MapEntry(key.toString(), value?.toString()),
      );
      if (data.containsKey('error') &&
          data['error'] != null &&
          data['error']!.isNotEmpty) {
        return Failure(data['error'] ?? "Unknown python error");
      }

      await db.setCache(
          cacheKey,
          jsonEncode({
            'timestamp': DateTime.now().millisecondsSinceEpoch,
            'data': data
          }));

      return Success(data);
    } catch (e) {
      debugPrint("Error in getStreamUrl: $e");
      return Failure("Failed to extract stream URL.", e);
    }
  }

  static const int _homeCacheTtlMs = 3 * 60 * 60 * 1000; // 3 hours

  static List<Map<String, dynamic>>? _decodeHomePayload(
    String raw, {
    required bool enforceTtl,
  }) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic> && decoded['data'] is List) {
        final ts = (decoded['timestamp'] as num?)?.toInt() ?? 0;
        if (enforceTtl &&
            (ts <= 0 ||
                DateTime.now().millisecondsSinceEpoch - ts > _homeCacheTtlMs)) {
          return null;
        }
        return (decoded['data'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
      if (!enforceTtl && decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (e) {
      debugPrint("Error decoding cached home: $e");
    }
    return null;
  }

  static Future<Result<List<Map<String, dynamic>>>> getHome({
    bool forceRefresh = false,
    List<String>? recentIds,
  }) async {
    final db = DatabaseService.instance;

    if (!forceRefresh) {
      final cachedString = await db.getCache(_homeCacheKey);
      if (cachedString != null) {
        final cached = _decodeHomePayload(cachedString, enforceTtl: true);
        if (cached != null && cached.isNotEmpty) {
          return Success(cached);
        }
      }
    }

    try {
      final String result = await _channel.invokeMethod('get_home', {
        'recent_ids_str': recentIds != null ? recentIds.join(',') : '',
      });
      final List<dynamic> decoded = jsonDecode(result);
      final data = decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      await db.setCache(
        _homeCacheKey,
        jsonEncode({
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'data': data,
        }),
      );
      return Success(data);
    } catch (e) {
      debugPrint("Error in getHome: $e");
      // Fallback to cache even on error (ignore TTL when offline)
      final cachedString = await db.getCache(_homeCacheKey);
      if (cachedString != null) {
        final cached = _decodeHomePayload(cachedString, enforceTtl: false);
        if (cached != null && cached.isNotEmpty) {
          return Success(cached);
        }
        return Failure("Failed to load home feed and cache is corrupted.", e);
      }
      return Failure(
        "Failed to load home feed. Please check your internet connection.",
        e,
      );
    }
  }

  static Future<Result<String>> lyrics(
    String videoId, {
    String title = "",
    String artist = "",
    String duration = "",
  }) async {
    try {
      final res = await _channel.invokeMethod('lyrics', {
        'videoId': videoId,
        'title': title,
        'artist': artist,
        'duration': duration,
      });
      if (res == null || res.toString().trim().isEmpty) {
        return const Failure("No lyrics found.");
      }
      return Success(res.toString());
    } catch (e) {
      debugPrint("Error in lyrics: $e");
      return Failure("Failed to fetch lyrics.", e);
    }
  }

  static Future<Result<Map<String, dynamic>>> getArtistDetails(
    String browseId,
  ) async {
    try {
      final String result = await _channel.invokeMethod('get_artist_details', {
        'browse_id': browseId,
      });
      return Success(jsonDecode(result) as Map<String, dynamic>);
    } catch (e) {
      debugPrint("Error in getArtistDetails: $e");
      return Failure("Failed to load artist details.");
    }
  }

  static Future<Result<Map<String, dynamic>>> importPlaylist(
    String identifier,
  ) async {
    try {
      final String result = await _channel.invokeMethod('import_playlist', {
        'identifier': identifier,
      });
      return Success(jsonDecode(result) as Map<String, dynamic>);
    } catch (e) {
      debugPrint("Error in importPlaylist: $e");
      return Failure("Failed to import playlist.");
    }
  }

  static Future<Result<Map<String, Map<String, double>>>> buildAffinityGraph(
    String historyJson,
  ) async {
    try {
      final String result =
          await _channel.invokeMethod('build_affinity_graph', {
        'history_json': historyJson,
      });
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      final Map<String, Map<String, double>> graph = {};
      decoded.forEach((key, value) {
        if (value is Map) {
          final Map<String, double> edges = {};
          value.forEach((k2, v2) {
            edges[k2.toString()] = (v2 as num).toDouble();
          });
          graph[key] = edges;
        }
      });
      return Success(graph);
    } catch (e) {
      debugPrint("Error in buildAffinityGraph: $e");
      return Failure("Failed to build affinity graph.", e);
    }
  }

  static Future<Result<Map<String, dynamic>>> analyzeTasteProfile(
    String eventsJson,
  ) async {
    try {
      final String result =
          await _channel.invokeMethod('analyze_taste_profile', {
        'events_json': eventsJson,
      });
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      return Success(decoded);
    } catch (e) {
      debugPrint("Error in analyzeTasteProfile: $e");
      return Failure("Failed to analyze taste profile.", e);
    }
  }

  static Future<Result<List<Map<String, String>>>> relatedTracks(
    String videoId, {
    int limit = 24,
  }) async {
    try {
      final List<dynamic> result =
          await _channel.invokeMethod('related_tracks', {
        'videoId': videoId,
        'limit': limit,
      });
      final data = result.map((e) {
        final map = e as Map<dynamic, dynamic>;
        return map.map(
          (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
        );
      }).toList();
      return Success(data);
    } catch (e) {
      debugPrint("Error in relatedTracks: $e");
      return Failure("Failed to fetch related tracks.", e);
    }
  }

  static Future<Result<List<Map<String, String>>>> moodMix(
    String mood, {
    int limit = 24,
  }) async {
    try {
      final List<dynamic> result = await _channel.invokeMethod('mood_mix', {
        'mood': mood,
        'limit': limit,
      });
      final data = result.map((e) {
        final map = e as Map<dynamic, dynamic>;
        return map.map(
          (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
        );
      }).toList();
      return Success(data);
    } catch (e) {
      debugPrint("Error in moodMix: $e");
      return Failure("Failed to load mood mix.", e);
    }
  }
}
