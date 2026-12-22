import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/device_profile.dart';
import '../../core/network/api_client.dart';
import '../../core/state/connection_controller.dart';
import '../comm/vowifi_controller.dart';
import '../esim/esim_controller.dart';
import '../more/device_ops_controller.dart';
import 'cellular_models.dart';

export 'cellular_models.dart';

part 'cellular_radio_ops.dart';

final NotifierProvider<CellularController, CellularPageState> cellularProvider =
    NotifierProvider<CellularController, CellularPageState>(
  CellularController.new,
);

String _cStr(dynamic v) => v == null ? '' : v.toString().trim();

bool? _cBoolOrNull(dynamic v) {
  if (v is bool) return v;
  if (v == 1 || v == '1' || v == 'true') return true;
  if (v == 0 || v == '0' || v == 'false') return false;
  return null;
}

int? _cExactSlot(dynamic v) {
  if (v is int && (v == 1 || v == 2)) return v;
  if (v is String) {
    final p = int.tryParse(v.trim());
    if (p == 1 || p == 2) return p;
  }
  return null;
}

const List<String> _cellularBusyPrefixes = [
  'sim.',
  'euicc.',
  'vowifi.',
  'call.',
  'lock.',
  'radio.',
  'modem.',
  'data.',
];

abstract class _CellularControllerBase extends Notifier<CellularPageState> {
  Timer? _refreshTimer;
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  int _apnSeq = 0;
  int _lockSeq = 0;
  bool _disposed = false;

  bool _isValid(int sGen) => !_disposed && sGen == _sessionGen;

  void _cancelTimer() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  String? _mutualExclusionError({bool checkStandby = false, int? targetSlot}) {
    final ops = ref.read(deviceOpsProvider);
    if (ops.busy || ops.switchRunning || ops.switchStatusUnknown) {
      return ops.switchStatusUnknown
          ? '切卡状态未确认，暂禁止修改蜂窝配置'
          : (ops.busy ? '设备维护操作进行中，请稍候' : '切卡任务进行中，暂禁止修改蜂窝配置');
    }
    final esim = ref.read(esimProvider);
    if (esim.busy ||
        esim.isDownloadLocked ||
        esim.opJob?.running == true ||
        esim.verifyingJob) {
      return 'eSIM 任务进行中或待确认，暂禁止修改蜂窝配置';
    }
    final vo = ref.read(vowifiProvider);
    if (vo.actionBusy ||
        vo.pendingDialCheck ||
        vo.pendingCellularDial != null ||
        vo.hasAnyCellularCall ||
        vo.bundle?.anyActiveOrRingingCall == true ||
        vo.bundle?.anyVoiceRecording == true ||
        vo.bundle?.anyVoiceOtpArmed == true) {
      return '当前有活动通话、录音或 VoWiFi 待处理操作，暂禁止修改蜂窝配置';
    }
    if (!state.voStatusKnown) {
      return '未能确认 VoWiFi/通话状态，请先刷新核实';
    }
    if (state.voBusy) {
      return '设备存在活动通话或 VoWiFi 待处理任务，暂禁止修改蜂窝配置';
    }
    if (!state.jobStatusKnown) {
      return '未能确认后台任务状态，请先刷新核实';
    }
    if (state.euJobRunning) {
      return '设备正在执行后台 eSIM/卡片任务，暂禁止修改蜂窝配置';
    }
    final conn = ref.read(connectionProvider);
    final hasInFlight = conn.activePendingWrites.any(
      (r) =>
          r.status == PendingWriteStatus.inFlight &&
          _cellularBusyPrefixes.any((p) => r.action.startsWith(p)),
    );
    if (hasInFlight) {
      return '存在正在提交的蜂窝/SIM 操作，请等待完成';
    }
    if (checkStandby &&
        ops.sim2StandbyProtected != false &&
        (targetSlot == null || targetSlot == 2)) {
      return ops.sim2StandbyProtected == true
          ? 'SIM 2 双待保护期间禁止此操作'
          : '双待保护状态未确认，请先刷新核实';
    }
    return null;
  }

  void _scheduleRefresh(Duration delay, int sGen, int lifeGen) {
    _cancelTimer();
    _refreshTimer = Timer(delay, () {
      _refreshTimer = null;
      if (_isValid(sGen) &&
          lifeGen == _lifecycleGen &&
          ref.read(appLifecycleProvider)) {
        unawaited(refreshAll());
      }
    });
  }

