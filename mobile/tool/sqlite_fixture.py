# In-memory SQLite transport for learning_sqlite_test.dart.
import sqlite3
import json
import sys

db = sqlite3.connect(":memory:", isolation_level=None)
db.row_factory = sqlite3.Row
version = int(sys.argv[1])
if version:
    db.executescript('''
        CREATE TABLE favorites(videoId TEXT PRIMARY KEY);
        INSERT INTO favorites VALUES('saved');
        CREATE TABLE play_history(videoId TEXT);
        CREATE TABLE cache(key TEXT PRIMARY KEY, data TEXT, timestamp INTEGER);
        INSERT INTO cache(key) VALUES('local_mix_v2_Focus'),('cache_built_home_v2'),('unrelated');
    ''')
if version == 2:
    db.executescript('''
        CREATE TABLE play_events(id INTEGER PRIMARY KEY AUTOINCREMENT,
          videoId TEXT, artistNormalized TEXT, title TEXT, startedAt INTEGER,
          playedMs INTEGER, durationMs INTEGER, completionRatio REAL,
          source TEXT, skippedEarly INTEGER, timeBucket TEXT);
        INSERT INTO play_events(videoId) VALUES('old');
        CREATE TABLE track_stats(videoId TEXT PRIMARY KEY, trackData TEXT,
          playCount INTEGER, completeCount INTEGER, earlySkipCount INTEGER,
          lastPlayedAt INTEGER, affinityScore REAL);
    ''')
db.execute("PRAGMA user_version = %d" % version)
for line in sys.stdin:
    try:
        op, sql, params = json.loads(line)
        c = db.execute(sql, params or [])
        if op == "query":
            out = [dict(row) for row in c.fetchall()]
        elif op == "insert":
            out = c.lastrowid
        else:
            out = c.rowcount
        print(json.dumps(out), flush=True)
    except Exception as exc:
        print(json.dumps({"error": str(exc)}), flush=True)
