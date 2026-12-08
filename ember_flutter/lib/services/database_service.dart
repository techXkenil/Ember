import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

class DatabaseService {
  static final DatabaseService instance = DatabaseService._init();
  static Database? _database;

  DatabaseService._init();

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDB('ember_storage.db');
    return _database!;
  }

  Future<Database> _initDB(String filePath) async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, filePath);

    return await openDatabase(
      path,
      version: 2,
      onCreate: _createDB,
      onUpgrade: (db, oldVersion, newVersion) async {
        // Safe migration: User playlists, favorites, history, and downloads are strictly preserved.
        if (oldVersion < 2) {
          await _createTelemetryTables(db);
        }
      },
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
    );
  }

  Future<void> _createTelemetryTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS play_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        videoId TEXT,
        artistNormalized TEXT,
        title TEXT,
        startedAt INTEGER,
        playedMs INTEGER,
        durationMs INTEGER,
        completionRatio REAL,
        source TEXT,
        skippedEarly INTEGER,
        timeBucket TEXT
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS track_stats (
        videoId TEXT PRIMARY KEY,
        trackData TEXT,
        playCount INTEGER DEFAULT 0,
        completeCount INTEGER DEFAULT 0,
        earlySkipCount INTEGER DEFAULT 0,
        lastPlayedAt INTEGER DEFAULT 0,
        affinityScore REAL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS track_feedback (
        videoId TEXT PRIMARY KEY,
        status TEXT,
        trackData TEXT,
        timestamp INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS muted_artists (
        artistNormalized TEXT PRIMARY KEY,
        timestamp INTEGER
      )
    ''');
  }

  Future<void> _createDB(Database db, int version) async {
    await db.execute('''
      CREATE TABLE search_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        query TEXT UNIQUE,
        timestamp INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE play_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        videoId TEXT UNIQUE,
        trackData TEXT,
        timestamp INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE favorites (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        videoId TEXT UNIQUE,
        trackData TEXT,
        timestamp INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE playlists (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT UNIQUE,
        timestamp INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE playlist_tracks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        playlistName TEXT,
        videoId TEXT,
        trackData TEXT,
        timestamp INTEGER,
        FOREIGN KEY (playlistName) REFERENCES playlists (name) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE cache (
        key TEXT PRIMARY KEY,
        data TEXT,
        timestamp INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE downloads (
        videoId TEXT PRIMARY KEY,
        filePath TEXT,
        trackData TEXT,
        timestamp INTEGER
      )
    ''');

    await _createTelemetryTables(db);
  }

  // --- Downloads ---
  Future<void> addDownload(Map<String, String> track, String filePath) async {
    final db = await instance.database;
    final videoId = track['videoId'];
    if (videoId == null) return;

    await db.insert(
        'downloads',
        {
          'videoId': videoId,
          'filePath': filePath,
          'trackData': jsonEncode(track),
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> removeDownload(String videoId) async {
    final db = await instance.database;
    await db.delete('downloads', where: 'videoId = ?', whereArgs: [videoId]);
  }

  Future<Map<String, dynamic>?> getDownload(String videoId) async {
    final db = await instance.database;
    final res = await db.query(
      'downloads',
      where: 'videoId = ?',
      whereArgs: [videoId],
    );
    if (res.isNotEmpty) {
      return {
        'filePath': res.first['filePath'],
        'trackData': Map<String, String>.from(
          jsonDecode(res.first['trackData'] as String),
        ),
      };
    }
    return null;
  }

  Future<List<Map<String, dynamic>>> getAllDownloads() async {
    final db = await instance.database;
    final res = await db.query('downloads', orderBy: 'timestamp DESC');
    return res.map((e) {
      return {
        'filePath': e['filePath'],
        'trackData': Map<String, String>.from(
          jsonDecode(e['trackData'] as String),
        ),
      };
    }).toList();
  }

  // --- Search History ---
  Future<void> addSearch(String query) async {
    final db = await instance.database;
    await db.insert(
        'search_history',
        {
          'query': query,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> removeSearch(String query) async {
    final db = await instance.database;
    await db.delete('search_history', where: 'query = ?', whereArgs: [query]);
  }

  Future<void> clearSearchHistory() async {
    final db = await instance.database;
    await db.delete('search_history');
  }

  Future<List<String>> getSearchHistory() async {
    final db = await instance.database;
    final res = await db.query(
      'search_history',
      orderBy: 'timestamp DESC',
      limit: 20,
    );
    return res.map((e) => e['query'] as String).toList();
  }

  // --- Play History ---
  Future<void> addPlayHistory(Map<String, String> track) async {
    final db = await instance.database;
    final videoId = track['videoId'];
    if (videoId == null || videoId.isEmpty) return;

    await db.insert(
        'play_history',
        {
          'videoId': videoId,
          'trackData': jsonEncode(track),
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);

    // Keep last 200 unique tracks so taste decay & listen-again have room
    final count = Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM play_history'),
        ) ??
        0;
    if (count > 200) {
      await db.execute(
        'DELETE FROM play_history WHERE id IN (SELECT id FROM play_history ORDER BY timestamp ASC LIMIT ?)',
        [count - 200],
      );
    }
  }

  Future<List<Map<String, String>>> getPlayHistory() async {
    final db = await instance.database;
    final res = await db.query('play_history', orderBy: 'timestamp DESC');
    return res.map((e) {
      final track =
          Map<String, String>.from(jsonDecode(e['trackData'] as String));
      track['timestamp'] = (e['timestamp'] ?? '').toString();
      return track;
    }).toList();
  }

  // --- Implicit Telemetry & Feedback (V2) ---
  static String normalizeArtistKey(String? raw) {
    final cleaned = (raw ?? '')
        .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
        .trim();
    if (cleaned.isEmpty) return '';
    final lower = cleaned.toLowerCase();
    if (lower == 'unknown' ||
        lower == 'unknown artist' ||
        lower == 'various artists') {
      return '';
    }
    return cleaned;
  }

  static String currentTimeBucket([DateTime? dt]) {
    final hour = (dt ?? DateTime.now()).hour;
    if (hour >= 5 && hour < 12) return 'morning';
    if (hour >= 12 && hour < 17) return 'afternoon';
    if (hour >= 17 && hour < 22) return 'evening';
    return 'night';
  }

  Future<void> recordPlayEvent({
    required Map<String, String> track,
    required int playedMs,
    required int durationMs,
    String source = 'queue',
  }) async {
    final videoId = track['videoId'];
    if (videoId == null || videoId.isEmpty || playedMs < 1500) return;

    final db = await instance.database;
    final now = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    final startedAt = nowMs - playedMs;
    final ratio = durationMs > 0
        ? (playedMs / durationMs).clamp(0.0, 1.5)
        : (playedMs / 180000.0).clamp(0.0, 1.2);
    final skippedEarly =
        (playedMs < 20000 && (durationMs <= 0 || ratio < 0.25)) ? 1 : 0;
    final completed = (ratio >= 0.60 || playedMs >= 90000) ? 1 : 0;
    final artistNorm = normalizeArtistKey(track['artist']);
    final bucket = currentTimeBucket(now);

    await db.insert('play_events', {
      'videoId': videoId,
      'artistNormalized': artistNorm,
      'title': track['title'] ?? '',
      'startedAt': startedAt,
      'playedMs': playedMs,
      'durationMs': durationMs,
      'completionRatio': ratio,
      'source': source,
      'skippedEarly': skippedEarly,
      'timeBucket': bucket,
    });

    // Keep latest 1500 events
    final count = Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM play_events'),
        ) ??
        0;
    if (count > 1500) {
      await db.execute(
        'DELETE FROM play_events WHERE id IN (SELECT id FROM play_events ORDER BY startedAt ASC LIMIT ?)',
        [count - 1500],
      );
    }

    // Update aggregated track stats
    final existing = await db.query(
      'track_stats',
      where: 'videoId = ?',
      whereArgs: [videoId],
    );
    int playCount = 1;
    int completeCount = completed;
    int earlySkipCount = skippedEarly;
    if (existing.isNotEmpty) {
      final row = existing.first;
      playCount = ((row['playCount'] as int?) ?? 0) + 1;
      completeCount = ((row['completeCount'] as int?) ?? 0) + completed;
      earlySkipCount = ((row['earlySkipCount'] as int?) ?? 0) + skippedEarly;
    }
    final double score =
        (completeCount * 3.0) + (playCount * 0.6) - (earlySkipCount * 2.5);

    await db.insert(
      'track_stats',
      {
        'videoId': videoId,
        'trackData': jsonEncode(track),
        'playCount': playCount,
        'completeCount': completeCount,
        'earlySkipCount': earlySkipCount,
        'lastPlayedAt': nowMs,
        'affinityScore': score,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Map<String, dynamic>>> getPlayEvents({int limit = 500}) async {
    final db = await instance.database;
    return await db.query(
      'play_events',
      orderBy: 'startedAt DESC',
      limit: limit,
    );
  }

  Future<Map<String, Map<String, dynamic>>> getTrackStatsMap() async {
    final db = await instance.database;
    final rows = await db.query('track_stats');
    final Map<String, Map<String, dynamic>> out = {};
    for (final row in rows) {
      final id = row['videoId'] as String?;
      if (id != null && id.isNotEmpty) {
        out[id] = row;
      }
    }
    return out;
  }

  Future<void> setTrackFeedback(
    Map<String, String> track,
    String status, // 'like', 'dislike', 'not_interested', or 'clear'
  ) async {
    final videoId = track['videoId'];
    if (videoId == null || videoId.isEmpty) return;
    final db = await instance.database;
    if (status == 'clear') {
      await db
          .delete('track_feedback', where: 'videoId = ?', whereArgs: [videoId]);
    } else {
      await db.insert(
        'track_feedback',
        {
          'videoId': videoId,
          'status': status,
          'trackData': jsonEncode(track),
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<Set<String>> getSuppressedVideoIds() async {
    final db = await instance.database;
    final rows = await db.query(
      'track_feedback',
      columns: ['videoId'],
      where: "status IN ('dislike', 'not_interested')",
    );
    return rows
        .map((r) => r['videoId'] as String? ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();
  }

  Future<void> setArtistMuted(String artist, bool muted) async {
    final norm = normalizeArtistKey(artist).toLowerCase();
    if (norm.isEmpty) return;
    final db = await instance.database;
    if (muted) {
      await db.insert(
        'muted_artists',
        {
          'artistNormalized': norm,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } else {
      await db.delete(
        'muted_artists',
        where: 'artistNormalized = ?',
        whereArgs: [norm],
      );
    }
  }

  Future<Set<String>> getMutedArtists() async {
    final db = await instance.database;
    final rows = await db.query('muted_artists');
    return rows
        .map((r) => (r['artistNormalized'] as String? ?? '').toLowerCase())
        .where((s) => s.isNotEmpty)
        .toSet();
  }

  Future<void> clearPlayHistory() async {
    final db = await instance.database;
    await db.delete('play_history');
  }

  Future<void> clearAllPlaybackData() async {
    final db = await instance.database;
    await db.transaction((txn) async {
      await txn.delete('play_history');
      await txn.delete('play_events');
      await txn.delete('track_stats');
    });
  }

  Future<void> pruneExpiredCache() async {
    try {
      final db = await instance.database;
      final cutoff = DateTime.now().millisecondsSinceEpoch - 86400000; // 24h
      await db.delete(
        'cache',
        where: "key LIKE 'stream_url_%' AND timestamp < ?",
        whereArgs: [cutoff],
      );
    } catch (_) {}
  }

  Future<void> reorderPlaylistTracks(
    String name,
    List<Map<String, String>> tracks,
  ) async {
    final db = await instance.database;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      await txn.delete(
        'playlist_tracks',
        where: 'playlistName = ?',
        whereArgs: [name],
      );
      final batch = txn.batch();
      for (int i = 0; i < tracks.length; i++) {
        final track = tracks[i];
        final videoId = track['videoId'];
        if (videoId == null || videoId.isEmpty) continue;
        batch.insert('playlist_tracks', {
          'playlistName': name,
          'videoId': videoId,
          'trackData': jsonEncode(track),
          'timestamp': nowMs + i,
        });
      }
      await batch.commit(noResult: true);
    });
  }

  // --- Favorites ---
  Future<void> toggleFavorite(Map<String, String> track) async {
    final db = await instance.database;
    final videoId = track['videoId'];
    if (videoId == null) return;

    final existing = await db.query(
      'favorites',
      where: 'videoId = ?',
      whereArgs: [videoId],
    );
    if (existing.isNotEmpty) {
      await db.delete('favorites', where: 'videoId = ?', whereArgs: [videoId]);
    } else {
      await db.insert('favorites', {
        'videoId': videoId,
        'trackData': jsonEncode(track),
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });
    }
  }

  Future<List<Map<String, String>>> getFavorites() async {
    final db = await instance.database;
    final res = await db.query('favorites', orderBy: 'timestamp DESC');
    return res.map((e) {
      return Map<String, String>.from(jsonDecode(e['trackData'] as String));
    }).toList();
  }

  // --- Playlists ---
  Future<void> createPlaylist(String name) async {
    final db = await instance.database;
    await db.insert(
      'playlists',
      {'name': name, 'timestamp': DateTime.now().millisecondsSinceEpoch},
      conflictAlgorithm: ConflictAlgorithm.ignore, // Don't override if exists
    );
  }

  Future<void> deletePlaylist(String name) async {
    final db = await instance.database;
    await db.delete('playlists', where: 'name = ?', whereArgs: [name]);
    // cascade deletes playlist_tracks
  }

  Future<void> addToPlaylist(String name, Map<String, String> track) async {
    final db = await instance.database;
    final videoId = track['videoId'];
    if (videoId == null) return;

    // verify playlist exists
    final pRes = await db.query(
      'playlists',
      where: 'name = ?',
      whereArgs: [name],
    );
    if (pRes.isEmpty) return;

    // Avoid duplicate in playlist
    final existing = await db.query(
      'playlist_tracks',
      where: 'playlistName = ? AND videoId = ?',
      whereArgs: [name, videoId],
    );
    if (existing.isNotEmpty) return;

    await db.insert('playlist_tracks', {
      'playlistName': name,
      'videoId': videoId,
      'trackData': jsonEncode(track),
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> removeFromPlaylist(String name, String videoId) async {
    final db = await instance.database;
    await db.delete(
      'playlist_tracks',
      where: 'playlistName = ? AND videoId = ?',
      whereArgs: [name, videoId],
    );
  }

  Future<Map<String, List<Map<String, String>>>> getAllPlaylists() async {
    final db = await instance.database;
    final playlistsRes = await db.query('playlists', orderBy: 'timestamp ASC');

    Map<String, List<Map<String, String>>> result = {};
    for (var p in playlistsRes) {
      final name = p['name'] as String;
      result[name] = [];
    }

    final tracksRes = await db.query(
      'playlist_tracks',
      orderBy: 'timestamp ASC',
    );
    for (var t in tracksRes) {
      final pName = t['playlistName'] as String;
      if (result.containsKey(pName)) {
        result[pName]!.add(
          Map<String, String>.from(jsonDecode(t['trackData'] as String)),
        );
      }
    }

    return result;
  }

  // --- Cache (For Home Feed, etc) ---
  Future<void> setCache(String key, String data) async {
    final db = await instance.database;
    await db.insert(
        'cache',
        {
          'key': key,
          'data': data,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> getCache(String key) async {
    final db = await instance.database;
    final res = await db.query('cache', where: 'key = ?', whereArgs: [key]);
    if (res.isNotEmpty) {
      return res.first['data'] as String;
    }
    return null;
  }

  Future<void> deleteCache(String key) async {
    final db = await instance.database;
    await db.delete('cache', where: 'key = ?', whereArgs: [key]);
  }

  // --- Resume State ---
  Future<void> saveResumeState(
      Map<String, String> track, int positionMs) async {
    final db = await instance.database;
    final data = {
      'track': track,
      'positionMs': positionMs,
    };
    await db.insert(
        'cache',
        {
          'key': 'resume_state',
          'data': jsonEncode(data),
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, dynamic>?> getResumeState() async {
    final db = await instance.database;
    final res =
        await db.query('cache', where: 'key = ?', whereArgs: ['resume_state']);
    if (res.isNotEmpty) {
      try {
        final decoded =
            jsonDecode(res.first['data'] as String) as Map<String, dynamic>;
        return {
          'track': Map<String, String>.from(decoded['track']),
          'positionMs': decoded['positionMs'] as int,
        };
      } catch (e) {
        return null;
      }
    }
    return null;
  }
}
