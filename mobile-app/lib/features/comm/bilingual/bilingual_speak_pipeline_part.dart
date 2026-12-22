part of 'bilingual_speak_controller.dart';

mixin _BilingualSpeakPipelineMixin on _BilingualSpeakControllerBase {
  @override
  void _connectFreshSessionB() {
    if (_disposed || !state.isArmed) return;
    if (ref.read(bilingualProvider.notifier).isConfigMutating) {
      _setArmedError(
        BilingualErrorKind.sessionExpired,
        statusText: '同传配置正在变更，请稍后重试连接（原声仍抑制）',
      );
      return;
    }
    final id = _identity;
    final cfg = ref.read(bilingualProvider).config;
    if (id == null || !isValidSpeakTargetLanguage(cfg.speakTargetLanguage)) {
      _setArmedError(
        BilingualErrorKind.protocolError,
        statusText: '发声目标语种无效，请重新选择（原声仍抑制）',
      );
      return;
    }
    _boundConfig = cfg;
    _closeClientOnly();
    final myConnGen = ++_wsConnGen;
    _bumpPolicyEpoch();
    state = state.copyWith(
      phase: BilingualSpeakPhase.connecting,
      uplinkPolicyEpoch: _uplinkPolicyEpoch,
      statusText: '正在连接发声通道…（原声已抑制）',
      clearError: true,
    );
    unawaited(_openSessionBAsync(myConnGen, id, cfg));
  }

  Future<void> _openSessionBAsync(
    int myConnGen,
    BilingualSpeakIdentity id,
    BilingualConfig cfg,
  ) async {
    String? apiKey;
    try {
      apiKey = await _store.resolveApiKeyForTarget(cfg);
    } on Object {
      apiKey = null;
    }
    if (_disposed || myConnGen != _wsConnGen || !state.isArmed) return;
    if (ref.read(bilingualProvider.notifier).isConfigMutating) {
      return _setArmedError(
        BilingualErrorKind.sessionExpired,
        statusText: '同传配置正在变更，请稍后重试连接（原声仍抑制）',
      );
    }
    if (apiKey == null || apiKey.isEmpty) {
      return _setArmedError(BilingualErrorKind.missingKey);
    }
    if (!ref.read(appLifecycleProvider)) {
      _discardSessionB(
        keepArmed: true,
        clearBubbles: true,
        statusText: '应用切至后台，已断开译音并锁定原声抑制',
      );
      return;
    }
    final client = GeminiLiveClient(connector: _connector, clock: _clock);
    _client = client;
    void fail(BilingualErrorKind k) => _discardSessionB(
          keepArmed: true,
          statusText: '${sanitizeBilingualError(k)}（原声仍抑制）',
          errorKind: k,
        );
    try {
      final latency = await client.connectAndSetup(
        config: cfg,
        apiKey: apiKey,
        // Phase 5B v1 uses Manual Activity exclusively (Codex R1 P1-3).
        setupPayloadJson: buildGeminiSpeakSetupMessage(
          modelSlug: cfg.modelSlug,
          nativeLanguage: cfg.nativeLanguage,
          targetLanguage: cfg.speakTargetLanguage,
          manualActivity: true,
        ),
        onEvent: (ev) => _handleServerEvent(myConnGen, ev),
        onFatalError: (kind) {
          if (_disposed || myConnGen != _wsConnGen || !state.isArmed) return;
          fail(kind);
        },
      );
      if (_disposed || myConnGen != _wsConnGen || !state.isArmed) {
        await client.close();
        return;
      }
      if (ref.read(bilingualProvider.notifier).isConfigMutating) {
        _client = null;
        await client.close();
        if (_disposed || myConnGen != _wsConnGen || !state.isArmed) return;
        return _setArmedError(
          BilingualErrorKind.sessionExpired,
          statusText: '同传配置正在变更，请稍后重试连接（原声仍抑制）',
        );
      }
      state = state.copyWith(
        phase: BilingualSpeakPhase.idle,
        statusText: '传译发声就绪 · ${latency}ms（原声已抑制）',
        clearError: true,
      );
    } on BilingualClientException catch (e) {
      if (!_disposed && myConnGen == _wsConnGen && state.isArmed) fail(e.kind);
    } on Object {
      if (!_disposed && myConnGen == _wsConnGen && state.isArmed) {
        fail(BilingualErrorKind.networkError);
      }
    }
  }

  void _setArmedError(BilingualErrorKind kind, {String? statusText}) {
    final msg = statusText ?? '${sanitizeBilingualError(kind)}（原声仍抑制）';
    state = state.copyWith(
      phase: BilingualSpeakPhase.error,
      errorKind: kind,
      errorText: msg,
      statusText: msg,
    );
  }

  void _closeClientOnly() {
    final old = _client;
    _client = null;
    if (old != null) unawaited(old.close());
  }

  @override
  void _discardSessionB({
    required bool keepArmed,
    String? statusText,
    BilingualErrorKind? errorKind,
    bool clearSpeakerBlocked = false,
    bool clearBubbles = false,
  }) {
    _wsConnGen++;
    _speakTurnGen++;
    _activeRouteSafeGen++;
    _bumpPolicyEpoch();
    _cancelTimers();
    _activePointerId = -1;
    _preRollCommitted = false;
    _turnCommitted = false;
    _turnCompleteReceived = false;
    _autoReleased = false;
    _speakerCaptureSuppressing = false;
    _speakerFlushConfirmed = false;
    _captureReady = false;
    _tailCutoffPending = false;
    _captureOpenDrainSeq = 0;
    _cutoffReleaseMs = 0;
    _maxPreRollEndMs = 0;
    _maxSentCaptureEndMs = 0;
    _pressEventTimeStampMs = null;
    _clearAutoReleasedMeta();
    _releaseSpeakerPlaybackPause();
    if (_currentTurnHasBubble) {
      if (!clearBubbles) _finalizeCurrentBubble();
      _currentTurnHasBubble = false;
      _turnSeq++;
    }
    _injectedBytesThisTurn = 0;
    _clearAndZeroBuffers();
    _closeClientOnly();
    if (!keepArmed) {
      _identity = null;
      _boundConfig = null;
      _micTo16k = null;
      _speakToCallRate = null;
      _preRollQueue = null;
      _injectQueue = null;
      _tokenBucket = null;
      _lastObservedRoute = null;
      return;
    }
    if (!_disposed) {
      state = state.copyWith(
        phase: BilingualSpeakPhase.error,
        uplinkPolicyEpoch: _uplinkPolicyEpoch,
        speakTurnGen: _speakTurnGen,
        capturingPreRoll: false,
        holdElapsedMs: 0,
        injectedMs: 0,
        speakerPttBlocked:
            clearSpeakerBlocked ? false : state.speakerPttBlocked,
        myBubbles: clearBubbles ? const <BilingualBubble>[] : state.myBubbles,
        statusText: statusText ?? '发声通道已重置（原声仍抑制）',
        errorKind: errorKind,
        errorText: errorKind != null
            ? (statusText ?? sanitizeBilingualError(errorKind))
            : null,
        clearError: errorKind == null,
      );
    }
  }

  @override
  bool _safeSendRaw(GeminiLiveClient c, String payload) {
    try {
      c.sendRawJson(payload);
      return true;
    } on Object {
      _discardSessionB(
        keepArmed: true,
        statusText: '发声通道发送异常，已中止本轮（原声仍抑制）',
        errorKind: BilingualErrorKind.protocolError,
      );
      return false;
    }
  }

  @override
  bool _safeSendPcm(GeminiLiveClient c, Uint8List pcm) {
    try {
      c.sendPcm16k(pcm);
      return true;
    } on Object {
      _discardSessionB(
        keepArmed: true,
        statusText: '发声通道音频发送异常，已中止本轮（原声仍抑制）',
        errorKind: BilingualErrorKind.protocolError,
      );
      return false;
    }
  }

  @override
  void _onResponseTimeout(int myTurnGen) {
    if (_disposed || myTurnGen != _speakTurnGen) return;
    if (state.phase != BilingualSpeakPhase.translating &&
        state.phase != BilingualSpeakPhase.injecting) {
      return;
    }
    _discardSessionB(
      keepArmed: true,
      statusText: '译音生成超时，已中止本轮（原声仍抑制）',
      errorKind: BilingualErrorKind.networkError,
    );
  }

  /// Reads at most Token-Bucket-allowed PCM bytes for carrier uplink.
  Uint8List takeInjectedUplinkPcm({
    required String callId,
    required String streamId,
    required int audioGen,
    required int turnGen,
    required int sampleRate,
    required int maxFrameBytes,
  }) {
    final id = _identity;
    final queue = _injectQueue;
    final bucket = _tokenBucket;
    if (_disposed ||
        id == null ||
        queue == null ||
        bucket == null ||
        !id.matchesAudio(
          callId: callId,
          streamId: streamId,
          audioGeneration: audioGen,
        ) ||
        sampleRate != id.callRateHz ||
        turnGen != _speakTurnGen ||
        _awaitingAutoReleaseConfirm ||
        state.phase != BilingualSpeakPhase.injecting ||
        ref.read(vowifiAudioProvider).muted) {
      return Uint8List(0);
    }
    final allowed = bucket.takeAllowedBytes(
      nowMs: _clock.elapsedMs,
      queuedBytes: queue.bufferedBytes,
      maxFrameBytes: maxFrameBytes,
      turnComplete: _turnCompleteReceived,
    );
    if (allowed <= 0) return Uint8List(0);
    return queue.read(allowed);
  }

  /// Aborts the turn without claiming delivery or auto-resending on RPC failure.
  void onInjectedUplinkOutcomeUnknown({required int turnGen}) {
    if (_disposed ||
        !state.isArmed ||
        !_turnCommitted ||
        state.phase != BilingualSpeakPhase.injecting ||
        turnGen != _speakTurnGen) {
      return;
    }
    _discardSessionB(
      keepArmed: true,
      statusText: '译音发送结果未确认（网络异常），已中止本轮且不自动重发（原声仍抑制）',
      errorKind: BilingualErrorKind.networkError,
    );
  }

  /// Called once `buildParamsBeforeSend` has committed [sentBytes] to the RPC.
  void recordCommittedUplink({required int turnGen, required int sentBytes}) {
    final id = _identity;
    if (_disposed ||
        id == null ||
        !_turnCommitted ||
        state.phase != BilingualSpeakPhase.injecting ||
        turnGen != _speakTurnGen) {
      return;
    }
    if (sentBytes > 0) {
      _injectedBytesThisTurn += sentBytes;
      final injectedMs = (_injectedBytesThisTurn * 1000) ~/ (id.callRateHz * 2);
      state = state.copyWith(injectedMs: injectedMs);
    }
    if (_turnCompleteReceived && !_awaitingAutoReleaseConfirm && (_injectQueue?.isEmpty ?? true)) {
      _turnCompleteReceived = false;
      _turnCommitted = false;
      _clearAutoReleasedMeta();
      _tokenBucket?.reset();
      _bumpPolicyEpoch();
      state = state.copyWith(
        phase: BilingualSpeakPhase.idle,
        uplinkPolicyEpoch: _uplinkPolicyEpoch,
        statusText: '本轮译音已发出（原声仍抑制）',
      );
    }
  }
}
