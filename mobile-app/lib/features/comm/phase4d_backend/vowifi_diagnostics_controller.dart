import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/vowifi_models.dart';
import '../../../core/network/api_client.dart';
import '../../../core/state/connection_controller.dart';
import '../phase4d_models.dart';
import '../vowifi_controller.dart';

final NotifierProvider<VoWifiDiagnosticsController, VoWifiDiagnosticsState>
    vowifiDiagnosticsProvider =
    NotifierProvider<VoWifiDiagnosticsController, VoWifiDiagnosticsState>(
  VoWifiDiagnosticsController.new,
);

class VoWifiDiagnosticsController extends Notifier<VoWifiDiagnosticsState> {
  int _generation = 0;
  int _readSeq = 0;
  Timer? _timer;
  static const _stale = (ok: false, message: '设备会话已变化，请重新登录');

  void _invalidate() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  @override
  VoWifiDiagnosticsState build() {
    ref.listen(
        connectionProvider.select((s) => (
              s.activeDeviceId,
              s.sessionEpoch,
              s.authStatus,
              s.isAuthenticated
            )), (_, __) {
      _invalidate();
      state = const VoWifiDiagnosticsState();
    });
    ref.onDispose(_invalidate);
    return const VoWifiDiagnosticsState();
  }

  Future<VoWifiProbeSnapshot?> _status(String id, int epoch) async {
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'vowifi.probe_status',
            expectedDeviceId: id,
            expectedEpoch: epoch,
          );
      final probe = env?.data['probe'];
      if (env?.ok == true && probe is Map) {
        return VoWifiProbeSnapshot.fromJson(Map<String, dynamic>.from(probe));
      }
    } catch (_) {}
    return null;
  }

  Future<void> loadProbeStatus({bool silent = false}) async {
    final session = ref.read(connectionProvider);
    final id = session.activeDeviceId;
    if (!session.isAuthenticated || id == null || state.probeSubmitting) return;
    // The correlated poll owns status until it finishes or becomes ambiguous.
    if (_timer != null) return;
    final gen = _generation;
    final seq = ++_readSeq;
    state = state.copyWith(probeLoading: !silent, clearProbeError: true);
    final snap = await _status(id, session.sessionEpoch);
    if (gen != _generation || seq != _readSeq) return;
    state = state.copyWith(
      probeLoading: false,
      probeSnapshot: snap,
      probeError: snap == null ? '读取探活状态失败' : null,
    );
  }

  Future<({bool ok, String message})> runSimCheck({int? slot}) async {
    if (state.simChecking) return (ok: false, message: '正在检查 SIM 卡');
    if (slot != null && slot != 1 && slot != 2) {
      return (ok: false, message: '请选择有效卡槽');
    }
    final session = ref.read(connectionProvider);
    if (!session.isAuthenticated || session.activeDeviceId == null) {
      return _stale;
    }
    final gen = _generation;
    state = state.copyWith(
        simChecking: true,
        clearSimCheckError: true,
        clearSimCheck: true,
        clearLastMessage: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeSingleShotRead(
                rpcMethod: 'vowifi.sim_check',
                params: slot == null ? const {} : {'slot': slot},
                expectedDeviceId: session.activeDeviceId,
                expectedEpoch: session.sessionEpoch,
                receiveTimeout: const Duration(seconds: 35),
              );
      if (gen != _generation) {
        return _stale;
      }
      if (env != null && env.ok) {
        final result = VoWifiSimCheckResult.fromJson(env.data);
        state = state.copyWith(
            simChecking: false, simCheck: result, lastMessage: 'SIM 卡检查完成');
        return (ok: true, message: 'SIM 卡检查完成');
      }
    } catch (_) {}
    if (gen != _generation) {
      return _stale;
    }
    const error = 'SIM 卡检查失败，请核对卡槽及设备状态';
    state = state.copyWith(simChecking: false, simCheckError: error);
    return (ok: false, message: error);
  }

  Future<({bool ok, String message})> startProbe({
    String? host,
    String? preset,
    List<String>? modes,
    List<int>? ports,
    String? ipFamily,
    int? dhGroup,
    double? timeoutSec,
  }) async {
    if (state.probeSubmitting ||
        state.probeSnapshot?.running == true ||
        _timer != null) {
      return (ok: false, message: '探活任务正在进行中');
    }
    final session = ref.read(connectionProvider);
    final id = session.activeDeviceId;
    final epoch = session.sessionEpoch;
    if (!session.isAuthenticated || id == null) {
      return _stale;
    }
    final cleanHost = host?.trim() ?? '';
    final family = ipFamily?.trim() ?? '';
    const validModes = {'default', 'direct', 'socks5', 'auto'};
    if (!RegExp(r'^[A-Za-z0-9.\-:\[\]]{0,253}$').hasMatch(cleanHost) ||
        (modes != null &&
            (!modes.every(validModes.contains) ||
                modes.toSet().length != modes.length)) ||
        (ports != null &&
            (ports.isEmpty ||
                ports.length > 4 ||
                ports.toSet().length != ports.length ||
                ports.any((p) => p < 1 || p > 65535))) ||
        (dhGroup != null &&
            !const {2, 5, 14, 15, 16, 19, 20, 21}.contains(dhGroup)) ||
        (family.isNotEmpty && family != 'ipv4' && family != 'ipv6') ||
        (timeoutSec != null && !(timeoutSec > 0 && timeoutSec <= 30))) {
      return (ok: false, message: '请检查探活主机、路由、端口、协议族、DH 组和超时');
    }
    final req = <String, dynamic>{
      if (cleanHost.isNotEmpty) 'host': cleanHost,
      if (preset != null && preset.trim().isNotEmpty) 'preset': preset.trim(),
      if (modes != null && modes.isNotEmpty) 'modes': List.of(modes),
      if (ports != null) 'ports': List.of(ports),
      if (family.isNotEmpty) 'ip_family': family,
      if (dhGroup != null) 'dh_group': dhGroup,
      if (timeoutSec != null) 'timeout': timeoutSec,
    };
    final gen = _generation;
    _readSeq++;
    state = state.copyWith(
        probeSubmitting: true,
        probeLoading: false,
        clearProbeError: true,
        clearLastMessage: true);
    final before = await _status(id, epoch);
    if (gen != _generation) {
      return _stale;
    }
    if (before == null || before.running) {
      final msg = before == null ? '无法核对设备状态，未启动探活' : '设备上已有探活任务';
      state = state.copyWith(
          probeSubmitting: false, probeSnapshot: before, probeError: msg);
      return (ok: false, message: msg);
    }

    final random = Random.secure();
    final trackingId =
        'u30probe_${List.generate(12, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    ApiResponseEnvelope? env;
    try {
      env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'vowifi.probe',
            params: req,
            targetScope: 'VoWiFi ePDG 探活',
            trackingId: trackingId,
            expectedDeviceId: id,
            expectedEpoch: epoch,
            keepPendingUntilReadback: true,
            receiveTimeout: const Duration(seconds: 20),
          );
    } catch (_) {}
    if (gen != _generation) {
      return _stale;
    }
    if (env != null &&
        (env.preDispatchRejected ||
            (!env.ok &&
                ConnectionController.isDefinitiveWriteResponse(env,
                    expectedTrackingId: trackingId,
                    treatAsyncAcceptAsPending: true)))) {
      const msg = '未能启动探活，请核对设备状态及参数';
      state = state.copyWith(
          probeSubmitting: false, probeSnapshot: before, probeError: msg);
      return (ok: false, message: msg);
    }
    final probe = env?.data['probe'];
    final started = probe is Map && probe['started_at'] is String
        ? (probe['started_at'] as String).trim()
        : '';
    if (env == null ||
        !env.ok ||
        env.partial ||
        env.data['started'] != true ||
        started.isEmpty ||
        started == before.startedAt) {
      const msg = '提交结果缺少可核对的新启动时间，无法确认本次探活，请勿重复提交';
      await _ambiguous(gen, id, trackingId, msg, before);
      if (gen == _generation) await loadProbeStatus(silent: true);
      return (ok: false, message: msg);
    }
    final expectedHost =
        env.data['host']?.toString().trim().toLowerCase() ?? '';
    _schedule(gen, id, epoch, trackingId, started, expectedHost, 1);
    state = state.copyWith(
      probeSubmitting: false,
      probeCorrelationAmbiguous: false,
      clearProbeAmbiguousMessage: true,
      lastMessage: '探活已启动',
      probeSnapshot: VoWifiProbeSnapshot(running: true, startedAt: started),
    );
    return (ok: true, message: '探活已启动');
  }

  Future<void> _ambiguous(int gen, String id, String trackingId, String message,
      VoWifiProbeSnapshot? latest) async {
    _timer?.cancel();
    try {
      await ref
          .read(connectionProvider.notifier)
          .markPendingWriteUnknownByTrackingId(
            id,
            trackingId,
            detailSummary: message,
          );
    } catch (_) {}
    if (gen != _generation) return;
    _timer = null;
    state = state.copyWith(
        probeSubmitting: false,
        probeSnapshot: latest,
        probeCorrelationAmbiguous: true,
        probeAmbiguousMessage: message,
        clearLastMessage: true);
  }

  void _schedule(int gen, String id, int epoch, String trackingId,
      String started, String host, int attempt) {
    _timer =
        Timer(Duration(milliseconds: attempt == 1 ? 1500 : 2000), () async {
      final snap = await _status(id, epoch);
      if (gen != _generation) return;
      if (snap != null) {
        _readSeq++;
        state = state.copyWith(
            probeSnapshot: snap, probeLoading: false, clearProbeError: true);
        final actual = snap.result?.host.toLowerCase() ?? '';
        if (snap.startedAt != started ||
            (!snap.running &&
                host.isNotEmpty &&
                actual.isNotEmpty &&
                host != actual)) {
          await _ambiguous(gen, id, trackingId,
              '探活启动时间或主机不符，可能已被其他终端替换。仅显示设备最新结果，请手动核对', snap);
          return;
        }
        if (!snap.running &&
            (snap.result != null ||
                snap.error.isNotEmpty ||
                snap.finishedAt.isNotEmpty)) {
          var resolved = false;
          try {
            resolved = await ref
                .read(connectionProvider.notifier)
                .resolvePendingWritesByTrackingId(id, trackingId);
          } catch (_) {}
          if (gen != _generation) return;
          _timer = null;
          state = state.copyWith(
            probeError: !resolved
                ? '探活已结束，待确认记录未能更新'
                : snap.error.isNotEmpty
                    ? '设备报告探活失败'
                    : null,
            lastMessage: '探活已结束',
          );
          return;
        }
      }
      if (attempt >= 24) {
        await _ambiguous(gen, id, trackingId, '已停止轮询，仍无法确认本次探活结果，请手动核对', snap);
        return;
      }
      _schedule(gen, id, epoch, trackingId, started, host, attempt + 1);
    });
  }

  Future<({bool ok, String message})> runEntitlement({
    required String lineId,
  }) async {
    if (state.entitlementRunning) return (ok: false, message: '正在检查运营商资格');
    final session = ref.read(connectionProvider);
    if (!session.isAuthenticated || session.activeDeviceId == null) {
      return _stale;
    }
    final line = lineId.trim();
    if (line.isEmpty
        ? ref.read(vowifiProvider).bundle?.isMultiMode == true
        : !isValidVoLineId(line)) {
      return (ok: false, message: '请选择有效线路');
    }
    final gen = _generation;
    state = state.copyWith(
        entitlementRunning: true,
        clearEntitlement: true,
        clearEntitlementError: true,
        clearLastMessage: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vowifi.entitlement',
                params: line.isEmpty ? const {} : {'line_id': line},
                targetScope: 'VoWiFi 资格检查',
                expectedDeviceId: session.activeDeviceId,
                expectedEpoch: session.sessionEpoch,
                receiveTimeout: const Duration(seconds: 45),
              );
      if (gen != _generation) {
        return _stale;
      }
      if (env != null && env.ok) {
        final result = VoWifiEntitlementResult.fromJson(env.data);
        final msg = result.pending ? '正在等待运营商确认，请勿重复提交' : '资格检查完成';
        state = state.copyWith(
            entitlementRunning: false, entitlement: result, lastMessage: msg);
        return (ok: true, message: msg);
      }
    } catch (_) {}
    if (gen != _generation) {
      return _stale;
    }
    const error = '未能确认运营商资格，请核对后再操作';
    state = state.copyWith(entitlementRunning: false, entitlementError: error);
    return (ok: false, message: error);
  }

  void clearNotices() {
    state = state.copyWith(
      clearSimCheckError: true,
      clearProbeError: true,
      clearProbeAmbiguousMessage: true,
      clearEntitlementError: true,
      clearLastMessage: true,
    );
  }
}
