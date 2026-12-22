import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/overview_models.dart';
import '../../core/state/connection_controller.dart';
import 'widgets/speed_sparkline.dart';

final NotifierProvider<OverviewController, OverviewState> overviewProvider =
    NotifierProvider<OverviewController, OverviewState>(OverviewController.new);

/// Passive read-only mirror of the latest overview snapshot so sibling tabs
/// (e.g. MorePage) can show live summaries without starting overview timers.
final StateProvider<OverviewSnapshot?> latestOverviewSnapshotProvider =
    StateProvider<OverviewSnapshot?>((ref) => null);

/// Rolling cellular signal sample collected from `/api/overview`.
class SignalSample {
  const SignalSample({
    this.rsrp,
    this.rsrq,
    this.sinr,
    this.band = '',
    this.rat = '',
    required this.sampledAt,
  });

  final double? rsrp;
  final double? rsrq;
  final double? sinr;
  final String band;
  final String rat;
  final DateTime sampledAt;
}

class OverviewState {
  const OverviewState({
    this.snapshot,
    this.speedHistory = const [],
    this.signalHistory = const [],
    this.loading = false,
    this.showingCachedSnapshot = false,
    this.actionBusy = false,
    this.simSwitchStatus,
    this.error,
    this.refreshError,
    this.notice,
  });

  final OverviewSnapshot? snapshot;
  final List<SpeedPoint> speedHistory;
  final List<SignalSample> signalHistory;
  final bool loading;
  final bool showingCachedSnapshot;
  final bool actionBusy;
  final SimSwitchStatus? simSwitchStatus;
  final String? error;
  final String? refreshError;
  final String? notice;

