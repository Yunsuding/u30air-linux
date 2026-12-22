import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';

part 'device_ops_state.dart';
part 'device_ops_actions.dart';

final NotifierProvider<DeviceOpsController, DeviceOpsState> deviceOpsProvider =
    NotifierProvider<DeviceOpsController, DeviceOpsState>(
  DeviceOpsController.new,
);

final RegExp _macRe = RegExp(r'^([0-9a-f]{2}:){5}[0-9a-f]{2}$');

abstract class _DeviceOpsControllerBase extends Notifier<DeviceOpsState> {
  Timer? _switchPollTimer;
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  int _standbySeq = 0;
  int _switchStateSeq = 0;
  int _switchPollOwnerToken = 0;
  int? _activeSwitchPollToken;
  bool _disposed = false;

  bool _isValid(int gen) => !_disposed && gen == _sessionGen;

  void _stopSwitchPoll() {
    _switchPollTimer?.cancel();
    _switchPollTimer = null;
  }

  bool? _inferIsFlash(Map<String, dynamic> data) {
    final explicitFlash = _dBoolOrNull(data['flash']);
    final mode = _dStr(data['mode']).trim().toLowerCase();
    final modeFlash = mode == 'flash'
        ? true
        : (mode == 'normal' || mode == 'switch' ? false : null);
    if (explicitFlash != null && modeFlash != null && explicitFlash != modeFlash) {
      return null;
    }
    return explicitFlash ?? modeFlash;
  }

  ({bool? running, bool isFlash, String phase, String msg}) _parseSwitchStatus(
    Map<String, dynamic> data,
  ) {
    final hasNested = data['switch'] is Map || data['flash'] is Map;
    if (hasNested) {
      if (data['switch'] is! Map || data['flash'] is! Map) {
        return (running: null, isFlash: false, phase: '', msg: '');
      }
      final sw = Map<String, dynamic>.from(data['switch'] as Map);
      final fl = Map<String, dynamic>.from(data['flash'] as Map);
      final swRun = _dBoolOrNull(sw['running']);
      final flRun = _dBoolOrNull(fl['running']);
      if (swRun == null || flRun == null || (swRun && flRun)) {
        return (running: null, isFlash: false, phase: '', msg: '');
      }
      if (flRun) {
        return (
          running: true,
          isFlash: true,
          phase: _dStr(fl['phase']),
          msg: _dStr(fl['msg']),
        );
      }
      if (swRun) {
        return (
          running: true,
          isFlash: false,
          phase: _dStr(sw['phase']),
          msg: _dStr(sw['msg']),
        );
      }
      final latest = _dInt(fl['finished_at']) > _dInt(sw['finished_at']) ? fl : sw;
      return (
        running: false,
        isFlash: false,
        phase: _dStr(latest['phase']),
        msg: _dStr(latest['msg']),
      );
    }
    final parsedRunning = _dBoolOrNull(data['running']);
    return (
      running: parsedRunning,
      isFlash: (parsedRunning == true) && (_inferIsFlash(data) ?? false),
      phase: _dStr(data['phase']),
      msg: _dStr(data['msg']),
    );
  }

  void updateStandbyFromRpc(
    Map<String, dynamic>? raw, {
    required String expectedDeviceId,
    required int expectedEpoch,
  }) {
    if (_disposed || raw == null || !ref.read(appLifecycleProvider)) return;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated ||
        conn.activeDeviceId != expectedDeviceId ||
        conn.sessionEpoch != expectedEpoch) {
      return;
    }
    _standbySeq++;
    final info = Sim2StandbyInfo.fromJson(raw);
    state = state.copyWith(
      sim2Standby: info,
      sim2StandbyProtected: info.active,
      clearSim2Standby: info.active == null,
    );
  }

  Future<void> refreshAll();
  void _ensureSwitchPoll();
}

