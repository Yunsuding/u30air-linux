part of 'bilingual_speak_controller.dart';

mixin _BilingualSpeakEventsMixin on _BilingualSpeakControllerBase {
  void _handleServerEvent(int myConnGen, GeminiServerEvent event) {
    if (_disposed || myConnGen != _wsConnGen || !state.isArmed) return;
    final myTurnGen = _speakTurnGen;
    switch (event) {
      case GeminiSetupCompleteEvent():
        return;
      case GeminiInputTranscriptEvent():
        if (_turnCompleteReceived ||
            (!_turnCommitted &&
                !_tailCutoffPending &&
                state.phase != BilingualSpeakPhase.capturing)) {
          return;
        }
        _appendMyBubble(isOriginal: true, chunk: event.text);
      case GeminiOutputTranscriptEvent():
        if (!_turnCommitted || _turnCompleteReceived) return;
        _appendMyBubble(isOriginal: false, chunk: event.text);
      case GeminiAudioChunkEvent():
        // Reject audio outside an active uncompleted turn (Codex P1-1 / R3 P1-4).
        if (!_turnCommitted ||
            _turnCompleteReceived ||
            (state.phase != BilingualSpeakPhase.translating &&
                state.phase != BilingualSpeakPhase.injecting)) {
          return;
        }
        final resampler = _speakToCallRate;
        final queue = _injectQueue;
        if (resampler == null || queue == null) return;
        final Uint8List callPcm;
        try {
          callPcm = resampler.process(event.pcm16Le);
        } on Object {
          return;
        }
        if (callPcm.isEmpty) return;
        // Strict non-drop-oldest overflow check (Codex P1-2).
        final wasEmpty = queue.isEmpty;
        if (!queue.tryWrite(callPcm)) {
          zeroUint8List(callPcm);
          _discardSessionB(
            keepArmed: true,
            statusText: '译音超过 15 秒上限，已中止播报（内容可能未完整发送）',
            errorKind: BilingualErrorKind.queueOverflowDegraded,
          );
          return;
        }
        zeroUint8List(callPcm);
        if (wasEmpty && !queue.isEmpty) {
          _tokenBucket?.onQueueBecameNonEmpty(_clock.elapsedMs);
        }
        _responseTimer?.cancel();
        _responseTimer = _clock.schedule(
          const Duration(milliseconds: speakStallTimeoutMs),
          () => _onResponseTimeout(myTurnGen),
        );
        if (state.phase == BilingualSpeakPhase.translating) {
          _bumpPolicyEpoch();
          state = state.copyWith(
            phase: BilingualSpeakPhase.injecting,
            uplinkPolicyEpoch: _uplinkPolicyEpoch,
            statusText: _awaitingAutoReleaseConfirm
                ? '译音已就绪，松手确认后发出（原声已抑制）'
                : '正在向对方播报译音…（原声已抑制）',
          );
        }
      case GeminiTurnCompleteEvent():
        if (!_turnCommitted || _turnCompleteReceived) return;
        _responseTimer?.cancel();
        _responseTimer = null;
        _turnCompleteReceived = true;
        _finalizeCurrentBubble();
        _turnSeq++;
        _currentTurnHasBubble = false;
        if (state.phase == BilingualSpeakPhase.translating &&
            (_injectQueue?.isEmpty ?? true)) {
          if (_awaitingAutoReleaseConfirm) {
            _discardSessionB(
              keepArmed: true,
              statusText: '未生成可发送译音且待松手确认，已重置安全通道（原声仍抑制）',
            );
            _connectFreshSessionB();
            return;
          }
          _turnCommitted = false;
          _clearAutoReleasedMeta();
          _bumpPolicyEpoch();
          state = state.copyWith(
            phase: BilingualSpeakPhase.idle,
            uplinkPolicyEpoch: _uplinkPolicyEpoch,
            statusText: '未生成可发送译音（原声仍抑制）',
          );
        }
      case GeminiInterruptedEvent():
        _discardSessionB(
          keepArmed: true,
          statusText: '译音被中断，正在重置通道…（原声仍抑制）',
        );
        _connectFreshSessionB();
      case GeminiGoAwayEvent():
        _discardSessionB(
          keepArmed: true,
          statusText: '${sanitizeBilingualError(BilingualErrorKind.serverGoAway)}（原声仍抑制）',
          errorKind: BilingualErrorKind.serverGoAway,
        );
      case GeminiUnknownEvent():
        return;
    }
  }

  void _appendMyBubble({required bool isOriginal, required String chunk}) {
    final cfg = _boundConfig ?? ref.read(bilingualProvider).config;
    final res = appendSpeakBubbleChunk(
      existingBubbles: state.myBubbles,
      currentTurnHasBubble: _currentTurnHasBubble,
      isOriginal: isOriginal,
      chunk: chunk,
      langPair: cfg.speakPairLabel,
      turnId: _turnSeq,
      timestampMs: _clock.elapsedMs,
      nextId: () => 's_${++_bubbleSeq}',
      maxChars: _maxSpeakBubbleChars,
    );
    _currentTurnHasBubble = res.currentTurnHasBubble;
    state = state.copyWith(myBubbles: res.bubbles);
  }

  void _finalizeCurrentBubble() {
    if (!_currentTurnHasBubble || state.myBubbles.isEmpty) return;
    final list = List<BilingualBubble>.from(state.myBubbles);
    list[list.length - 1] = list.last.copyWith(finalized: true);
    state = state.copyWith(myBubbles: List<BilingualBubble>.unmodifiable(list));
  }
}
