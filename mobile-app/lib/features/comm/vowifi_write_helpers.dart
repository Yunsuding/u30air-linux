part of 'vowifi_controller.dart';

mixin _VoWifiWriteHelpersMixin on _VoWifiControllerBase {
  bool _isValidVoActiveCall(dynamic raw) {
    if (raw == null) return true;
    if (raw is! Map) return false;
    if (raw.isEmpty) return true;
    final callId = raw['call_id'];
    final callState = raw['state'];
    return callId is String &&
        callId.trim().isNotEmpty &&
        callState is String &&
        callState.trim().isNotEmpty;
  }

  bool _hasValidVoiceCallActiveField(Map item) =>
      !item.containsKey('voice_call_active') ||
      item['voice_call_active'] == null ||
      parseVoBoolOrNull(item['voice_call_active']) != null;

  bool _isValidVoLineMap(dynamic item) {
    if (item is! Map || item.isEmpty) return false;
    final hasState = item['state'] is String &&
        (item['state'] as String).trim().isNotEmpty;
    final hasRegistered = item['registered'] is bool;
    if (!hasState && !hasRegistered) return false;
    if (!_isValidVoActiveCall(item['active_call'])) return false;
    if (!_hasValidVoiceCallActiveField(item)) return false;
    return true;
  }

  @override
  bool _hasCompleteStatusPayload(Map<String, dynamic> data) {
    if (data['service_active'] is! bool) return false;
    final st = data['status'];
    if (st is! Map || st.isEmpty) return false;
    var hasValidLines = false;
    if (st.containsKey('lines')) {
      final rawLines = st['lines'];
      if (rawLines is! List) return false;
      if (rawLines.isNotEmpty) {
        for (final item in rawLines) {
          if (!_isValidVoLineMap(item)) return false;
        }
        hasValidLines = true;
      }
    }
    if (hasValidLines) return true;
    final rawState = st['state'];
    final hasValidState = rawState is String && rawState.trim().isNotEmpty;
    return hasValidState &&
        _isValidVoActiveCall(st['active_call']) &&
        _hasValidVoiceCallActiveField(st);
  }

  @override
  VoWifiLineStatus? _resolveLineTarget(
    VoWifiStatusBundle? b, {
    required String wantLineId,
    bool requireServiceActive = false,
    bool requireRegistered = false,
    bool forbidMultiBlocked = false,
    bool forbidAnyCall = false,
    String? wantIccid,
    int? wantSlot,
    String? wantMsisdn,
    String? wantCarrier,
    bool strictFreeze = false,
  }) {
    if (b == null) return null;
    if (requireServiceActive && !b.serviceActive) return null;
    if (forbidMultiBlocked && b.multiBlocked) return null;
    if (forbidAnyCall && (b.anyActiveOrRingingCall || b.anyVoiceRecording)) {
      return null;
    }
    if (wantLineId.isEmpty && b.isMultiMode) return null;
    VoWifiLineStatus? matched;
    if (wantLineId.isNotEmpty) {
      final matches = b.lines.where((l) => l.lineId == wantLineId).toList();
      if (matches.length != 1) return null;
      matched = matches.single;
      if (strictFreeze &&
          (matched.iccidMasked != wantIccid ||
              ((wantIccid == null || wantIccid.isEmpty) &&
                  (matched.slot != wantSlot ||
                      matched.msisdn != wantMsisdn ||
                      matched.carrier != wantCarrier)))) {
        return null;
      }
    } else if (!b.isMultiMode && b.lines.length == 1) {
      matched = b.lines.first;
      if (strictFreeze) {
        // Always compare full identity fields for empty line_id (masked ICCID alone may collide).
        if (matched.lineId.isNotEmpty ||
            matched.iccidMasked != wantIccid ||
            matched.slot != wantSlot ||
            matched.msisdn != wantMsisdn ||
            matched.carrier != wantCarrier) {
          return null;
        }
      }
    }
    if (matched == null) return null;
    if (requireRegistered && !matched.registered) return null;
    if (forbidMultiBlocked && matched.multiBlocked) return null;
    if (forbidAnyCall &&
        (matched.voiceCallActive || matched.activeCall != null)) {
      return null;
    }
    return matched;
  }

  @override
  bool _matchesPendingCellularDial(
    PendingCellularDialTarget pending,
    CellularCallsSnapshot parsed,
  ) {
    if (pending.slot != parsed.slot) return false;
    for (final c in parsed.calls) {
      if (!c.isOutgoing) continue;
      if (pending.callId != null) {
        if (c.id == pending.callId) return true;
        continue;
      }
      final norm = normalizeDialNumber(c.number);
      if (norm.isNotEmpty && c.number != '未知号码' && norm == pending.number) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<({bool ok, String message})> _runVoWriteWithBundle({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    String? expectedDeviceId,
    int? expectedEpoch,
    String? Function()? guard,
  }) async {
    if (state.actionBusy) {
      return (ok: false, message: '上一项操作正在执行，请稍候');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearRefreshError: true);
    try {
      final res = await _runVoWriteWithBundleLocked(
        rpcMethod: rpcMethod,
        params: params,
        scope: scope,
        fallbackOk: fallbackOk,
        expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
        expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
        sGen: sGen,
        opSeq: opSeq,
        guard: guard,
      );
      return (ok: res.ok, message: res.message);
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  @override
  Future<
      ({
        bool ok,
        bool preDispatchRejected,
        bool definiteFailure,
        bool hasFreshStatus,
        bool? freshServiceActive,
        String message,
      })> _runVoWriteWithBundleLocked({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    required String? expectedDeviceId,
    required int expectedEpoch,
    required int sGen,
    required int opSeq,
    int? expectedLifeGen,
    bool isServiceControl = false,
    String? Function()? guard,
  }) async {
    final lifeGen = expectedLifeGen ?? _lifecycleGen;
    final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
          rpcMethod: rpcMethod,
          params: params,
          targetScope: scope,
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
          receiveTimeout: const Duration(seconds: 30),
          preDispatchGuard: guard,
        );
    if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) {
      return (
        ok: false,
        preDispatchRejected: false,
        definiteFailure: false,
        hasFreshStatus: false,
        freshServiceActive: null,
        message: '会话已切换',
      );
    }
    final definitive = ConnectionController.isDefinitiveWriteResponse(env);
    if (env.ok && definitive) {
      final hasCompleteStatus = _hasCompleteStatusPayload(env.data);
      final msg = env.data['msg']?.toString() ?? fallbackOk;
      if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
        // Never apply a pre-pause bundle or clear stale flags across pause/resume boundaries.
        _loadSeq++;
        _activeRefreshSeq = null;
        state = state.copyWith(
          sim2StandbyStale: true,
          serviceStatusStale:
              state.bundle != null ? true : state.serviceStatusStale,
          lastMessage: msg,
        );
        if (ref.read(appLifecycleProvider) && !isServiceControl) {
          unawaited(refreshStatus());
          _syncPolling();
        }
        return (
          ok: true,
          preDispatchRejected: false,
          definiteFailure: false,
          hasFreshStatus: false,
          freshServiceActive: null,
          message: msg,
        );
      }
      if (hasCompleteStatus) {
        _loadSeq++;
        _activeRefreshSeq = null;
        final parsed = VoWifiStatusBundle.fromJson(env.data);
        _pruneHangingUp(parsed);
        if (!isServiceControl &&
            !_serviceOpInFlight &&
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
          lastMessage: msg,
          clearError: true,
        );
        _syncAudioWithBundle(parsed);
        _syncPolling();
        return (
          ok: true,
          preDispatchRejected: false,
          definiteFailure: false,
          hasFreshStatus: true,
          freshServiceActive: parsed.serviceActiveExplicit,
          message: msg,
        );
      } else {
        _loadSeq++;
        _activeRefreshSeq = null;
        state = state.copyWith(
          sim2StandbyStale: true,
          serviceStatusStale:
              state.bundle != null ? true : state.serviceStatusStale,
          lastMessage: msg,
        );
        if (!isServiceControl) {
          unawaited(refreshStatus());
          _syncPolling();
        }
        return (
          ok: true,
          preDispatchRejected: false,
          definiteFailure: false,
          hasFreshStatus: false,
          freshServiceActive: null,
          message: msg,
        );
      }
    }
    final err = env.errorMessage ?? env.data['error']?.toString() ?? '操作失败或结果待核实';
    if (!env.preDispatchRejected && !definitive) {
      _loadSeq++;
      _activeRefreshSeq = null;
      state = state.copyWith(
        sim2StandbyStale: true,
        serviceStatusStale:
            state.bundle != null ? true : state.serviceStatusStale,
        refreshError: err,
      );
      if (!isServiceControl) {
        unawaited(refreshStatus());
        _syncPolling();
      }
    } else {
      state = state.copyWith(refreshError: err);
    }
    return (
      ok: false,
      preDispatchRejected: env.preDispatchRejected,
      definiteFailure: definitive && !env.ok,
      hasFreshStatus: false,
      freshServiceActive: null,
      message: err,
    );
  }

  @override
  Future<({bool ok, String message})> _runSimpleWrite({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    bool captureUssdResult = false,
    String? expectedDeviceId,
    int? expectedEpoch,
    void Function()? onSuccess,
    void Function(bool lifecycleChanged)? onAcceptedOrUncertain,
    String? Function()? guard,
  }) async {
    if (state.actionBusy) {
      return (ok: false, message: '上一项操作正在执行，请稍候');
    }
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许执行通信操作');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearRefreshError: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: rpcMethod,
                params: params,
                targetScope: scope,
                expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
                expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
                receiveTimeout: const Duration(seconds: 35),
                preDispatchGuard: () {
                  if (lifeGen != _lifecycleGen ||
                      !ref.read(appLifecycleProvider)) {
                    return '应用已切换前后台，已中止通信操作';
                  }
                  return guard?.call();
                },
              );
      if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final lifecycleChanged =
          lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider);
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (env.ok && definitive) {
        final msg = env.data['msg']?.toString() ??
            env.data['text']?.toString() ??
            env.data['response']?.toString() ??
            fallbackOk;
        if (!lifecycleChanged) {
          state = state.copyWith(
            lastMessage: msg,
            lastUssdResult: captureUssdResult ? msg : state.lastUssdResult,
          );
        }
        onAcceptedOrUncertain?.call(lifecycleChanged);
        if (!lifecycleChanged || ref.read(appLifecycleProvider)) {
          onSuccess?.call();
        }
        return (ok: true, message: msg);
      }
      if (!env.preDispatchRejected && !definitive) {
        onAcceptedOrUncertain?.call(lifecycleChanged);
      }
      final err =
          env.errorMessage ?? env.data['error']?.toString() ?? '操作失败或结果待核实';
      if (!lifecycleChanged) {
        state = state.copyWith(refreshError: err);
      }
      return (ok: false, message: err);
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }
}
