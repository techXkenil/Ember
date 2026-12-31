# Ember Android • Better song retrieval and on-device learning

**Implementation plan · 31 December 2026 · First release target — Home → For you → Quick picks**

**Decision.** Fix duplicate fetches and inaccurate source weights first. Then record why a track was played or stopped. Test a small, per-listener logistic model alongside the existing ranking rules. Let it change the order only after it beats a simple baseline on later listening sessions and passes a limited live comparison.

## Current implementation

The Android build uses the corrected retrieval and ranking rules. A small Dart model learns locally from direct Quick picks selections. **Its predictions have zero effect on the order in the default build**, even after enough plays accumulate. The research and rollout sections below describe the full proposal. Use this section as the record of what is actually implemented.

| Component | Behavior in this build |
| --- | --- |
| [Catalog bridge](../pc/ember/android_api.py) | Android requests related songs without the radio fallback. Desktop keeps its existing fallback. Sparse results remain sparse and a failed lookup cannot promote another source to the first slot. |
| [Request planner](../mobile/lib/services/recommendations/retrieval.dart) | Home admits up to three scoped catalog calls, at most two background calls. Quick picks starts up to two lookups, checks for 16 eligible recordings spanning four primary artists and stops scheduling optional calls when sufficient. Allow up to 120 ms for a pending lookup within a 2.1 s collection budget. A caller timeout cannot cancel a native request already running. |
| [Home](../mobile/lib/screens/home/bloc/home_bloc.dart) | A repeat pull on For you can finish when at least four fresh picks are ready. Keep the previous lower shelves until replacements arrive. A 2.5 s guard ends the spinner on an existing feed. Cold launch and mood requests have different paths. These deadlines are design settings, not measured latency. |
| [Scoring](../mobile/lib/services/recommender_service.dart) | Rotate the second seed. Keep source weights stable, count independent seed groups, exclude reserved recordings before truncation and break ties deterministically. If the filtered pool is empty, try up to 80 recent downloads in batches of eight, checking for nonempty files. Favorites are a last resort and may need network access. |
| [Exposure](../mobile/lib/screens/home/pick_exposure.dart) and [playback](../mobile/lib/blocs/audio/audio_bloc.dart) | Count a visible row after 500 ms at half visibility or a tap, deduplicated by decision and video. Only the selected entry carries its pre-play vector. Count ready, playing time with a stopwatch. Reject unreliable plays, unknown duration and ambiguous labels. Queue advances do not inherit a tap. General queue provenance and play-all attribution remain future work. |
| [SQLite v3](../mobile/lib/services/database_service.dart) | Use nullable fields on play_events and a separate pick_impressions table. One transaction updates counters and inserts the play with a unique play ID. The latest 1,500 events form the journal. Replay valid labels from the last 30 days on startup and at the next daily profile refresh. Keep up to 3,000 impressions for 24 hours. Cleanup runs on use. Existing v2 plays do not acquire invented labels. |
| [Model](../mobile/lib/services/recommendations/online_ranker.dart) | One 16-input logistic model, updated after a committed outcome. Reconstruct weights in insertion order from the journal. This replaces the proposed separate checkpoint and pending-update tables. Replaying a moving window may drop older examples. Model scoring adds no catalog requests. |

### Controls and verification

- **Reset** through Settings > Clear Playback History & Taste. This clears the training journal, impressions, learned state, listening counters and built Home and mood caches. Delayed callbacks from the previous reset epoch cannot repopulate them. Favorites, playlists, downloads and explicit feedback are independent. The delete button in Listening History only clears the visible history list.
- **Disable learning** with `--dart-define=EMBER_PICK_LEARNING=false` at build time. This disables new pick snapshots, impression collection and model training. Existing playback statistics still run. Use the reset action to delete previously stored data.
- **Experimental build only** with `--dart-define=EMBER_PICK_TRIAL=true`. The model can affect Quick picks after 60 labels, at least 10 positives and 10 negatives across seven distinct UTC days. The score adjustment is `6 * min(1, labels / 300) * (prediction - poolMean)`. These checks measure data volume. They do not test quality. There is no automatic promotion or randomized trial in the release build.
- **Offline evaluation** with [evaluate_picks.py](../mobile/tool/evaluate_picks.py). Running without arguments checks synthetic arithmetic. Running with a path to an authorized, consistent local SQLite v3 copy reads it in read-only mode and prints aggregates. Use a SQLite backup that includes committed WAL data. Avoid sharing the database. Compare pre-play predictions with a smoothed global rate, a global-rate-shrunk artist rate and a chronological v1 replay. Lower log loss and Brier score are better. The historical baselines use prior committed labels. A cached pick may have been scored earlier, so the replay and recorded predictions can differ. These metrics cover selected songs only and cannot establish ranking uplift.
- **Pending evidence** includes device traces for battery and frame times, live provider latency, reliable session-level evaluation, randomized opt-in comparison and a rollback rehearsal. The complete diagnostics, independent flags and model tables described later are proposals. Use a schema-v3-compatible build for rollback.

## 1. What should change for a listener?

