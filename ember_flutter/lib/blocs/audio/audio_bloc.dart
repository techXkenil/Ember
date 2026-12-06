import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:palette_generator/palette_generator.dart';

import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';

class AudioBloc extends Bloc<AudioEvent, AudioState> {
  final AndroidEqualizer equalizer = AndroidEqualizer();
  late final AudioPlayer player;

  // ignore: deprecated_member_use
  ConcatenatingAudioSource _playlist = ConcatenatingAudioSource(children: []);
  bool _isPreloading = false;
  bool _isRecoveringError = false;
  bool _isHandlingCompletion = false;
  bool _shouldBePlaying = false;
  bool _wakeLockHeld = false;
  int _queueGeneration = 0;
  DateTime _lastPositionProgressAt = DateTime.now();
  Duration _lastRecordedPosition = Duration.zero;
  final Map<String, int> _trackRetryCounts = {};
  final Map<String, Duration> _lastKnownPositions = {};

  // Play-session telemetry & live queue steering
  Map<String, String>? _sessionTrack;
  Map<String, String>? _lastEnjoyedTrack;
  int _sessionAccumulatedMs = 0;
  DateTime? _sessionPlayStartedAt;
  String _sessionSource = 'queue';

  // Storage of stream subs
  StreamSubscription? _currentIndexSub;
  StreamSubscription? _playerStateSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<PlayerException>? _errorSub;
  StreamSubscription<AudioDevicesChangedEvent>? _devicesChangedSub;
  Timer? _resumeSaveTimer;
  Timer? _stallWatchdogTimer;

