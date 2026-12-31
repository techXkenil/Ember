'''Evaluate Quick picks on a local, consistent SQLite v3 copy. No uploads.

By default, run the synthetic check. The optional database is opened read-only.
Output is aggregate only. Scores describe chosen songs, not the whole slate.
'''

import argparse
import json
import math
import sqlite3
import time
from collections import defaultdict
from contextlib import closing
from pathlib import Path

DAY = 86_400_000


def evaluate(rows):
    '''Rows are ordered by commit ID. Use only preceding committed labels.'''
    rates = defaultdict(lambda: [0, 0])
    totals = [0, 0]
    metrics = {name: [0.0, 0.0] for name in (
        "served_prediction", "global_rate", "artist_rate", "replay"
    )}
    weights = [0.0] * 16
    bias = 0.0
    days = set()
    skipped = 0
    for row in rows:
        label, prediction, raw, started, ended, artist = row
        try:
            features = json.loads(raw)
            valid = (
                label in (0, 1) and 0 <= prediction <= 1
                and isinstance(started, int) and isinstance(ended, int)
                and started <= ended and isinstance(features, list)
                and len(features) == 16
                and all(type(v) in (float, int) and 0 <= v <= 1 for v in features)
            )
        except (ValueError, TypeError):
            valid = False
        if not valid:
            skipped += 1
            continue
        # Reconstruct the v1 model from the available window. The recorded
        # prediction may predate a restart, cache hit or retention cutoff.
        n, positives = totals
        z = bias + sum(a * b for a, b in zip(features, weights))
        replay = 1 / (1 + math.exp(-max(-12, min(12, z))))
        mean = (positives + 1) / (n + 2)
        count, liked = rates[artist]
        per_artist = (liked + 5 * mean) / (count + 5) if artist else mean
        for name, score in zip(metrics, (prediction, mean, per_artist, replay)):
            p = max(1e-7, min(1 - 1e-7, score))
            metrics[name][0] -= math.log(p if label else 1 - p)
            metrics[name][1] += (score - label) ** 2

        # Update only after evaluating this observation.
        eta, error = 0.05 / math.sqrt(1 + n / 100), label - replay
        bias = max(-5, min(5, bias + eta * error))
        weights = [max(-3, min(3, w + eta * (error * x - 0.001 * w)))
                   for w, x in zip(weights, features)]
        totals[:] = [n + 1, positives + label]
        rates[artist] = [count + 1, liked + label]
        days.add(ended // DAY)

    n, positives = totals
    return {
        "labeled": n, "positive": positives, "days": len(days),
        "unknown_or_invalid": skipped,
        "scores": {name: {"log_loss": loss / n, "brier": square / n}
                   for name, (loss, square) in metrics.items()} if n else {},
    }


def synthetic_check():
    vector = json.dumps([1] + [0] * 15)
    rows = [
        (1, 0.5, vector, 1, 2, "A"),
        (0, 0.5124973964842103, vector, 3, 4, "A"),
        (None, 0.8, vector, 5, 6, "A"),
        (1, 0.9, "bad", 7, 8, "A"),
    ]
    result = evaluate(rows)
    assert result["labeled"] == result["unknown_or_invalid"] == 2
    scores = result["scores"]
    for metric in ("log_loss", "brier"):
        assert math.isclose(scores["served_prediction"][metric],
                            scores["replay"][metric], abs_tol=1e-10)
    assert math.isclose(scores["global_rate"]["brier"], (0.25 + (2/3)**2) / 2)
    assert evaluate([])["scores"] == {}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path, nargs="?")
    args = parser.parse_args()
    if args.database is None:
        print("Synthetic arithmetic check only")
        report = synthetic_check()
    else:
        uri = args.database.resolve(strict=True).as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            now = int(time.time() * 1000)
            report = evaluate(db.execute('''
                SELECT pickLabel, prediction, pickFeatures, startedAt, endedAt,
                       artistNormalized FROM play_events
                WHERE featureVersion=1 AND source='quick_picks'
                  AND endedAt BETWEEN ? AND ?
                ORDER BY id
            ''', (now - 30 * DAY, now)))
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
