import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import '../overview/overview_controller.dart';
import 'traffic_models.dart';

export 'traffic_models.dart';

final NotifierProvider<TrafficLedgerController, TrafficLedgerState>
    trafficLedgerProvider =
    NotifierProvider<TrafficLedgerController, TrafficLedgerState>(
  TrafficLedgerController.new,
);

class TrafficLedgerController extends Notifier<TrafficLedgerState> {
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  bool _disposed = false;

  bool _isValid(int sGen) => !_disposed && sGen == _sessionGen;

  @override
  TrafficLedgerState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _sessionGen++;
        _lifecycleGen++;
        _loadSeq = 0;
        state = const TrafficLedgerState();
      }
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed) {
        _lifecycleGen++;
        _loadSeq++;
        state = state.copyWith(loading: false, bindingVerified: false);
      } else if (prev == false &&
          resumed &&
          ref.read(connectionProvider).isAuthenticated) {
        unawaited(refreshAll());
      }
    });
    return const TrafficLedgerState();
  }

  Future<void> refreshAll() async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final seq = ++_loadSeq;
    state = state.copyWith(loading: true, clearError: true);
    final ctrl = ref.read(connectionProvider.notifier);
    try {
      final results = await Future.wait([
        ctrl.executeSafeRead(
          rpcMethod: 'traffic.get',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 15),
        ),
        ctrl.executeSafeRead(
          rpcMethod: 'sim.overview',
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 15),
        ),
      ]);
      if (!_isValid(sGen) ||
          lifeGen != _lifecycleGen ||
          seq != _loadSeq ||
          !ref.read(appLifecycleProvider)) {
        return;
      }

      final trEnv = results[0];
      final ovEnv = results[1];
      final trOk = trEnv != null && trEnv.ok && trEnv.data['traffic'] is Map;
      final ovOk = ovEnv != null && ovEnv.ok && ovEnv.data['slots'] is List;
      final traffic = trOk
          ? Map<String, dynamic>.from(trEnv.data['traffic'] as Map)
          : const <String, dynamic>{};

      bool? standbyProtected;
      if (ovOk && ovEnv.data['sim2_standby'] is Map) {
        final sb = ovEnv.data['sim2_standby'] as Map;
        if (sb['active'] is bool) {
          standbyProtected = sb['active'] as bool;
        } else if (sb['active'] == 1 || sb['active'] == '1') {
          standbyProtected = true;
        } else if (sb['active'] == 0 || sb['active'] == '0') {
          standbyProtected = false;
        }
      }

      Map<String, dynamic>? activeSlotObj;
      if (ovOk) {
        final activeSlotNum = tInt(ovEnv.data['active_slot'], 0);
        for (final raw in ovEnv.data['slots'] as List) {
          if (raw is Map &&
              raw['active'] == true &&
              tInt(raw['slot'], -1) == activeSlotNum) {
            activeSlotObj = Map<String, dynamic>.from(raw);
            break;
          }
        }
      }

      final iccid = activeSlotObj != null ? tStr(activeSlotObj['iccid']) : '';
      final iface = activeSlotObj != null ? tStr(activeSlotObj['iface']) : '';
      final trafficDev = tStr(traffic['device']);
      final bindingVerified = activeSlotObj != null &&
          iccid.isNotEmpty &&
          iface.isNotEmpty &&
          trOk &&
          trafficDev == iface;

      final daysRaw = traffic['days'];
      final days = daysRaw is List
          ? List<TrafficDayEntry>.unmodifiable(
              daysRaw
                  .whereType<Map>()
                  .map((e) => TrafficDayEntry.fromJson(Map<String, dynamic>.from(e))),
            )
          : const <TrafficDayEntry>[];

      TrafficCardBinding? binding;
      if (activeSlotObj != null) {
        final profile = activeSlotObj['profile'] is Map
            ? Map<String, dynamic>.from(activeSlotObj['profile'] as Map)
            : const <String, dynamic>{};
        final rawPend = profile['traffic_pending'];
        final pending = rawPend is List
            ? List<String>.unmodifiable(
                rawPend
                    .map((e) => tStr(e).toUpperCase())
                    .where((e) => e.isNotEmpty),
              )
            : const <String>[];
        final archivePending = profile['traffic_archive_pending'] == true;
        final capMap = traffic['cap'] is Map
            ? Map<String, dynamic>.from(traffic['cap'] as Map)
            : const <String, dynamic>{};
        final dailyMap = traffic['daily'] is Map
            ? Map<String, dynamic>.from(traffic['daily'] as Map)
            : const <String, dynamic>{};
        final cycleMap = traffic['cycle'] is Map
            ? Map<String, dynamic>.from(traffic['cycle'] as Map)
            : const <String, dynamic>{};
        final todayMap = traffic['today'] is Map
            ? Map<String, dynamic>.from(traffic['today'] as Map)
            : const <String, dynamic>{};
        final capBytes = tInt(capMap['bytes']);
        final dailyCapBytes = tInt(dailyMap['bytes']);
        final cycleBytes = tInt(
          cycleMap['used'],
          tInt(cycleMap['counted'], tInt(cycleMap['rx']) + tInt(cycleMap['tx'])),
        );
        final todayBytes = tInt(
          todayMap['used'],
          tInt(todayMap['rx']) + tInt(todayMap['tx']),
        );
        var resetDay = tInt(traffic['reset_day'], tInt(profile['reset_day'], 1)).clamp(1, 31);
        var capGb = capBytes > 0 ? tRound2(capBytes / kGibBytes) : tDouble(profile['cap_gb'], 0);
        var dailyGb = dailyCapBytes > 0
            ? tRound2(dailyCapBytes / kGibBytes)
            : tDouble(profile['daily_gb'], 0);
        var warnPct = tInt(capMap['warn'], tInt(profile['warn_pct'], 80)).clamp(1, 100);
        final profAct = tStr(profile['over_limit_action']);
        var overAct = (capMap['cut'] == true ||
                capMap['cut'] == 1 ||
                dailyMap['cut'] == true ||
                dailyMap['cut'] == 1)
            ? 'cut_data'
            : (profAct == 'switch_sim' ? 'switch_sim' : 'none');

        if (pending.contains('RESET_DAY')) {
          resetDay = tInt(profile['reset_day'], resetDay).clamp(1, 31);
        }
        if (pending.contains('CAP')) capGb = tDouble(profile['cap_gb'], capGb);
        if (pending.contains('DAILY')) {
          dailyGb = tDouble(profile['daily_gb'], dailyGb);
        }
        if (pending.contains('WARN')) {
          warnPct = tInt(profile['warn_pct'], warnPct).clamp(1, 100);
        }
        if (pending.contains('CUT') || pending.contains('DAILY_CUT')) {
          overAct = (profAct == 'cut_data' || profAct == 'switch_sim') ? profAct : 'none';
        }
        binding = TrafficCardBinding(
          slot: tInt(activeSlotObj['slot'], 1),
          iccid: iccid,
          iccidMasked: tStr(activeSlotObj['iccid_masked']),
          iface: iface,
          nickname: tStr(profile['nickname']),
          phone: tStr(profile['phone']),
          carrier: tStr(activeSlotObj['carrier']),
          resetDay: resetDay,
          capGb: capGb,
          dailyGb: dailyGb,
          warnPct: warnPct,
          overLimitAction: overAct,
          trafficPending: pending,
          trafficArchivePending: archivePending,
          todayBytes: todayBytes,
          cycleBytes: cycleBytes,
          capBytes: capBytes,
          dailyCapBytes: dailyCapBytes,
          daysLeft: tInt(cycleMap['days_left'], tInt(traffic['days_left'], 0)),
        );
      }

      final err = !trOk
          ? (trEnv?.errorMessage ?? '读取流量账本失败')
          : (!ovOk
              ? (ovEnv?.errorMessage ?? '读取卡槽状态失败')
              : (!bindingVerified
                  ? '当前流量网卡（${trafficDev.isEmpty ? '未知' : trafficDev}）与活动 SIM 账本无法确认匹配，已禁用保存'
                  : null));
      state = state.copyWith(
        loading: false,
        bindingVerified: bindingVerified,
        card: binding,
        clearCard: binding == null,
        days: days,
        sim2StandbyProtected: standbyProtected,
        clearStandby: standbyProtected == null,
        dataVersion: state.dataVersion + 1,
        error: err,
        clearError: err == null,
      );
    } finally {
      if (_isValid(sGen) && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  /// Submits ONLY modified fields (or pending-only fields when `retryPendingOnly`).
  Future<({bool ok, String message})> saveQuota({
    int? resetDay,
    double? capGb,
    double? dailyGb,
    int? warnPct,
    String? overLimitAction,
    bool retryPendingOnly = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.busy) return (ok: false, message: '正在保存流量策略，请稍候');
    final card = state.card;
    if (!state.bindingVerified || card == null || card.iccid.isEmpty) {
      return (ok: false, message: '当前卡片或账本归属未确认，请先刷新核实');
    }
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许保存配额');
    }

    final req = <String, dynamic>{
      'slot': card.slot,
      'iccid': card.iccid,
      'require_active': true,
    };
    if (retryPendingOnly) {
      final p = card.retryablePending;
      if (p.contains('RESET_DAY')) req['reset_day'] = card.resetDay;
      if (p.contains('CAP')) req['cap_gb'] = card.capGb;
      if (p.contains('DAILY')) req['daily_gb'] = card.dailyGb;
      if (p.contains('WARN')) req['warn_pct'] = card.warnPct;
      if (p.contains('CUT') || p.contains('DAILY_CUT')) {
        req['over_limit_action'] = card.overLimitAction;
      }
      if (req.length == 3) {
        if (card.trafficArchivePending || card.unsupportedPending.isNotEmpty) {
          final items = [
            ...card.unsupportedPending,
            if (card.trafficArchivePending) '历史归档',
          ].join('、');
          return (
            ok: false,
            message: '仅存在归档或非表单待同步项（$items），请刷新并在确认配额后重新保存或前往 Web 控制台核对，App 不擅自补写无关字段',
          );
        }
        return (ok: false, message: '当前没有待同步的流量策略字段');
      }
    } else {
      if (resetDay != null) req['reset_day'] = resetDay;
      if (capGb != null) req['cap_gb'] = tRound2(capGb);
      if (dailyGb != null) req['daily_gb'] = tRound2(dailyGb);
      if (warnPct != null) req['warn_pct'] = warnPct;
      if (overLimitAction != null) req['over_limit_action'] = overLimitAction;
      if (req.length == 3) {
        return (ok: false, message: '未检测到修改字段');
      }
    }

    if (req.containsKey('reset_day')) {
      final v = req['reset_day'] as int;
      if (v < 1 || v > 31) return (ok: false, message: '重置日需在 1~31 之间');
    }
    for (final k in ['cap_gb', 'daily_gb']) {
      if (req.containsKey(k)) {
        final v = (req[k] as num).toDouble();
        if (!v.isFinite || v < 0 || v > 9000000) {
          return (ok: false, message: '流量限额数值需在 0~9000000 GB 之间');
        }
      }
    }
    if (req.containsKey('warn_pct')) {
      final v = req['warn_pct'] as int;
      if (v < 1 || v > 100) return (ok: false, message: '预警比例需在 1~100% 之间');
    }
    if (req.containsKey('over_limit_action')) {
      final a = req['over_limit_action'].toString();
      if (a != 'none' && a != 'cut_data' && a != 'switch_sim') {
        return (ok: false, message: '无效的超额策略');
      }
      if (a == 'switch_sim' && state.sim2StandbyProtected != false) {
        return (ok: false, message: '双待保护期间或状态未确认时不可启用超额自动切卡');
      }
    }

    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(
      busy: true,
      clearError: true,
      clearNotice: true,
      clearPartialNotice: true,
    );
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'sim.card_save',
            params: req,
            targetScope: 'traffic:quota:SIM${card.slot}',
            simSlot: card.slot,
            iccidMasked: card.iccidMasked,
            expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
            expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 180),
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止配额保存';
              }
              if (req['over_limit_action'] == 'switch_sim' &&
                  state.sim2StandbyProtected != false) {
                return '双待保护状态已变化，已中止启用自动切卡';
              }
              return null;
            },
          );
      if (!_isValid(sGen) || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final outcome = classifyWriteOutcome(
        env,
        action: 'sim.card_save',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      if (outcome.kind == WriteOutcomeKind.partial) {
        final hasProfile = env.data['profile'] is Map;
        final prof = hasProfile
            ? Map<String, dynamic>.from(env.data['profile'] as Map)
            : const <String, dynamic>{};
        final merged = applyPartialTrafficProfile(
          card: card,
          hasProfile: hasProfile,
          profile: prof,
          data: env.data,
          archiveFlagFromOutcome: outcome.trafficArchivePending,
          pendingFieldsFromOutcome: outcome.pendingFields,
        );
        final partialMsg = !hasProfile
            ? '${outcome.detailSummary}（未返回完整档案，请先刷新确认目标值后再重试）'
            : (merged.targetsValid
                ? outcome.detailSummary
                : '${outcome.detailSummary}（待同步目标值缺失或异常，已禁用直接重试，请先刷新核实）');
        state = state.copyWith(
          bindingVerified: merged.targetsValid ? state.bindingVerified : false,
          card: merged.card,
          dataVersion: hasProfile ? state.dataVersion + 1 : state.dataVersion,
          partialNotice: partialMsg,
        );
        return (ok: false, message: partialMsg);
      }
      if (outcome.kind == WriteOutcomeKind.acceptedPending) {
        const msg = '配额策略已受理，设备正在后台同步，请稍后刷新核对';
        state = state.copyWith(notice: msg, clearPartialNotice: true);
        return (ok: true, message: msg);
      }
      if (outcome.kind == WriteOutcomeKind.succeeded) {
        final msg = tStr(env.data['msg']).isNotEmpty
            ? tStr(env.data['msg'])
            : '当前 SIM 卡配额策略已保存';
        state = state.copyWith(notice: msg, clearPartialNotice: true);
        unawaited(refreshAll());
        unawaited(ref.read(overviewProvider.notifier).refreshOverview(force: true));
        return (ok: true, message: msg);
      }
      if (outcome.kind == WriteOutcomeKind.unknown) {
        const msg = '配额提交结果未知，请勿重复覆盖；请先刷新或在配置中心只读核对';
        state = state.copyWith(error: msg);
        return (ok: false, message: msg);
      }
      final err = env.errorMessage ?? tStr(env.data['error']);
      final msg = err.isNotEmpty ? err : '保存配额策略失败';
      state = state.copyWith(error: msg);
      return (ok: false, message: msg);
    } finally {
      if (_isValid(sGen)) {
        state = state.copyWith(busy: false);
      }
    }
  }
}