| Situation | Intended behavior | How to check it |
| --- | --- | --- |
| Open Home after listening offline | Show the last usable feed immediately. Re-rank eligible cached songs with the latest local preferences. | Disable networking, play a download, reopen Home. No blank replacement feed. |
| Pull twice after liking an artist | Keep one recent anchor, rotate the other, prefer unseen songs and preserve a way back to familiar music. | Count requests and unique recordings in the first four picks per pull. |
| Play a run of acoustic tracks after weeks of dance music | Let the recent session influence a few picks while retaining long-term favorites. | Replay a synthetic session, then advance the clock. The short-term effect should fade. |
| Skip a song intentionally | Reduce that track's near-term priority. Allow later good listens to restore it. | Compare the next eligible ranking with and without the skip. |
| Lose connectivity, stop playback or receive a call | Treat the interrupted play as unknown. | Check that no negative training label or new skip penalty appears. |
| Hide a song or mute an artist | Remove it immediately, including guest appearances, cached lists, late responses and nested mixes. | Assert zero violations after every merge, restart and refresh. |

**Primary outcome:** more Home visits that lead to a deliberately chosen Quick pick being enjoyed. Track early skips, new artists enjoyed, time to first useful picks, network work and playback failures alongside it. A faster screen full of familiar repeats would miss the goal.

## 2. Baseline before the retrieval changes

Reviewed the mobile working tree based on `3a95cf6`, including the pending Home changes and second-seed rotation. Older [system notes](current_recommendation_system.md) describe a simpler scorer. Use the linked code as the baseline. See also the [earlier discovery research](android_discovery_research.md).

| Responsibility | Entry point | Current behavior that matters |
| --- | --- | --- |
| Home orchestration | [HomeBloc](../mobile/lib/screens/home/bloc/home_bloc.dart) | Reads a built feed with 45-minute freshness, shares overlapping loads, keeps results visible on refresh, runs catalog and personalized work concurrently, and can defer artist cards. The final merge still waits for the remote feed and personalized builder. |
| Personalized retrieval | [RecommenderService](../mobile/lib/services/recommender_service.dart) | Selects up to four distinct seeds from recent plays, strong replay history, favorites and time of day. Home queries two similar lists, optionally the first seed's related tab, and a top-artist search. The second slot rotates on manual refresh. Quick picks requests 28 ranked candidates and displays up to 16 after earlier shelves reserve songs. |
| Candidate collection | [PythonService](../mobile/lib/services/python_service.dart) | Shares in-flight lookups. Memory freshness is 15 minutes for similar, related and mood, five minutes for search. Raw Home has a three-hour disk cache. Home and search channel waits are eight seconds, similar and related ten. |
| Android bridge | [MainActivity](../mobile/android/app/src/main/kotlin/com/ember/app/MainActivity.kt) and [Gradle](../mobile/android/app/build.gradle.kts) | Chaquopy imports shared Python from `pc/ember`. Six general workers handle catalog and profile work. Interactive search, playback and preload have separate pools of two, four and two. Preserve that isolation. |
| Catalog | [android_api.py](../pc/ember/android_api.py) and [catalog.py](../pc/ember/catalog.py) | A guest client fetches metadata. Home can fall back to a popular search. The `recent_ids_str` argument is unused. Ember supplies the personal ranking locally. The inspected Ember ARM64 build bundled `ytmusicapi` 1.12.5, while Gradle permits versions from 1.7.0 upward. |
| Selection | [HomeFeed](../mobile/lib/screens/home/home_feed.dart) and [mood service](../mobile/lib/services/ai_recommendation_service.dart) | Earlier shelves reserve IDs and normalized recordings, including songs in accepted mixes. Mood uses mood-specific queries and a separate four-hour cache. Keep it isolated. |
| Listening and feedback | [AudioBloc](../mobile/lib/blocs/audio/audio_bloc.dart), [database](../mobile/lib/services/database_service.dart), [Python profile](../pc/ember/recommendation_engine.py) | SQLite v2 retains 1,500 play events and aggregate track statistics. Affinity initialization reads 500 events. Python builds session co-occurrence, time buckets and clusters. Dart uses feedback, freshness, completions, artist limits and skip penalties. |

### A reproduced problem in song fetching

I ran the real `CatalogSource.similar` and `song_related` methods against a deterministic fake catalog. The fake returns the same 26 songs on each radio request and disjoint tracks for the related tab. These counts describe **library method calls on a cache miss**, not measured HTTP traffic or real-world overlap. The reproduction is in Appendix A.

| Related response | Calls for the same seed | Rows in related result | Also in radio | New tracks from related |
| --- | --- | ---: | ---: | ---: |
| Missing tab | radio → watch → radio | 26 | 26 | 0 |
| Three songs | radio → watch → related → radio | 24 | 21 | 3 |
| Twelve songs | radio → watch → related | 12 | 0 | 12 |

Two details explain this result.

1. `song_related` calls `similar` again if the related key is missing or fewer than half the requested songs survive. The call happens inside Python, outside Dart's shared-request map. A repeated song can then earn the scorer's 20-point agreement bonus. For example, a first-place Home radio result receives `1.15 × 70 / 3 = 26.83` source points. If the same song is first in the third list via fallback, it can receive another `0.90 × 70 / 3 + 20 = 41` points before taste adjustments. The extra evidence came from the same source.
2. `collectSources` removes empty slots before `rankAndFilterCandidates` assigns weights by list index. A failed primary source can promote an artist search to primary weighting. Its early-exit count also includes raw IDs that might be muted, reserved, invalid or duplicate versions. Twelve raw IDs can yield zero usable picks.

