import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/overview_models.dart';
import '../../core/state/connection_controller.dart';

final NotifierProvider<PowerController, PowerState> powerProvider =
    NotifierProvider<PowerController, PowerState>(PowerController.new);

class PowerState {
  const PowerState({
    this.snapshot = const PowerCpuSnapshot(),
    this.loading = false,
    this.saving = false,
    this.error,
    this.refreshError,
    this.notice,
  });

  final PowerCpuSnapshot snapshot;
  final bool loading;
  final bool saving;
  final String? error;
  final String? refreshError;
  final String? notice;

  PowerState copyWith({
    PowerCpuSnapshot? snapshot,
    bool? loading,
    bool? saving,
    String? error,
    bool clearError = false,
    String? refreshError,
    bool clearRefreshError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return PowerState(
      snapshot: snapshot ?? this.snapshot,
      loading: loading ?? this.loading,
      saving: saving ?? this.saving,
      error: clearError ? null : (error ?? this.error),
      refreshError:
          clearRefreshError ? null : (refreshError ?? this.refreshError),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}

class PowerController extends Notifier<PowerState> {
  int _sessionGen = 0;
  int _loadSeq = 0;
  int _opSeq = 0;

  @override
  PowerState build() {
    ref.onDispose(() {
      _sessionGen++;
      _loadSeq++;
    });
    ref.watch(
      connectionProvider.select(
        (s) => (
          activeDeviceId: s.activeDeviceId,
          epoch: s.sessionEpoch,
          authed: s.isAuthenticated,
        ),
      ),
    );
    _sessionGen++;
    _loadSeq++;
    return const PowerState();
  }

  Future<void> loadAll() async {
    final gen = _sessionGen;
    final seq = ++_loadSeq;
    state = state.copyWith(loading: true, clearRefreshError: true);
    try {
      final conn = ref.read(connectionProvider.notifier);

      final results = await Future.wait([
        conn.executeSafeRead(
          getPath: '/api/battery',
          receiveTimeout: const Duration(seconds: 12),
        ),
        conn.executeSafeRead(
          rpcMethod: 'power.get',
          params: const {},
          receiveTimeout: const Duration(seconds: 12),
        ),
        conn.executeSafeRead(
          rpcMethod: 'cpu.get',
          params: const {},
          receiveTimeout: const Duration(seconds: 10),
        ),
        conn.executeSafeRead(
          rpcMethod: 'zram.get',
          params: const {},
          receiveTimeout: const Duration(seconds: 10),
        ),
        conn.executeSafeRead(
          rpcMethod: 'led.get',
          params: const {},
          receiveTimeout: const Duration(seconds: 10),
        ),
      ]);

      if (gen != _sessionGen || seq != _loadSeq) {
        return;
      }

      final batEnv = results[0];
      final pwrEnv = results[1];
      final cpuEnv = results[2];
      final zramEnv = results[3];
      final ledEnv = results[4];

      final prev = state.snapshot;
      final batData = (batEnv != null && batEnv.ok)
          ? jsonMap(batEnv.data['data'])
          : const <String, dynamic>{};
      final battery =
          batData.isNotEmpty ? BatteryDetails.fromJson(batData) : prev.battery;
      final policy = (pwrEnv != null && pwrEnv.ok)
          ? PowerPolicyConfig.fromJson(pwrEnv.data)
          : prev.policy;
      final cpuProfile = (cpuEnv != null && cpuEnv.ok)
          ? (parseCpuProfile(cpuEnv.data) ?? prev.cpuProfile)
          : prev.cpuProfile;
      final zramEnabled = (zramEnv != null && zramEnv.ok)
          ? (jsonBoolNullable(zramEnv.data['enabled']) ?? prev.zramEnabled)
          : prev.zramEnabled;
      final ledMode = (ledEnv != null && ledEnv.ok)
          ? parseLedMode(ledEnv.data)
          : prev.ledMode;

      final errs = <String>[
        if (batEnv != null && !batEnv.ok) '电池: ${batEnv.errorMessage ?? '失败'}',
        if (pwrEnv != null && !pwrEnv.ok) '电源: ${pwrEnv.errorMessage ?? '失败'}',
        if (cpuEnv != null && !cpuEnv.ok) 'CPU: ${cpuEnv.errorMessage ?? '失败'}',
        if (zramEnv != null && !zramEnv.ok) 'ZRAM: ${zramEnv.errorMessage ?? '失败'}',
        if (ledEnv != null && !ledEnv.ok) 'LED: ${ledEnv.errorMessage ?? '失败'}',
      ];

      state = state.copyWith(
        snapshot: PowerCpuSnapshot(
          battery: battery,
          policy: policy,
          cpuProfile: cpuProfile,
          zramEnabled: zramEnabled,
          ledMode: ledMode,
        ),
        loading: false,
        refreshError: errs.isNotEmpty ? errs.join('；') : null,
        clearRefreshError: errs.isEmpty,
      );
    } finally {
      if (gen == _sessionGen && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  Future<void> _runPowerControl(
    Map<String, dynamic> params,
    String targetScope,
    String successMsg, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (state.saving) {
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_opSeq;
    state = state.copyWith(saving: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'power.control',
                params: params,
                targetScope: targetScope,
                receiveTimeout: timeout,
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '操作未完全确认，已重新读取硬件状态',
        );
        await loadAll();
        return;
      }
      state = state.copyWith(
        notice: jsonString(env.data['msg'], fallback: successMsg),
      );
      await loadAll();
    } finally {
      if (gen == _sessionGen && opSeq == _opSeq && state.saving) {
        state = state.copyWith(saving: false);
      }
    }
  }

  Future<void> applyChargePreset(String action) async {
    if (action != 'preset_server_60' && action != 'preset_portable_80') {
      state = state.copyWith(error: '仅支持 60% 或 80% 养护预设');
      return;
    }
    final label = action == 'preset_server_60' ? '60% 长期插电' : '80% 日常随身';
    await _runPowerControl(
      {'action': action},
      '电池预设 $label',
      '已切换至 $label 养护模式',
    );
  }

  Future<void> saveChargeThresholds({
    required int chargeTo,
    required int resumeAt,
    required int saverBelow,
  }) async {
    if (state.snapshot.policy == null) {
      state = state.copyWith(error: '尚未读取当前电源策略，请先刷新后再保存');
      return;
    }
    final safeChargeTo = chargeTo.clamp(50, 100);
    final safeResume =
        safeChargeTo >= 100 ? 0 : resumeAt.clamp(0, safeChargeTo - 1);
    final safeSaver = saverBelow.clamp(5, 50);
    await _runPowerControl(
      {
        'charge_to': safeChargeTo,
        'resume_at': safeResume,
        'saver_below': safeSaver,
      },
      '限充阈值 $safeChargeTo% / 恢复 $safeResume%',
      '电池保护与滞回阈值已生效',
    );
  }

  Future<void> toggleFullOnce(bool currentlyFullOnce) {
    return _runPowerControl(
      {'action': currentlyFullOnce ? 'cancel_full_once' : 'full_once'},
      currentlyFullOnce ? '取消单次充满' : '单次充满 100%',
      currentlyFullOnce ? '已恢复限充保护' : '已启用单次充满 100%',
    );
  }

  Future<void> toggleChargePause(bool currentlyPaused) {
    return _runPowerControl(
      {'action': currentlyPaused ? 'resume' : 'pause'},
      currentlyPaused ? '恢复自动充电' : '手动停充直供',
      currentlyPaused ? '已恢复自动充电护航' : '已切换为手动停充直供',
    );
  }

  Future<void> toggleAutoHizDrain(bool enable) {
    return _runPowerControl(
      {'action': enable ? 'auto_drain_on' : 'auto_drain_off'},
      enable ? '开启自动 HIZ 回落' : '关闭自动 HIZ 回落',
      enable ? '已开启超限自动放电回落' : '已关闭自动放电回落',
    );
  }

  Future<void> triggerHizDrain(bool stop) {
    return _runPowerControl(
      {'action': stop ? 'hiz_drain_stop' : 'hiz_drain_now'},
      stop ? '停止 HIZ 放电' : '立即启动 HIZ 回落',
      stop ? '已停止 HIZ 放电' : '已启动免拔线内部放电回落',
      timeout: const Duration(seconds: 25),
    );
  }

  Future<void> setCpuEco(bool enableEco) {
    return _runPowerControl(
      {'action': enableEco ? 'cpu_eco_on' : 'cpu_eco_off'},
      enableEco ? 'CPU Eco 低温档' : 'CPU 8核满血档',
      enableEco ? '已切换至 CPU Eco 低温长续航' : '已恢复 8 核满血智能调度',
    );
  }

  Future<void> togglePowerOnCharger(bool currentlyOn) {
    return _runPowerControl(
      {'action': currentlyOn ? 'power_on_charger_off' : 'power_on_charger_on'},
      currentlyOn ? '关闭来电自启' : '开启来电自启',
      currentlyOn ? '已关闭来电自动开机' : '已开启断电再来电自动开机',
    );
  }

  Future<void> saveWifiIdlePolicy({
    int? batteryMinutes,
    int? saverMinutes,
    int? pluggedMinutes,
  }) async {
    final params = <String, dynamic>{'idle_only_save': true};
    if (batteryMinutes != null) {
      params['battery_wifi_idle'] = batteryMinutes;
    }
    if (saverMinutes != null) {
      params['saver_wifi_idle'] = saverMinutes;
    }
    if (pluggedMinutes != null) {
      params['plugged_wifi_idle'] = pluggedMinutes;
    }
    if (params.length <= 1) {
      return;
    }
    await _runPowerControl(
      params,
      'Wi-Fi 空闲省电休眠策略',
      'Wi-Fi 空闲休眠策略已生效',
    );
  }

  Future<void> toggleRps(bool enable) async {
    if (state.saving) {
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_opSeq;
    state = state.copyWith(saving: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'perf.set',
                params: {'rps_enabled': enable},
                targetScope: enable ? '开启 RPS 加速' : '关闭 RPS 加速',
                receiveTimeout: const Duration(seconds: 15),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? 'RPS 配置未完全生效',
        );
      } else {
        state = state.copyWith(
          notice: enable ? '已开启多核网络软中断 RPS 加速' : '已关闭 RPS 加速',
        );
      }
      await loadAll();
    } finally {
      if (gen == _sessionGen && opSeq == _opSeq && state.saving) {
        state = state.copyWith(saving: false);
      }
    }
  }

  Future<void> saveCpuAndZram({
    String? profile,
    bool? zramEnabled,
  }) async {
    if (state.saving || (profile == null && zramEnabled == null)) {
      return;
    }
    if (profile != null &&
        profile != 'balanced' &&
        profile != 'performance' &&
        profile != 'saving') {
      state = state.copyWith(error: '无效的 CPU 调度档位');
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_opSeq;
    final snapConn = ref.read(connectionProvider);
    final expectedDeviceId = snapConn.activeDeviceId;
    final expectedEpoch = snapConn.sessionEpoch;
    state = state.copyWith(saving: true, clearError: true, clearNotice: true);
    final okNotes = <String>[];
    final errNotes = <String>[];
    try {
      final conn = ref.read(connectionProvider.notifier);
      if (profile != null) {
        final r1 = await conn.executeTrackedWrite(
          rpcMethod: 'cpu.profile',
          params: {'name': profile},
          targetScope: 'CPU 调度策略 $profile',
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
          receiveTimeout: const Duration(seconds: 15),
        );
        if (gen != _sessionGen || r1 == null) {
          // Session changed; abort without sending the second write.
          return;
        }
        if (r1.ok && !r1.partial) {
          okNotes.add('CPU 已设为 $profile');
        } else {
          errNotes.add('CPU: ${r1.errorMessage ?? '未完全生效'}');
        }
      }
      if (zramEnabled != null) {
        final r2 = await conn.executeTrackedWrite(
          rpcMethod: 'zram.set',
          params: {'state': zramEnabled ? 'on' : 'off'},
          targetScope: 'ZRAM ${zramEnabled ? '开启' : '关闭'}',
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
          receiveTimeout: const Duration(seconds: 15),
        );
        if (gen != _sessionGen || r2 == null) {
          if (gen == _sessionGen && okNotes.isNotEmpty) {
            state = state.copyWith(
              notice: okNotes.join('；'),
              error: 'ZRAM: 会话已变化，操作已中止',
            );
          }
          return;
        }
        if (r2.ok && !r2.partial) {
          okNotes.add('ZRAM 已${zramEnabled ? '开启' : '关闭'}');
        } else {
          errNotes.add('ZRAM: ${r2.errorMessage ?? '未完全生效'}');
        }
      }
      state = state.copyWith(
        notice: okNotes.isNotEmpty ? okNotes.join('；') : null,
        error: errNotes.isNotEmpty ? errNotes.join('；') : null,
      );
      await loadAll();
    } finally {
      if (gen == _sessionGen && opSeq == _opSeq && state.saving) {
        state = state.copyWith(saving: false);
      }
    }
  }

  Future<void> setLedMode(String mode) async {
    if (state.saving || (mode != 'on' && mode != 'breath' && mode != 'off')) {
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_opSeq;
    final isOn = mode != 'off';
    state = state.copyWith(saving: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'led.set',
                params: {
                  'network': isOn,
                  'wifi': isOn,
                  'battery': isOn,
                  'timeout': mode == 'breath' ? 60 : 0,
                },
                targetScope: '机身指示灯 $mode',
                receiveTimeout: const Duration(seconds: 15),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '指示灯设置未完全生效',
        );
      } else {
        state = state.copyWith(
          notice: mode == 'off'
              ? '机身指示灯已全部熄灭'
              : (mode == 'breath' ? '已设为亮 60 秒后自动熄灭' : '已恢复常亮指示'),
        );
      }
      await loadAll();
    } finally {
      if (gen == _sessionGen && opSeq == _opSeq && state.saving) {
        state = state.copyWith(saving: false);
      }
    }
  }

  void clearMessages() {
    state = state.copyWith(
      clearError: true,
      clearRefreshError: true,
      clearNotice: true,
    );
  }
}