  OverviewState copyWith({
    OverviewSnapshot? snapshot,
    bool clearSnapshot = false,
    List<SpeedPoint>? speedHistory,
    List<SignalSample>? signalHistory,
    bool? loading,
    bool? showingCachedSnapshot,
    bool? actionBusy,
    SimSwitchStatus? simSwitchStatus,
    bool clearSimSwitch = false,
    String? error,
    bool clearError = false,
    String? refreshError,
    bool clearRefreshError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return OverviewState(
      snapshot: clearSnapshot ? null : (snapshot ?? this.snapshot),
      speedHistory: speedHistory ?? this.speedHistory,
      signalHistory: signalHistory ?? this.signalHistory,
      loading: loading ?? this.loading,
      showingCachedSnapshot:
          showingCachedSnapshot ?? this.showingCachedSnapshot,
      actionBusy: actionBusy ?? this.actionBusy,
      simSwitchStatus:
          clearSimSwitch ? null : (simSwitchStatus ?? this.simSwitchStatus),
      error: clearError ? null : (error ?? this.error),
      refreshError:
          clearRefreshError ? null : (refreshError ?? this.refreshError),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}

class OverviewController extends Notifier<OverviewState> {
  static const String _swrVaultKey = 'u30_swr_overview_v1';
  static const int _maxSpeedPoints = 24;
  static const int _maxSignalPoints = 30;
  static const int _maxSimPollRounds = 35;

  Timer? _netTimer;
  Timer? _overviewTimer;
  Timer? _simPollTimer;
  bool _netInFlight = false;
  bool _overviewInFlight = false;
  bool _pendingForceRefresh = false;
  bool _hasLiveOverview = false;
  DateTime? _lastOverviewAt;
  int _sessionGen = 0;
  int _simPollId = 0;
  int _actionSeq = 0;

  @override
  OverviewState build() {
    ref.onDispose(() {
      _sessionGen++;
      _simPollId++;
      _cancelAllTimers();
    });

    final conn = ref.watch(
      connectionProvider.select(
        (s) => (
          activeDeviceId: s.activeDeviceId,
          epoch: s.sessionEpoch,
          authed: s.isAuthenticated,
        ),
      ),
    );

    _cancelAllTimers();
    _netInFlight = false;
    _overviewInFlight = false;
    _pendingForceRefresh = false;
    _hasLiveOverview = false;
    _lastOverviewAt = null;
    _simPollId++;
    final gen = ++_sessionGen;
    Future.microtask(() {
      if (gen == _sessionGen) {
        ref.read(latestOverviewSnapshotProvider.notifier).state = null;
      }
    });

    // Pause polling on tab switch / background without wiping cached snapshots.
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      _syncOverviewPolling(gen, triggerImmediate: prev == false && resumed);
    });
    ref.listen<int>(activeTabIndexProvider, (prev, next) {
      _syncOverviewPolling(gen, triggerImmediate: next == 0 && prev != next);
    });

    if (!conn.authed) {
      unawaited(_clearSwrSnapshot());
    } else if (ref.read(appLifecycleProvider) &&
        ref.read(activeTabIndexProvider) == 0) {
      final devId = conn.activeDeviceId ?? '';
      Future.microtask(() {
        if (gen != _sessionGen) {
          return;
        }
        unawaited(_restoreSwrForDevice(devId, gen));
        refreshOverview();
        _startPolling(gen);
      });
    }

    return const OverviewState();
  }

  Future<void> _clearSwrSnapshot() async {
    try {
      await ref.read(secureVaultProvider).writeMetadata(_swrVaultKey, '');
    } catch (_) {}
  }

  Future<void> _saveSwrSnapshot(String deviceId, Map<String, dynamic> rawData) async {
    if (deviceId.isEmpty) return;
    try {
      await ref.read(secureVaultProvider).writeMetadata(
            _swrVaultKey,
            jsonEncode({'deviceId': deviceId, 'data': rawData}),
          );
    } catch (_) {}
  }

  Future<void> _restoreSwrForDevice(String deviceId, int gen) async {
    if (deviceId.isEmpty || gen != _sessionGen || _hasLiveOverview || state.snapshot != null) {
      return;
    }
    try {
      final raw = await ref.read(secureVaultProvider).readMetadata(_swrVaultKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['deviceId']?.toString() != deviceId) return;
      final data = decoded['data'];
      if (data is! Map) return;
      if (gen != _sessionGen || _hasLiveOverview || state.snapshot != null) return;
      final snap = OverviewSnapshot.fromJson(Map<String, dynamic>.from(data));
      state = state.copyWith(snapshot: snap, showingCachedSnapshot: true);
      ref.read(latestOverviewSnapshotProvider.notifier).state = snap;
    } catch (_) {}
  }

  void _syncOverviewPolling(int gen, {bool triggerImmediate = false}) {
    if (gen != _sessionGen) return;
    final conn = ref.read(connectionProvider);
    final shouldPoll = conn.isAuthenticated &&
        ref.read(appLifecycleProvider) &&
        ref.read(activeTabIndexProvider) == 0;
    if (!shouldPoll) {
      _netTimer?.cancel();
      _netTimer = null;
      _overviewTimer?.cancel();
      _overviewTimer = null;
      return;
    }
    if (_netTimer == null || _overviewTimer == null) {
      _startPolling(gen);
    }
    if (triggerImmediate) {
      final isStale = _lastOverviewAt == null ||
          DateTime.now().difference(_lastOverviewAt!) >=
              const Duration(seconds: 5);
      if (state.snapshot == null || isStale) {
        unawaited(refreshOverview());
      }
    }
  }

  void _cancelAllTimers() {
    _netTimer?.cancel();
    _netTimer = null;
    _overviewTimer?.cancel();
    _overviewTimer = null;
    _simPollTimer?.cancel();
    _simPollTimer = null;
  }

  void _startPolling(int gen) {
    _netTimer?.cancel();
    _overviewTimer?.cancel();
    _netTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (gen != _sessionGen) {
        return;
      }
      _pollRealtimeNet(gen);
    });
    _overviewTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (gen != _sessionGen) {
        return;
      }
      refreshOverview();
    });
  }

  Future<void> _pollRealtimeNet(int gen) async {
    if (_netInFlight) {
      return;
    }
    _netInFlight = true;
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            getPath: '/api/realtime_net',
            receiveTimeout: const Duration(seconds: 4),
          );
      if (gen != _sessionGen || env == null || !env.ok) {
        return;
      }
      final sample = RealtimeNetSample.fromJson(env.data);
      final nextHistory = [
        ...state.speedHistory,
        SpeedPoint(
          rxBytesPerSec: sample.rxRateBytesPerSec,
          txBytesPerSec: sample.txRateBytesPerSec,
        ),
      ];
      if (nextHistory.length > _maxSpeedPoints) {
        nextHistory.removeRange(0, nextHistory.length - _maxSpeedPoints);
      }
      final nextSnap = state.snapshot?.copyWith(realtime: sample);
      state = state.copyWith(
        snapshot: nextSnap,
        speedHistory: List<SpeedPoint>.unmodifiable(nextHistory),
      );
      if (nextSnap != null) {
        ref.read(latestOverviewSnapshotProvider.notifier).state = nextSnap;
      }
    } finally {
      if (gen == _sessionGen) {
        _netInFlight = false;
      }
    }
  }

  Future<void> refreshOverview({bool force = false}) async {
    if (_overviewInFlight) {
      if (force) {
        _pendingForceRefresh = true;
      }
      return;
    }
    final gen = _sessionGen;
    _overviewInFlight = true;
    if (state.snapshot == null) {
      state = state.copyWith(loading: true, clearRefreshError: true);
    }
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            getPath: '/api/overview',
            query: force ? const {'force': '1'} : null,
            receiveTimeout: const Duration(seconds: 12),
          );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok) {
        state = state.copyWith(
          loading: false,
          refreshError: env.errorMessage ?? '无法获取设备概览',
        );
        return;
      }
      _hasLiveOverview = true;
      final snap = OverviewSnapshot.fromJson(env.data);
      _lastOverviewAt = DateTime.now();
      unawaited(_saveSwrSnapshot(
        ref.read(connectionProvider).activeDeviceId ?? '',
        env.data,
      ));
      final nextHistory = state.speedHistory.toList();
      final rt = snap.realtime;
      if (rt != null && nextHistory.isEmpty) {
        nextHistory.add(
          SpeedPoint(
            rxBytesPerSec: rt.rxRateBytesPerSec,
            txBytesPerSec: rt.txRateBytesPerSec,
          ),
        );
      }
      final nextSignals = state.signalHistory.toList();
      final qos = snap.cellularQos;
      if (qos.rsrp != null || qos.sinr != null) {
        nextSignals.add(
          SignalSample(
            rsrp: qos.rsrp,
            rsrq: qos.rsrq,
            sinr: qos.sinr,
            band: qos.band,
            rat: qos.rat,
            sampledAt: DateTime.now(),
          ),
        );
        if (nextSignals.length > _maxSignalPoints) {
          nextSignals.removeRange(0, nextSignals.length - _maxSignalPoints);
        }
      }
      state = state.copyWith(
        snapshot: snap,
        speedHistory: List<SpeedPoint>.unmodifiable(nextHistory),
        signalHistory: List<SignalSample>.unmodifiable(nextSignals),
        loading: false,
        showingCachedSnapshot: false,
        clearRefreshError: true,
      );
      ref.read(latestOverviewSnapshotProvider.notifier).state = snap;
    } finally {
      if (gen == _sessionGen) {
        _overviewInFlight = false;
        if (state.loading) {
          state = state.copyWith(loading: false);
        }
        if (_pendingForceRefresh) {
          _pendingForceRefresh = false;
          Future.microtask(() {
            if (gen == _sessionGen) {
              refreshOverview(force: true);
            }
          });
        }
      }
    }
  }

  Future<void> setChargeLimitPreset(int limit) async {
    if (state.actionBusy) {
      return;
    }
    if (limit != 60 && limit != 80) {
      state = state.copyWith(error: '仅支持 60% 或 80% 限充预设');
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    final action = limit == 60 ? 'preset_server_60' : 'preset_portable_80';
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'power.control',
                params: {'action': action},
                targetScope: '充电上限 $limit%',
                receiveTimeout: const Duration(seconds: 20),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '充电策略未完全生效，正在回查设备状态',
        );
        await refreshOverview(force: true);
        return;
      }
      final batJson = jsonMap(env.data['battery']);
      final nextSnap = (batJson.isNotEmpty && state.snapshot != null)
          ? state.snapshot!.copyWith(battery: BatteryDetails.fromJson(batJson))
          : state.snapshot;
      state = state.copyWith(
        snapshot: nextSnap,
        notice: '已切换至 $limit% 限充模式',
      );
      if (batJson.isEmpty) {
        await refreshOverview(force: true);
      }
    } finally {
      if (gen == _sessionGen && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> toggleCpuEco(bool enableEco) async {
    if (state.actionBusy) {
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    final action = enableEco ? 'cpu_eco_on' : 'cpu_eco_off';
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'power.control',
                params: {'action': action},
                targetScope: enableEco ? 'CPU Eco 省电' : 'CPU 8核满血',
                receiveTimeout: const Duration(seconds: 20),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? 'CPU 档位未完全生效，已重新读取设备状态',
        );
        await refreshOverview(force: true);
        return;
      }
      final perfJson = jsonMap(env.data['perf']);
      final activeEco = jsonBoolNullable(perfJson['cpu_eco_active']);
      if (activeEco == null) {
        state = state.copyWith(
          notice: '指令已发送，实测档位待核验，正在回查设备状态',
        );
        await refreshOverview(force: true);
        return;
      }
      state = state.copyWith(
        snapshot: state.snapshot?.copyWith(cpuEcoActive: activeEco),
        notice: activeEco ? '已切换至 CPU Eco 低温模式' : '已恢复 8 核满血调度',
      );
    } finally {
      if (gen == _sessionGen && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> redialCellular({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.actionBusy) {
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'cellular.redial',
                params: const {},
                targetScope: '蜂窝重拨换 IP',
                expectedDeviceId: expectedDeviceId,
                expectedEpoch: expectedEpoch,
                receiveTimeout: const Duration(seconds: 60),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '蜂窝重拨未确认成功',
        );
        await refreshOverview(force: true);
        return;
      }
      final newIp = jsonString(env.data['new_ipv4']);
      state = state.copyWith(
        notice: newIp.isNotEmpty ? '重拨完成，新 IP：$newIp' : '数据承载已刷新',
      );
      await refreshOverview(force: true);
    } finally {
      if (gen == _sessionGen && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> switchSimSlot(
    int targetSlot, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.actionBusy) {
      return;
    }
    if (targetSlot != 1 && targetSlot != 2) {
      state = state.copyWith(error: '无效的目标卡槽');
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'sim.switch',
                params: {
                  'slot': targetSlot,
                  'wan_wait': 45,
                  'make_default': false,
                },
                targetScope: '切卡至 SIM $targetSlot',
                expectedDeviceId: expectedDeviceId,
                expectedEpoch: expectedEpoch,
                receiveTimeout: const Duration(seconds: 90),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '切卡请求未确认',
        );
        return;
      }
      state = state.copyWith(
        notice: '正在切换至 SIM $targetSlot，请等待连接恢复...',
      );
      _startSimStatusPolling(gen);
    } finally {
      if (gen == _sessionGen && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  void _startSimStatusPolling(int gen) {
    _simPollTimer?.cancel();
    final pollId = ++_simPollId;
    var rounds = 0;

    void scheduleNext() {
      if (gen != _sessionGen || pollId != _simPollId) {
        return;
      }
      if (rounds >= _maxSimPollRounds) {
        _simPollId++;
        state = state.copyWith(
          clearNotice: true,
          clearSimSwitch: true,
          error: '切卡状态轮询超时，请手动刷新核对当前卡槽',
        );
        return;
      }
      _simPollTimer = Timer(const Duration(seconds: 2), () async {
        rounds++;
        if (gen != _sessionGen || pollId != _simPollId) {
          return;
        }
        final env = await ref.read(connectionProvider.notifier).executeSafeRead(
              rpcMethod: 'sim.switch_status',
              params: const {},
              receiveTimeout: const Duration(seconds: 8),
            );
        if (gen != _sessionGen || pollId != _simPollId) {
          return;
        }
        if (env != null && env.ok) {
          final status = SimSwitchStatus.fromJson(env.data);
          state = state.copyWith(simSwitchStatus: status);
          if (!status.running) {
            _simPollId++;
            state = state.copyWith(
              notice: status.ok == true
                  ? (status.msg.isNotEmpty
                      ? status.msg
                      : '已切换至 SIM ${status.actualSlot ?? status.activeSlot}')
                  : null,
              clearNotice: status.ok != true,
              error: status.ok == false
                  ? (status.error.isNotEmpty ? status.error : '切卡失败，已回退')
                  : null,
              clearError: status.ok == true,
              clearSimSwitch: true,
            );
            await refreshOverview(force: true);
            return;
          }
        }
        scheduleNext();
      });
    }

    scheduleNext();
  }

  void clearMessages() {
    state = state.copyWith(
      clearError: true,
      clearRefreshError: true,
      clearNotice: true,
    );
  }
}