class DeviceOpsController extends _DeviceOpsControllerBase
    with _DeviceOpsActionsMixin {
  @override
  DeviceOpsState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
      _switchStateSeq++;
      _activeSwitchPollToken = null;
      _stopSwitchPoll();
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _sessionGen++;
        _lifecycleGen++;
        _loadSeq = 0;
        _standbySeq++;
        _switchStateSeq++;
        _activeSwitchPollToken = null;
        _stopSwitchPoll();
        state = const DeviceOpsState();
      }
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed) {
        _lifecycleGen++;
        _loadSeq++;
        _standbySeq++;
        _switchStateSeq++;
        _activeSwitchPollToken = null;
        _stopSwitchPoll();
        state = state.copyWith(
          loading: false,
          clearActiveSlot: true,
          clearAirplaneMode: true,
          clearWanUserDown: true,
          clearSim2Standby: true,
          clearSim2StandbyInfo: true,
          switchStatusUnknown: true,
          btKnown: false,
          wifiKnown: false,
          storageKnown: false,
        );
      } else if (prev == false && resumed) {
        if (ref.read(connectionProvider).isAuthenticated) {
          unawaited(refreshAll());
        }
      }
    });
    return const DeviceOpsState();
  }

  @override
  Future<void> refreshAll() async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final seq = ++_loadSeq;
    final sbSeq = ++_standbySeq;
    final swSeq = ++_switchStateSeq;
    state = state.copyWith(loading: true, clearError: true);
    final ctrl = ref.read(connectionProvider.notifier);
    try {
      final results = await Future.wait([
        ctrl.executeSafeRead(
          rpcMethod: 'sim.overview',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 15),
        ),
        ctrl.executeSafeRead(
          getPath: '/api/wifi/clients',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 12),
        ),
        ctrl.executeSafeRead(
          getPath: '/api/logs/status',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 12),
        ),
        ctrl.executeSafeRead(
          getPath: '/api/bluetooth/status',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 10),
        ),
        ctrl.executeSafeRead(
          rpcMethod: 'sim.switch_status',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 10),
        ),
        ctrl.executeSafeRead(
          rpcMethod: 'vpn.status',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 10),
        ),
        ctrl.executeSafeRead(
          rpcMethod: 'vowifi.status',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 10),
        ),
        ctrl.executeSafeRead(
          rpcMethod: 'tailscale.status',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 10),
        ),
      ]);
      if (!_isValid(sGen) ||
          lifeGen != _lifecycleGen ||
          seq != _loadSeq ||
          !ref.read(appLifecycleProvider)) {
        return;
      }

      final simEnv = results[0];
      final wifiEnv = results[1];
      final logEnv = results[2];
      final btEnv = results[3];
      final swEnv = results[4];
      final vpnEnv = results[5];
      final voEnv = results[6];
      final tsEnv = results[7];

      final stale = <String>[];
      final slots = <SimSlotSummary>[];
      bool? standbyActive;
      Sim2StandbyInfo? standbyInfo;
      int? activeSlot;
      bool? airplaneMode;
      bool? wanUserDown;
      final simOk = simEnv != null && simEnv.ok;
      if (simOk) {
        final rawActive = _dExactInt(simEnv.data['active_slot']);
        if (rawActive == 1 || rawActive == 2) activeSlot = rawActive;
        airplaneMode = _dBoolOrNull(simEnv.data['airplane_mode']);
        wanUserDown = _dBoolOrNull(simEnv.data['wan_user_down']);
        final rawSlots = simEnv.data['slots'];
        if (rawSlots is List) {
          for (final item in rawSlots) {
            if (item is Map) {
              final parsed =
                  SimSlotSummary.fromJson(Map<String, dynamic>.from(item));
              if (parsed.isValidSlot) {
                slots.add(parsed);
              }
            }
          }
        }
        if (simEnv.data['sim2_standby'] is Map) {
          standbyInfo = Sim2StandbyInfo.fromJson(
            Map<String, dynamic>.from(simEnv.data['sim2_standby'] as Map),
          );
          standbyActive = standbyInfo.active;
        }
      } else {
        stale.add('SIM 状态');
      }

      final wifiOk = wifiEnv != null && wifiEnv.ok;
      final clients = <WifiClientEntry>[];
      if (wifiOk) {
        final rawList = wifiEnv.data['clients'] ?? wifiEnv.data['stations'];
        if (rawList is List) {
          for (final item in rawList) {
            if (item is Map) {
              clients
                  .add(WifiClientEntry.fromJson(Map<String, dynamic>.from(item)));
            }
          }
        }
      } else {
        stale.add('Wi-Fi 终端');
      }

      final logOk = logEnv != null && logEnv.ok;
      if (!logOk) stale.add('存储日志');
      final storage = logOk ? StorageLogStatus.fromJson(logEnv.data) : state.storage;

      final parsedBtRunning =
          (btEnv != null && btEnv.ok) ? _dBoolOrNull(btEnv.data['running']) : null;
      final btOk = btEnv != null && btEnv.ok && parsedBtRunning != null;
      if (!btOk) stale.add('蓝牙状态');
      final btRunning = btOk ? parsedBtRunning : state.btRunning;
      final btEnabled = btOk
          ? (_dBoolOrNull(btEnv.data['enabled']) ?? false)
          : state.btEnabled;

      final swOk = swEnv != null && swEnv.ok;
      final canApplySwitch = swSeq == _switchStateSeq;
      final bool swRunning;
      final bool swFlash;
      final bool swUnknown;
      final String swPhase;
      final String swMsg;
      if (!canApplySwitch) {
        swRunning = state.switchRunning;
        swFlash = state.switchIsFlash;
        swUnknown = state.switchStatusUnknown;
        swPhase = state.switchPhase;
        swMsg = state.switchMsg;
      } else if (swOk) {
        final parsed = _parseSwitchStatus(swEnv.data);
        if (parsed.running == null) {
          stale.add('切卡状态');
          swRunning = state.switchRunning;
          swFlash = state.switchIsFlash;
          swUnknown = true;
          swPhase = state.switchPhase;
          swMsg = state.switchMsg;
        } else {
          swRunning = parsed.running!;
          swFlash = parsed.isFlash;
          swUnknown = false;
          swPhase = parsed.phase;
          swMsg = parsed.msg;
        }
      } else {
        stale.add('切卡状态');
        swRunning = state.switchRunning;
        swFlash = state.switchIsFlash;
        swUnknown = true;
        swPhase = state.switchPhase;
        swMsg = state.switchMsg;
      }

      final vpnOk = vpnEnv != null && vpnEnv.ok;
      final vpnRunning = vpnOk && (_dBoolOrNull(vpnEnv.data['running']) ?? false);
      final vpnProfile = vpnOk ? _dStr(vpnEnv.data['profile_id']).trim() : state.vpnProfile;

      final voOk = voEnv != null && voEnv.ok;
      final voRunning = voOk && (_dBoolOrNull(voEnv.data['running']) ?? false);
      var voOnline = 0;
      if (voOk && voEnv.data['lines'] is List) {
        for (final raw in voEnv.data['lines'] as List) {
          if (raw is Map && (_dBoolOrNull(raw['registered']) == true || _dStr(raw['state']).toLowerCase() == 'registered')) {
            voOnline++;
          }
        }
      }

      final tsOk = tsEnv != null && tsEnv.ok;
      final tsRunning = tsOk && (_dBoolOrNull(tsEnv.data['running']) ?? false);
      final tsIp = tsOk ? _dStr(tsEnv.data['ip']).trim() : state.tailscaleIp;

      final canApplyStandby = sbSeq == _standbySeq;
      state = state.copyWith(
        loading: false,
        activeSlot: simOk ? activeSlot : null,
        clearActiveSlot: !simOk || activeSlot == null,
        airplaneMode: simOk ? airplaneMode : null,
        clearAirplaneMode: !simOk || airplaneMode == null,
        wanUserDown: simOk ? wanUserDown : null,
        clearWanUserDown: !simOk || wanUserDown == null,
        simSlots: simOk ? slots : state.simSlots,
        simKnown: simOk ? true : state.simKnown,
        sim2StandbyProtected: canApplyStandby
            ? (simOk ? standbyActive : null)
            : state.sim2StandbyProtected,
        clearSim2Standby: canApplyStandby && (!simOk || standbyActive == null),
        sim2Standby: canApplyStandby
            ? (simOk ? standbyInfo : null)
            : state.sim2Standby,
        clearSim2StandbyInfo:
            canApplyStandby && (!simOk || standbyInfo == null),
        clients: wifiOk ? clients : state.clients,
        wifiKnown: wifiOk ? true : state.wifiKnown,
        storage: storage,
        storageKnown: logOk ? true : state.storageKnown,
        btRunning: btRunning,
        btEnabled: btEnabled,
        btKnown: btOk,
        vpnKnown: vpnOk,
        vpnRunning: vpnRunning,
        vpnProfile: vpnProfile,
        vowifiKnown: voOk,
        vowifiRunning: voRunning,
        vowifiOnlineLines: voOk ? voOnline : state.vowifiOnlineLines,
        tailscaleKnown: tsOk,
        tailscaleRunning: tsRunning,
        tailscaleIp: tsIp,
        switchRunning: swRunning,
        switchIsFlash: swFlash,
        switchStatusUnknown: swUnknown,
        switchPhase: swPhase,
        switchMsg: swMsg,
        staleSections: List<String>.unmodifiable(stale),
      );
      if (canApplySwitch) {
        if (swRunning || swUnknown) {
          _ensureSwitchPoll();
        } else {
          _stopSwitchPoll();
        }
      }
    } finally {
      if (_isValid(sGen) && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  @override
  void _ensureSwitchPoll() {
    if (_switchPollTimer != null || _disposed || !ref.read(appLifecycleProvider)) {
      return;
    }
    final sGen = _sessionGen;
    _switchPollTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_isValid(sGen)) {
        _stopSwitchPoll();
        return;
      }
      if (_activeSwitchPollToken != null) return;
      final conn = ref.read(connectionProvider);
      if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return;
      final lifeGen = _lifecycleGen;
      final swSeq = ++_switchStateSeq;
      final pollToken = ++_switchPollOwnerToken;
      _activeSwitchPollToken = pollToken;
      try {
        final env = await ref.read(connectionProvider.notifier).executeSafeRead(
              rpcMethod: 'sim.switch_status',
              expectedDeviceId: conn.activeDeviceId,
              expectedEpoch: conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 10),
            );
        if (!_isValid(sGen) ||
            lifeGen != _lifecycleGen ||
            swSeq != _switchStateSeq ||
            !ref.read(appLifecycleProvider)) {
          return;
        }
        if (env == null || !env.ok) {
          // Keep switch marked running & unknown on poll error rather than assuming finished.
          state = state.copyWith(
            switchRunning: true,
            switchStatusUnknown: true,
          );
          return;
        }
        final parsed = _parseSwitchStatus(env.data);
        if (parsed.running == null) {
          // Missing/null/invalid/contradictory `running` must never unlock switch protection.
          state = state.copyWith(
            switchRunning: true,
            switchStatusUnknown: true,
          );
          return;
        }
        final running = parsed.running!;
        state = state.copyWith(
          switchRunning: running,
          switchIsFlash: parsed.isFlash,
          switchStatusUnknown: false,
          switchPhase: parsed.phase,
          switchMsg: parsed.msg,
        );
        if (!running) {
          _stopSwitchPoll();
          unawaited(refreshAll());
        }
      } finally {
        if (_activeSwitchPollToken == pollToken) {
          _activeSwitchPollToken = null;
        }
      }
    });
  }
}