  Future<({bool ok, String message})> _runTracked(
    String method,
    Map<String, dynamic> params,
    String scope, {
    int? simSlot,
    bool checkStandby = false,
    Duration timeout = const Duration(seconds: 25),
    String fallbackOk = '操作已完成',
    void Function()? onConfirmed,
  }) async {
    if (state.busy) return (ok: false, message: '正在执行其他蜂窝操作');
    final mx = _mutualExclusionError(checkStandby: checkStandby, targetSlot: simSlot);
    if (mx != null) return (ok: false, message: mx);
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许执行蜂窝操作');
    }
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(busy: true, clearError: true, clearNotice: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: method,
            params: params,
            targetScope: scope,
            simSlot: simSlot,
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: timeout,
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止操作';
              }
              return _mutualExclusionError(
                checkStandby: checkStandby,
                targetSlot: simSlot,
              );
            },
          );
      if (!_isValid(sGen) || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (env.ok && definitive) {
        final msg = _cStr(env.data['msg']).isNotEmpty ? _cStr(env.data['msg']) : fallbackOk;
        state = state.copyWith(notice: msg);
        onConfirmed?.call();
        return (ok: true, message: msg);
      }
      final err = env.errorMessage ??
          (_cStr(env.data['error']).isNotEmpty
              ? _cStr(env.data['error'])
              : (!definitive ? '操作结果待核实，请勿重复提交并在配置中心只读核对' : '操作失败'));
      state = state.copyWith(error: err);
      return (ok: false, message: err);
    } finally {
      if (_isValid(sGen)) state = state.copyWith(busy: false);
    }
  }

  Future<void> refreshAll();
}