  AudioBloc() : super(const AudioState()) {
    // Instantiate AudioPlayer without attaching AndroidEqualizer in AudioPipeline;
    // enabling android.media.audiofx.Equalizer by default conflicts with Bluetooth
    // A2DP/LE Audio offload and HAL routing on many Android devices, muting earbuds.
    // Configure generous Android buffering so lock-screen network dips don't stall playback.
    player = AudioPlayer(
      audioLoadConfiguration: const AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          minBufferDuration: Duration(seconds: 30),
          maxBufferDuration: Duration(seconds: 120),
          bufferForPlaybackDuration: Duration(milliseconds: 2500),
          bufferForPlaybackAfterRebufferDuration: Duration(seconds: 5),
        ),
      ),
    );

    _initAudioSession();
    _loadResumeState();

    _resumeSaveTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (player.playing && state.currentTrack != null) {
        DatabaseService.instance.saveResumeState(
            state.currentTrack!, player.position.inMilliseconds);
      }
    });

    _stallWatchdogTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _checkPlaybackStall();
    });

    on<AudioPlayQueue>(_onPlayQueue);
    on<AudioPause>((event, emit) {
      _shouldBePlaying = false;
      _syncWakeLock();
      player.pause();
      if (state.currentTrack != null) {
        DatabaseService.instance.saveResumeState(
            state.currentTrack!, player.position.inMilliseconds);
      }
    });
    on<AudioResume>((event, emit) async {
      _shouldBePlaying = true;
      _lastPositionProgressAt = DateTime.now();
      _syncWakeLock();
      if (player.audioSource == null &&
          state.currentTrack != null &&
          state.queue.isEmpty) {
        add(AudioPlayQueue([state.currentTrack!], startIndex: 0));
      } else if (player.processingState == ProcessingState.idle &&
          state.currentTrack != null) {
        final videoId = state.currentTrack!['videoId'];
        final idx = _currentQueueIndex();
        if (idx >= 0 && idx < state.queue.length) {
          add(
            AudioPlayQueue(
              state.queue,
              startIndex: idx,
              initialPosition: videoId != null ? _lastKnownPositions[videoId] : null,
            ),
          );
        }
      } else {
        final session = await AudioSession.instance;
        await session.setActive(true);
        await player.play();
      }
    });

    on<AudioSetResumeState>((event, emit) {
      emit(state.copyWith(
        currentTrack: event.track,
        resumePositionMs: event.positionMs,
      ));
    });

    on<AudioStop>((event, emit) {
      _shouldBePlaying = false;
      _syncWakeLock();
      return player.stop();
    });
    on<AudioClear>((event, emit) {
      _shouldBePlaying = false;
      _queueGeneration++;
      _lastKnownPositions.clear();
      _syncWakeLock();
      player.stop();
      emit(const AudioState());
    });
    on<AudioSeekToNext>(_onSeekToNext);
    on<AudioSeekToPrevious>(_onSeekToPrevious);
    on<AudioJumpToQueueIndex>(_onJumpToQueueIndex);

    // Internal state updates from streams
    on<AudioPlayerStateChanged>((event, emit) {
      final wasPlaying = state.playerState?.playing == true;
      emit(state.copyWith(playerState: event.playerState));
      if (event.playerState.playing) {
        _shouldBePlaying = true;
        _sessionPlayStartedAt ??= DateTime.now();
      } else {
        if (_sessionPlayStartedAt != null) {
          _sessionAccumulatedMs +=
              DateTime.now().difference(_sessionPlayStartedAt!).inMilliseconds;
          _sessionPlayStartedAt = null;
        }
        if (wasPlaying &&
            event.playerState.processingState == ProcessingState.ready) {
          // Genuine transition from playing -> paused (notification, earbuds, or audio focus).
          _shouldBePlaying = false;
        }
      }
      _syncWakeLock();
      if (event.playerState.processingState == ProcessingState.completed) {
        _handlePlaybackCompleted();
      } else if (event.playerState.processingState == ProcessingState.idle &&
          _shouldBePlaying &&
          !state.isFetchingStream &&
          !_isRecoveringError &&
          !_isHandlingCompletion &&
          player.audioSource != null &&
          state.currentTrack != null) {
        // Native player dropped to idle unexpectedly (e.g., lock-screen socket drop).
        _recoverCurrentTrack(forceRefresh: true);
      }
    });

    on<AudioCurrentIndexChanged>(_onCurrentIndexChanged);
    on<AudioDominantColorUpdated>((event, emit) {
      emit(state.copyWith(dominantColor: event.color));
    });

    on<AudioUpdateQueue>((event, emit) {
      emit(state.copyWith(queue: event.newQueue));
    });

    on<AudioPlayNext>(_onPlayNext);
    on<AudioAddToQueue>(_onAddToQueue);
    on<AudioToggleShuffle>(_onToggleShuffle);
    on<AudioCycleRepeatMode>(_onCycleRepeatMode);
    on<AudioReorderQueue>(_onReorderQueue);

    _currentIndexSub = player.currentIndexStream.listen((index) {
      add(AudioCurrentIndexChanged(index));
    });

    _playerStateSub = player.playerStateStream.listen((state) {
      add(AudioPlayerStateChanged(state));
    });

    _positionSub = player.positionStream.listen((position) {
      if (position != _lastRecordedPosition) {
        _lastRecordedPosition = position;
        _lastPositionProgressAt = DateTime.now();
      }
      final videoId = state.currentTrack?['videoId'];
      if (videoId != null && position > Duration.zero && player.playing) {
        _lastKnownPositions[videoId] = position;
      }
    });

    _errorSub = player.errorStream.listen(_onPlayerError);
  }

  Future<void> _initAudioSession() async {
    try {
      final session = await AudioSession.instance;
      if (!session.isConfigured) {
        await session.configure(const AudioSessionConfiguration.music());
      }
      _devicesChangedSub =
          session.devicesChangedEventStream.listen((event) async {
        final hasAddedOutput = event.devicesAdded.any(
          (device) => device.isOutput,
        );
        if (hasAddedOutput && !isClosed && player.playing) {
          await session.setActive(true);
        }
      });
    } catch (e) {
      debugPrint("Error initializing AudioSession: $e");
    }
  }

  Future<void> _loadResumeState() async {
    final resumeState = await DatabaseService.instance.getResumeState();
    if (resumeState != null &&
        state.currentTrack == null &&
        state.queue.isEmpty) {
      final track = resumeState['track'] as Map<String, String>;
      final positionMs = resumeState['positionMs'] as int;
      add(AudioSetResumeState(track, positionMs));
      if (track['artworkUrl'] != null && track['artworkUrl']!.isNotEmpty) {
        _updatePalette(track['artworkUrl']!);
      }
    }
  }

  @override
  Future<void> close() {
    _flushSessionTelemetry(steerQueue: false);
    _currentIndexSub?.cancel();
    _playerStateSub?.cancel();
    _positionSub?.cancel();
    _errorSub?.cancel();
    _devicesChangedSub?.cancel();
    _resumeSaveTimer?.cancel();
    _stallWatchdogTimer?.cancel();
    _shouldBePlaying = false;
    PythonService.setPlaybackWakeLock(false);
    if (state.currentTrack != null) {
      DatabaseService.instance
          .saveResumeState(state.currentTrack!, player.position.inMilliseconds);
    }
    player.dispose();
    return super.close();
  }

  void _syncWakeLock({bool forceFetching = false}) {
    final processing = player.processingState;
    final wantLock = forceFetching ||
        _shouldBePlaying ||
        state.isFetchingStream ||
        player.playing ||
        processing == ProcessingState.loading ||
        processing == ProcessingState.buffering;
    if (wantLock != _wakeLockHeld) {
      _wakeLockHeld = wantLock;
      PythonService.setPlaybackWakeLock(wantLock);
    }
  }

  int _currentQueueIndex() {
    final track = state.currentTrack;
    if (track == null || state.queue.isEmpty) return -1;
    if (player.audioSource != null && player.currentIndex != null) {
      final candidate = state.nativeIndexOffset + player.currentIndex!;
      if (candidate >= 0 &&
          candidate < state.queue.length &&
          state.queue[candidate]['videoId'] == track['videoId']) {
        return candidate;
      }
    }
    return state.queue.indexWhere((t) => t['videoId'] == track['videoId']);
  }

  void _checkPlaybackStall() {
    if (isClosed ||
        !_shouldBePlaying ||
        state.isFetchingStream ||
        _isRecoveringError ||
        _isHandlingCompletion ||
        state.currentTrack == null) {
      return;
    }

    final proc = player.processingState;
    if (proc == ProcessingState.idle && player.audioSource != null) {
      _recoverCurrentTrack(forceRefresh: true);
      return;
    }

    if ((proc == ProcessingState.buffering || proc == ProcessingState.loading) &&
        DateTime.now().difference(_lastPositionProgressAt) >
            const Duration(seconds: 18)) {
      _recoverCurrentTrack(forceRefresh: true);
    }
  }

  Future<void> _recoverCurrentTrack({bool forceRefresh = true}) async {
    if (isClosed || _isRecoveringError || state.queue.isEmpty) return;
    _isRecoveringError = true;
    try {
      final currQueueIndex = _currentQueueIndex();
      if (currQueueIndex < 0 || currQueueIndex >= state.queue.length) return;
      final track = state.queue[currQueueIndex];
      final videoId = track['videoId'];
      final savedPos =
          videoId != null ? (_lastKnownPositions[videoId] ?? player.position) : player.position;

      if (videoId != null && (_trackRetryCounts[videoId] ?? 0) < 3) {
        final attempt = (_trackRetryCounts[videoId] ?? 0) + 1;
        _trackRetryCounts[videoId] = attempt;
        if (forceRefresh) {
          await PythonService.invalidateStreamUrl(videoId);
        }
        await Future.delayed(Duration(milliseconds: 600 * attempt));
        if (!isClosed && _shouldBePlaying) {
          _lastPositionProgressAt = DateTime.now();
          add(
            AudioPlayQueue(
              state.queue,
              startIndex: currQueueIndex,
              initialPosition:
                  savedPos > const Duration(seconds: 2) ? savedPos : Duration.zero,
              isRecovery: true,
            ),
          );
          return;
        }
      }

      if (currQueueIndex + 1 < state.queue.length && !isClosed && _shouldBePlaying) {
        add(AudioPlayQueue(state.queue, startIndex: currQueueIndex + 1));
      }
    } finally {
      _isRecoveringError = false;
    }
  }

  Future<void> _updatePalette(String url) async {
    try {
      final palette = await PaletteGenerator.fromImageProvider(
        NetworkImage(url),
      );
      final dominantColor =
          palette.dominantColor?.color ?? palette.mutedColor?.color;
      if (dominantColor != null && !isClosed) {
        add(AudioDominantColorUpdated(dominantColor));
      }
    } catch (e) {
      // Ignored
    }
  }

  void _beginSessionTelemetry(Map<String, String> track, {String source = 'queue'}) {
    if (_sessionTrack?['videoId'] == track['videoId']) return;
    _flushSessionTelemetry(steerQueue: true);
    _sessionTrack = track;
    _sessionAccumulatedMs = 0;
    _sessionPlayStartedAt = player.playing ? DateTime.now() : null;
    _sessionSource = source;
  }

  void _flushSessionTelemetry({required bool steerQueue}) {
    final track = _sessionTrack;
    if (track == null) return;
    if (_sessionPlayStartedAt != null) {
      _sessionAccumulatedMs +=
          DateTime.now().difference(_sessionPlayStartedAt!).inMilliseconds;
      _sessionPlayStartedAt = null;
    }
    final playedMs = _sessionAccumulatedMs;
    final durationMs = player.duration?.inMilliseconds ?? 0;
    final src = _sessionSource;
    _sessionTrack = null;
    _sessionAccumulatedMs = 0;
    if (playedMs < 1500) return;

    RecommenderService.instance
        .recordPlaybackTelemetry(
      track: track,
      playedMs: playedMs,
      durationMs: durationMs,
      source: src,
    )
        .then((skippedEarly) {
      if (!skippedEarly && playedMs >= 20000) {
        _lastEnjoyedTrack = track;
      }
      if (skippedEarly && steerQueue && !isClosed && state.queue.isNotEmpty) {
        final anchor = _lastEnjoyedTrack;
        if (anchor != null &&
            anchor['videoId'] != null &&
            anchor['videoId'] != track['videoId']) {
          // Drop un-queued tail items beyond what is already buffered in ExoPlayer
          // and steer upcoming radio from the last enjoyed track.
          final keepCount =
              (state.nativeIndexOffset + _playlist.length).clamp(0, state.queue.length);
          final trimmedQueue = state.queue.sublist(0, keepCount);
          _checkAndLoadRadio(
            baseQueue: trimmedQueue,
            overrideSeed: anchor,
          );
        }
      }
    }).catchError((_) {});
  }

  Future<void> _onPlayQueue(
    AudioPlayQueue event,
    Emitter<AudioState> emit,
  ) async {
    final gen = ++_queueGeneration;
    if (!event.isRecovery) {
      _trackRetryCounts.clear();
    }
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    _syncWakeLock(forceFetching: true);

    final queue = List<Map<String, String>>.from(event.tracks);
    final offset = event.startIndex;
    if (offset < 0 || offset >= queue.length) return;
    final currentTrack = queue[offset];
    if (!event.isRecovery) {
      _beginSessionTelemetry(currentTrack, source: 'queue');
      // Silence previous song immediately while AudioService remains foreground-alive
      // so audio matches the newly tapped song card right away.
      if (player.playing) {
        await player.pause();
      }
    }
    final videoId = currentTrack['videoId'];
    final resumeMs = (state.currentTrack?['videoId'] == videoId)
        ? state.resumePositionMs
        : null;
    final startPosition = event.initialPosition ??
        ((resumeMs != null && resumeMs > 0)
            ? Duration(milliseconds: resumeMs)
            : Duration.zero);

    emit(
      state.copyWithNullified(dominantColor: true).copyWith(
            queue: queue,
            nativeIndexOffset: offset,
            currentTrack: currentTrack,
            resumePositionMs: 0,
            isFetchingStream: true,
          ),
    );

    if (currentTrack['artworkUrl'] != null &&
        currentTrack['artworkUrl']!.isNotEmpty) {
      _updatePalette(currentTrack['artworkUrl']!);
    }

    // Do NOT call player.stop() before resolving the stream URL: stopping
    // transitions AudioService into ProcessingState.idle and triggers stopSelf(),
    // which Android 12+ blocks from restarting once the phone screen is locked.
    final firstSource = await _createAudioSource(
      currentTrack,
      forceRefresh: event.isRecovery,
    );

    if (isClosed || gen != _queueGeneration) {
      emit(state.copyWith(isFetchingStream: false));
      return;
    }

    if (firstSource != null) {
      // ignore: deprecated_member_use
      final newPlaylist = ConcatenatingAudioSource(children: [firstSource]);
      _playlist = newPlaylist;
      try {
        await player.setAudioSource(
          newPlaylist,
          initialPosition: startPosition,
        );
        emit(state.copyWith(isFetchingStream: false));
        _lastPositionProgressAt = DateTime.now();
        final session = await AudioSession.instance;
        await session.setActive(true);
        _syncWakeLock();
        player.play();
        // Preload next tracks safely for this queue generation
        _preloadNext(offset + 1, queueOverride: queue, generation: gen);
        return;
      } catch (e) {
        debugPrint("Error preparing/playing audio source for $videoId: $e");
        emit(state.copyWith(isFetchingStream: false));
        if (videoId != null && (_trackRetryCounts[videoId] ?? 0) < 3) {
          final attempt = (_trackRetryCounts[videoId] ?? 0) + 1;
          _trackRetryCounts[videoId] = attempt;
          await PythonService.invalidateStreamUrl(videoId);
          await Future.delayed(Duration(milliseconds: 700 * attempt));
          if (!isClosed && gen == _queueGeneration && _shouldBePlaying) {
            add(
              AudioPlayQueue(
                queue,
                startIndex: offset,
                initialPosition: startPosition,
                isRecovery: true,
              ),
            );
            return;
          }
        }
      }
    } else {
      emit(state.copyWith(isFetchingStream: false));
      if (videoId != null && (_trackRetryCounts[videoId] ?? 0) < 2) {
        final attempt = (_trackRetryCounts[videoId] ?? 0) + 1;
        _trackRetryCounts[videoId] = attempt;
        await PythonService.invalidateStreamUrl(videoId);
        await Future.delayed(Duration(milliseconds: 900 * attempt));
        if (!isClosed && gen == _queueGeneration && _shouldBePlaying) {
          add(
            AudioPlayQueue(
              queue,
              startIndex: offset,
              initialPosition: startPosition,
              isRecovery: true,
            ),
          );
          return;
        }
      }
    }

    if (offset + 1 < queue.length &&
        !isClosed &&
        gen == _queueGeneration &&
        _shouldBePlaying) {
      add(AudioPlayQueue(queue, startIndex: offset + 1));
    } else {
      _shouldBePlaying = false;
      _syncWakeLock();
    }
  }

  Future<void> _onCurrentIndexChanged(
    AudioCurrentIndexChanged event,
    Emitter<AudioState> emit,
  ) async {
    final index = event.index;
    if (index != null && state.queue.isNotEmpty) {
      final queueIndex = state.nativeIndexOffset + index;
      if (queueIndex < state.queue.length) {
        final track = state.queue[queueIndex];
        _beginSessionTelemetry(track, source: 'autoplay');

        emit(
          state
              .copyWithNullified(dominantColor: true)
              .copyWith(currentTrack: track),
        );

        if (track['artworkUrl'] != null && track['artworkUrl']!.isNotEmpty) {
          _updatePalette(track['artworkUrl']!);
        }

        // Ensure gapless playback by preloading the next 3 tracks instead of just 1
        _preloadNext(queueIndex + 1);
      }
    }
  }

  Future<void> _onSeekToNext(
    AudioSeekToNext event,
    Emitter<AudioState> emit,
  ) async {
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    _syncWakeLock();
    if (player.hasNext) {
      await player.seekToNext();
      if (!player.playing) {
        final session = await AudioSession.instance;
        await session.setActive(true);
        player.play();
      }
      return;
    }
    final currNative = player.currentIndex ?? 0;
    final nextQueueIndex = state.nativeIndexOffset + currNative + 1;
    var activeQueue = state.queue;
    if (nextQueueIndex >= activeQueue.length) {
      activeQueue = await _checkAndLoadRadio(baseQueue: activeQueue);
    }
    if (nextQueueIndex < activeQueue.length && !isClosed) {
      add(AudioPlayQueue(activeQueue, startIndex: nextQueueIndex));
    }
  }

  Future<void> _onSeekToPrevious(
    AudioSeekToPrevious event,
    Emitter<AudioState> emit,
  ) async {
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    _syncWakeLock();
    if (player.hasPrevious) {
      await player.seekToPrevious();
      if (!player.playing) {
        final session = await AudioSession.instance;
        await session.setActive(true);
        player.play();
      }
    } else if (state.nativeIndexOffset > 0) {
      add(
        AudioPlayQueue(state.queue, startIndex: state.nativeIndexOffset - 1),
      );
    } else if (player.position > const Duration(seconds: 2)) {
      await player.seek(Duration.zero);
    }
  }

  Future<void> _onJumpToQueueIndex(
    AudioJumpToQueueIndex event,
    Emitter<AudioState> emit,
  ) async {
    final targetIndex = event.targetIndex;
    if (targetIndex < 0 || targetIndex >= state.queue.length) return;

    if (targetIndex >= state.nativeIndexOffset &&
        targetIndex < (state.nativeIndexOffset + _playlist.length)) {
      final nativeIndex = targetIndex - state.nativeIndexOffset;
      await player.seek(Duration.zero, index: nativeIndex);
    } else {
      add(AudioPlayQueue(state.queue, startIndex: targetIndex));
    }
  }

  Future<void> _onPlayNext(
    AudioPlayNext event,
    Emitter<AudioState> emit,
  ) async {
    if (state.queue.isEmpty || state.currentTrack == null) {
      add(AudioPlayQueue([event.track], startIndex: 0));
      return;
    }

    final currNative = player.currentIndex ?? 0;
    final currQueue = state.nativeIndexOffset + currNative;
    final insertQueueIndex = (currQueue + 1).clamp(0, state.queue.length);
    final insertNativeIndex = (currNative + 1).clamp(0, _playlist.length);

    final newQueue = List<Map<String, String>>.from(state.queue);
    newQueue.insert(insertQueueIndex, event.track);
    emit(state.copyWith(queue: newQueue));

    final source = await _createAudioSource(event.track);
    if (source != null) {
      // ignore: deprecated_member_use
      await _playlist.insert(insertNativeIndex, source);
    }
  }

  Future<void> _onAddToQueue(
    AudioAddToQueue event,
    Emitter<AudioState> emit,
  ) async {
    if (state.queue.isEmpty || state.currentTrack == null) {
      add(AudioPlayQueue([event.track], startIndex: 0));
      return;
    }

    final newQueue = List<Map<String, String>>.from(state.queue)
      ..add(event.track);
    emit(state.copyWith(queue: newQueue));

    // If preloading is near the end, ensure next track is queued
    _preloadNext(state.nativeIndexOffset + _playlist.length);
  }

  Future<AudioSource?> _createAudioSource(
    Map<String, String> track, {
    bool forceRefresh = false,
  }) async {
    final videoId = track['videoId'];
    if (videoId == null) return null;

    try {
      // Offline/Local check first
      final dbDownload = await DatabaseService.instance.getDownload(videoId);
      String? audioUrl;

      if (dbDownload != null) {
        audioUrl = 'file://${dbDownload['filePath']}';
      } else {
        final infoResult = await PythonService.getStreamUrl(
          videoId,
          forceRefresh: forceRefresh,
        );
        if (infoResult is Success<Map<String, String?>>) {
          audioUrl = infoResult.data['url'];
        }
      }

      if (audioUrl != null && audioUrl.isNotEmpty) {
        Uri? artUri;
        if (track['artworkUrl'] != null && track['artworkUrl']!.isNotEmpty) {
          artUri = Uri.tryParse(track['artworkUrl']!);
        }
        return AudioSource.uri(
          Uri.parse(audioUrl),
          tag: MediaItem(
            id: videoId,
            album: 'Ember Music',
            artist: track['artist'] ?? 'Unknown Artist',
            title: track['title'] ?? 'Unknown',
            artUri: artUri,
          ),
        );
      }
    } catch (e) {
      debugPrint("Error fetching track url for Queue: $e");
    }
    return null;
  }

  Future<void> _onPlayerError(PlayerException error) async {
    if (isClosed || _isRecoveringError || state.isFetchingStream) return;
    _isRecoveringError = true;
    try {
      final currNative = error.index ?? player.currentIndex ?? 0;
      final currQueueIndex = state.nativeIndexOffset + currNative;
      if (currQueueIndex < 0 || currQueueIndex >= state.queue.length) return;

      final track = state.queue[currQueueIndex];
      final videoId = track['videoId'];
      final resumePos =
          (videoId != null ? _lastKnownPositions[videoId] : null) ?? player.position;
      debugPrint(
        "Player error (${error.code}: ${error.message}) on $videoId at ${resumePos.inSeconds}s",
      );

      if (videoId != null && (_trackRetryCounts[videoId] ?? 0) < 3) {
        final attempt = (_trackRetryCounts[videoId] ?? 0) + 1;
        _trackRetryCounts[videoId] = attempt;
        await PythonService.invalidateStreamUrl(videoId);
        await Future.delayed(Duration(milliseconds: 700 * attempt));
        if (!isClosed) {
          _lastPositionProgressAt = DateTime.now();
          add(
            AudioPlayQueue(
              state.queue,
              startIndex: currQueueIndex,
              initialPosition: resumePos > const Duration(seconds: 2)
                  ? resumePos
                  : Duration.zero,
              isRecovery: true,
            ),
          );
          return;
        }
      }

      if (currQueueIndex + 1 < state.queue.length && !isClosed) {
        add(AudioPlayQueue(state.queue, startIndex: currQueueIndex + 1));
      }
    } finally {
      _isRecoveringError = false;
    }
  }

  Future<void> _handlePlaybackCompleted() async {
    if (isClosed || _isHandlingCompletion) return;
    _isHandlingCompletion = true;
    final gen = _queueGeneration;
    try {
      final currNative = player.currentIndex ?? 0;
      final nextQueueIndex = state.nativeIndexOffset + currNative + 1;
      var activeQueue = state.queue;

      if (nextQueueIndex >= activeQueue.length) {
        activeQueue = await _checkAndLoadRadio(baseQueue: activeQueue);
      }

      if (isClosed || gen != _queueGeneration || !_shouldBePlaying) return;

      if (nextQueueIndex < activeQueue.length) {
        if (nextQueueIndex < state.nativeIndexOffset + _playlist.length) {
          final targetNative = nextQueueIndex - state.nativeIndexOffset;
          await player.seek(Duration.zero, index: targetNative);
          final session = await AudioSession.instance;
          await session.setActive(true);
          player.play();
        } else {
          add(AudioPlayQueue(activeQueue, startIndex: nextQueueIndex));
        }
      } else if (state.loopMode == LoopMode.all && activeQueue.isNotEmpty) {
        add(AudioPlayQueue(activeQueue, startIndex: 0));
      } else {
        _shouldBePlaying = false;
        _syncWakeLock();
      }
    } finally {
      _isHandlingCompletion = false;
    }
  }

  Future<void> _onToggleShuffle(
    AudioToggleShuffle event,
    Emitter<AudioState> emit,
  ) async {
    final nextShuffle = !state.shuffleEnabled;
    emit(state.copyWith(shuffleEnabled: nextShuffle));

    if (nextShuffle && state.queue.length > 2) {
      final currIdx = _currentQueueIndex();
      if (currIdx >= 0 && currIdx + 1 < state.queue.length) {
        final head = state.queue.sublist(0, currIdx + 1);
        final tail = state.queue.sublist(currIdx + 1)..shuffle();
        final newQueue = [...head, ...tail];
        emit(state.copyWith(queue: newQueue));
        // Trim upcoming preloaded native items beyond current so shuffled order plays next
        final currNative = player.currentIndex ?? 0;
        if (_playlist.length > currNative + 1) {
          // ignore: deprecated_member_use
          await _playlist.removeRange(currNative + 1, _playlist.length);
        }
        _preloadNext(currIdx + 1, queueOverride: newQueue);
      }
    }
  }

  Future<void> _onCycleRepeatMode(
    AudioCycleRepeatMode event,
    Emitter<AudioState> emit,
  ) async {
    final LoopMode nextMode;
    switch (state.loopMode) {
      case LoopMode.off:
        nextMode = LoopMode.all;
        break;
      case LoopMode.all:
        nextMode = LoopMode.one;
        break;
      case LoopMode.one:
        nextMode = LoopMode.off;
        break;
    }
    await player.setLoopMode(nextMode);
    emit(state.copyWith(loopMode: nextMode));
  }

  Future<void> _onReorderQueue(
    AudioReorderQueue event,
    Emitter<AudioState> emit,
  ) async {
    if (event.oldIndex < 0 || event.oldIndex >= state.queue.length) return;
    int newIndex = event.newIndex;
    if (event.oldIndex < newIndex) newIndex -= 1;
    if (newIndex < 0 || newIndex >= state.queue.length) return;
    if (event.oldIndex == newIndex) return;

    final currIdx = _currentQueueIndex();
    final updated = List<Map<String, String>>.from(state.queue);
    final moved = updated.removeAt(event.oldIndex);
    updated.insert(newIndex, moved);

    int newOffset = state.nativeIndexOffset;
    if (event.oldIndex == currIdx) {
      // Tracked item moved
      newOffset = state.nativeIndexOffset;
    } else if (event.oldIndex < state.nativeIndexOffset &&
        newIndex >= state.nativeIndexOffset) {
      newOffset = (state.nativeIndexOffset - 1).clamp(0, updated.length - 1);
    } else if (event.oldIndex >= state.nativeIndexOffset &&
        newIndex < state.nativeIndexOffset) {
      newOffset = (state.nativeIndexOffset + 1).clamp(0, updated.length - 1);
    }

    emit(state.copyWith(queue: updated, nativeIndexOffset: newOffset));

    final currNative = player.currentIndex ?? 0;
    if (_playlist.length > currNative + 1) {
      // ignore: deprecated_member_use
      await _playlist.removeRange(currNative + 1, _playlist.length);
      final liveCurr = _currentQueueIndex();
      if (liveCurr >= 0) {
        _preloadNext(liveCurr + 1, queueOverride: updated);
      }
    }
  }

  Future<bool> _addTrackToPlaylist(
    int index,
    List<Map<String, String>> currentQueue, {
    required int generation,
    // ignore: deprecated_member_use
    required ConcatenatingAudioSource targetPlaylist,
  }) async {
    if (isClosed ||
        generation != _queueGeneration ||
        !identical(targetPlaylist, _playlist) ||
        index >= currentQueue.length) {
      return false;
    }

    final track = currentQueue[index];
    var audioSource = await _createAudioSource(track);
    audioSource ??= await _createAudioSource(track, forceRefresh: true);
    if (isClosed ||
        generation != _queueGeneration ||
        !identical(targetPlaylist, _playlist)) {
      return false;
    }
    if (audioSource != null) {
      // ignore: deprecated_member_use
      await targetPlaylist.add(audioSource);
      return true;
    }
    return false;
  }

  Future<void> _preloadNext(
    int nextIndexBase, {
    List<Map<String, String>>? queueOverride,
    int? generation,
  }) async {
    final gen = generation ?? _queueGeneration;
    final targetPlaylist = _playlist;
    if (_isPreloading || isClosed || gen != _queueGeneration) return;
    _isPreloading = true;
    try {
      var activeQueue = queueOverride ?? state.queue;

      // Check if we are nearing the end of the explicit queue dynamically.
      if (nextIndexBase + 2 >= activeQueue.length) {
        activeQueue = await _checkAndLoadRadio(baseQueue: activeQueue);
      }

      if (isClosed ||
          gen != _queueGeneration ||
          !identical(targetPlaylist, _playlist)) {
        return;
      }

      // Keep up to 3 upcoming tracks queued in _playlist without breaking early
      // when _playlist already contains prefetched tracks ahead of nextIndexBase.
      var nextToAppend = state.nativeIndexOffset + targetPlaylist.length;
      while (!isClosed &&
          gen == _queueGeneration &&
          identical(targetPlaylist, _playlist) &&
          nextToAppend < activeQueue.length &&
          nextToAppend < nextIndexBase + 3) {
        final added = await _addTrackToPlaylist(
          nextToAppend,
          activeQueue,
          generation: gen,
          targetPlaylist: targetPlaylist,
        );
        if (!added) break;
        nextToAppend = state.nativeIndexOffset + targetPlaylist.length;
      }
    } finally {
      _isPreloading = false;
    }
  }

  Future<List<Map<String, String>>> _checkAndLoadRadio({
    List<Map<String, String>>? baseQueue,
    Map<String, String>? overrideSeed,
  }) async {
    final activeQueue = baseQueue ?? state.queue;
    if (activeQueue.isEmpty) return activeQueue;

    final seedTrack = overrideSeed ?? activeQueue.last;
    final videoId = seedTrack['videoId'];
    if (videoId == null || videoId.isEmpty) return activeQueue;

    final seedIds = <String>[videoId];
    final enjoyedId = _lastEnjoyedTrack?['videoId'];
    if (enjoyedId != null && enjoyedId.isNotEmpty && enjoyedId != videoId) {
      seedIds.add(enjoyedId);
    }
    final activeIds = activeQueue
        .map((e) => e['videoId'] ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();

    try {
      final recommendedTracks =
          await RecommenderService.instance.getRecommendations(
        seedIds,
        currentArtist: seedTrack['artist'] ?? state.currentTrack?['artist'],
        excludeIds: activeIds,
        limit: 16,
      );
      if (recommendedTracks.isNotEmpty) {
        final newTracks = recommendedTracks
            .where((t) => !activeIds.contains(t['videoId']))
            .toList();

        if (newTracks.isNotEmpty) {
          final updatedQueue = List<Map<String, String>>.from(activeQueue)
            ..addAll(newTracks.take(12));
          if (!isClosed) {
            _internalEmitQueueUpdate(updatedQueue);
          }
          return updatedQueue;
        }
      }
    } catch (e) {
      debugPrint("Autoplay fetch error: $e");
    }
    return activeQueue;
  }

  // A helper method if we need to emit explicitly from inside an async background op safely.
  // Note: standard BLoC says all emits must be from on<Event>, so we should properly add an event.
  // Let's refactor this slightly by just appending to the state using a custom event.
  void _internalEmitQueueUpdate(List<Map<String, String>> newQueue) {
    add(AudioUpdateQueue(newQueue));
  }
}
