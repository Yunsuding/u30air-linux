part of 'vowifi_controller.dart';

mixin _VoWifiServiceControlMixin on _VoWifiControllerBase {
  Future<({bool ok, String message})> controlService(String action) async {
    if (action != 'start' && action != 'stop' && action != 'restart') {
      return (ok: false, message: '无效的服务操作');
    }
    if (state.actionBusy) {
      return (ok: false, message: '上一项操作正在执行，请稍候');
    }
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) {
      return (ok: false, message: '未登录，无法控制服务');
    }
    if (action != 'stop' && !ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许启动或重启服务');
    }
    final devId = conn.activeDeviceId;
    final epoch = conn.sessionEpoch;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final opSeq = ++_actionSeq;
    final isStoppingOrRestart = action == 'stop' || action == 'restart';
    final prevStopping = _serviceStopping;
    final prevClearOnRun = _clearStopLockOnRunning;
    _serviceStopOpGen++;
    _serviceOpInFlight = true;
    _loadSeq++;
    _activeRefreshSeq = null;
    if (action == 'stop') {
      _clearStopLockOnRunning = false;
    }
    if (isStoppingOrRestart) {
      _serviceStopping = true;
    }
    state = state.copyWith(actionBusy: true, clearRefreshError: true);
    var keepStopFlag = false;
    var clearedStaleStop = false;
    var needRefreshAfter = false;
    var restorePrevClearOnRun = false;
    try {
      if (isStoppingOrRestart) {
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
        return (ok: false, message: '设备会话已切换，已取消服务操作');
      }
      if (action != 'stop' &&
          (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider))) {
        restorePrevClearOnRun = true;
        return (ok: false, message: '应用已切换前后台，已取消服务操作');
      }
      final res = await _runVoWriteWithBundleLocked(
        rpcMethod: 'vowifi.$action',
        params: const {},
        scope: 'vowifi:svc:$action',
        fallbackOk: '服务指令已执行',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        sGen: sGen,
        opSeq: opSeq,
        expectedLifeGen: lifeGen,
        isServiceControl: true,
        guard: action == 'stop'
            ? null
            : () => (lifeGen != _lifecycleGen ||
                    !ref.read(appLifecycleProvider))
                ? '应用已切换前后台，已中止服务操作'
                : null,
      );
      if (!_isSessionValid(sGen) || opSeq != _actionSeq) {
        return (ok: false, message: '会话已切换');
      }
      final uncertain = !res.preDispatchRejected && !res.definiteFailure && !res.ok;
      if (action == 'stop') {
        if (res.preDispatchRejected || res.definiteFailure) {
          restorePrevClearOnRun = true;
        } else if (res.ok &&
            res.hasFreshStatus &&
            res.freshServiceActive == false) {
          _serviceStopping = false;
          _clearStopLockOnRunning = false;
          clearedStaleStop = true;
        } else {
          keepStopFlag = true;
          needRefreshAfter = true;
          if (res.hasFreshStatus || uncertain) {
            _loadSeq++;
            _activeRefreshSeq = null;
            state = state.copyWith(
              sim2StandbyStale: true,
              serviceStatusStale:
                  state.bundle != null ? true : state.serviceStatusStale,
            );
          }
        }
      } else if (action == 'restart') {
        if (res.ok && res.hasFreshStatus && res.freshServiceActive == true) {
          _serviceStopping = false;
          _clearStopLockOnRunning = false;
          clearedStaleStop = true;
        } else if (res.ok || uncertain) {
          // Keep stop lock across incomplete or uncertain restart until a fresh post-op status confirms running.
          _clearStopLockOnRunning = true;
          keepStopFlag = true;
          needRefreshAfter = true;
        }
      } else if (action == 'start') {
        if (res.ok && res.hasFreshStatus && res.freshServiceActive == true) {
          _serviceStopping = false;
          _clearStopLockOnRunning = false;
          clearedStaleStop = true;
        } else if (res.ok || uncertain) {
          if (_serviceStopping) {
            _clearStopLockOnRunning = true;
            keepStopFlag = true;
          }
          needRefreshAfter = true;
        }
      }
      return (ok: res.ok, message: res.message);
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        _serviceOpInFlight = false;
        _serviceStopOpGen++;
        if (restorePrevClearOnRun) {
          _clearStopLockOnRunning = prevClearOnRun;
        }
        if (isStoppingOrRestart &&
            !keepStopFlag &&
            (!prevStopping || clearedStaleStop)) {
          _serviceStopping = false;
        }
        state = state.copyWith(actionBusy: false);
        if (needRefreshAfter && ref.read(appLifecycleProvider)) {
          unawaited(refreshStatus());
          _syncPolling();
        }
      }
    }
  }

  Future<({bool ok, String message})> reregister({
    String lineId = '',
    bool global = false,
  }) async {
    final cleanLine = lineId.trim();
    if (global) {
      if (cleanLine.isNotEmpty) {
        return (ok: false, message: '全局重新注册不可指定单条线路 ID');
      }
      return _runSimpleWrite(
        rpcMethod: 'vowifi.reregister',
        params: const {},
        scope: 'vowifi:reregister',
        fallbackOk: '已触发全局重新注册',
        onSuccess: () => unawaited(refreshStatus()),
      );
    }
    if (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine)) {
      return (ok: false, message: '线路 ID 无效');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再重新注册');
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
    return _runSimpleWrite(
      rpcMethod: 'vowifi.reregister',
      params: {if (frozenLineId.isNotEmpty) 'line_id': frozenLineId},
      scope: 'vowifi:reregister',
      fallbackOk: '已触发重新注册',
      onSuccess: () => unawaited(refreshStatus()),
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
          ? '目标 VoWiFi 线路或状态已过期/变化，已中止重新注册'
          : null,
    );
  }

  Future<({bool ok, String message})> saveMultiConfig({
    required bool multiEnabled,
    required List<String> multiProfiles,
    required String busyCallMode,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final cleanMode = busyCallMode == 'record' ? 'record' : 'reject';
    final cleanIds = <String>{};
    for (final raw in multiProfiles) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (!isValidVoLineId(t)) {
        return (ok: false, message: '包含无效的副卡线路 ID');
      }
      cleanIds.add(t);
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再保存多号策略');
    }
    final lifeGen = _lifecycleGen;
    final b = state.bundle;
    String? validateSelection(VoWifiStatusBundle? live) {
      if (lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider) ||
          state.serviceStatusStale) {
        return '应用已切换前后台或 VoWiFi 状态已过期，已中止保存策略';
      }
      if (!multiEnabled) {
        if (cleanIds.isEmpty) return null;
        if (live == null) {
          return '未读取到 SIM 2 候选号码列表，无法校验历史号码 ID，请先刷新状态';
        }
        final candIds = live.multiCandidates.map((c) => c.lineId).toSet();
        if (cleanIds.any((id) => !candIds.contains(id))) {
          return '包含已失效的历史号码 ID，请取消勾选后再保存';
        }
        return null;
      }
      if (live == null || live.multiCandidates.isEmpty) {
        return '未读取到 SIM 2 候选号码列表，请先刷新状态';
      }
      if (cleanIds.length < 2 || cleanIds.length > 8) {
        return '多号码待机需在 SIM 2 上选择 2 至 8 个号码';
      }
      final candById = {for (final c in live.multiCandidates) c.lineId: c};
      for (final id in cleanIds) {
        final cand = candById[id];
        if (cand == null || (!cand.available && !cand.enabled)) {
          return '选中的号码不在当前可用 SIM 2 候选中，请刷新重选或取消失效项';
        }
      }
      for (final c in live.multiCandidates) {
        if (c.enabled && isValidVoLineId(c.lineId) && !cleanIds.contains(c.lineId)) {
          return '多号码集合必须包含副卡当前已启用的号码';
        }
      }
      return null;
    }

    final initErr = validateSelection(b);
    if (initErr != null) {
      return (ok: false, message: initErr);
    }
    return _runVoWriteWithBundle(
      rpcMethod: 'vowifi.config_set',
      params: {
        'multi_enabled': multiEnabled,
        'multi_profiles': cleanIds.toList(),
        'busy_call_mode': cleanMode,
      },
      scope: 'vowifi:multi_cfg',
      fallbackOk: '已保存多号码待机策略',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      guard: () => validateSelection(state.bundle),
    );
  }

  Future<({bool ok, String message})> acknowledgeMultiBlocked(
    String lineId, {
    bool manualVerified = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final cleanLine = lineId.trim();
    if (!isValidVoLineId(cleanLine)) {
      return (ok: false, message: '请先选择副卡当前已启用的号码');
    }
    if (!manualVerified) {
      return (ok: false, message: '请先勾选确认已停止服务并人工核对 SIM 2 当前号码');
    }

    String? validateAck(VoWifiStatusBundle? live) {
      if (state.serviceStatusStale) {
        return 'VoWiFi 服务状态已过期或待核实，请先重新刷新并确认已停止服务';
      }
      if (live == null) return '未读取到 VoWiFi 状态，请先刷新';
      if (!live.isServiceConfirmedStopped) {
        return '未能确认 VoWiFi 服务已停止，请先停止服务并刷新';
      }
      if (!live.multiBlocked) return '当前未处于副卡切换锁定状态';
      final cand = live.multiCandidates
          .where((c) => c.lineId == cleanLine)
          .firstOrNull;
      if (cand == null || (!cand.enabled && !cand.available)) {
        return '所选号码不在当前可用 SIM 2 候选中，请刷新核对';
      }
      final anyEnabled = live.multiCandidates.any((c) => c.enabled);
      if (anyEnabled && !cand.enabled) {
        return '请选择当前标记为已启用的副卡号码';
      }
      return null;
    }

    final initErr = validateAck(state.bundle);
    if (initErr != null) {
      return (ok: false, message: initErr);
    }
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许解除副卡锁定');
    }
    final lifeGen = _lifecycleGen;
    return _runSimpleWrite(
      rpcMethod: 'vowifi.multi_ack',
      params: {'line_id': cleanLine, 'confirm': true},
      scope: 'vowifi:multi_ack',
      fallbackOk: '已解除副卡切换锁定',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      onSuccess: () => unawaited(refreshStatus()),
      guard: () {
        if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return '应用已切换前后台，已中止解除锁定';
        }
        return validateAck(state.bundle);
      },
    );
  }

  Future<({bool ok, String message})> sendVoWifiUssi({
    required String lineId,
    required String action,
    required String code,
    String? expectedDeviceId,
    int? expectedEpoch,
    String? expectedIccid,
    int? expectedSlot,
    String? expectedMsisdn,
    String? expectedCarrier,
  }) async {
    final cleanLine = lineId.trim();
    if (cleanLine.isNotEmpty && !isValidVoLineId(cleanLine)) {
      return (ok: false, message: '线路 ID 无效');
    }
    final cleanAction = action.trim().toLowerCase();
    final cleanCode = code.trim();
    if (cleanAction != 'send' &&
        cleanAction != 'reply' &&
        cleanAction != 'close') {
      return (ok: false, message: 'USSI 操作无效');
    }
    if (cleanAction != 'close' && !isValidUssiCode(cleanCode)) {
      return (ok: false, message: 'USSI 指令需为 1~64 位可见 ASCII 字符');
    }
    if (!ref.read(appLifecycleProvider) || state.serviceStatusStale) {
      return (ok: false, message: '应用不在前台或 VoWiFi 状态已过期，请刷新后再发送 USSI');
    }
    final lifeGen = _lifecycleGen;
    final requireReg = cleanAction != 'close';
    final target = _resolveLineTarget(
      state.bundle,
      wantLineId: cleanLine,
      requireRegistered: requireReg,
      wantIccid: expectedIccid,
      wantSlot: expectedSlot,
      wantMsisdn: expectedMsisdn,
      wantCarrier: expectedCarrier,
      strictFreeze: expectedIccid != null,
    );
    if (target == null) {
      return (
        ok: false,
        message: '未能唯一定位目标 VoWiFi 线路或线路状态已变化，请刷新后再试',
      );
    }
    final frozenLineId = target.lineId;
    final frozenIccid = target.iccidMasked;
    final frozenSlot = target.slot;
    final frozenMsisdn = target.msisdn;
    final frozenCarrier = target.carrier;
    return _runSimpleWrite(
      rpcMethod: 'vowifi.ussd',
      params: {
        if (frozenLineId.isNotEmpty) 'line_id': frozenLineId,
        'action': cleanAction,
        if (cleanAction != 'close') 'code': cleanCode,
      },
      scope: 'vowifi:ussd',
      fallbackOk: 'USSI 指令已返回',
      captureUssdResult: true,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      guard: () => (lifeGen != _lifecycleGen ||
              !ref.read(appLifecycleProvider) ||
              state.serviceStatusStale ||
              _resolveLineTarget(
                    state.bundle,
                    wantLineId: frozenLineId,
                    requireRegistered: requireReg,
                    wantIccid: frozenIccid,
                    wantSlot: frozenSlot,
                    wantMsisdn: frozenMsisdn,
                    wantCarrier: frozenCarrier,
                    strictFreeze: true,
                  ) ==
                  null)
          ? '目标 VoWiFi 线路或状态已过期/变化，已中止 USSI 操作'
          : null,
    );
  }

  Future<({bool ok, String message})> sendCellularUssd({
    required int slot,
    required String code,
  }) async {
    if (slot != 1 && slot != 2) {
      return (ok: false, message: '无效 SIM 卡槽');
    }
    if (slot == 2 && !state.isSim2CellularAllowed) {
      return (ok: false, message: 'SIM 2 处于双待仅接收保护模式或状态未确认，禁止蜂窝 USSD');
    }
    final cleanCode = code.trim();
    if (cleanCode.isEmpty || cleanCode.length > 64) {
      return (ok: false, message: '请输入有效的 USSD 代码');
    }
    return _runSimpleWrite(
      rpcMethod: 'ussd.send',
      params: {'slot': slot, 'code': cleanCode},
      scope: 'cell:ussd:SIM$slot',
      fallbackOk: 'USSD 已返回',
      captureUssdResult: true,
      guard: () => (slot == 2 && !state.isSim2CellularAllowed)
          ? 'SIM 2 保护状态已变化或未知，未发送 USSD'
          : null,
    );
  }
}
