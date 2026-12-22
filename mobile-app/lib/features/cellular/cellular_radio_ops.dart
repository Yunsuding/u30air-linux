part of 'cellular_controller.dart';

mixin _CellularRadioOpsMixin on _CellularControllerBase {
  BandLockState? _parseBandLock(ApiResponseEnvelope? env) {
    if (env == null || !env.ok) return null;
    final data = env.data['data'] is Map
        ? Map<String, dynamic>.from(env.data['data'] as Map)
        : env.data;
    final nrMap = data['nr'] is Map ? data['nr'] as Map : null;
    final lteMap = data['lte'] is Map ? data['lte'] as Map : null;
    if (nrMap == null ||
        lteMap == null ||
        nrMap['locked'] is! String ||
        lteMap['locked'] is! String) {
      return null;
    }
    final modeMap = data['mode'] is Map ? data['mode'] as Map : null;
    final modeRaw = modeMap != null
        ? _cStr(modeMap['value'] ?? modeMap['label'] ?? modeMap['current'])
        : '';
    final modeKnown = kNetModeOptions.any((m) => m.value == modeRaw);
    return BandLockState(
      known: true,
      modeKnown: modeKnown,
      nrLocked: (nrMap['locked'] as String).trim(),
      lteLocked: (lteMap['locked'] as String).trim(),
      mode: modeKnown ? modeRaw : 'auto',
    );
  }

  Future<BandLockState?> _refreshLockOnly(int sGen, int lifeGen) async {
    final conn = ref.read(connectionProvider);
    final lockSeq = ++_lockSeq;
    final env = await ref.read(connectionProvider.notifier).executeSafeRead(
          rpcMethod: 'lock.get',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 12),
        );
    if (!_isValid(sGen) ||
        lifeGen != _lifecycleGen ||
        lockSeq != _lockSeq ||
        !ref.read(appLifecycleProvider)) {
      return null;
    }
    final parsed = _parseBandLock(env);
    if (parsed != null) {
      state = state.copyWith(
        bandLock: parsed,
        bandLockVersion: state.bandLockVersion + 1,
      );
    } else {
      state = state.copyWith(bandLock: const BandLockState());
    }
    return parsed;
  }

  /// Strict two-step `lock.set` guard: baseline `lock.get` -> `nr` -> abort if
  /// step 1 fails/unknown -> `lte` -> distinguish definitive reject vs unknown.
  Future<({bool ok, String message})> applyBandLock({
    required String nrVal,
    required String lteVal,
  }) async {
    if (state.busy) return (ok: false, message: '正在执行其他蜂窝操作');
    final mx = _mutualExclusionError();
    if (mx != null) return (ok: false, message: mx);
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许锁频');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final ctrl = ref.read(connectionProvider.notifier);
    state = state.copyWith(busy: true, clearError: true, clearNotice: true);
    try {
      final baseLock = await _refreshLockOnly(sGen, lifeGen);
      if (!_isValid(sGen) || lifeGen != _lifecycleGen) {
        return (ok: false, message: '会话已切换');
      }
      if (baseLock == null) {
        const msg = '无法读取当前锁频基线，已中止修改';
        state = state.copyWith(error: msg);
        return (ok: false, message: msg);
      }

      final env1 = await ctrl.executeTrackedWrite(
        rpcMethod: 'lock.set',
        params: {'kind': 'nr', 'val': nrVal},
        targetScope: 'lock:nr',
        expectedDeviceId: conn.activeDeviceId,
        expectedEpoch: conn.sessionEpoch,
        preDispatchGuard: () {
          if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
            return '应用已切换前后台，已中止 NR 锁频';
          }
          return _mutualExclusionError();
        },
      );
      if (!_isValid(sGen) || env1 == null) return (ok: false, message: '会话已切换');
      final def1 = ConnectionController.isDefinitiveWriteResponse(env1);
      if (!env1.ok || !def1) {
        unawaited(_refreshLockOnly(sGen, lifeGen));
        final msg = !def1
            ? 'NR 锁频结果未知，已立即阻断 LTE 修改，请勿自动重试'
            : (env1.errorMessage ?? 'NR 锁频失败，已中止 LTE 修改');
        state = state.copyWith(error: msg);
        return (ok: false, message: msg);
      }

      final mx2 = _mutualExclusionError();
      if (mx2 != null ||
          lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider)) {
        final msg = 'NR 已更新，LTE 未更新（${mx2 ?? '前后台已切换'}）；可先刷新确认或手动恢复原 NR 配置';
        state = state.copyWith(
          bandLockHalfApplied: BandLockHalfApplied(
            prevNr: baseLock.nrLocked,
            prevLte: baseLock.lteLocked,
            appliedNr: nrVal,
            error: msg,
            lteOutcomeUnknown: false,
          ),
          error: msg,
        );
        return (ok: false, message: msg);
      }

      final env2 = await ctrl.executeTrackedWrite(
        rpcMethod: 'lock.set',
        params: {'kind': 'lte', 'val': lteVal},
        targetScope: 'lock:lte',
        expectedDeviceId: conn.activeDeviceId,
        expectedEpoch: conn.sessionEpoch,
        preDispatchGuard: () {
          if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
            return '应用已切换前后台，已中止 LTE 锁频';
          }
          return _mutualExclusionError();
        },
      );
      if (!_isValid(sGen) || env2 == null) return (ok: false, message: '会话已切换');
      final def2 = ConnectionController.isDefinitiveWriteResponse(env2);
      if (!env2.ok || !def2) {
        final unknown = !def2;
        final msg = unknown
            ? 'NR 已更新，LTE 下发结果未知（可能已生效）；请先刷新回读 NR 与 LTE 实际状态，切勿盲目恢复或重试'
            : 'NR 已更新，LTE 被设备拒绝（未更新）；可先刷新确认或手动恢复原 NR 配置';
        state = state.copyWith(
          bandLockHalfApplied: BandLockHalfApplied(
            prevNr: baseLock.nrLocked,
            prevLte: baseLock.lteLocked,
            appliedNr: nrVal,
            error: msg,
            lteOutcomeUnknown: unknown,
          ),
          error: msg,
        );
        unawaited(_refreshLockOnly(sGen, lifeGen));
        return (ok: false, message: msg);
      }

      const msg = 'NR 与 LTE 频段锁定已更新，正在回读确认';
      state = state.copyWith(clearHalfApplied: true, notice: msg);
      unawaited(_refreshLockOnly(sGen, lifeGen));
      return (ok: true, message: msg);
    } finally {
      if (_isValid(sGen)) state = state.copyWith(busy: false);
    }
  }

  Future<({bool ok, String message})> restorePreviousNrBand() async {
    final half = state.bandLockHalfApplied;
    if (half == null) return (ok: false, message: '没有需要恢复的 NR 锁频记录');
    if (half.lteOutcomeUnknown) {
      return (ok: false, message: 'LTE 结果未知，请先刷新核对当前频段，禁止盲目恢复 NR');
    }
    final mx = _mutualExclusionError();
    if (mx != null) return (ok: false, message: mx);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final liveLock = await _refreshLockOnly(sGen, lifeGen);
    if (!_isValid(sGen) || lifeGen != _lifecycleGen) {
      return (ok: false, message: '会话已切换');
    }
    if (liveLock == null) {
      const msg = '恢复前未能回读当前 NR 频段，已中止覆盖操作';
      state = state.copyWith(error: msg);
      return (ok: false, message: msg);
    }
    if (liveLock.nrLocked != half.appliedNr) {
      const msg = '当前 NR 频段已变化，已取消恢复以避免覆盖新配置';
      state = state.copyWith(clearHalfApplied: true, error: msg);
      return (ok: false, message: msg);
    }
    return _runTracked(
      'lock.set',
      {'kind': 'nr', 'val': half.prevNr},
      'lock:nr:restore',
      fallbackOk: '已恢复原 NR 频段配置',
      onConfirmed: () {
        state = state.copyWith(clearHalfApplied: true);
        unawaited(_refreshLockOnly(sGen, lifeGen));
      },
    );
  }

  Future<({bool ok, String message})> quickLockBand({
    required String kind,
    required String val,
  }) async {
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    return _runTracked(
      'lock.set',
      {'kind': kind, 'val': val},
      'lock:$kind',
      fallbackOk: '已提交频段/制式设置',
      onConfirmed: () => unawaited(_refreshLockOnly(sGen, lifeGen)),
    );
  }

  /// Airplane mode ON sends `radio.set {slot: 'all', state: 'off'}`.
  Future<({bool ok, String message})> setAirplaneMode(bool enable) async {
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    return _runTracked(
      'radio.set',
      {'slot': 'all', 'state': enable ? 'off' : 'on'},
      'radio:airplane:${enable ? 'on' : 'off'}',
      checkStandby: true,
      fallbackOk: enable ? '已进入飞行模式' : '已关闭飞行模式并恢复射频',
      onConfirmed: () => _scheduleRefresh(const Duration(milliseconds: 1800), sGen, lifeGen),
    );
  }

  Future<({bool ok, String message})> restartModem() async {
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    return _runTracked(
      'modem.restart',
      const {},
      'modem:restart',
      timeout: const Duration(seconds: 40),
      fallbackOk: '已发送基带重启指令，预计 15~30 秒恢复',
      onConfirmed: () => _scheduleRefresh(const Duration(seconds: 5), sGen, lifeGen),
    );
  }

  Future<({bool ok, String message})> setSim2Standby(bool enable) async {
    if (state.busy) return (ok: false, message: '正在执行其他蜂窝操作');
    final mx = _mutualExclusionError();
    if (mx != null) return (ok: false, message: mx);
    final sb = ref.read(deviceOpsProvider).sim2Standby;
    if (sb == null || !sb.canToggle) {
      return (ok: false, message: '双待状态未知或设备不支持，请刷新核实');
    }
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(busy: true, clearError: true, clearNotice: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'sim.standby_set',
            params: {'enabled': enable},
            targetScope: 'sim:standby:${enable ? 'on' : 'off'}',
            expectedDeviceId: devId,
            expectedEpoch: epoch,
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止双待设置';
              }
              return _mutualExclusionError();
            },
          );
      if (!_isValid(sGen) ||
          lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider) ||
          env == null) {
        return (ok: false, message: '会话或前后台已切换');
      }
      final rawSb = env.data['sim2_standby'] is Map
          ? Map<String, dynamic>.from(env.data['sim2_standby'] as Map)
          : null;
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (env.ok &&
          definitive &&
          rawSb != null &&
          _cBoolOrNull(rawSb['enabled']) == enable) {
        ref.read(deviceOpsProvider.notifier).updateStandbyFromRpc(
              rawSb,
              expectedDeviceId: devId,
              expectedEpoch: epoch,
            );
        const msg = '已保存下次开机设置（下次正常开机生效，当前网络保持不变，不会自动重启）';
        state = state.copyWith(notice: msg);
        return (ok: true, message: msg);
      }
      unawaited(ref.read(deviceOpsProvider.notifier).refreshAll());
      final err = env.errorMessage ?? _cStr(env.data['error']);
      final msg = err.isNotEmpty ? err : '未确认双待设置结果，已触发只读刷新核对';
      state = state.copyWith(error: msg);
      return (ok: false, message: msg);
    } finally {
      if (_isValid(sGen)) state = state.copyWith(busy: false);
    }
  }
}
