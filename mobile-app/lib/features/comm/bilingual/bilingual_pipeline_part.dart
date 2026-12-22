part of 'bilingual_controller.dart';

mixin _BilingualPipelineMixin on _BilingualControllerBase {
  bool get _isSpeakerPttPaused {
    final ag = _identity?.audioGeneration;
    return ag != null
        ? isSpeakerPttPlaybackPausedFor(ag)
        : isSpeakerPttPlaybackPaused;
  }

  /// Synchronously stops Whisper pacer and scrubs queued playback when
  /// speakerphone PTT capture begins (Codex R1 P0-4).
  void pauseForSpeakerPtt() {
    if (_disposed) return;
    _stopPacer();
    _clearAndZeroAudioBuffers();
  }

  /// Actively resumes Whisper pacer after Speaker PTT ends even when no new
  /// raw downlink PCM arrives (Codex R2 P1-5).
  void resumeAfterSpeakerPtt() {
    if (_disposed || !state.isActive || _isSpeakerPttPaused) return;
    if (state.receiveMode != BilingualReceiveMode.whisper) return;
    final audioCtrl = ref.read(vowifiAudioProvider.notifier);
    if (!_routeSafe ||
        !audioCtrl.isRouteSafe ||
        audioCtrl.routeEpoch != _boundRouteEpoch) {
      return;
    }
    if (!_pacerRunning) _startPacer(_gen);
  }

  void _handleServerEvent(int myGen, GeminiServerEvent event) {
    if (!_isActiveGen(myGen)) return;
    switch (event) {
      case GeminiSetupCompleteEvent():
        return;
      case GeminiInputTranscriptEvent():
        _appendTranscript(isOriginal: true, chunk: event.text);
      case GeminiOutputTranscriptEvent():
        _appendTranscript(isOriginal: false, chunk: event.text);
      case GeminiAudioChunkEvent():
        if (state.receiveMode != BilingualReceiveMode.whisper ||
            !_routeSafe ||
            _isSpeakerPttPaused) {
          return;
        }
        final Uint8List callRatePcm;
        try {
          final resampler = _getOrRebuildWhisperResampler(event.sampleRateHz);
          callRatePcm = resampler.process(event.pcm16Le);
        } on Object {
          return;
        }
        final ring = _whisperRing;
        if (ring != null && callRatePcm.isNotEmpty && _routeSafe) {
          final dropped = ring.write(callRatePcm);
          if (dropped > 0) {
            _overflowStreak++;
            if (_overflowStreak >= _maxOverflowDropsBeforeDegrade) {
              _stopPacer();
              _clearAndZeroAudioBuffers();
              unawaited(_safeFlushNative());
              state = state.copyWith(
                receiveMode: BilingualReceiveMode.subtitlesOnly,
                errorKind: BilingualErrorKind.queueOverflowDegraded,
                errorText: sanitizeBilingualError(
                  BilingualErrorKind.queueOverflowDegraded,
                ),
              );
              return;
            }
          } else {
            _overflowStreak = 0;
          }
          if (!_prebufferReady &&
              ring.bufferedBytes >=
                  _BilingualControllerBase._bytesForMs(
                    _boundCallRate,
                    _whisperPrebufferMs,
                  )) {
            _prebufferReady = true;
          }
        }
      case GeminiTurnCompleteEvent():
        _turnCompletePendingDrain = _whisperRing != null && !_whisperRing!.isEmpty;
        _finalizeCurrentBubble();
        _turnSeq++;
        _currentTurnHasBubble = false;
      case GeminiInterruptedEvent():
        _finalizeCurrentBubble();
        _turnSeq++;
        _currentTurnHasBubble = false;
        if (state.receiveMode == BilingualReceiveMode.whisper) {
          _whisperRing?.clearAndZero();
          _whisperToCallRate?.reset();
          _prebufferReady = false;
          _turnCompletePendingDrain = false;
          unawaited(_safeFlushNative());
        }
      case GeminiGoAwayEvent():
        stopSession(
          reason: sanitizeBilingualError(BilingualErrorKind.serverGoAway),
          errorKind: BilingualErrorKind.serverGoAway,
          flushNative: true,
        );
      case GeminiUnknownEvent():
        return;
    }
  }

  PcmResampler _getOrRebuildWhisperResampler(int serverRate) {
    final existing = _whisperToCallRate;
    if (existing != null && existing.inputRate == serverRate) {
      return existing;
    }
    final next = PcmResampler(inputRate: serverRate, outputRate: _boundCallRate);
    _whisperToCallRate = next;
    return next;
  }

  static int _safeSplitEnd(String s, int start, int maxLen) {
    var end = min(s.length, start + maxLen);
    if (end < s.length &&
        end > start &&
        (s.codeUnitAt(end - 1) & 0xFC00) == 0xD800 &&
        (s.codeUnitAt(end) & 0xFC00) == 0xDC00) {
      end--;
    }
    return end;
  }

  void _appendTranscript({required bool isOriginal, required String chunk}) {
    if (chunk.isEmpty) return;
    const maxBubbleChars = 2000;
    final list = List<BilingualBubble>.from(state.bubbles);
    var offset = 0;
    while (offset < chunk.length) {
      final prev =
          (_currentTurnHasBubble && list.isNotEmpty && !list.last.finalized)
              ? list.last
              : null;
      if (prev != null) {
        final existing = isOriginal ? prev.originalText : prev.translatedText;
        final avail = maxBubbleChars - existing.length;
        if (avail > 0) {
          final end = _safeSplitEnd(chunk, offset, avail);
          if (end > offset) {
            final joined = _mergeText(existing, chunk.substring(offset, end));
            final doneHere = end < chunk.length;
            list[list.length - 1] = isOriginal
                ? prev.copyWith(originalText: joined, finalized: doneHere)
                : prev.copyWith(translatedText: joined, finalized: doneHere);
            offset = end;
            continue;
          }
        }
        list[list.length - 1] = prev.copyWith(finalized: true);
      }
      final end = _safeSplitEnd(chunk, offset, maxBubbleChars);
      final piece = chunk.substring(offset, end);
      final hasMore = end < chunk.length;
      _currentTurnHasBubble = !hasMore;
      list.add(
        BilingualBubble(
          id: 'b_${++_bubbleSeq}',
          turnId: _turnSeq,
          isPeer: true,
          langPair: state.config.langPairLabel,
          originalText: isOriginal ? piece : '',
          translatedText: isOriginal ? '' : piece,
          timestampMs: _clock.elapsedMs,
          finalized: hasMore,
        ),
      );
      offset = end;
    }
    if (list.length > BilingualState.maxBubbles) {
      list.removeRange(0, list.length - BilingualState.maxBubbles);
    }
    state = state.copyWith(bubbles: List<BilingualBubble>.unmodifiable(list));
  }

  void _finalizeCurrentBubble() {
    if (!_currentTurnHasBubble || state.bubbles.isEmpty) return;
    final list = List<BilingualBubble>.from(state.bubbles);
    list[list.length - 1] = list.last.copyWith(finalized: true);
    state = state.copyWith(bubbles: List<BilingualBubble>.unmodifiable(list));
  }

  void _startPacer(int myGen) {
    _stopPacer();
    if (!_isActiveGen(myGen) ||
        state.receiveMode != BilingualReceiveMode.whisper) {
      return;
    }
    _pacerRunning = true;
    _nextTickMs = _clock.elapsedMs + _pacerFrameMs;
    _scheduleNextTick(myGen);
  }

  void _scheduleNextTick(int myGen) {
    if (!_pacerRunning || !_isActiveGen(myGen)) return;
    final delayMs = max(0, _nextTickMs - _clock.elapsedMs);
    _pacerTimer = _clock.schedule(Duration(milliseconds: delayMs), () {
      _onPacerTick(myGen);
    });
  }

  void _onPacerTick(int myGen) {
    if (!_pacerRunning || !_isActiveGen(myGen)) return;
    if (state.receiveMode != BilingualReceiveMode.whisper) {
      _stopPacer();
      return;
    }
    if (_isSpeakerPttPaused) {
      _clearAndZeroAudioBuffers();
      _stopPacer();
      return;
    }

    final capturedRouteEpoch = _boundRouteEpoch;
    final audioCtrl = ref.read(vowifiAudioProvider.notifier);
    // Point 3 (dequeue): fail-closed route & epoch check.
    if (!_routeSafe ||
        !audioCtrl.isRouteSafe ||
        audioCtrl.routeEpoch != capturedRouteEpoch) {
      _clearAndZeroAudioBuffers();
      _stopPacer();
      unawaited(_safeFlushNative());
      return;
    }

    // Check backpressure BEFORE dequeueing so audio is never silently dropped (P1-3).
    if (_inFlightPlays >= 3) {
      _backpressureStreak++;
      if (_backpressureStreak >= 5) {
        _stopPacer();
        _clearAndZeroAudioBuffers();
        unawaited(_safeFlushNative());
        state = state.copyWith(
          receiveMode: BilingualReceiveMode.subtitlesOnly,
          errorKind: BilingualErrorKind.queueOverflowDegraded,
          errorText: sanitizeBilingualError(BilingualErrorKind.queueOverflowDegraded),
        );
        return;
      }
      _nextTickMs = _clock.elapsedMs + _pacerFrameMs;
      _scheduleNextTick(myGen);
      return;
    }
    _backpressureStreak = 0;

    final frameBytes =
        _BilingualControllerBase._bytesForMs(_boundCallRate, _pacerFrameMs);
    final rawPeer = _peerRawRing?.read(frameBytes) ?? Uint8List(0);
    Uint8List whisper = Uint8List(0);
    final wRing = _whisperRing;
    if (wRing != null &&
        (_prebufferReady || _turnCompletePendingDrain) &&
        !wRing.isEmpty) {
      whisper = wRing.read(frameBytes);
      if (wRing.isEmpty) {
        _prebufferReady = false;
        _turnCompletePendingDrain = false;
      }
    }

    if (rawPeer.isNotEmpty || whisper.isNotEmpty) {
      final mixed = _mixer?.mix(
            rawPeerPcm: rawPeer,
            whisperPcm: whisper,
            duckingRatio: state.config.duckingRatio,
          ) ??
          Uint8List(0);
      if (mixed.isNotEmpty &&
          _isActiveGen(myGen) &&
          _routeSafe &&
          audioCtrl.isRouteSafe &&
          audioCtrl.routeEpoch == capturedRouteEpoch) {
        final playGenSnap = _playTrackGen;
        _inFlightPlays++;
        unawaited(
          _engineCached.playDownlinkPcm(mixed).then(
            (_) {
              if (playGenSnap != _playTrackGen) return;
              if (_inFlightPlays > 0) _inFlightPlays--;
            },
            onError: (Object _) {
              if (playGenSnap != _playTrackGen) return;
              if (_inFlightPlays > 0) _inFlightPlays--;
              if (_isActiveGen(myGen) &&
                  state.receiveMode == BilingualReceiveMode.whisper) {
                _stopPacer();
                _clearAndZeroAudioBuffers();
                unawaited(_safeFlushNative());
                state = state.copyWith(
                  receiveMode: BilingualReceiveMode.subtitlesOnly,
                  errorKind: BilingualErrorKind.protocolError,
                  errorText: '译音播放异常，已自动降级为仅显示双语字幕',
                );
              }
            },
          ),
        );
      }
    }

    final now = _clock.elapsedMs;
    _nextTickMs += _pacerFrameMs;
    if (_nextTickMs < now - _pacerFrameMs * 2) {
      _nextTickMs = now + _pacerFrameMs;
    }
    _scheduleNextTick(myGen);
  }

  void _teardownSync({required bool flushNative, required bool resetPanel}) {
    final expectedAudioGen = _identity?.audioGeneration;
    _gen++;
    _probeGen++;
    _probeOrigin = '';
    _playTrackGen++;
    _inFlightPlays = 0;
    _backpressureStreak = 0;
    _pendingStart = false;
    _identity = null;
    _lastObservedRoute = null;
    _boundCallRate = 0;
    _overflowStreak = 0;
    _stopPacer();
    _clearAndZeroAudioBuffers();
    _downlinkTo16k?.reset();
    _whisperToCallRate?.reset();
    _downlinkTo16k = null;
    _whisperToCallRate = null;
    _peerRawRing = null;
    _whisperRing = null;
    _mixer = null;

    final c = _client;
    _client = null;
    final p = _probeClient;
    _probeClient = null;
    if (c != null) unawaited(c.close());
    if (p != null) unawaited(p.close());
    if (flushNative) unawaited(_safeFlushNative(expectedAudioGen));
    if (!_disposed && (resetPanel || state.probeBusy)) {
      state = state.copyWith(
        panelExpanded: resetPanel ? false : state.panelExpanded,
        probeBusy: false,
      );
    }
  }

  void _stopPacer() {
    _pacerRunning = false;
    _pacerTimer?.cancel();
    _pacerTimer = null;
    _playTrackGen++;
    _inFlightPlays = 0;
    _backpressureStreak = 0;
  }

  void _clearAndZeroAudioBuffers() {
    _peerRawRing?.clearAndZero();
    _whisperRing?.clearAndZero();
    _downlinkTo16k?.reset();
    _whisperToCallRate?.reset();
    _mixer?.reset();
    _prebufferReady = false;
    _turnCompletePendingDrain = false;
  }

  Future<void> _safeFlushNative([int? expectedAudioGen]) async {
    final targetAudioGen = expectedAudioGen ?? _identity?.audioGeneration;
    if (targetAudioGen == null) return;
    bool ok = false;
    try {
      ok = await _engineCached.flushPlayback();
    } on Object {
      ok = false;
    }
    if (!ok && !_disposed) {
      try {
        ref
            .read(vowifiAudioProvider.notifier)
            .onUnsafeFlushFailed(targetAudioGen);
      } on Object {
        // Ignore if provider container is tearing down.
      }
    }
  }

  static String _mergeText(String existing, String chunk) {
    if (existing.isEmpty) return chunk;
    return '$existing$chunk';
  }
}
