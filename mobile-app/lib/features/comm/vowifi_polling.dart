part of 'vowifi_controller.dart';

mixin _VoWifiPollingMixin on _VoWifiControllerBase {
  void _cancelPendingTimers() {
    _pendingDialTimer?.cancel();
    _pendingDialTimer = null;
    _pendingCellularDialTimer?.cancel();
    _pendingCellularDialTimer = null;
  }

  void _resetForSession(U30ConnectionState next) {
    _sessionGen++;
    _lifecycleGen++;
    _loadSeq = 0;
    _activeRefreshSeq = null;
    _cellularLoadSeqBySlot.clear();
    _cellularInFlightCountBySlot.clear();
    _cellularFetchedAtBySlot.clear();
    _actionSeq = 0;
    _serviceStopOpGen++;
    _serviceOpInFlight = false;
    _hangingUpCallIds.clear();
    _serviceStopping = false;
    _clearStopLockOnRunning = false;
    _cancelPendingTimers();
    _stopPolling();
    state = const VoWifiState();
    Future.microtask(() {
      if (!_disposed) {
        ref.read(focusedVoWifiCallProvider.notifier).state = null;
      }
    });
    unawaited(
      ref.read(vowifiAudioProvider.notifier).disconnect(sendRemoteClose: false),
    );
    if (next.isAuthenticated) {
      final sGen = _sessionGen;
      Future.microtask(() {
        if (!_isSessionValid(sGen)) return;
        _syncPolling(triggerImmediate: true);
      });
    }
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollInterval = null;
  }

  @override
  void _armPendingDialTimer() {
    _pendingDialTimer?.cancel();
    final sGen = _sessionGen;
    _pendingDialTimer = Timer(_pendingDialTimeout, () {
      if (!_isSessionValid(sGen)) return;
      final p = state.pendingDial;
      if (p != null && !p.timedOut) {
        state = state.copyWith(pendingDial: p.copyWith(timedOut: true));
        _syncPolling();
      }
    });
  }

  @override
  void _armPendingCellularDialTimer() {
    _pendingCellularDialTimer?.cancel();
    final sGen = _sessionGen;
    _pendingCellularDialTimer = Timer(_pendingCellularDialTimeout, () {
      if (!_isSessionValid(sGen)) return;
      final p = state.pendingCellularDial;
      if (p != null && !p.timedOut) {
        state =
            state.copyWith(pendingCellularDial: p.copyWith(timedOut: true));
        _syncPolling();
      }
    });
  }

  @override
  void _syncPolling({
    bool triggerImmediate = false,
    bool forceImmediate = false,
  }) {
    if (_disposed) {
      _stopPolling();
      return;
    }
    final conn = ref.read(connectionProvider);
    final active = ref.read(appLifecycleProvider);
    if (!conn.isAuthenticated || !active) {
      _stopPolling();
      return;
    }

    final tab = ref.read(activeTabIndexProvider);
    final subTab = ref.read(commSubTabProvider);
    final b = state.bundle;
    final pendingActive =
        state.pendingDial != null && !state.pendingDial!.timedOut;
    final pendingCellActive = state.pendingCellularDial != null &&
        !state.pendingCellularDial!.timedOut;
    final cellActive = state.hasAnyCellularCall;
    final needsFastPoll = pendingActive ||
        pendingCellActive ||
        cellActive ||
        _hangingUpCallIds.isNotEmpty ||
        _serviceStopping ||
        (b != null &&
            (b.anyActiveOrRingingCall ||
                b.anyVoiceOtpArmed ||
                b.anyVoiceRecording)) ||
        (tab == _commTabIndex && (subTab == 1 || subTab == 2));

    if (triggerImmediate &&
        (forceImmediate ||
            (_activeRefreshSeq == null && (_loadSeq == 0 || needsFastPoll)))) {
      unawaited(refreshStatus());
    }

    final desired = needsFastPoll ? _fastPollDuration : _idlePollDuration;
    if (_pollTimer != null && _pollInterval == desired) return;
    _stopPolling();
    _pollInterval = desired;
    _pollTimer = Timer.periodic(desired, (_) {
      if (_disposed) return;
      if (_activeRefreshSeq == null) {
        unawaited(refreshStatus());
      }
      final slotsToPoll = <int>{};
      final pendingSlot = state.pendingCellularDial?.slot;
      if (pendingSlot == 1 || pendingSlot == 2) {
        slotsToPoll.add(pendingSlot!);
      }
      for (final entry in state.cellularCallsBySlot.entries) {
        if (entry.value.calls.isNotEmpty && (entry.key == 1 || entry.key == 2)) {
          slotsToPoll.add(entry.key);
        }
      }
      for (final s in slotsToPoll) {
        unawaited(refreshCellularCalls(s, fromTimer: true));
      }
    });
  }

  @override
  PendingDialTarget? _reconcilePendingDial(VoWifiStatusBundle parsed) {
    final pending = state.pendingDial;
    if (pending == null) return null;
    for (final l in parsed.lines) {
      final c = l.activeCall;
      if (c == null || c.isIncoming) continue;
      if (pending.callId != null && pending.callId!.isNotEmpty) {
        // Strict match when callId is known: a different callId must never clear pending.
        if (c.callId == pending.callId &&
            (pending.lineId.isEmpty || l.lineId == pending.lineId)) {
          _pendingDialTimer?.cancel();
          _pendingDialTimer = null;
          return null;
        }
      } else {
        final lineAndPeerMatch =
            (pending.lineId.isEmpty || l.lineId == pending.lineId) &&
                normalizeDialNumber(c.to) == pending.to;
        if (lineAndPeerMatch) {
          _pendingDialTimer?.cancel();
          _pendingDialTimer = null;
          return null;
        }
      }
    }
    if (!pending.timedOut &&
        DateTime.now().difference(pending.startedAt) >= _pendingDialTimeout) {
      return pending.copyWith(timedOut: true);
    }
    return pending;
  }

  @override
  void _pruneHangingUp(VoWifiStatusBundle parsed) {
    if (_hangingUpCallIds.isEmpty) return;
    final liveIds = {
      for (final l in parsed.lines)
        if (l.activeCall != null && l.activeCall!.callId.isNotEmpty)
          l.activeCall!.callId,
    };
    _hangingUpCallIds.removeWhere((id) => !liveIds.contains(id));
  }

  void dismissPendingDial() {
    if (state.pendingDial == null) return;
    _pendingDialTimer?.cancel();
    _pendingDialTimer = null;
    state = state.copyWith(clearPendingDial: true);
    _syncPolling();
  }

  void dismissPendingCellularDial() {
    if (state.pendingCellularDial == null) return;
    _pendingCellularDialTimer?.cancel();
    _pendingCellularDialTimer = null;
    state = state.copyWith(clearPendingCellularDial: true);
    _syncPolling();
  }

  @override
  void _syncAudioWithBundle(VoWifiStatusBundle bundle) {
    final audioState = ref.read(vowifiAudioProvider);
    if (!audioState.isActive || audioState.callId.isEmpty) return;
    final matched = bundle.findUniqueLineByCallId(audioState.callId);
    final valid = !_serviceStopping &&
        !_hangingUpCallIds.contains(audioState.callId) &&
        matched != null &&
        !matched.voiceCallActive &&
        matched.activeCall?.isEstablished == true &&
        matched.supportsBrowserAudio;
    if (!valid) {
      unawaited(
        ref.read(vowifiAudioProvider.notifier).disconnect(
              sendRemoteClose: false,
              reason: matched?.voiceCallActive == true
                  ? '通话已转入自动录音，已断开手机语音'
                  : '通话已结束或状态变化，已断开手机语音',
            ),
      );
    }
  }

  bool isCallAudioReady(String callId, {String lineId = ''}) {
    if (_serviceStopping || state.serviceStatusStale) return false;
    final cleanCall = callId.trim();
    final cleanLine = lineId.trim();
    if (_hangingUpCallIds.contains(cleanCall)) return false;
    final b = state.bundle;
    if (b == null ||
        !isValidVoControlId(cleanCall) ||
        (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine))) {
      return false;
    }
    final line = b.findLineByCall(cleanCall, lineId: cleanLine);
    return line != null &&
        !line.voiceCallActive &&
        line.activeCall?.isEstablished == true &&
        line.supportsBrowserAudio;
  }

  @override
  Future<bool> refreshStatus() async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return false;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final startSvcGen = _serviceStopOpGen;
    final seq = ++_loadSeq;
    _activeRefreshSeq = seq;
    final hasData = state.bundle != null;
    if (!hasData) {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'vowifi.status',
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 15),
          );
      if (!_isSessionValid(sGen) ||
          lifeGen != _lifecycleGen ||
          seq != _loadSeq ||
          !ref.read(appLifecycleProvider)) {
        return false;
      }
      if (env == null || !env.ok) {
        final msg = env?.errorMessage ?? '无法读取 VoWiFi 状态';
        state = state.copyWith(
          loading: false,
          sim2StandbyStale: true,
          serviceStatusStale: hasData ? true : state.serviceStatusStale,
          error: hasData ? null : msg,
          refreshError: hasData ? msg : null,
        );
        return false;
      }
      if (!_hasCompleteStatusPayload(env.data)) {
        const msg = '服务端返回了不完整的 VoWiFi 状态，已保留当前快照';
        state = state.copyWith(
          loading: false,
          sim2StandbyStale: true,
          serviceStatusStale: hasData ? true : state.serviceStatusStale,
          error: hasData ? null : msg,
          refreshError: hasData ? msg : null,
        );
        return false;
      }
      final parsed = VoWifiStatusBundle.fromJson(env.data);
      _pruneHangingUp(parsed);
      if (!_serviceOpInFlight &&
          startSvcGen == _serviceStopOpGen &&
          _serviceStopping &&
          (parsed.isServiceConfirmedStopped ||
              (_clearStopLockOnRunning && parsed.serviceActive))) {
        _serviceStopping = false;
        _clearStopLockOnRunning = false;
      }
      final nextPending = _reconcilePendingDial(parsed);
      state = state.copyWith(
        loading: false,
        bundle: parsed,
        sim2StandbyStale: false,
        serviceStatusStale: false,
        pendingDial: nextPending,
        clearPendingDial: nextPending == null,
        clearError: true,
        clearRefreshError: true,
      );
      _syncAudioWithBundle(parsed);
      _syncPolling();
      return true;
    } finally {
      if (_isSessionValid(sGen) && _activeRefreshSeq == seq) {
        _activeRefreshSeq = null;
        if (state.loading) {
          state = state.copyWith(loading: false);
        }
      }
    }
  }

  @override
  Future<void> refreshCellularCalls(
    int slot, {
    bool fromTimer = false,
  }) async {
    if (slot != 1 && slot != 2) return;
    if (fromTimer && (_cellularInFlightCountBySlot[slot] ?? 0) > 0) return;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final seq = (_cellularLoadSeqBySlot[slot] ?? 0) + 1;
    _cellularLoadSeqBySlot[slot] = seq;
    _cellularInFlightCountBySlot[slot] =
        (_cellularInFlightCountBySlot[slot] ?? 0) + 1;
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'call.status',
            params: {'slot': slot},
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 10),
          );
      if (!_isSessionValid(sGen) ||
          lifeGen != _lifecycleGen ||
          _cellularLoadSeqBySlot[slot] != seq ||
          !ref.read(appLifecycleProvider)) {
        return;
      }
      if (env == null || !env.ok) {
        _cellularFetchedAtBySlot.remove(slot);
        state = state.copyWith(
          staleCellularSlots: {...state.staleCellularSlots, slot},
        );
        return;
      }
      final parsed = CellularCallsSnapshot.tryParseStrict(
        env.data,
        expectedSlot: slot,
      );
      if (parsed == null) {
        _cellularFetchedAtBySlot.remove(slot);
        state = state.copyWith(
          staleCellularSlots: {...state.staleCellularSlots, slot},
        );
        return;
      }
      _cellularFetchedAtBySlot[slot] = DateTime.now();
      final nextBySlot = Map<int, CellularCallsSnapshot>.from(
        state.cellularCallsBySlot,
      )..[slot] = parsed;
      final nextStale = Set<int>.from(state.staleCellularSlots)..remove(slot);
      final prevActive = state.activeCellularSlot;
      final prevHasCalls = prevActive != null &&
          (nextBySlot[prevActive]?.calls.isNotEmpty == true);
      final nextActive =
          parsed.calls.isNotEmpty || !prevHasCalls ? slot : prevActive;

      final pending = state.pendingCellularDial;
      final clearPending =
          pending != null && _matchesPendingCellularDial(pending, parsed);
      if (clearPending) {
        _pendingCellularDialTimer?.cancel();
        _pendingCellularDialTimer = null;
      }
      state = state.copyWith(
        cellularCallsBySlot: Map<int, CellularCallsSnapshot>.unmodifiable(
          nextBySlot,
        ),
        staleCellularSlots: Set<int>.unmodifiable(nextStale),
        activeCellularSlot: nextActive,
        clearPendingCellularDial: clearPending,
      );
      _syncPolling();
    } finally {
      if (_isSessionValid(sGen)) {
        final nextCount = (_cellularInFlightCountBySlot[slot] ?? 1) - 1;
        if (nextCount <= 0) {
          _cellularInFlightCountBySlot.remove(slot);
        } else {
          _cellularInFlightCountBySlot[slot] = nextCount;
        }
      }
    }
  }
}
