part of 'bilingual_speak_controller.dart';

mixin _BilingualSpeakCaptureMixin on _BilingualSpeakControllerBase {
  int _effectivePressStartMs() {
    final ts = _pressEventTimeStampMs;
    return ts != null ? min(_pressStartMs, _pointerClock.project(ts, _pressStartMs, sameTimeline: _clock.sharesPointerTimeline)) : _pressStartMs;
  }

  ({int pressStartMs, int cutoffMs, int heldMs, bool invalidTimestamp}) _computeReleaseBounds({
    required bool forcedAutoRelease, required int nowMs,
    int? pressStartOverrideMs, int? pressEventTsOverrideMs, int? eventHeldMs, int? eventTimeStampMs,
  }) {
    final sameTl = _clock.sharesPointerTimeline;
    int? alignedReleaseMs;
    var invalidTimestamp = false;
    if (!forcedAutoRelease && eventTimeStampMs != null) {
      alignedReleaseMs = _pointerClock.alignOrNull(eventTimeStampMs, nowMs, sameTimeline: sameTl);
      if (alignedReleaseMs == null) invalidTimestamp = true;
    }
    final basePress = pressStartOverrideMs ?? _pressStartMs, pressTs = pressEventTsOverrideMs ?? _pressEventTimeStampMs;
    final pressStartMs = pressTs != null ? min(basePress, _pointerClock.project(pressTs, basePress, sameTimeline: sameTl)) : basePress;
    var rawReleaseMs = nowMs;
    if (!forcedAutoRelease) {
      if (alignedReleaseMs != null) rawReleaseMs = min(rawReleaseMs, alignedReleaseMs);
      if (eventHeldMs != null && eventHeldMs >= 0) rawReleaseMs = min(rawReleaseMs, pressStartMs + eventHeldMs);
    }
    final cutoffMs = min(rawReleaseMs, pressStartMs + pttMaxHoldMs);
    return (pressStartMs: pressStartMs, cutoffMs: cutoffMs, heldMs: max(0, cutoffMs - pressStartMs), invalidTimestamp: invalidTimestamp);
  }

  void _onAutoReleaseConfirmTimeout(int myTurnGen) {
    if (_disposed || myTurnGen != _speakTurnGen || !_awaitingAutoReleaseConfirm) return;
    _discardSessionB(keepArmed: true, statusText: '20 秒上限后未收到松手确认，已中止播报并重置通道（原声仍抑制）');
    _connectFreshSessionB();
  }

  void _reconcileLateAutoRelease({int? eventHeldMs, int? eventTimeStampMs}) {
    final nowMs = _clock.elapsedMs;
    if (_awaitingAutoReleaseConfirm && _autoReleaseConfirmDeadlineMs > 0 && nowMs >= _autoReleaseConfirmDeadlineMs) {
      _clearAutoReleasedMeta();
      _discardSessionB(keepArmed: true, statusText: '20 秒上限松手确认已超时，已中止播报并重置通道（原声仍抑制）');
      _connectFreshSessionB();
      return;
    }
    final bounds = _computeReleaseBounds(
      forcedAutoRelease: false, nowMs: nowMs,
      pressStartOverrideMs: _autoReleasedPressStartMs, pressEventTsOverrideMs: _autoReleasedPressEventTsMs,
      eventHeldMs: eventHeldMs, eventTimeStampMs: eventTimeStampMs,
    );
    final hasValidHeld = eventHeldMs != null && eventHeldMs >= 0 && eventHeldMs <= 60000;
    final hasValidTs = eventTimeStampMs != null && !bounds.invalidTimestamp;
    final missingTiming = bounds.invalidTimestamp || (_autoReleasedPressEventTsMs != null && !hasValidTs) || (!hasValidTs && !hasValidHeld);
    final autoCutoffMs = _autoReleasedCutoffMs, wasAwaiting = _awaitingAutoReleaseConfirm;
    _clearAutoReleasedMeta();
    if (missingTiming) {
      _discardSessionB(keepArmed: true, statusText: '缺少可信松手时间，已中止本轮并重置通道（原声仍抑制）');
      _connectFreshSessionB();
      return;
    }
    if (bounds.cutoffMs < autoCutoffMs && (_tailCutoffPending || _maxSentCaptureEndMs > bounds.cutoffMs || bounds.heldMs < pttMinHoldMs)) {
      _discardSessionB(keepArmed: true, statusText: '松手早于自动截断，已中止本轮并重置通道（原声仍抑制）');
      _connectFreshSessionB();
      return;
    }
    if (wasAwaiting && !_disposed) {
      state = state.copyWith(statusText: state.phase == BilingualSpeakPhase.injecting
          ? '正在向对方播报译音…（原声已抑制）'
          : (_tailCutoffPending ? '正在收尾句尾语音并翻译…' : '已达单次 20 秒上限，正在翻译发出…'));
    }
  }

  void _onPreRollElapsed(int myTurnGen) {
    if (_disposed || myTurnGen != _speakTurnGen || state.phase != BilingualSpeakPhase.capturing) return;
    _tryCommitPreRoll(myTurnGen);
  }

  void _onMaxHoldReached(int myTurnGen) {
    if (_disposed || myTurnGen != _speakTurnGen || state.phase != BilingualSpeakPhase.capturing) return;
    _autoReleased = true;
    _commitOrDiscardCapture(forcedAutoRelease: true);
  }

  void _tryCommitPreRoll(int myTurnGen) {
    if (_preRollCommitted || myTurnGen != _speakTurnGen) return;
    final heldMs = max(0, _clock.elapsedMs - _effectivePressStartMs());
    if (heldMs < pttMinHoldMs) return;
    if (_speakerCaptureSuppressing && !_speakerFlushConfirmed) return;
    final pre = _preRollQueue;
    final client = _client;
    if (pre == null || pre.isEmpty || client == null || !client.isReady) {
      return;
    }
    _preRollCommitted = true;
    if (!_safeSendRaw(client, buildGeminiActivityStartMessage())) return;
    while (!pre.isEmpty) {
      final chunk = pre.read(3200);
      if (chunk.isEmpty) break;
      final ok = _safeSendPcm(client, chunk);
      zeroUint8List(chunk);
      if (!ok) return;
    }
    _maxSentCaptureEndMs = max(_maxSentCaptureEndMs, _maxPreRollEndMs);
    state = state.copyWith(
      capturingPreRoll: false,
      holdElapsedMs: heldMs,
      statusText: '正在说母语…（松开后翻译发出）',
    );
  }

  void _commitOrDiscardCapture({required bool forcedAutoRelease, int? eventHeldMs, int? eventTimeStampMs}) {
    final myTurnGen = _speakTurnGen, myConnGen = _wsConnGen, myRouteEpoch = _boundRouteEpoch;
    final prevPointerId = _activePointerId, prevPressTs = _pressEventTimeStampMs, nowMs = _clock.elapsedMs;
    final bounds = _computeReleaseBounds(forcedAutoRelease: forcedAutoRelease, nowMs: nowMs, eventHeldMs: eventHeldMs, eventTimeStampMs: eventTimeStampMs);
    final cutoffMs = bounds.cutoffMs, heldMs = bounds.heldMs;
    final canDrainTail = _captureReady && heldMs >= pttMinHoldMs && (!_speakerCaptureSuppressing || _speakerFlushConfirmed);
    // P0-5: synchronously lock off new live capture; preserve calibrated pressStartMs (R8 P1-2).
    _cancelTimers();
    _activePointerId = -1;
    _pressStartMs = bounds.pressStartMs;
    _pressEventTimeStampMs = null;
    final hadCaptureReady = _captureReady;
    _captureReady = false;
    final confirmDeadlineMs = bounds.pressStartMs + pttMaxHoldMs + speakAutoReleaseConfirmTimeoutMs;
    if (nowMs >= confirmDeadlineMs) {
      if (_preRollCommitted) {
        _discardSessionB(keepArmed: true, statusText: '20 秒上限松手确认已超时，已中止本轮并重置通道（原声仍抑制）');
        _connectFreshSessionB();
      } else {
        _resetShortOrEmptyCapture(clearText: '按住确认已超时，已忽略');
      }
      return;
    }
    final missingTiming = !forcedAutoRelease &&
        (bounds.invalidTimestamp || (prevPressTs != null && eventTimeStampMs == null));
    if (missingTiming) {
      if (_preRollCommitted) {
        _discardSessionB(keepArmed: true, statusText: '缺少可信松手时间，已中止本轮并重置通道（原声仍抑制）');
        _connectFreshSessionB();
      } else {
        _resetShortOrEmptyCapture(clearText: '缺少可信松手时间，已忽略');
      }
      return;
    }
    final overranCutoff = _preRollCommitted && _maxSentCaptureEndMs > cutoffMs;
    if (heldMs < pttMinHoldMs || overranCutoff) {
      if (_preRollCommitted) {
        _discardSessionB(keepArmed: true, statusText: overranCutoff ? '松手事件延迟导致超窗采集，已中止并重置通道（原声仍抑制）' : '按住时间不足 250ms，已中止并重置通道（原声仍抑制）');
        _connectFreshSessionB();
      } else {
        _resetShortOrEmptyCapture(clearText: '按住时间过短（<250ms），已忽略');
      }
      return;
    }
    if (!hadCaptureReady && !_preRollCommitted) {
      _resetShortOrEmptyCapture(clearText: '未采集到有效语音，请重新按住说话');
      return;
    }
    if (forcedAutoRelease) {
      final confirmDelayMs = confirmDeadlineMs - nowMs;
      _awaitingAutoReleaseConfirm = true;
      _autoReleaseConfirmDeadlineMs = confirmDeadlineMs;
      _autoReleasedPointerId = prevPointerId; _autoReleasedTurnGen = myTurnGen;
      _autoReleasedPressStartMs = bounds.pressStartMs; _autoReleasedPressEventTsMs = prevPressTs; _autoReleasedCutoffMs = cutoffMs;
      _autoReleaseConfirmTimer = _clock.schedule(Duration(milliseconds: confirmDelayMs), () => _onAutoReleaseConfirmTimeout(myTurnGen));
    } else {
      _clearAutoReleasedMeta();
    }
    // Keep _uplinkPolicyEpoch unchanged while _tailCutoffPending so an already
    // in-flight pre-release exchange matching turnGen/policyEpoch can finish.
    _cutoffReleaseMs = cutoffMs; _tailCutoffPending = true;
    state = state.copyWith(
      phase: BilingualSpeakPhase.translating, capturingPreRoll: false, holdElapsedMs: heldMs, injectedMs: 0,
      statusText: forcedAutoRelease ? '已达单次 20 秒上限，松手确认后发出译音…' : '正在收尾句尾语音并翻译…',
    );
    unawaited(_finishCaptureCutoff(
      myTurnGen: myTurnGen,
      myConnGen: myConnGen,
      myRouteEpoch: myRouteEpoch,
      heldMs: heldMs,
      forcedAutoRelease: forcedAutoRelease,
      drainTail: canDrainTail,
    ));
  }

  void _resetShortOrEmptyCapture({required String clearText}) {
    _tailCutoffPending = false;
    _pressEventTimeStampMs = null;
    _clearAutoReleasedMeta();
    _maxPreRollEndMs = 0; _maxSentCaptureEndMs = 0;
    _speakerCaptureSuppressing = false;
    _speakerFlushConfirmed = false;
    _releaseSpeakerPlaybackPause();
    _preRollQueue?.clearAndZero();
    _micTo16k?.reset();
    _preRollCommitted = false;
    _speakTurnGen++;
    _bumpPolicyEpoch();
    state = state.copyWith(
      phase: BilingualSpeakPhase.idle,
      uplinkPolicyEpoch: _uplinkPolicyEpoch,
      speakTurnGen: _speakTurnGen,
      capturingPreRoll: false,
      holdElapsedMs: 0,
      statusText: clearText,
    );
  }

  bool _feedTailPcmBytes(Uint8List tail, {int? tailEndMs}) {
    final to16k = _micTo16k;
    if (to16k == null || tail.isEmpty) return true;
    final pcm16k = to16k.process(tail);
    if (pcm16k.isEmpty) return true;
    if (!_preRollCommitted) {
      final wrote = _preRollQueue?.tryWrite(pcm16k) ?? false;
      zeroUint8List(pcm16k);
      if (!wrote) {
        _discardSessionB(
          keepArmed: true,
          statusText: '采集预缓存已满，请重新按住说话（原声仍抑制）',
          errorKind: BilingualErrorKind.queueOverflowDegraded,
        );
        return false;
      }
      if (tailEndMs != null) _maxPreRollEndMs = max(_maxPreRollEndMs, tailEndMs);
      return true;
    }
    final client = _client;
    if (client == null || !client.isReady) {
      zeroUint8List(pcm16k);
      _discardSessionB(
        keepArmed: true,
        statusText: '发声连接已中断，本轮未发送（原声仍抑制）',
        errorKind: BilingualErrorKind.networkError,
      );
      return false;
    }
    final ok = _safeSendPcm(client, pcm16k);
    zeroUint8List(pcm16k);
    if (ok && tailEndMs != null) {
      _maxSentCaptureEndMs = max(_maxSentCaptureEndMs, tailEndMs);
    }
    return ok;
  }

  Uint8List _trimPostReleaseTail(
    Uint8List raw, {
    required int sampleRate,
    required int drainEndMs,
    required int cutoffMs,
  }) {
    if (raw.isEmpty) return raw;
    final postMs = drainEndMs - cutoffMs;
    if (postMs <= 0) return raw;
    if (postMs >= 160) return Uint8List(0);
    final dropBytes = ((postMs * sampleRate) ~/ 1000) * 2;
    final keepBytes = (raw.length - dropBytes) & ~1;
    return keepBytes > 0 ? Uint8List.sublistView(raw, 0, keepBytes) : Uint8List(0);
  }

  Future<void> _finishCaptureCutoff({
    required int myTurnGen,
    required int myConnGen,
    required int myRouteEpoch,
    required int heldMs,
    required bool forcedAutoRelease,
    required bool drainTail,
  }) async {
    final id = _identity;
    final cutoffMs = _cutoffReleaseMs;
    final clock = _clock;
    if (drainTail && id != null) {
      Uint8List tail = Uint8List(0);
      var tailStartMs = cutoffMs;
      try {
        tail = await micDrainSerializerFor(_engineCached).runSerialized(
          () => _engineCached.drainMicPcm(
            maxBytes: (id.callRateHz ~/ 50) * 2 * 8,
          ),
          timeout: const Duration(milliseconds: 400),
          onStarted: (_) => tailStartMs = clock.elapsedMs,
        );
      } on Object {
        // R3 P1-1: never let a delayed throw from an old turn touch a newer session.
        if (_disposed ||
            myTurnGen != _speakTurnGen ||
            myConnGen != _wsConnGen ||
            !state.isArmed) {
          return;
        }
        _discardSessionB(
          keepArmed: true,
          statusText: '句尾采集异常或超时，已中止本轮（原声仍抑制）',
          errorKind: BilingualErrorKind.protocolError,
        );
        return;
      }
      if (_disposed ||
          myTurnGen != _speakTurnGen ||
          myConnGen != _wsConnGen ||
          !state.isArmed) {
        zeroUint8List(tail);
        return;
      }
      final tailEndMs = clock.elapsedMs;
      final valid = !ref.read(vowifiAudioProvider).muted &&
          ref.read(vowifiAudioProvider.notifier).routeEpoch == myRouteEpoch;
      if (!valid) {
        zeroUint8List(tail);
        _discardSessionB(
          keepArmed: true,
          statusText: '通话已静音或路由已切换，已中止本轮（原声仍抑制）',
        );
        return;
      }
      final trimmed = (tailEndMs < tailStartMs || tailStartMs - cutoffMs >= 160)
          ? Uint8List(0)
          : _trimPostReleaseTail(
              tail,
              sampleRate: id.callRateHz,
              drainEndMs: tailEndMs,
              cutoffMs: cutoffMs,
            );
      final ok = _feedTailPcmBytes(trimmed, tailEndMs: min(tailEndMs, cutoffMs));
      zeroUint8List(tail);
      if (!ok || _disposed || myTurnGen != _speakTurnGen || !state.isArmed) {
        return;
      }
    }
    _tailCutoffPending = false;
    if (heldMs >= pttMinHoldMs && !_preRollCommitted) {
      _tryCommitPreRoll(myTurnGen);
      // P2-1: re-check turnGen right after _tryCommitPreRoll in case send failed.
      if (_disposed || myTurnGen != _speakTurnGen || !state.isArmed) return;
    }
    _speakerCaptureSuppressing = false;
    _speakerFlushConfirmed = false;
    _releaseSpeakerPlaybackPause();
    if (!_preRollCommitted) {
      _resetShortOrEmptyCapture(clearText: '未采集到有效语音，请重新按住说话');
      return;
    }
    final client = _client;
    if (client == null || !client.isReady) {
      _discardSessionB(
        keepArmed: true,
        statusText: '发声连接已中断，本轮未发送（原声仍抑制）',
        errorKind: BilingualErrorKind.networkError,
      );
      return;
    }
    _preRollCommitted = false;
    _turnCommitted = true;
    _turnCompleteReceived = false;
    _injectedBytesThisTurn = 0;
    _tokenBucket?.reset();
    _bumpPolicyEpoch();
    state = state.copyWith(
      phase: BilingualSpeakPhase.translating,
      uplinkPolicyEpoch: _uplinkPolicyEpoch,
      statusText: forcedAutoRelease
          ? (_awaitingAutoReleaseConfirm ? '已达单次 20 秒上限，松手确认后发出译音…' : '已达单次 20 秒上限，正在翻译发出…')
          : '正在翻译并等待发出…',
    );
    if (!_safeSendRaw(client, buildGeminiActivityEndMessage())) return;
    _responseTimer = _clock.schedule(
      const Duration(milliseconds: speakFirstAudioTimeoutMs),
      () => _onResponseTimeout(myTurnGen),
    );
  }

  /// Accepts drained mic PCM during active capture or pre-release tail cutoff.
  void ingestMicPcm({
    required String callId,
    required String streamId,
    required int audioGen,
    required int turnGen,
    required int policyEpoch,
    required int routeEpoch,
    required int sampleRate,
    required Uint8List rawMicPcm,
    int? drainSeq,
    int? drainStartedMs,
    int? drainEndedMs,
  }) {
    final id = _identity;
    final allowCapture = state.phase == BilingualSpeakPhase.capturing &&
        _captureReady &&
        _activePointerId != -1;
    final allowTail =
        state.phase == BilingualSpeakPhase.translating && _tailCutoffPending;
    if (_disposed ||
        id == null ||
        (!allowCapture && !allowTail) ||
        (drainSeq != null && drainSeq <= _captureOpenDrainSeq) ||
        turnGen != _speakTurnGen ||
        policyEpoch != _uplinkPolicyEpoch ||
        routeEpoch != _boundRouteEpoch ||
        !id.matchesAudio(
          callId: callId,
          streamId: streamId,
          audioGeneration: audioGen,
        ) ||
        sampleRate != id.callRateHz ||
        ref.read(vowifiAudioProvider).muted ||
        rawMicPcm.isEmpty) {
      return;
    }
    if (_speakerCaptureSuppressing && !_speakerFlushConfirmed) return;
    if (drainStartedMs != null &&
        drainEndedMs != null &&
        drainEndedMs < drainStartedMs) {
      return;
    }
    if (allowTail && drainStartedMs != null && drainStartedMs > _cutoffReleaseMs) {
      return;
    }
    final pressStartMs = _effectivePressStartMs();
    final maxCutoffMs = pressStartMs + pttMaxHoldMs;
    final effEndMs = drainEndedMs ?? _clock.elapsedMs;
    if (allowCapture &&
        drainStartedMs != null &&
        drainStartedMs >= maxCutoffMs &&
        !_autoReleased) {
      _autoReleased = true;
      _commitOrDiscardCapture(forcedAutoRelease: true);
      return;
    }
    final hitMaxAfterTrim = allowCapture && effEndMs > maxCutoffMs;
    final effectivePcm = allowTail
        ? _trimPostReleaseTail(
            rawMicPcm,
            sampleRate: sampleRate,
            drainEndMs: effEndMs,
            cutoffMs: _cutoffReleaseMs,
          )
        : (hitMaxAfterTrim
            ? _trimPostReleaseTail(
                rawMicPcm,
                sampleRate: sampleRate,
                drainEndMs: effEndMs,
                cutoffMs: maxCutoffMs,
              )
            : rawMicPcm);
    if (effectivePcm.isEmpty) {
      if (hitMaxAfterTrim && !_autoReleased) {
        _autoReleased = true;
        _commitOrDiscardCapture(forcedAutoRelease: true);
      }
      return;
    }
    final heldMs = max(0, min(effEndMs, maxCutoffMs) - pressStartMs);
    if (allowCapture && effEndMs >= maxCutoffMs && !_autoReleased) {
      final to16kCap = _micTo16k;
      if (to16kCap != null && _preRollCommitted) {
        final pcm16kCap = to16kCap.process(effectivePcm);
        if (pcm16kCap.isNotEmpty) {
          final client = _client;
          final ok = client != null && client.isReady ? _safeSendPcm(client, pcm16kCap) : true;
          if (client != null && client.isReady && ok) _maxSentCaptureEndMs = max(_maxSentCaptureEndMs, min(effEndMs, maxCutoffMs));
          zeroUint8List(pcm16kCap);
          if (!ok) return;
        }
      }
      _autoReleased = true;
      _commitOrDiscardCapture(forcedAutoRelease: true);
      return;
    }
    final to16k = _micTo16k;
    if (to16k == null) return;
    final pcm16k = to16k.process(effectivePcm);
    if (pcm16k.isEmpty) return;
    final recEndMs = min(effEndMs, allowTail ? _cutoffReleaseMs : maxCutoffMs);
    if (!_preRollCommitted) {
      final wrote = _preRollQueue?.tryWrite(pcm16k) ?? false;
      zeroUint8List(pcm16k);
      if (!wrote) {
        _discardSessionB(keepArmed: true, statusText: '采集预缓存已满，请重新按住说话（原声仍抑制）', errorKind: BilingualErrorKind.queueOverflowDegraded);
        return;
      }
      _maxPreRollEndMs = max(_maxPreRollEndMs, recEndMs);
      if (allowCapture && heldMs >= pttMinHoldMs) _tryCommitPreRoll(_speakTurnGen);
      return;
    }
    final client = _client;
    if (client != null && client.isReady) {
      if (_safeSendPcm(client, pcm16k)) _maxSentCaptureEndMs = max(_maxSentCaptureEndMs, recEndMs);
    }
    zeroUint8List(pcm16k);
    if (allowCapture && (heldMs - state.holdElapsedMs) >= 200) {
      state = state.copyWith(holdElapsedMs: heldMs);
    }
  }
}
