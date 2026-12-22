part of 'device_ops_controller.dart';

mixin _DeviceOpsActionsMixin on _DeviceOpsControllerBase {
  Future<({bool ok, String message})> switchSim(
    int slot, {
    bool flash = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (slot != 1 && slot != 2) {
      return (ok: false, message: '无效的目标卡槽');
    }
    if (state.switchRunning || state.switchStatusUnknown) {
      return (
        ok: false,
        message: state.switchStatusUnknown
            ? '切卡状态未确认，请先刷新核实后再切卡'
            : '已有切卡任务进行中，请等待完成',
      );
    }
    if (state.sim2StandbyProtected != false) {
      return (
        ok: false,
        message: state.sim2StandbyProtected == true
            ? 'SIM 2 当前处于双待保护模式，请先关闭双待模式后再切卡'
            : '未能确认 SIM 2 双待保护状态，已禁止切卡，请先刷新核实',
      );
    }
    return _runRpc(
      method: flash ? 'sim.flash_switch' : 'sim.switch',
      params: {'slot': slot},
      scope: 'sim:${flash ? 'flash' : 'switch'}:SIM$slot',
      fallbackOk: flash ? '已发起闪切接码（完成后自动回切）' : '已发起切卡，请勿断电',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      isAsyncSwitch: true,
      flash: flash,
      guard: () {
        if (state.switchRunning || state.switchStatusUnknown) {
          return '已有切卡任务进行中或状态未确认，已中止重复切卡';
        }
        if (state.sim2StandbyProtected != false) {
          return 'SIM 2 双待保护状态已变化或未知，已中止切卡';
        }
        return null;
      },
    );
  }

  Future<({bool ok, String message})> cancelFlashSwitch({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) {
    if (!state.switchRunning ||
        !state.switchIsFlash ||
        state.switchStatusUnknown) {
      return Future.value((
        ok: false,
        message: state.switchStatusUnknown
            ? '切卡状态未确认，暂无法提前切回，请先刷新核实'
            : '当前没有可提前切回的闪切任务',
      ));
    }
    return _runRpc(
      method: 'sim.flash_cancel',
      params: const {},
      scope: 'sim:flash_cancel',
      fallbackOk: '已发送提前切回指令',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      guard: () => (!state.switchRunning ||
              !state.switchIsFlash ||
              state.switchStatusUnknown)
          ? '闪切任务状态已变化或未知，已中止提前切回'
          : null,
      afterOk: _ensureSwitchPoll,
    );
  }

  Future<({bool ok, String message})> probeSimSlot(
    int slot, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) {
    if (slot != 1 && slot != 2) {
      return Future.value((ok: false, message: '无效卡槽'));
    }
    if (state.switchRunning || state.switchStatusUnknown) {
      return Future.value((
        ok: false,
        message: state.switchStatusUnknown
            ? '切卡状态未知或待核实，暂禁止探测卡槽'
            : '切卡任务正在进行，暂禁止探测卡槽',
      ));
    }
    return _runRpc(
      method: 'sim.probe_slot',
      params: {'slot': slot, 'power_sim': true, 'check_euicc': true},
      scope: 'sim:probe:SIM$slot',
      fallbackOk: '已完成 SIM $slot 探测',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      guard: () => (state.switchRunning || state.switchStatusUnknown)
          ? '切卡状态变化或未知，已中止探测卡槽'
          : null,
      afterOk: () => unawaited(refreshAll()),
    );
  }

  Future<({bool ok, String message})> manageWifiClient(
    String action,
    String mac, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) {
    final cleanMac = mac.trim().toLowerCase();
    if (!_macRe.hasMatch(cleanMac)) {
      return Future.value((ok: false, message: 'MAC 地址格式无效'));
    }
    if (action != 'kick' && action != 'block' && action != 'unblock') {
      return Future.value((ok: false, message: '无效的终端操作'));
    }
    return _runDirectPost(
      path: '/api/wifi/$action',
      body: {'mac': cleanMac},
      scope: 'wifi:$action',
      fallbackOk: '已执行终端操作',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      afterOk: () => unawaited(refreshAll()),
    );
  }

  Future<({bool ok, String message})> cleanLogs({
    bool force = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) {
    return _runDirectPost(
      path: '/api/logs/clean',
      body: {'target': 'all', 'force': force},
      scope: 'logs:clean',
      fallbackOk: '日志清理已完成',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      afterOk: () => unawaited(refreshAll()),
    );
  }

  Future<({bool ok, String message})> toggleBluetooth(
    bool enable, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) {
    return _runDirectPost(
      path: '/api/bluetooth/toggle',
      body: {'enable': enable},
      scope: 'bt:toggle',
      fallbackOk: enable ? '已开启蓝牙服务' : '已关闭蓝牙服务',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      afterOk: () => unawaited(refreshAll()),
    );
  }

  Future<({bool ok, String message})> dropCaches({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) {
    return _runRpc(
      method: 'system.drop_caches',
      params: const {},
      scope: 'sys:drop_caches',
      fallbackOk: '已释放页缓存',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
  }

  Future<({bool ok, String message})> _runRpc({
    required String method,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    String? expectedDeviceId,
    int? expectedEpoch,
    bool isAsyncSwitch = false,
    bool flash = false,
    void Function()? afterOk,
    String? Function()? guard,
  }) async {
    if (state.busy) return (ok: false, message: '正在执行其他维护操作');
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许执行设备维护操作');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(busy: true, clearError: true, clearLastMessage: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: method,
            params: params,
            targetScope: scope,
            expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
            expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 30),
            simSlot: (isAsyncSwitch &&
                    (params['slot'] == 1 || params['slot'] == 2))
                ? params['slot'] as int
                : null,
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止设备维护操作';
              }
              return guard?.call();
            },
          );
      if (!_isValid(sGen) || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final lifecycleChanged =
          lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider);
      if (isAsyncSwitch &&
          !env.preDispatchRejected &&
          env.httpStatus >= 200 &&
          env.httpStatus < 300 &&
          (env.ok || env.data['accepted'] == true || env.data['started'] == true)) {
        _switchStateSeq++;
        final hasPartialWarning = env.partial &&
            !env.ok &&
            (env.errorMessage?.trim().isNotEmpty ?? false);
        final msg = hasPartialWarning
            ? env.errorMessage!
            : (env.data['msg']?.toString() ?? fallbackOk);
        final delivery =
            env.data['delivery_status']?.toString().trim().toLowerCase() ?? '';
        final hasUncertainFlag = env.partial ||
            env.data['partial'] == true ||
            env.data['needs_confirmation'] == true ||
            env.data['pending'] == true ||
            env.busy ||
            env.data['busy'] == true ||
            delivery == 'unknown' ||
            delivery == 'pending';
        final inferredFlash = _inferIsFlash(env.data);
        if (lifecycleChanged ||
            hasUncertainFlag ||
            hasPartialWarning ||
            inferredFlash == null) {
          state = state.copyWith(
            switchRunning: true,
            switchIsFlash: false,
            switchStatusUnknown: true,
            switchPhase: (hasUncertainFlag || lifecycleChanged)
                ? '状态待核实'
                : '切卡启动中',
            switchMsg: msg,
            lastMessage: hasPartialWarning ? state.lastMessage : msg,
            error: hasPartialWarning ? msg : state.error,
          );
          if (!lifecycleChanged) {
            _ensureSwitchPoll();
          } else if (ref.read(appLifecycleProvider)) {
            unawaited(refreshAll());
          }
          return (ok: !hasPartialWarning, message: msg);
        }
        state = state.copyWith(
          switchRunning: true,
          switchIsFlash: inferredFlash,
          switchStatusUnknown: false,
          switchPhase: inferredFlash ? '闪切启动中' : '切卡启动中',
          switchMsg: msg,
          lastMessage: msg,
        );
        _ensureSwitchPoll();
        return (ok: true, message: msg);
      }
      final definitive = ConnectionController.isDefinitiveWriteResponse(
        env,
        treatAsyncAcceptAsPending: isAsyncSwitch,
      );
      if (isAsyncSwitch && !env.preDispatchRejected && !definitive) {
        // Outcome uncertain after bytes may have left -> keep switch lock active until poll confirms.
        _switchStateSeq++;
        final err = env.errorMessage ?? '切卡结果待核实，请勿重复切卡或断电，正在查询进度…';
        state = state.copyWith(
          switchRunning: true,
          switchIsFlash: false,
          switchStatusUnknown: true,
          switchPhase: '结果待核实',
          switchMsg: err,
          error: err,
        );
        if (!lifecycleChanged) {
          _ensureSwitchPoll();
        } else if (ref.read(appLifecycleProvider)) {
          unawaited(refreshAll());
        }
        return (ok: false, message: err);
      }
      if (env.ok && definitive) {
        final msg = env.data['msg']?.toString() ?? fallbackOk;
        state = state.copyWith(lastMessage: msg);
        if (!lifecycleChanged) {
          afterOk?.call();
        } else if (ref.read(appLifecycleProvider)) {
          unawaited(refreshAll());
        }
        return (ok: true, message: msg);
      }
      final err = env.errorMessage ??
          env.data['error']?.toString() ??
          (!definitive ? '操作结果待核实，请刷新核对设备状态' : '操作失败');
      state = state.copyWith(error: err);
      return (ok: false, message: err);
    } finally {
      if (_isValid(sGen)) {
        state = state.copyWith(busy: false);
      }
    }
  }

  Future<({bool ok, String message})> restartVpnService({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) =>
      _runRpc(
        method: 'vpn.service',
        params: const {'op': 'restart'},
        scope: 'svc:vpn:restart',
        fallbackOk: '已重启 VPN (Mihomo) 服务',
        expectedDeviceId: expectedDeviceId,
        expectedEpoch: expectedEpoch,
        afterOk: () => unawaited(refreshAll()),
      );

  Future<({bool ok, String message})> restartVoWifiService({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) =>
      _runRpc(
        method: 'vowifi.restart',
        params: const {},
        scope: 'svc:vowifi:restart',
        fallbackOk: '已重启 VoWiFi IMS 服务',
        expectedDeviceId: expectedDeviceId,
        expectedEpoch: expectedEpoch,
        afterOk: () => unawaited(refreshAll()),
      );

  Future<({bool ok, String message})> _runDirectPost({
    required String path,
    required Map<String, dynamic> body,
    required String scope,
    required String fallbackOk,
    String? expectedDeviceId,
    int? expectedEpoch,
    void Function()? afterOk,
    String? Function()? guard,
  }) async {
    if (state.busy) return (ok: false, message: '正在执行其他维护操作');
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许执行设备维护操作');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(busy: true, clearError: true, clearLastMessage: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedDirectPost(
                path: path,
                body: body,
                targetScope: scope,
                expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
                expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
                receiveTimeout: const Duration(seconds: 25),
                preDispatchGuard: () {
                  if (lifeGen != _lifecycleGen ||
                      !ref.read(appLifecycleProvider)) {
                    return '应用已切换前后台，已中止设备维护操作';
                  }
                  return guard?.call();
                },
              );
      if (!_isValid(sGen) || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final lifecycleChanged =
          lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider);
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (env.ok && definitive) {
        final msg = env.data['msg']?.toString() ??
            (env.data['freed_str'] != null
                ? '已释放 ${env.data['freed_str']}'
                : fallbackOk);
        state = state.copyWith(lastMessage: msg);
        if (!lifecycleChanged) {
          afterOk?.call();
        } else if (ref.read(appLifecycleProvider)) {
          unawaited(refreshAll());
        }
        return (ok: true, message: msg);
      }
      final err = env.errorMessage ??
          env.data['error']?.toString() ??
          (!definitive ? '操作结果待核实，请刷新核对设备状态' : '操作失败');
      state = state.copyWith(error: err);
      return (ok: false, message: err);
    } finally {
      if (_isValid(sGen)) {
        state = state.copyWith(busy: false);
      }
    }
  }
}