A separate issue affects latency. The collector gives sources up to five seconds and starts a 350 ms grace period after 12 raw IDs arrive. That bounds one collection. Additional Home, mix and catalog work can still keep refresh pending. A Dart [Future.timeout](https://api.dart.dev/dart-async/Future/timeout.html) only ends the caller's wait. The underlying work can continue to occupy a worker.

## 3. Research behind the choices

| Evidence | Decision for Ember |
| --- | --- |
| Covington, Adams and Sargin describe separate candidate generation and ranking in [Deep Neural Networks for YouTube Recommendations](https://research.google/pubs/deep-neural-networks-for-youtube-recommendations/). | Measure retrieval coverage and ranking quality separately. The paper describes YouTube in 2016. Neither it nor the supplied APK reveals today's YouTube Music ranking weights. |
| The library documents [watch playlists and radio](https://ytmusicapi.readthedocs.io/en/latest/reference/watch.html) and the [related tab and Home](https://ytmusicapi.readthedocs.io/en/latest/reference/browsing.html). The radio flag changes the request and the watch limit is a minimum. | Preserve the two watch modes. Share identical requests only. Cap accepted results locally, verify response fixtures against the packaged version and treat missing related tabs as normal. |
| Spotify studied [short- and long-term preferences](https://research.atspotify.com/2022/2/modeling-users-according-to-their-slow-and-fast-moving-interests) and [ordering within sessions](https://research.atspotify.com/publications/exploiting-sequential-music-preferences-via-optimisation-based-sequencing). | Separate current-session taste from durable taste. Evaluate queue continuation independently from Home. Their large-scale results cannot predict Ember's uplift. |
| [The Music Streaming Sessions Dataset](https://arxiv.org/abs/1901.09851) records listening sequences and user actions. [Li et al.](https://www.microsoft.com/en-us/research/publication/a-contextual-bandit-approach-to-personalized-news-article-recommendation-3/) evaluate adaptive choices with randomized traffic. | Record actual exposure, selection and outcome separately. A skipped autoplay song and a manually selected song have different contexts. Ordinary historical plays cannot establish how an unseen alternative would have performed. |
| [Incremental linear models](https://scikit-learn.org/stable/modules/linear_model.html) support incremental logistic learning. [Ji et al.](https://arxiv.org/abs/2010.11060) show how future information leaks into recommendation evaluation. | Start with a small online model expressed directly in Dart and evaluate each prediction before updating. Reconstruct only information available at that decision. |

### Language and model choice

Use Dart for the planner, scoring and small online updates. Keep SQLite as the durable store, Kotlin for worker scheduling and the existing Python layer for catalog calls and profiling. Use Python on a development machine for repeatable offline experiments. No additional Android ML dependency is required for this plan.

| Option | When it earns its cost |
| --- | --- |
| Dart rules plus a bounded linear update | Default. Features and feedback are already in Dart. A 16-feature model needs 16 multiply-adds per candidate plus the intercept and sigmoid. Measure end-to-end cost, including parsing and allocation. |
| Dart worker isolate | Profile on a midrange ARM64 phone. If ranking or decoding repeatedly blocks frames, send immutable numeric batches to a [worker isolate](https://dart.dev/language/isolates) and measure transfer overhead. |
| Rust via FFI | Consider only if profiling after batching shows a CPU bottleneck such as a large local vector search. Benchmark the same fixtures including bridge overhead, build size and crashes. Faster arithmetic cannot remove repeated catalog calls. |
| Larger neural or collaborative model | Revisit when Ember has a permitted catalog feature source and enough representative training outcomes to beat this baseline. A single device cannot learn cross-user collaborative patterns from its owner's history alone. |

## 4. Implementation A — fetch more useful songs per request

### A1. Preserve source identity from request to score

Introduce typed records in `mobile/lib/services/recommendations/`. Keep existing track maps at UI and bridge boundaries. Carry evidence separately so the same song can contribute to several shelves without modifying cached maps.

```text
RequestKey    = (provider, operation, seedOrQuery, filter, radioMode, limit, locale)
SourceTask    = (key, role, priority, generation, deadline, shelf)
SourceResult  = (key, status, tracks, cacheAgeMs, queueMs, elapsedMs, attempts)
Evidence      = (key, role, rankZeroBased, originalId)
Candidate     = (track, recordingKey, evidence[], baselineScore, features[])
Decision      = (id, shelf, generation, profileRevision, policyVersion, orderedItems)
```

- Separate **request key** from **role**. A single seed radio result can serve Quick picks and a mix. It earns one source vote per ranking, even when reused by two tasks. Keep the distinct role when one source fails. Do not derive weights from the order responses arrive.
- Add an Android-specific related-only path through `PythonService`, Kotlin and `android_api.py`. In `CatalogSource.song_related`, add a keyword such as `allow_radio_fill=True` with the current behavior as default for desktop. Pass false from the new path. For a missing tab return a successful empty list. For three unique related tracks return three. Reuse the planned primary radio list in Dart if a shelf needs more. Keep the ordinary watch request for the related key unless equivalence with radio has been verified.
- Distinguish `ok`, `empty`, `timeout`, `unavailable`, `malformed`, `cancelled` and `rateLimited`. Some Python helpers currently turn exceptions into empty lists. Return structured status before those exceptions are swallowed. Keep legacy callers working with an adapter. Treat missing optional fields as sparse data.
- Reuse the existing in-flight maps and memory caches. Include the new related-only mode in its cache key. Never let a legacy filled response masquerade as independent related evidence. Record actual provider calls separately from bridge calls because a single helper can issue several requests. Preserve interactive search and direct playback priority.
- One user pull permits a fresh Home lookup and rotates one anchor. Keep useful radio, artist, mood and stream caches. Do not fetch streams for every recommendation. Preserve the existing speculative preparation limit and check the queue again before preparing a newly selected first pick.

### A2. Share one fetch budget across Home

Starting values below are engineering hypotheses. Tune with production-like fixtures and device traces. They are not current measurements.

| Priority | Start rule | Resource limit |
| --- | --- | --- |
| P0 • already local | On entry, validate saved Home against current mutes, hides and reset epoch. Read available replays and cached candidate lists. | No network. Keep prior usable content during refresh. |
| P1 • first useful picks | For warm taste, primary radio, secondary radio if distinct, and general Home if due. For onboarding without seeds, query selected artists. For an empty profile, use Home and one existing broad source. | Up to three simultaneous general Home tasks. Reserve capacity for non-Home work. |
| P2 • fill gaps | Start related-only and one top-artist search as slots free if the first page lacks enough eligible recordings or artists. For a cold start, reuse Home songs before another broad search. | At most four distinct Quick picks source tasks for a seeded load, plus general Home. No per-candidate lookups. |
| P3 • lower shelves | Once primary picks are usable, share completed pools with mixes and Inspired by. Fetch artist portraits last. Prioritize the visible shelf. | Initially allow two additional uncached tasks in the background at a time, within the same three-slot budget. Drop queued work from obsolete generations. |

**Collection algorithm**

1. Snapshot current feedback, profile revision, generation, seeds and earlier shelf reservations. Anchor on the most recent credible listen if available. Prefer a liked or replayed track from another artist for the second slot. Keep the current rotation and exclude every selected seed from its own discovery results.
2. Filter each arriving list to playable types with a nonempty ID. Exclude suppressed IDs, muted collaborators, seed IDs, recent permanent playback failures with an unexpired cooldown, and recordings already reserved by Listen again. Use the same normalized key as `HomeFeed`. If artist or title is missing, fall back to ID. Keep live and remix variants distinct. Recheck feedback immediately before publishing.
3. Count eligible IDs **after** normalization, filtering and artist limits. Once there are 16 picks with at least four artists, allow up to 120 ms for an already-running source to finish. Stop launching extra Quick picks requests. If supply is sparse, show the eligible remainder without relaxing explicit exclusions. For the first page seek four different artists when supply permits.
4. On an empty screen, publish a playable preview as soon as four eligible picks or usable replays exist. On refresh, replace the first shelves together when ready, preserving existing lower shelves through `HomeFeed.clean`. Resolve the shared refresh completer once this coherent update is visible, or after a proposed 2.5 s foreground deadline with a clear retained-content state. Never report a stale fallback as fresh.
5. Let lower shelves complete independently. Keep the visible first page stable while scrolling. Late general catalog data can fill missing sections or warm the next load. Avoid replacing a successful personal result with the old feed when a secondary request fails. A later pull, mood change, reset or disposal invalidates pending UI writes. Coalesced callers must all complete, including error and cancellation paths.
6. Keep a single retry owner. For transient failures retry once only when enough budget remains. Respect server retry guidance. Skip retries on invalid input or an unavailable item. Bound Python request timeouts, account for worker queue time and check the remaining budget before each nested request. A timed-out listener releases interest, but its worker slot stays occupied until native completion. Cancel pending work only when it has no remaining consumer.
7. Store candidate metadata independently from assembled Home. Start with memory reuse. If restart misses justify disk storage, add a bounded SQLite cache of 50 lists with 15-minute freshness and at most 24 hours of explicitly stale fallback. Cache empty successes briefly, never persist transport failures as empty results. When fully offline, prioritize files that actually exist. Cached metadata alone cannot guarantee playback.

**Integration detail.** Keep a generation-specific foreground future and a separate background completion path in `HomeBloc`. Resolve foreground work in a guarded `finally`. Reuse the existing event-based artist completion pattern for late shelves. Never call an expired BLoC emitter. Only update `_lastTasteVersion` to the revision actually ranked. If taste changes mid-flight, schedule one local re-rank on the next safe return to Home.

### A3. Keep ranking explainable

For the first comparison preserve current score magnitudes. Assign source multipliers by role, with 1.15 for primary radio, 1.00 for secondary radio and 0.90 for related or artist search. Define separate explicit roles for cold-start sources. Preserve existing mood and radio weights outside this experiment.

```text
sourcePoints = sum(roleWeight * 70 / (rankZeroBased + 3)) over unique request keys
agreement    = 20 * max(0, independentEvidenceGroups - 1)
base         = sourcePoints + agreement + existing taste and freshness adjustments
final        = base + boundedPersonalAdjustment
```

Group primary radio and any fallback from the same seed together. Initially cap agreement to one vote per seed across radio and related for that seed, and one per distinct artist query. A separate related-only result can still contribute rank points. Merge duplicate evidence by best rank per key. Use the original source rank before filtering and deterministic ties by best original rank then ID. Keep full precision until sorting.

Apply existing artist spacing, recording deduplication and cross-shelf reservations after scoring. Refill from the unused pool if the highest rows were reserved. Preserve deliberate repeats in Listen again. For manual pulls, retain the existing previous-picks penalty and allow repeats when alternatives run out. Do not penalize a track merely because it appeared below the fold. Evaluate any change to the 20-point bonus separately from the source correction.

**Example.** Two seeded radio calls and a related lookup return 34 rows. Seven repeat an ID, three are duplicate uploads, two were hidden, and six already belong to Listen again. If these exclusions are disjoint, 16 recordings remain before artist spacing. A count of 34 cannot decide whether the second page is ready.

## 5. Implementation B — give the learner reliable evidence

### B1. Trace each choice to the right play

The existing session clock counts ready playback and drops events under 1.5 seconds. SQLite flags an early skip below 20 seconds and below 25% of known duration, with the time threshold alone for unknown durations. The completion counter uses 60% or 90 seconds. These are useful historical heuristics. A short play currently lacks a reliable terminal reason. `_onCurrentIndexChanged` can tag an ordinary queue transition as autoplay, and `startedAt` is reconstructed at flush time. A pause can therefore shift the inferred start.

1. Generate a unique decision ID per committed ranking and a stable item token per queue entry. Carry them from [HomeShelf](../mobile/lib/screens/home/home_shelf.dart) through [SharedUI.playFromList](../mobile/lib/widgets/shared_ui.dart) and [AudioPlayQueue](../mobile/lib/blocs/audio/audio_event.dart) into AudioBloc. Keep tokens with entries through shuffle, seek, queue extension, restoration and recovery. A repeated video ID alone cannot identify a play.
2. Record an impression once when at least half the item is visible for 500 ms on the active foreground tab. A deliberate tap before that threshold also counts. Ignore build calls, prefetches, hidden tabs and offscreen pages. Keep original shelf, position, policy version and the **pre-play** features. Never train on a later recomputation of those features.
3. Separate origin (`quick_picks`, `listen_again`, `mix`, `mood`, `search`, `library`, `radio`) from action (`direct_tap`, `play_all`, `queue_advance`, `radio_append`). Store an explicit end reason, first-ready wall time and monotonic ready-play duration. Pause and buffering stop the clock. Seeking forward adds no listened seconds. A same-track recovery retains the play ID. A deliberate replay starts a new one.
4. Finalize once on a real transition. Write telemetry off the playback-critical path. Keep technical failures in availability diagnostics and out of taste penalties, including the current artist cooldown. Serialize writes with reset. Missing provenance or a killed process yields an unknown outcome.

### B2. First training target

Predict **a qualified listen versus a clear early skip, conditional on a direct Quick picks start**. This is narrower than predicting a click. Keep the existing local affinity features for the rest of the app.

| Evidence | Initial model treatment |
| --- | --- |
| Direct start followed by natural finish or at least 60% ready-play time for a known duration | Positive, weight 1. Require at least 20 seconds, or 80% of duration for a song shorter than 25 seconds. Exclude seek-to-end and recovery artifacts. |
| Deliberate Next or selection of a different song, 1.5–20 seconds heard and under 25% of known duration | Negative, weight 1. Use a strict upper bound of 20 seconds. |
| Explicit like, replay or playlist addition | Update existing preference rules and measure as a separate outcome. Avoid a second label for the same play. Removing a like clears that signal. |
| Hide or artist mute | Enforce immediately as a hard exclusion, independent of prediction. |
| Unselected impression, pause, call, timer, queue clear, background termination, playback error, unknown duration or ambiguous partial listen | No training label. A missing duration can be filled from the player before finalization. |
| Automatic queue advance, Play all, repeat loop or radio | Preserve context for evaluation. Exclude from the first learner to avoid confusing passive listening with a deliberate choice. |

These are proposed thresholds. Start conservatively, measure labeled coverage and compare with alternate cutoffs. Historical v2 plays can initialize affinity features. They lack the necessary decision snapshots and end reasons for supervised backfill.

### B3. SQLite v3 migration and privacy

Extend both `_createDB` and `onUpgrade` in DatabaseService. Run the existing v2 migration first for old installations. Add nullable fields to `play_events` for `playId`, `decisionId`, `entryId`, `action`, `endReason`, `firstReadyAt` and `endedAt`. Use the existing `source` column for origin. Check migration state with `PRAGMA table_info` before retrying a partially applied migration. Leave legacy rows unknown.

Proposed additional schema, with every timestamp in UTC epoch milliseconds and the local time bucket frozen at decision time.

```sql
CREATE UNIQUE INDEX IF NOT EXISTS play_once ON play_events(playId)
  WHERE playId IS NOT NULL;

CREATE TABLE IF NOT EXISTS rec_decision_item (
  decisionId TEXT NOT NULL, entryId TEXT NOT NULL, epoch INTEGER NOT NULL,
  videoId TEXT NOT NULL, shelf TEXT NOT NULL, position INTEGER NOT NULL,
  decidedAt INTEGER NOT NULL, visibleAt INTEGER, selectedAt INTEGER,
  policy TEXT NOT NULL, featureVersion INTEGER NOT NULL,
  featuresJson TEXT NOT NULL, baseline REAL NOT NULL, prediction REAL,
  PRIMARY KEY (decisionId, entryId)
);
CREATE INDEX IF NOT EXISTS rec_item_age ON rec_decision_item(decidedAt);

CREATE TABLE IF NOT EXISTS rec_outcome (
  playId TEXT PRIMARY KEY, decisionId TEXT NOT NULL, entryId TEXT NOT NULL,
  endedAt INTEGER NOT NULL, label INTEGER CHECK (label IN (0,1)),
  weight REAL NOT NULL, appliedVersion INTEGER
);

CREATE TABLE IF NOT EXISTS rec_model (
  name TEXT PRIMARY KEY, epoch INTEGER NOT NULL, featureVersion INTEGER NOT NULL,
  revision INTEGER NOT NULL, weightsJson TEXT NOT NULL,
  positiveCount INTEGER NOT NULL, negativeCount INTEGER NOT NULL,
  updatedAt INTEGER NOT NULL
);
```

- Keep impressions and decisions distinct. Store only the displayed Quick picks slate in normal operation. In an opt-in diagnostic build, store compact pre-ranking candidate snapshots for offline comparisons. Store source roles, ranks and numeric features. Omit raw queries, stream URLs, cookies and audio. Catalog requests still send the relevant seeds and queries to the provider.
- Keep SQLite as a single writer. In the existing play transaction, insert by unique play ID and update counters only on the first insert. Add the labeled outcome in that transaction. For each pending outcome, apply the model update and mark `appliedVersion` atomically. Process pending rows in end-time order with a deterministic tie-break. Reject a stale epoch before any write. A duplicate callback must change neither statistics nor weights twice.
- Keep a persistent reset epoch even when there are no learned weights. Bound decision rows to 3,000 and outcomes to 1,500, with a 30-day expiry, whichever comes first. Prune linked rows together. Never train an orphan. Keep diagnostic snapshots off by default and expire them after seven days. Rebuild weights from retained examples on scheduled compaction so deletions remove learned influence too.
- Tie the new state to [Clear Playback History & Taste](../mobile/lib/screens/settings/settings_screen.dart). Increment the epoch, invalidate live sessions and in-flight profile/feed writes, delete learned state, decision rows, outcomes and personalized caches including `cache_built_home_v2` and `local_mix_v2_*`, then rebuild from permitted explicit preferences. Preserve favorites, playlists, downloads, onboarding choices and explicit blocks. Keep the separate history-only action clearly distinct. Verify Android backup and restore behavior before promising device-only retention.

## 6. Implementation C — a small model that learns while you listen

### C1. Inputs and update

Train one regularized logistic model per local profile. No user identifier or remote training service is needed. Begin with 16 features computed from information available at ranking time. Scale each to [0, 1], define a stable order and persist a feature version. Never include the current play's duration heard, its outcome, future likes, screen position or raw track ID as predictors.

| Slots | Values | Suggested transform |
| --- | --- | --- |
| 1–4 | Best rank in primary radio, secondary radio, related-only and artist search | `3 / (3 + rankZeroBased)`, zero if absent |
| 5–7 | Independent group count, artist affinity, local time-bucket affinity | Cap count at three and divide by three. For positive affinity use `a / (a + 5)`. |
| 8–10 | Artist graph proximity to anchor, current session artist match, same cluster as last enjoyed artist | Compress nonnegative edge with `a / (a + 5)`. Recency-weight recent enjoyed matches. Binary cluster flag. |
| 11–13 | Previously unheard recording, favorited artist evidence, derivative version flag | Binary values, based on known credits and local history. |
| 14–16 | Recent recording exposure, artist skip fatigue, past track completion evidence | Cap actual impressions in 24 hours at four and divide by four. Bound skip evidence. Smooth completion share as `(completes + 1) / (plays + 2)`. |

Use the latest five qualified listens within a 30-minute session for the short-term match. Weight each by `exp(-ageMinutes / 10)` and divide matched weight by total weight, returning zero for an empty session. Use the existing longer-term 21-day exponential decay for enduring taste. Expire session effects independently of the built Home cache.

```text
# Proposed online update, evaluated before each new label is learned
z = clamp(b + dot(w, x), -12, 12)
p = 1 / (1 + exp(-z))
error = exampleWeight * (label - p)
eta = 0.05 / sqrt(1 + learnedCount / 100)
b = clamp(b + eta * error, -5, 5)
for j in 0..15:
    w[j] = clamp(w[j] + eta * (error * x[j] - 0.001 * w[j]), -3, 3)
```

Initialize coefficients and intercept to zero. Use the stored decision features for the gradient with the latest valid weights. Evaluate the **saved pre-play prediction** for metrics. Reject non-finite values, wrong feature lengths and incompatible model versions. Store a last-known-good revision. On failure continue with the heuristic scorer without blocking playback.

**Unit-test check.** With zero weights, one input equal to 1 and the rest zero, a first positive example predicts 0.5. With weight 1 and learning rate 0.05, the intercept and matching coefficient each become 0.025. The next identical example predicts about 0.5125. A first negative example instead gives about 0.4875. Unknown outcomes cause no update.

### C2. Limit the model's influence

1. **Cold start:** serve the corrected rules. While there are fewer than 60 eligible outcomes, fewer than 10 examples of either class or fewer than seven distinct listening days, never use the model for ordering. These are minimum readiness checks, not statistical proof.
2. **Shadow:** freeze one candidate snapshot for both scorers. Log model predictions and baseline rankings locally. Make no additional catalog calls. Compare predictive loss against a smoothed historical positive rate and a simple artist-rate baseline. A better prediction on selected songs does not establish better ranking for unselected ones.
3. **Limited trial:** after the evaluation gates below pass, change only the ordering of near-tied Quick picks. Compute `confidence = min(1, eligibleCount / 300)`, `delta = 6 × confidence × (p - meanP)` where `meanP` is the candidate-pool mean prediction. Add delta to the rule score. Its absolute value cannot exceed six points. Keep the same safety filters and diversity pass. At confidence 0.5 and mean 0.50, a prediction of 0.80 contributes 0.90 points.
4. **Adaptation:** update after each eligible outcome, make the revised profile available to the next Home decision, and never reshuffle the current queue. Compare rolling performance over recent sessions. Fall back to rules when the learner becomes stale, invalid or consistently worse. If labels rarely accumulate, leave rules active. Do not loosen labeling just to activate ML.
5. **Later experiments:** test a separate autoplay model only after Home works. Keep the last queued song as its anchor, preserve same-cluster secondary logic and append-only queue extension. A contextual bandit is optional. It requires a defined exploration policy, logged choice probabilities and enough observations. Avoid randomizing the first slot in the initial release.

## 7. Verification and rollout

### Metrics that a developer can implement

| Metric | Definition | Decision it supports |
| --- | --- | --- |
| Useful starts per visit | Share of active Home visits with a visible Quick picks row and at least one direct qualified start from that row. Attribute a play by its original decision even if it ends after navigation. | Primary product metric. Track visits with no visible row separately to catch missing shelves. |
| Early skip rate | Intentional early skips divided by direct starts with known duration and a known terminal reason. Also report unknown and unlabeled shares. | Guard against misleading gains from missing labels. |
| Successful discovery | Distinct previously unheard recordings with a qualified listen per 100 eligible visits. Also count distinct artists. | Ensure novelty is useful and artist concentration stays reasonable. |
| Source yield | Newly eligible normalized recordings per provider call after reservations. Report by role, cache state and failure type. | Identify repeated or low-yield requests. Count retries and nested calls. |
| First-page repetition | Intersection of consecutive manual-refresh top-four keys divided by the smaller nonempty page size. Group by supply size. | Prevent repeated pulls from cycling the same songs. |
| Performance | p50 and p95 of warm paint, first four eligible picks, pull release to settled indicator, tap to ready playback, worker wait, rank CPU, bytes and provider calls. | Distinguish backend delay, local scoring and playback. Separate cold/warm, device tier and connection. |
| Learning | Pre-update log loss, Brier score, labeled coverage and calibration by prediction band. Clip probabilities away from zero and one for log loss. | Decide if a model is learning anything useful before letting it reorder picks. |

**Offline checks.** Split by decision time. Rebuild the candidate pool, caches, blocks, session state and feature vector using past data only. Apply outcomes only once they have actually arrived. Use identical snapshots for scorer comparisons. On controlled fixtures with known relevance, measure candidate recall and NDCG@10. On personal logs, report the observed chosen song's rank as a diagnostic. Unseen and unplayed songs have unknown relevance. Historical deterministic logs cannot provide an unbiased estimate of a different policy's lift.

**Live check.** With explicit opt-in, compare corrected rules against rules plus the bounded model. Randomize by listener where enough independent testers exist. For a single device, use balanced randomized day blocks, record the assignment once per block and compare matched weekdays. Keep training and candidate budgets identical. Report sample counts, uncertainty and carryover risk. Predefine a minimum meaningful improvement and calculate the needed sample from the baseline rate before rollout. If evidence is inconclusive, keep the model in shadow.

**Proposed engineering gates.** Verify on at least a lower-end and a midrange ARM64 device. Establish baseline traces first. Repeat each synthetic latency scenario at least 100 times with fixed inputs and a monotonic clock. These are proposed limits, not measured improvements.

- Zero muted/hidden tracks, duplicate recording violations, expired-generation writes, repeated model updates and changes to explicit queue order in regression fixtures.
- Zero duplicate same-seed radio calls caused by related fallback. No increase in median upstream calls per seeded Home load under matched fixtures. Track background tasks until completion.
- Warm cached Home p95 under 250 ms from Home request to first usable shelf, excluding process startup. Refresh p95 under 2.8 s to a coherent result or explicit retained-content state. Report fresh success separately so a timeout cannot count as a quality win.
- Rank 200 candidates in under 8 ms p95 on the target midrange device. No more than 5% regression in tap-to-ready p95. If the ranker misses, profile first.
- Promote the learner only with better held-out predictive performance, evidence of better useful starts in the live comparison, and no material regressions in early skips, successful discovery, technical failures or latency. Record uncertainty. A model that only improves a development fixture stays disabled.

### Delivery order and exit criteria

| Change | Files or component | Required evidence before advancing |
| --- | --- | --- |
| 1. Capture the baseline | Add fake catalog counters to `pc/tests/test_catalog_retrieval.py` and fake-clock planner fixtures to `mobile/test/`. Keep live diagnostics local and opt-in. | Reproduce Appendix A, a missing first source, an entirely filtered list and a slow secondary endpoint. Record per-layer calls and eligible yield. |
| 2. Fix retrieval | `catalog.py`, `android_api.py`, `MainActivity.kt`, `python_service.dart`, new `source_result.dart` | Related-only mode makes zero radio calls. Legacy desktop fallback still works. Test empty, sparse, malformed, duplicate and failed sources. A missing source never changes another role's weight. |
| 3. Schedule and merge | New `home_candidate_planner.dart`, `home_bloc.dart`, `home_feed.dart`, `recommender_service.dart` | One shared pull, bounded worker use, preserved scroll position, usable partial results, no stale mood overwrite, continued playback during refresh. |
| 4. Instrument choices | `database_service.dart`, `home_shelf.dart`, `shared_ui.dart`, `audio_event.dart`, `audio_bloc.dart` | Test new install, v1→v3, v2→v3, pause, seek, manual skip, automatic advance, retry, shuffle, same-ID replay, duplicate terminal callback and reset mid-write. Preserve user library data. |
| 5. Train in shadow | New `feature_encoder.dart`, `online_ranker.dart`, `model_store.dart` and a Python replay tool under `pc/tests/` or `tools/` | Matching Dart/Python vectors and updates within 1e-6, deterministic restart, corrupt-model fallback, no additional network calls and no changes to served order. |
| 6. Trial and decide | Quick picks only. Separate flags for corrected retrieval, recording, shadow scoring and live blending. | Report baseline and candidate results by cohort, sample sizes, uncertainty, failures and rollback rehearsal. Keep the corrected fetcher useful independently of ML. |

**Rollback.** Disable live blending first, then disable training or recording independently. Preserve explicit exclusions and resume the existing heuristic path. Roll back the planner separately if necessary. Keep the v3 database readable by the rollback build. Avoid a binary downgrade to a build that opens only schema v2. Version and invalidate incompatible cache entries. Do not delete a user's library to recover a model.

### Regression commands

Run from the repository root in PowerShell. The SQLite fixtures use a local Python process and an in-memory database. Each migration runs in its own process.

```powershell
Push-Location pc
try {
  python -m pytest -q tests/test_catalog_retrieval.py tests/test_recommendation_engine.py
} finally { Pop-Location }

Push-Location mobile
try {
  flutter test --no-pub
  foreach ($version in 0,1,2) {
    flutter test --no-pub --dart-define=START=$version tool/learning_sqlite_test.dart
  }
  flutter test --no-pub --dart-define=EMBER_PICK_TRIAL=true test/quick_picks_learning_test.dart
  flutter analyze --no-pub lib/screens/home lib/services/recommendations lib/services/recommender_service.dart lib/services/python_service.dart
  python tool/evaluate_picks.py
} finally { Pop-Location }
```

## Appendix A. Reproduce the duplicate lookup offline

From `pc/`, run the following Python with Ember's existing dependencies. The fake replaces the network client and calls the current production methods. It deliberately returns 26 radio results even for a requested minimum of 24. The last two numbers are overlap and new recordings respectively. After change 2, repeat in related-only mode and assert that the radio call count stays at one for the complete sequence.

```python
from ember.catalog import CatalogSource

class Fake:
    def __init__(self, n):
        self.n, self.calls = n, []
    def items(self, prefix, n):
        return [dict(videoId=prefix+str(i), title=prefix+str(i),
                     artists=[dict(name="Demo")]) for i in range(n)]
    def get_watch_playlist(self, videoId, limit, radio=False):
        self.calls.append("radio" if radio else "watch")
        if radio:
            return dict(tracks=self.items("R", 26))
        return {} if self.n is None else dict(related="tab")
    def get_song_related(self, related_id):
        self.calls.append("related")
        return [dict(contents=self.items("S", self.n))]

for n in [None, 3, 12]:
    cat = CatalogSource.__new__(CatalogSource)
    cat.api = Fake(n)
    radio = {t.video_id for t in cat.similar("demo")}
    related = {t.video_id for t in cat.song_related("demo", limit=24)}
    print(n, cat.api.calls, len(radio), len(related),
          len(radio & related), len(related - radio))
```

**Evidence.** The original synthetic cases above reproduced the duplicate lookup. The current Android path passes `allow_radio_fill=False`. The retrieval and profile suites cover 11 cases, and the Flutter suite covers 71. Separate checks exercise the SQLite migrations, reset, duplicate play handling and the experimental model gate. No real listening history was used to claim a quality gain.
