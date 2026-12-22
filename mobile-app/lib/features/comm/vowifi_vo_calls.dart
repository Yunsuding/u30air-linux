part of 'vowifi_controller.dart';

mixin _VoWifiVoCallsMixin on _VoWifiControllerBase {
  Future<({bool ok, bool pending, String? callId, String message})> dialVoWifi({
    required String lineId,
    required String to,
  }) async {
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, pending: false, callId: null, message: '应用不在前台，暂不允许拨号');
    }
    final cleanTo = normalizeDialNumber(to);
    if (!isValidDialNumber(cleanTo)) {
      return (
        ok: false,
        pending: false,
        callId: null,
        message: '号码格式无效（2~24 位数字/*/#，可选 +）',
      );
    }
    final cleanLineId = lineId.trim();
    if (cleanLineId.isNotEmpty && !isValidVoLineId(cleanLineId)) {
      return (ok: false, pending: false, callId: null, message: 'VoWiFi 线路 ID 无效');
    }
    if (state.pendingDial != null) {
      return (
        ok: false,
        pending: true,
        callId: state.pendingDial!.callId,
        message: '上次拨号结果待确认，请先查询或解除后再拨打',
      );
    }
    if (state.pendingCellularDial != null || _hasFreshCellularCall()) {
      return (ok: false, pending: false, callId: null, message: '当前有蜂窝通话或待确认拨号');
    }
    if (state.actionBusy) {
      return (ok: false, pending: false, callId: null, message: '上一项操作正在执行，请稍候');
    }

    final b = state.bundle;
    if (b == null || state.serviceStatusStale || _serviceStopping) {
      return (
        ok: false,
        pending: false,
        callId: null,
        message: _serviceStopping
            ? 'VoWiFi 服务正在停止/重启中，请稍候刷新'
            : 'VoWiFi 状态未确认或已过期，请先刷新状态',
      );
    }
    final targetLine = _resolveLineTarget(
      b,
      wantLineId: cleanLineId,
      requireServiceActive: true,
      requireRegistered: true,
      forbidMultiBlocked: true,
      forbidAnyCall: true,
    );
    if (targetLine == null) {
      return (
        ok: false,
        pending: false,
        callId: null,
        message: b.multiBlocked
            ? '副卡多号码切换状态待核对，已禁止呼出'
            : (b.anyVoiceRecording
                ? '当前有自动录音活动，禁止发起人工 VoWiFi 拨号'
                : (b.anyActiveOrRingingCall
                    ? '当前已有进行中或振铃通话，请勿重复呼出'
                    : '所选 VoWiFi 线路不可用、未注册或已下线，请重新选择')),
      );
    }

    final frozenLineId = targetLine.lineId;
    final frozenIccid = targetLine.iccidMasked;
    final frozenSlot = targetLine.slot;
    final frozenMsisdn = targetLine.msisdn;
    final frozenCarrier = targetLine.carrier;
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(
      actionBusy: true,
      clearLastMessage: true,
      clearRefreshError: true,
    );
    try {
      final needCellRefresh = [
        for (final s in _allCellularSlots)
          if (!_isCellularSlotFresh(s)) s,
      ];
      if (needCellRefresh.isNotEmpty) {
        await Future.wait(needCellRefresh.map((s) => refreshCellularCalls(s)));
        if (!_isSessionValid(sGen) || opSeq != _actionSeq) {
          return (ok: false, pending: false, callId: null, message: '会话已切换');
        }
        if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return (
            ok: false,
            pending: false,
            callId: null,
            message: '应用已切换前后台，已取消拨号',
          );
        }
      }
      if (state.staleCellularSlots.isNotEmpty ||
          !_allCellularSlots.every(_isCellularSlotFresh)) {
        const msg = '蜂窝通话状态未核实或刷新失败，已禁止拨号';
        state = state.copyWith(refreshError: msg);
        return (ok: false, pending: false, callId: null, message: msg);
      }
      if (state.pendingDial != null) {
        return (
          ok: false,
          pending: true,
          callId: state.pendingDial!.callId,
          message: '上次拨号结果待确认，请先查询或解除后再拨打',
        );
      }
      if (state.pendingCellularDial != null || state.hasAnyCellularCall) {
        const msg = '当前有蜂窝通话或待确认拨号';
        state = state.copyWith(refreshError: msg);
        return (ok: false, pending: false, callId: null, message: msg);
      }
      if (state.serviceStatusStale || _serviceStopping) {
        final msg = _serviceStopping
            ? 'VoWiFi 服务正在停止/重启中，请稍候刷新'
            : 'VoWiFi 状态未确认或已过期，请先刷新状态';
        state = state.copyWith(refreshError: msg);
        return (ok: false, pending: false, callId: null, message: msg);
      }
      if (_resolveLineTarget(
            state.bundle,
            wantLineId: frozenLineId,
            requireServiceActive: true,
            requireRegistered: true,
            forbidMultiBlocked: true,
            forbidAnyCall: true,
            wantIccid: frozenIccid,
            wantSlot: frozenSlot,
            wantMsisdn: frozenMsisdn,
            wantCarrier: frozenCarrier,
            strictFreeze: true,
          ) ==
          null) {
        const msg = '发送前目标线路状态已变化，已中止拨号';
        state = state.copyWith(refreshError: msg);
        return (ok: false, pending: false, callId: null, message: msg);
      }
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vowifi.call',
                params: {
                  'action': 'dial',
                  'call_id': '', // Server requires empty call_id on dial.
                  'to': cleanTo,
                  if (frozenLineId.isNotEmpty) 'line_id': frozenLineId,
                },
                targetScope: 'vowifi:dial',
                expectedDeviceId: devId,
                expectedEpoch: epoch,
                receiveTimeout: const Duration(seconds: 28),
                preDispatchGuard: () {
                  if (lifeGen != _lifecycleGen ||
                      !ref.read(appLifecycleProvider)) {
                    return '应用已切换前后台，已中止 VoWiFi 拨号';
                  }
                  if (state.serviceStatusStale || _serviceStopping) {
                    return 'VoWiFi 服务状态已过期或正在停止/重启，已中止拨号';
                  }
                  if (state.pendingDial != null) {
                    return '已有待确认拨号，已阻止重复呼出';
                  }
                  if (state.staleCellularSlots.isNotEmpty ||
                      !_allCellularSlots.every(_isCellularSlotFresh)) {
                    return '蜂窝通话状态未核实或已过期，无法核实互斥，已中止 VoWiFi 拨号';
                  }
                  if (state.pendingCellularDial != null ||
                      state.hasAnyCellularCall) {
                    return '当前有蜂窝通话进行中，已中止 VoWiFi 拨号';
                  }
                  if (_resolveLineTarget(
                        state.bundle,
                        wantLineId: frozenLineId,
                        requireServiceActive: true,
                        requireRegistered: true,
                        forbidMultiBlocked: true,
                        forbidAnyCall: true,
                        wantIccid: frozenIccid,
                        wantSlot: frozenSlot,
                        wantMsisdn: frozenMsisdn,
                        wantCarrier: frozenCarrier,
                        strictFreeze: true,
                      ) ==
                      null) {
                    return '发送前目标线路状态已变化，已中止拨号';
                  }
                  return null;
                },
              );
      if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) {
        return (ok: false, pending: false, callId: null, message: '会话已切换');
      }
      final lifecycleChanged =
          lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider);
      if (env.preDispatchRejected) {
        final msg = env.errorMessage ?? '发送前状态变化，未发起呼叫';
        if (!lifecycleChanged) {
          state = state.copyWith(refreshError: msg);
        }
        return (ok: false, pending: false, callId: null, message: msg);
      }
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      final rawCallId = env.data['call_id']?.toString().trim();
      final validCallId =
          (rawCallId != null && isValidVoControlId(rawCallId)) ? rawCallId : null;
      final pending = !definitive || env.data['pending'] == true;
      if (pending || env.ok) {
        // Track EVERY accepted or uncertain dial until status confirms the call, times out, or is dismissed.
        final nextPending = PendingDialTarget(
          lineId: frozenLineId,
          to: cleanTo,
          callId: validCallId,
          startedAt: DateTime.now(),
        );
        _armPendingDialTimer();
        final hasPartialWarning = env.partial &&
            !env.ok &&
            (env.errorMessage?.trim().isNotEmpty ?? false);
        final displayMsg = hasPartialWarning
            ? env.errorMessage!
            : (env.data['msg']?.toString() ?? '已发起拨号，正在同步通话状态…');
        if (hasPartialWarning) {
          state = state.copyWith(
            pendingDial: nextPending,
            refreshError: lifecycleChanged ? state.refreshError : displayMsg,
          );
        } else {
          state = state.copyWith(
            pendingDial: nextPending,
            lastMessage: lifecycleChanged ? state.lastMessage : displayMsg,
          );
        }
        if (!lifecycleChanged || ref.read(appLifecycleProvider)) {
          unawaited(refreshStatus());
          _syncPolling();
        }
        if (hasPartialWarning) {
          return (
            ok: false,
            pending: true,
            callId: validCallId,
            message: displayMsg,
          );
        }
        return (
          ok: env.ok || pending,
          pending: pending,
          callId: validCallId,
          message: env.data['msg']?.toString() ?? '已发起拨号，请勿重复拨打',
        );
      }
      final err = env.errorMessage ?? env.data['error']?.toString() ?? '拨号失败';
      if (!lifecycleChanged) {
        state = state.copyWith(refreshError: err);
      }
      return (ok: false, pending: false, callId: null, message: err);
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<({bool ok, String message})> answerCall({
    required String callId,
    required String lineId,
  }) async {
    final cleanCall = callId.trim();
    final cleanLine = lineId.trim();
    if (!isValidVoControlId(cleanCall) ||
        (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine))) {
      return (ok: false, message: '通话或线路 ID 无效，请刷新状态');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再接听');
    }
    final lifeGen = _lifecycleGen;
    final liveLine =
        state.bundle?.findLineByCall(cleanCall, lineId: cleanLine);
    if (liveLine?.activeCall?.isRinging != true) {
      return (ok: false, message: '来电已结束或线路不匹配，请刷新状态');
    }
    if (liveLine!.voiceCallActive) {
      return (ok: false, message: '当前通话正在自动录音，无法人工接听');
    }
    final frozenLineId = liveLine.lineId;
    return _sendVoCallAction(
      action: 'answer',
      callId: cleanCall,
      lineId: frozenLineId,
      successFallback: '已发送接听响应',
      guard: () {
        if (lifeGen != _lifecycleGen ||
            !ref.read(appLifecycleProvider) ||
            state.serviceStatusStale) {
          return '生命周期变化或 VoWiFi 状态已过期，未发送接听';
        }
        final l = state.bundle?.findLineByCall(cleanCall, lineId: frozenLineId);
        if (l == null || l.lineId != frozenLineId) return '目标线路已变化，未发送接听';
        if (l.activeCall?.isRinging != true) return '来电状态已变化，未发送接听';
        if (l.voiceCallActive) return '通话已进入自动录音，未发送接听';
        return null;
      },
    );
  }

  Future<({bool ok, String message})> rejectCall({
    required String callId,
    required String lineId,
  }) async {
    final cleanCall = callId.trim();
    final cleanLine = lineId.trim();
    if (!isValidVoControlId(cleanCall) ||
        (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine))) {
      return (ok: false, message: '通话或线路 ID 无效，请刷新状态');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再拒接');
    }
    final lifeGen = _lifecycleGen;
    final liveLine =
        state.bundle?.findLineByCall(cleanCall, lineId: cleanLine);
    if (liveLine?.activeCall?.isRinging != true) {
      return (ok: false, message: '来电已结束或线路不匹配，请刷新状态');
    }
    if (liveLine!.voiceCallActive) {
      return (ok: false, message: '当前通话正在自动录音，无法按来电拒接');
    }
    final frozenLineId = liveLine.lineId;
    return _sendVoCallAction(
      action: 'reject',
      callId: cleanCall,
      lineId: frozenLineId,
      successFallback: '已发送拒接响应',
      guard: () {
        if (lifeGen != _lifecycleGen ||
            !ref.read(appLifecycleProvider) ||
            state.serviceStatusStale) {
          return '生命周期变化或 VoWiFi 状态已过期，未发送拒接';
        }
        final l = state.bundle?.findLineByCall(cleanCall, lineId: frozenLineId);
        if (l == null || l.lineId != frozenLineId) return '目标线路已变化，未发送拒接';
        if (l.activeCall?.isRinging != true) return '来电状态已变化，未发送拒接';
        if (l.voiceCallActive) return '通话已进入自动录音，未发送拒接';
        return null;
      },
    );
  }

  /// Hangs up the carrier SIP call (or ends active auto-recording).
  /// Scopes audio teardown strictly to the target `callId` so sibling calls keep audio.
  Future<({bool ok, String message})> hangupCall({
    required String callId,
    required String lineId,
  }) async {
    final cleanCall = callId.trim();
    final cleanLine = lineId.trim();
    if (!isValidVoControlId(cleanCall) ||
        (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine))) {
      return (ok: false, message: '通话或线路 ID 无效，请刷新状态');
    }
    final liveLine =
        state.bundle?.findLineByCall(cleanCall, lineId: cleanLine);
    if (liveLine?.activeCall == null) {
      return (ok: false, message: '目标通话已结束或线路不匹配，请刷新状态');
    }
    if (state.actionBusy) {
      return (ok: false, message: '上一项操作正在执行，请稍候');
    }
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) {
      return (ok: false, message: '未登录，无法挂断');
    }
    if (!_hangingUpCallIds.add(cleanCall)) {
      return (ok: false, message: '该通话正在挂断中，请等待状态刷新确认');
    }
    final frozenLineId = liveLine!.lineId;
    final devId = conn.activeDeviceId;
    final epoch = conn.sessionEpoch;
    final sGen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearRefreshError: true);
    var keepHangupLock = false;
    try {
      final audio = ref.read(vowifiAudioProvider);
      if (audio.isActive && audio.callId == cleanCall) {
        await ref
            .read(vowifiAudioProvider.notifier)
            .disconnect(sendRemoteClose: true);
      }
      final liveConn = ref.read(connectionProvider);
      if (!_isSessionValid(sGen) ||
          opSeq != _actionSeq ||
          !liveConn.isAuthenticated ||
          liveConn.activeDeviceId != devId ||
          liveConn.sessionEpoch != epoch) {
        return (ok: false, message: '设备会话已切换，已取消挂断');
      }
      final res = await _sendVoCallActionLocked(
        action: 'hangup',
        callId: cleanCall,
        lineId: frozenLineId,
        successFallback: '已发送挂断请求',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        sGen: sGen,
        opSeq: opSeq,
        guard: () {
          final l =
              state.bundle?.findLineByCall(cleanCall, lineId: frozenLineId);
          return (l != null && l.lineId == frozenLineId && l.activeCall != null)
              ? null
              : '通话已结束或线路已变化，未重复发送挂断';
        },
      );
      if (!res.preDispatchRejected && !res.definiteFailure) {
        // Keep this callId locked out from audio reconnect on both accepted and uncertain outcomes.
        keepHangupLock = true;
        _syncPolling();
      }
      return (ok: res.ok, message: res.message);
    } finally {
      if (_isSessionValid(sGen) && !keepHangupLock) {
        _hangingUpCallIds.remove(cleanCall);
      }
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<({bool ok, String message})> sendVoWifiDtmf({
    required String callId,
    required String lineId,
    required String digits,
  }) async {
    final cleanCall = callId.trim();
    final cleanLine = lineId.trim();
    final clean = digits.trim();
    if (!isValidVoControlId(cleanCall) ||
        (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine)) ||
        !isValidVoDtmf(clean)) {
      return (ok: false, message: 'DTMF 按键或通话 ID 无效（仅支持 0-9 * # A-D，最多 16 位）');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再发送按键');
    }
    final lifeGen = _lifecycleGen;
    final liveLine =
        state.bundle?.findLineByCall(cleanCall, lineId: cleanLine);
    if (liveLine?.activeCall?.isEstablished != true ||
        liveLine!.voiceCallActive) {
      return (ok: false, message: '仅可在已接通且非录音的人工通话中发送按键');
    }
    final frozenLineId = liveLine.lineId;
    return _sendVoCallAction(
      action: 'dtmf',
      callId: cleanCall,
      lineId: frozenLineId,
      digits: clean,
      successFallback: '已发送按键 $clean',
      guard: () {
        if (lifeGen != _lifecycleGen ||
            !ref.read(appLifecycleProvider) ||
            state.serviceStatusStale) {
          return '生命周期变化或 VoWiFi 状态已过期，未发送按键';
        }
        final l = state.bundle?.findLineByCall(cleanCall, lineId: frozenLineId);
        if (l == null || l.lineId != frozenLineId) return '目标线路已变化，未发送按键';
        if (l.activeCall?.isEstablished != true || l.voiceCallActive) {
          return '通话状态已变化或进入录音，未发送按键';
        }
        return null;
      },
    );
  }

  Future<({bool ok, String message})> _sendVoCallAction({
    required String action,
    required String callId,
    required String lineId,
    String digits = '',
    required String successFallback,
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
      final res = await _sendVoCallActionLocked(
        action: action,
        callId: callId,
        lineId: lineId,
        digits: digits,
        successFallback: successFallback,
        expectedDeviceId: conn.activeDeviceId,
        expectedEpoch: conn.sessionEpoch,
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

  Future<
      ({
        bool ok,
        bool preDispatchRejected,
        bool definiteFailure,
        String message,
      })> _sendVoCallActionLocked({
    required String action,
    required String callId,
    required String lineId,
    String digits = '',
    required String successFallback,
    required String? expectedDeviceId,
    required int expectedEpoch,
    required int sGen,
    required int opSeq,
    String? Function()? guard,
  }) async {
    final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
          rpcMethod: 'vowifi.call',
          params: {
            'action': action,
            'call_id': callId,
            if (lineId.isNotEmpty) 'line_id': lineId,
            if (digits.isNotEmpty) 'digits': digits,
          },
          targetScope: 'vowifi:call:$action',
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
          receiveTimeout: const Duration(seconds: 26),
          preDispatchGuard: guard,
        );
    if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) {
      return (
        ok: false,
        preDispatchRejected: false,
        definiteFailure: false,
        message: '会话已切换',
      );
    }
    unawaited(refreshStatus());
    final definitive = ConnectionController.isDefinitiveWriteResponse(env);
    if ((env.ok && definitive) || env.data['pending'] == true) {
      final msg = env.data['msg']?.toString() ?? successFallback;
      state = state.copyWith(lastMessage: msg);
      return (
        ok: true,
        preDispatchRejected: false,
        definiteFailure: false,
        message: msg,
      );
    }
    final err = env.errorMessage ?? env.data['error']?.toString() ?? '操作失败或结果待核实';
    state = state.copyWith(refreshError: err);
    return (
      ok: false,
      preDispatchRejected: env.preDispatchRejected,
      definiteFailure: definitive && !env.ok,
      message: err,
    );
  }
}
