part of 'vowifi_controller.dart';

mixin _VoWifiCellularCallsMixin on _VoWifiControllerBase {
  Future<({bool ok, String message})> dialCellular({
    required int slot,
    required String number,
  }) async {
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许蜂窝拨号');
    }
    if (slot != 1 && slot != 2) {
      return (ok: false, message: '无效 SIM 卡槽');
    }
    if (slot == 2 && !state.isSim2CellularAllowed) {
      return (ok: false, message: 'SIM 2 处于双待仅接收保护模式或状态未确认，禁止蜂窝拨号');
    }
    if (state.bundle == null || state.serviceStatusStale) {
      return (ok: false, message: 'VoWiFi 状态未确认或已过期，请先刷新核实互斥状态后再拨打');
    }
    if (state.pendingDial != null ||
        state.bundle?.anyActiveOrRingingCall == true ||
        state.bundle?.anyVoiceRecording == true) {
      return (ok: false, message: '当前有 VoWiFi 通话、自动录音或待确认拨号，禁止并发蜂窝拨号');
    }
    if (state.pendingCellularDial != null) {
      return (ok: false, message: '上次蜂窝拨号结果待确认，请等待或手动解除后再拨打');
    }
    if (_hasFreshCellularCall()) {
      return (ok: false, message: '当前已有活动蜂窝通话，请先挂断');
    }
    final clean = normalizeDialNumber(number);
    if (!isValidDialNumber(clean)) {
      return (ok: false, message: '号码格式无效');
    }
    if (state.actionBusy) {
      return (ok: false, message: '上一项操作正在执行，请稍候');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearRefreshError: true);
    try {
      final needCellRefresh = [
        for (final s in _allCellularSlots)
          if (!_isCellularSlotFresh(s)) s,
      ];
      if (needCellRefresh.isNotEmpty) {
        await Future.wait(needCellRefresh.map((s) => refreshCellularCalls(s)));
        if (!_isSessionValid(sGen) || opSeq != _actionSeq) {
          return (ok: false, message: '会话已切换');
        }
        if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return (ok: false, message: '应用已切换前后台，已取消蜂窝拨号');
        }
      }
      if (state.staleCellularSlots.isNotEmpty ||
          !_allCellularSlots.every(_isCellularSlotFresh)) {
        const msg = '蜂窝通话状态未核实或刷新失败，已禁止拨号';
        state = state.copyWith(refreshError: msg);
        return (ok: false, message: msg);
      }
      if (slot == 2 && !state.isSim2CellularAllowed) {
        const msg = 'SIM 2 保护状态已变化或未知，已中止拨号';
        state = state.copyWith(refreshError: msg);
        return (ok: false, message: msg);
      }
      if (state.bundle == null || state.serviceStatusStale) {
        const msg = 'VoWiFi 状态未确认或已过期，请先刷新核实互斥状态后再拨打';
        state = state.copyWith(refreshError: msg);
        return (ok: false, message: msg);
      }
      if (state.pendingDial != null ||
          state.bundle?.anyActiveOrRingingCall == true ||
          state.bundle?.anyVoiceRecording == true) {
        const msg = '当前有 VoWiFi 通话、自动录音或待确认拨号，禁止并发蜂窝拨号';
        state = state.copyWith(refreshError: msg);
        return (ok: false, message: msg);
      }
      if (state.pendingCellularDial != null || state.hasAnyCellularCall) {
        const msg = '当前已有活动或待确认蜂窝通话，请先挂断或等待确认';
        state = state.copyWith(refreshError: msg);
        return (ok: false, message: msg);
      }
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'call.dial',
                params: {'slot': slot, 'number': clean},
                targetScope: 'cell:dial:SIM$slot',
                expectedDeviceId: conn.activeDeviceId,
                expectedEpoch: conn.sessionEpoch,
                receiveTimeout: const Duration(seconds: 35),
                preDispatchGuard: () {
                  if (lifeGen != _lifecycleGen ||
                      !ref.read(appLifecycleProvider)) {
                    return '应用已切换前后台，已中止蜂窝拨号';
                  }
                  if (slot == 2 && !state.isSim2CellularAllowed) {
                    return 'SIM 2 保护状态已变化或未知，已中止拨号';
                  }
                  if (state.bundle == null || state.serviceStatusStale) {
                    return 'VoWiFi 状态已过期或未确认，无法核实录音互斥，已中止蜂窝拨号';
                  }
                  if (state.pendingDial != null ||
                      state.bundle?.anyActiveOrRingingCall == true ||
                      state.bundle?.anyVoiceRecording == true) {
                    return '发送前检测到 VoWiFi 通话、自动录音或待确认拨号，已中止蜂窝拨号';
                  }
                  if (state.staleCellularSlots.isNotEmpty ||
                      !_allCellularSlots.every(_isCellularSlotFresh)) {
                    return '蜂窝通话状态未核实或已过期，无法核实互斥，已中止蜂窝拨号';
                  }
                  if (state.pendingCellularDial != null ||
                      state.hasAnyCellularCall) {
                    return '已有活动或待确认蜂窝通话，已中止重复拨号';
                  }
                  return null;
                },
              );
      if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final lifecycleChanged =
          lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider);
      if (env.preDispatchRejected) {
        final msg = env.errorMessage ?? '发送前状态变化，未发起呼叫';
        if (!lifecycleChanged) {
          state = state.copyWith(refreshError: msg);
        }
        return (ok: false, message: msg);
      }
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      final isDefiniteFailure = definitive && !env.ok;
      if (isDefiniteFailure) {
        final err = env.errorMessage ?? env.data['error']?.toString() ?? '蜂窝拨号失败';
        if (!lifecycleChanged) {
          state = state.copyWith(refreshError: err);
        }
        return (ok: false, message: err);
      }
      // Track pending cellular dial until call.status confirms or 25s timer expires.
      _armPendingCellularDialTimer();
      final hasPartialWarning = env.partial &&
          !env.ok &&
          (env.errorMessage?.trim().isNotEmpty ?? false);
      final msg = hasPartialWarning
          ? env.errorMessage!
          : (env.ok
              ? (env.data['msg']?.toString() ?? '已发起 SIM $slot 语音呼叫，正在核实状态…')
              : (env.errorMessage ?? '蜂窝拨号结果待确认，请勿重复拨打'));
      final nextCellPending = PendingCellularDialTarget(
        slot: slot,
        number: clean,
        startedAt: DateTime.now(),
      );
      if (hasPartialWarning) {
        state = state.copyWith(
          pendingCellularDial: nextCellPending,
          refreshError: lifecycleChanged ? state.refreshError : msg,
        );
      } else {
        state = state.copyWith(
          pendingCellularDial: nextCellPending,
          lastMessage: lifecycleChanged ? state.lastMessage : msg,
        );
      }
      if (!lifecycleChanged || ref.read(appLifecycleProvider)) {
        unawaited(refreshCellularCalls(slot));
        _syncPolling();
      }
      return (ok: hasPartialWarning ? false : env.ok, message: msg);
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<({bool ok, String message})> sendCellularDtmf({
    required int slot,
    required String digits,
    int? expectedCallId,
  }) async {
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许发送按键');
    }
    if (slot != 1 && slot != 2) {
      return (ok: false, message: '无效 SIM 卡槽');
    }
    if (slot == 2 && !state.isSim2CellularAllowed) {
      return (ok: false, message: 'SIM 2 处于双待仅接收保护模式或状态未确认，禁止发送按键');
    }
    final clean = digits.trim().toUpperCase();
    if (!isValidCellDtmf(clean)) {
      return (ok: false, message: '蜂窝 DTMF 仅支持 1~8 位 0-9 * # A-D');
    }

    CellularCallItem? resolveUniqueTarget(int? wantCallId) {
      if (!_isCellularSlotFresh(slot)) return null;
      final snap = state.cellularCallsBySlot[slot];
      // Backend `call.dtmf` accepts only slot+digits (no call_id), so refuse multi-call ambiguity.
      if (snap == null || snap.slot != slot || snap.calls.length != 1) {
        return null;
      }
      if (!snap.hasUniqueValidIds) return null;
      final only = snap.calls.first;
      if (only.id == null) return null;
      if (wantCallId != null && only.id != wantCallId) return null;
      return only;
    }

    final slotSnap = state.cellularCallsBySlot[slot];
    if (slotSnap != null && slotSnap.calls.length > 1) {
      return (ok: false, message: '当前卡槽存在多路通话，后端仅支持按槽发送按键，已拒绝发送以防误触');
    }
    final target = resolveUniqueTarget(expectedCallId);
    if (target == null) {
      return (ok: false, message: '未找到唯一且 ID 有效的蜂窝通话，或状态已过期，请先刷新');
    }
    if (!target.isEstablished) {
      return (ok: false, message: '仅可在已接通的蜂窝通话中发送 DTMF 按键');
    }
    final frozenCallId = target.id!;
    final lifeGen = _lifecycleGen;
    return _runSimpleWrite(
      rpcMethod: 'call.dtmf',
      params: {'slot': slot, 'digits': clean},
      scope: 'cell:dtmf:SIM$slot',
      fallbackOk: '已发送按键 $clean',
      guard: () {
        if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return '应用已切换前后台，未发送按键';
        }
        if (slot == 2 && !state.isSim2CellularAllowed) {
          return 'SIM 2 保护状态已变化或未知，未发送按键';
        }
        final live = resolveUniqueTarget(frozenCallId);
        if (live == null || !live.isEstablished) {
          return '蜂窝通话状态已变化、出现多路歧义或已结束，未发送按键';
        }
        return null;
      },
    );
  }

  /// Strict SIM 2 `!= false` policy plus snapshot freshness & frozen call IDs apply to hangup.
  Future<({bool ok, String message})> hangupCellular({
    required int slot,
    Set<int>? expectedCallIds,
  }) async {
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许挂断蜂窝通话');
    }
    if (slot != 1 && slot != 2) {
      return (ok: false, message: '无效 SIM 卡槽');
    }
    if (slot == 2 && !state.isSim2CellularAllowed) {
      return (ok: false, message: 'SIM 2 处于双待仅接收保护模式或状态未确认，已阻止蜂窝挂断');
    }
    Set<int>? currentValidCallIds() {
      if (!_isCellularSlotFresh(slot)) return null;
      final snap = state.cellularCallsBySlot[slot];
      if (snap == null ||
          snap.slot != slot ||
          snap.calls.isEmpty ||
          !snap.hasUniqueValidIds) {
        return null;
      }
      return snap.calls.map((c) => c.id!).toSet();
    }

    final liveIds = currentValidCallIds();
    if (liveIds == null) {
      return (ok: false, message: '蜂窝通话状态已过期、无通话或 ID 无效，请先刷新确认');
    }
    final frozenIds = expectedCallIds != null
        ? Set<int>.unmodifiable(expectedCallIds)
        : Set<int>.unmodifiable(liveIds);
    if (frozenIds.isEmpty ||
        liveIds.length != frozenIds.length ||
        !liveIds.containsAll(frozenIds)) {
      return (ok: false, message: '蜂窝通话目标已变化，请刷新确认后再挂断');
    }
    final lifeGen = _lifecycleGen;
    return _runSimpleWrite(
      rpcMethod: 'call.hangup',
      params: {'slot': slot},
      scope: 'cell:hangup:SIM$slot',
      fallbackOk: '已挂断 SIM $slot 通话',
      onAcceptedOrUncertain: (lifecycleChanged) {
        // Always invalidate pre-ACK reads & block DTMF/repeat hangup until a post-ACK call.status confirms,
        // while keeping cellularCallsBySlot intact for UI display.
        _cellularLoadSeqBySlot[slot] = (_cellularLoadSeqBySlot[slot] ?? 0) + 1;
        _cellularFetchedAtBySlot.remove(slot);
        state = state.copyWith(
          staleCellularSlots: Set<int>.unmodifiable({
            ...state.staleCellularSlots,
            slot,
          }),
        );
        if (ref.read(appLifecycleProvider)) {
          unawaited(refreshCellularCalls(slot));
        }
      },
      guard: () {
        if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return '应用已切换前后台，已中止挂断';
        }
        if (slot == 2 && !state.isSim2CellularAllowed) {
          return 'SIM 2 保护状态已变化或未知，已中止挂断';
        }
        final nowIds = currentValidCallIds();
        if (nowIds == null ||
            nowIds.length != frozenIds.length ||
            !nowIds.containsAll(frozenIds)) {
          return '发送前蜂窝通话状态已过期或目标已变化，已中止挂断';
        }
        return null;
      },
    );
  }

  Future<({bool ok, String message})> armVoiceOtp({
    required String lineId,
    int seconds = 300,
  }) async {
    final cleanLine = lineId.trim();
    if (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine)) {
      return (ok: false, message: '线路 ID 无效');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再操作');
    }
    final lifeGen = _lifecycleGen;
    final target = _resolveLineTarget(state.bundle, wantLineId: cleanLine);
    if (target == null) {
      return (ok: false, message: '未能唯一定位目标 VoWiFi 线路（多号模式必须指定号码），请先刷新');
    }
    final frozenLineId = target.lineId;
    final frozenIccid = target.iccidMasked;
    final frozenSlot = target.slot;
    final frozenMsisdn = target.msisdn;
    final frozenCarrier = target.carrier;
    final sec = seconds.clamp(30, 1800);
    return _runVoWriteWithBundle(
      rpcMethod: 'vowifi.voice_arm',
      params: {
        if (frozenLineId.isNotEmpty) 'line_id': frozenLineId,
        'seconds': sec,
      },
      scope: 'vowifi:voice_arm',
      fallbackOk: '已开启语音验证码自动接听窗口（$sec 秒）',
      guard: () => (lifeGen != _lifecycleGen ||
              !ref.read(appLifecycleProvider) ||
              state.serviceStatusStale ||
              _resolveLineTarget(
                    state.bundle,
                    wantLineId: frozenLineId,
                    wantIccid: frozenIccid,
                    wantSlot: frozenSlot,
                    wantMsisdn: frozenMsisdn,
                    wantCarrier: frozenCarrier,
                    strictFreeze: true,
                  ) ==
                  null)
          ? '目标 VoWiFi 线路或状态已过期/变化，已中止开启接听窗口'
          : null,
    );
  }

  Future<({bool ok, String message})> disarmVoiceOtp({
    String lineId = '',
  }) async {
    final cleanLine = lineId.trim();
    if (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine)) {
      return (ok: false, message: '线路 ID 无效');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再操作');
    }
    final lifeGen = _lifecycleGen;
    final target = _resolveLineTarget(state.bundle, wantLineId: cleanLine);
    if (target == null) {
      return (ok: false, message: '未能唯一定位目标 VoWiFi 线路（多号模式必须指定号码），请先刷新');
    }
    final frozenLineId = target.lineId;
    final frozenIccid = target.iccidMasked;
    final frozenSlot = target.slot;
    final frozenMsisdn = target.msisdn;
    final frozenCarrier = target.carrier;
    return _runVoWriteWithBundle(
      rpcMethod: 'vowifi.voice_disarm',
      params: {
        if (frozenLineId.isNotEmpty) 'line_id': frozenLineId,
      },
      scope: 'vowifi:voice_disarm',
      fallbackOk: '已关闭语音验证码自动接听窗口',
      guard: () => (lifeGen != _lifecycleGen ||
              !ref.read(appLifecycleProvider) ||
              state.serviceStatusStale ||
              _resolveLineTarget(
                    state.bundle,
                    wantLineId: frozenLineId,
                    wantIccid: frozenIccid,
                    wantSlot: frozenSlot,
                    wantMsisdn: frozenMsisdn,
                    wantCarrier: frozenCarrier,
                    strictFreeze: true,
                  ) ==
                  null)
          ? '目标 VoWiFi 线路或状态已过期/变化，已中止关闭接听窗口'
          : null,
    );
  }
}