class CellularController extends _CellularControllerBase
    with _CellularRadioOpsMixin {
  @override
  CellularPageState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
      _cancelTimer();
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _sessionGen++;
        _lifecycleGen++;
        _loadSeq = 0;
        _apnSeq = 0;
        _lockSeq++;
        _cancelTimer();
        state = const CellularPageState();
      }
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed) {
        _lifecycleGen++;
        _loadSeq++;
        _apnSeq++;
        _lockSeq++;
        _cancelTimer();
        state = state.copyWith(
          loading: false,
          clearDataUp: true,
          bandLock: const BandLockState(),
          voStatusKnown: false,
          jobStatusKnown: false,
        );
      } else if (prev == false &&
          resumed &&
          ref.read(connectionProvider).isAuthenticated) {
        unawaited(refreshAll());
      }
    });
    return const CellularPageState();
  }

  @override
  Future<void> refreshAll() async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final seq = ++_loadSeq;
    final lockSeq = ++_lockSeq;
    state = state.copyWith(loading: true, clearError: true);
    final ctrl = ref.read(connectionProvider.notifier);
    try {
      await Future.wait([
        ref.read(deviceOpsProvider.notifier).refreshAll(),
        () async {
          final results = await Future.wait([
            ctrl.executeSafeRead(
              rpcMethod: 'data.get',
              expectedDeviceId: conn.activeDeviceId,
              expectedEpoch: conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 12),
            ),
            ctrl.executeSafeRead(
              rpcMethod: 'lock.get',
              expectedDeviceId: conn.activeDeviceId,
              expectedEpoch: conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 12),
            ),
            ctrl.executeSafeRead(
              rpcMethod: 'vowifi.status',
              expectedDeviceId: conn.activeDeviceId,
              expectedEpoch: conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 10),
            ),
            ctrl.executeSafeRead(
              rpcMethod: 'job.status',
              expectedDeviceId: conn.activeDeviceId,
              expectedEpoch: conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 10),
            ),
            ctrl.executeSafeRead(
              rpcMethod: 'euicc.download_status',
              expectedDeviceId: conn.activeDeviceId,
              expectedEpoch: conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 10),
            ),
            ctrl.executeSafeRead(
              rpcMethod: 'euicc.op_status',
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
          final dataEnv = results[0];
          final lockEnv = results[1];
          final voEnv = results[2];
          final jobEnv = results[3];
          final dlEnv = results[4];
          final opEnv = results[5];

          bool? dataUp;
          var iface = state.iface;
          var ipv4 = state.ipv4;
          var pubIpv4 = state.publicIpv4;
          var ipv6 = state.ipv6;
          if (dataEnv != null && dataEnv.ok) {
            final stText = _cStr(dataEnv.data['state']).toLowerCase();
            if (stText == 'up') dataUp = true;
            if (stText == 'down') dataUp = false;
            iface = _cStr(dataEnv.data['iface']);
            final rawAddr = _cStr(dataEnv.data['address']);
            ipv4 = _cStr(dataEnv.data['ipv4']).isNotEmpty
                ? _cStr(dataEnv.data['ipv4'])
                : (rawAddr.contains('/') ? rawAddr.split('/').first : rawAddr);
            pubIpv4 = _cStr(dataEnv.data['public_ipv4']);
            ipv6 = _cStr(dataEnv.data['ipv6']);
          }

          final voRes = (voEnv != null && voEnv.ok)
              ? parseVoWifiMutualExclusion(voEnv.data)
              : (known: false, busy: false);
          final jobRes = parseBackgroundJobsMutualExclusion(
            dlOk: dlEnv != null && dlEnv.ok,
            dlData: dlEnv?.data ?? const {},
            opOk: opEnv != null && opEnv.ok,
            opData: opEnv?.data ?? const {},
            sysJobOk: jobEnv != null && jobEnv.ok,
            sysJobData: jobEnv?.data ?? const {},
          );

          final canApplyLock = lockSeq == _lockSeq;
          final parsedLock = canApplyLock ? _parseBandLock(lockEnv) : null;
          state = state.copyWith(
            dataUp: dataUp,
            clearDataUp: dataUp == null,
            iface: iface,
            ipv4: ipv4,
            publicIpv4: pubIpv4,
            ipv6: ipv6,
            voStatusKnown: voRes.known,
            voBusy: voRes.busy,
            jobStatusKnown: jobRes.known,
            euJobRunning: jobRes.busy,
            bandLock: canApplyLock ? (parsedLock ?? const BandLockState()) : state.bandLock,
            bandLockVersion: (canApplyLock && parsedLock != null)
                ? state.bandLockVersion + 1
                : state.bandLockVersion,
          );
        }(),
      ]);
      if (!_isValid(sGen) || lifeGen != _lifecycleGen || seq != _loadSeq) return;
      await loadApnForSlot(state.selectedApnSlot);
    } finally {
      if (_isValid(sGen) && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  Future<void> loadApnForSlot(int slot) async {
    if (slot != 1 && slot != 2) return;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final seq = ++_apnSeq;
    state = state.copyWith(
      selectedApnSlot: slot,
      apn: ApnSlotConfig(slot: slot, loaded: false),
    );
    final env = await ref.read(connectionProvider.notifier).executeSafeRead(
          rpcMethod: 'data.get',
          params: {'slot': slot},
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 12),
        );
    if (!_isValid(sGen) ||
        lifeGen != _lifecycleGen ||
        seq != _apnSeq ||
        state.selectedApnSlot != slot) {
      return;
    }
    if (env == null || !env.ok) {
      state = state.copyWith(error: env?.errorMessage ?? '读取 SIM $slot APN 配置失败');
      return;
    }
    final echoedSlot = _cExactSlot(env.data['slot']);
    if (echoedSlot != slot) {
      state = state.copyWith(error: 'APN 响应缺少卡槽字段或与目标 SIM $slot 不匹配，已禁止保存');
      return;
    }
    final pdpRaw = _cStr(env.data['pdp']).toUpperCase();
    final pdp = kApnPdpOptions.contains(pdpRaw) ? pdpRaw : null;
    final rawAuth = env.data['auth'];
    String? auth;
    if (env.data.containsKey('auth') && rawAuth is String) {
      final norm = rawAuth.trim().toLowerCase();
      final mapped = norm.isEmpty ? 'none' : norm;
      if (kApnAuthOptions.contains(mapped)) auth = mapped;
    }
    bool? roam;
    final rawRoam = env.data['roaming'];
    if (rawRoam is Map) {
      final slots = rawRoam['slots'];
      if (slots is List && slots.length >= slot) {
        roam = _cBoolOrNull(slots[slot - 1]);
      } else {
        roam = _cBoolOrNull(rawRoam['allowed']);
      }
    } else {
      roam = _cBoolOrNull(rawRoam);
    }
    final complete = pdp != null && auth != null && roam != null;
    state = state.copyWith(
      apn: ApnSlotConfig(
        slot: slot,
        loaded: complete,
        apn: _cStr(env.data['apn']),
        pdp: pdp,
        auth: auth,
        user: _cStr(env.data['user']),
        passwordSet: _cBoolOrNull(env.data['password_set']) == true,
        roaming: roam,
      ),
      apnVersion: complete ? state.apnVersion + 1 : state.apnVersion,
      error: complete
          ? null
          : 'SIM $slot 的 PDP/鉴权或漫游状态缺失，已禁止保存以免误改配置',
      clearError: complete,
    );
  }

  Future<({bool ok, String message})> toggleMobileData(bool enable) async {
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    return _runTracked(
      'data.power',
      {'state': enable ? 'on' : 'off'},
      'data:power:${enable ? 'on' : 'off'}',
      fallbackOk: enable ? '已提交开启移动数据' : '已提交关闭移动数据',
      onConfirmed: () => _scheduleRefresh(const Duration(milliseconds: 2500), sGen, lifeGen),
    );
  }

  Future<({bool ok, String message})> saveApn({
    required int slot,
    required String apn,
    required String pdp,
    required String auth,
    required String user,
    required String password,
    required bool roaming,
  }) async {
    if (!state.apn.isComplete || state.apn.slot != slot) {
      return (ok: false, message: 'SIM $slot APN 配置未完整加载，已禁止保存');
    }
    if (!kApnPdpOptions.contains(pdp) || !kApnAuthOptions.contains(auth)) {
      return (ok: false, message: 'PDP 或鉴权参数无效');
    }
    final req = <String, dynamic>{
      'slot': slot,
      'apn': apn.trim(),
      'pdp': pdp,
      'auth': auth,
      'user': user.trim(),
      'roaming': roaming,
      if (password.isNotEmpty) 'password': password,
    };
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    return _runTracked(
      'data.set',
      req,
      // Never leak APN password into PendingWriteStore targetScope.
      'data:apn:SIM$slot',
      simSlot: slot,
      checkStandby: slot == 2,
      fallbackOk: 'SIM $slot APN 已保存',
      onConfirmed: () => _scheduleRefresh(const Duration(milliseconds: 2000), sGen, lifeGen),
    );
  }
}
