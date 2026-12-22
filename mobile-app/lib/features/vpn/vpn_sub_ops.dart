part of 'vpn_controller.dart';

final RegExp _vpnSubControlCharRe = RegExp(r'[\x00-\x1f\x7f]');

String? validateVpnSubscriptionInput({
  required String name,
  required String group,
  required String url,
  required int intervalHours,
  required bool isEdit,
}) {
  final cleanName = name.trim();
  final cleanGroup = group.trim();
  final cleanUrl = url.trim();
  if (cleanName.isEmpty) return '订阅名称不能为空';
  if (cleanGroup.isEmpty) return '策略组名称不能为空';
  if (cleanName.contains("'") ||
      cleanGroup.contains("'") ||
      cleanGroup.contains(',') ||
      _vpnSubControlCharRe.hasMatch(cleanName + cleanGroup + cleanUrl)) {
    return '名称或策略组含非法字符（禁止单引号、控制字符与策略组逗号）';
  }
  if (intervalHours < 0 || intervalHours > 720) {
    return '刷新间隔需为 0 至 720 小时整数';
  }
  if (!isEdit && cleanUrl.isEmpty) {
    return '新增订阅必须填写 HTTP/HTTPS 订阅地址';
  }
  if (cleanUrl.isNotEmpty) {
    final uri = Uri.tryParse(cleanUrl);
    final scheme = uri?.scheme.toLowerCase() ?? '';
    if (uri == null ||
        (scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty) {
      return '订阅地址必须为有效的 http:// 或 https:// URL';
    }
  }
  return null;
}

mixin _VpnSubOpsMixin on _VpnControllerBase {
  String? _vpnConfigBlockReason() {
    if (state.actionBusy) return '正在执行其他 VPN 操作';
    if (_hasUnresolvedVpnConfigWrite()) {
      return '存在进行中或待核实的 VPN 配置写入，请先在配置中心核对或归档';
    }
    if (!ref.read(appLifecycleProvider)) {
      return '应用不在前台，暂不允许执行 VPN 配置写入';
    }
    return null;
  }

  String _formatSubRefreshFailure(
    VpnSubRefreshReport? report,
    WriteOutcomeAssessment outcome,
  ) {
    if (report == null) return sanitizeVpnDisplayText(outcome.detailSummary);
    final failedCount = report.effectiveFailedIds.length;
    if (failedCount == 0 && report.hasMergeFailure) {
      final unch = report.unchangedIds.isNotEmpty
          ? '（无变化 ${report.unchangedIds.length} 项）'
          : '';
      return '订阅已更新 ${report.changedIds.length} 项$unch，配置合并失败，请核实当前运行配置';
    }
    if (report.hasPartialFailure) {
      final mergeSuffix = report.hasMergeFailure ? '，且配置合并失败' : '';
      return '部分订阅刷新失败（失败 $failedCount 项，更新 ${report.changedIds.length} 项，无变化 ${report.unchangedIds.length} 项$mergeSuffix）';
    }
    if (report.error.isNotEmpty) return report.error;
    return failedCount > 0 ? '订阅刷新失败（$failedCount 项）' : '订阅刷新未确认成功';
  }

  Future<({bool ok, String message, VpnSubRefreshReport? report})>
      refreshSubscriptions({
    String id = 'all',
    bool force = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) {
      const msg = '订阅 ID 不能为空（全量刷新请传 all）';
      state = state.copyWith(error: msg);
      return (ok: false, message: msg, report: null);
    }
    final blocked = _vpnConfigBlockReason();
    if (blocked != null) return (ok: false, message: blocked, report: null);
    final gen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'vpn.sub_refresh',
            params: {'id': cleanId, if (force) 'force': true},
            targetScope: cleanId == 'all'
                ? 'vpn:sub_refresh:all'
                : 'vpn:sub_refresh:$cleanId',
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: const Duration(seconds: 120),
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止订阅刷新';
              }
              if (_hasUnresolvedVpnConfigWrite()) {
                return '存在未核实的 VPN 配置写入，已中止重复刷新';
              }
              return null;
            },
          );
      if (!_isValid(gen) ||
          lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider) ||
          env == null) {
        return (ok: false, message: '会话或前后台已切换，请刷新核实结果', report: null);
      }
      final report = VpnSubRefreshReport.hasStructuredPayload(env.data)
          ? VpnSubRefreshReport.fromJson(env.data)
          : null;
      final outcome = classifyWriteOutcome(
        env,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: ConnectionController.isDefinitiveWriteResponse,
      );
      if (report != null) {
        state = state.copyWith(lastSubRefreshReport: report);
      }
      if (outcome.kind == WriteOutcomeKind.partial ||
          (report != null &&
              (report.effectiveFailedIds.isNotEmpty || report.hasMergeFailure))) {
        final msg = _formatSubRefreshFailure(report, outcome);
        state = state.copyWith(error: msg);
        unawaited(loadAll());
        return (ok: false, message: msg, report: report);
      }
      if (outcome.kind == WriteOutcomeKind.succeeded) {
        final changed = env.data['changed'] != false;
        final mergedMsg = report?.mergedMsg ??
            sanitizeVpnDisplayText(jsonString(jsonMap(env.data['merged'])['msg']));
        final warn = report?.warning ??
            sanitizeVpnDisplayText(jsonString(env.data['warning']));
        final baseMsg = changed
            ? (mergedMsg.isNotEmpty ? mergedMsg : '订阅已更新并融合')
            : '订阅内容无变化，保持当前配置';
        final fullMsg = warn.isNotEmpty ? '$baseMsg（提示：$warn）' : baseMsg;
        state = state.copyWith(notice: fullMsg);
        unawaited(loadAll());
        return (ok: true, message: fullMsg, report: report);
      }
      if (outcome.kind == WriteOutcomeKind.acceptedPending) {
        const msg = '订阅刷新请求已受理，请稍后刷新核对';
        state = state.copyWith(notice: msg);
        return (ok: true, message: msg, report: report);
      }
      final err = outcome.kind == WriteOutcomeKind.unknown
          ? '订阅刷新结果未知，请勿重复提交；请稍后刷新查看订阅状态'
          : sanitizeVpnDisplayText(env.errorMessage ?? '订阅刷新未确认成功');
      state = state.copyWith(error: err);
      unawaited(loadAll());
      return (ok: false, message: err, report: report);
    } finally {
      if (_isValid(gen) && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<({bool ok, String message})> saveSubscription({
    String? id,
    bool isEdit = false,
    required String name,
    required String group,
    required String url,
    required int intervalHours,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final blocked = _vpnConfigBlockReason();
    if (blocked != null) return (ok: false, message: blocked);
    final cleanId = id?.trim() ?? '';
    if (isEdit && cleanId.isEmpty) return (ok: false, message: '缺少目标订阅 ID');
    final validationErr = validateVpnSubscriptionInput(
      name: name,
      group: group,
      url: url,
      intervalHours: intervalHours,
      isEdit: isEdit,
    );
    if (validationErr != null) {
      state = state.copyWith(error: validationErr);
      return (ok: false, message: validationErr);
    }
    final cleanUrl = url.trim();
    final params = <String, dynamic>{
      if (cleanId.isNotEmpty) 'id': cleanId,
      if (isEdit) 'edit': true,
      'name': name.trim(),
      'group': group.trim(),
      if (cleanUrl.isNotEmpty) 'url': cleanUrl,
      'interval': intervalHours,
    };
    return _runSimpleVpnConfigWrite(
      method: 'vpn.sub_add',
      params: params,
      scope: isEdit ? 'vpn:sub_edit:$cleanId' : 'vpn:sub_add',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      timeout: const Duration(seconds: 120),
      fallbackOk: isEdit ? '订阅已更新并融合' : '订阅已添加并融合',
      unknownMsg: '保存订阅结果未知，请勿重复提交；请刷新订阅列表核实',
      failMsg: '保存订阅失败',
    );
  }

  Future<({bool ok, String message})> removeSubscription(
    String id, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return (ok: false, message: '无效的订阅 ID');
    if (state.subscriptions.length < 2) {
      const msg = '为避免代理中断，不能删除最后一个订阅，请先添加替代订阅';
      state = state.copyWith(error: msg);
      return (ok: false, message: msg);
    }
    final blocked = _vpnConfigBlockReason();
    if (blocked != null) return (ok: false, message: blocked);
    return _runSimpleVpnConfigWrite(
      method: 'vpn.sub_remove',
      params: {'id': cleanId},
      scope: 'vpn:sub_remove:$cleanId',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      timeout: const Duration(seconds: 60),
      fallbackOk: '已删除订阅并重新融合配置',
      unknownMsg: '删除订阅结果未知，请先刷新订阅列表确认后再操作',
      failMsg: '删除订阅失败',
    );
  }

  Future<({bool ok, String message})> mergeVpnConfig({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final blocked = _vpnConfigBlockReason();
    if (blocked != null) return (ok: false, message: blocked);
    return _runSimpleVpnConfigWrite(
      method: 'vpn.merge',
      params: const {},
      scope: 'vpn:merge',
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      timeout: const Duration(seconds: 90),
      fallbackOk: '已重新合并融合配置',
      unknownMsg: '配置合并结果未知，请勿重复点击；请刷新 VPN 状态核实',
      failMsg: '重新合并配置失败',
      useServerMsg: true,
    );
  }

  Future<({bool ok, String message})> _runSimpleVpnConfigWrite({
    required String method,
    required Map<String, dynamic> params,
    required String scope,
    required Duration timeout,
    required String fallbackOk,
    required String unknownMsg,
    required String failMsg,
    bool useServerMsg = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final gen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: method,
            params: params,
            targetScope: scope,
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: timeout,
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止操作';
              }
              if (_hasUnresolvedVpnConfigWrite()) {
                return '存在未核实的 VPN 配置写入，已中止操作';
              }
              return null;
            },
          );
      if (!_isValid(gen) ||
          lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider) ||
          env == null) {
        return (ok: false, message: '会话或前后台已切换，请刷新核实结果');
      }
      final outcome = classifyWriteOutcome(
        env,
        action: method,
        isDefinitiveCheck: ConnectionController.isDefinitiveWriteResponse,
      );
      if (outcome.kind == WriteOutcomeKind.succeeded) {
        final srvMsg = useServerMsg
            ? sanitizeVpnDisplayText(jsonString(env.data['msg']))
            : '';
        final msg = srvMsg.isNotEmpty ? srvMsg : fallbackOk;
        state = state.copyWith(notice: msg);
        unawaited(loadAll());
        return (ok: true, message: msg);
      }
      if (outcome.kind == WriteOutcomeKind.unknown) {
        state = state.copyWith(error: unknownMsg);
        return (ok: false, message: unknownMsg);
      }
      final err = sanitizeVpnDisplayText(
        env.errorMessage ?? jsonString(env.data['error'], fallback: failMsg),
      );
      final msg = err.isNotEmpty ? err : failMsg;
      state = state.copyWith(error: msg);
      unawaited(loadAll());
      return (ok: false, message: msg);
    } finally {
      if (_isValid(gen) && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  /// Pure read-only Tailscale diagnostics (NEVER calls `vpn.merge`).
  Future<void> loadTailscaleDiagnostics() async {
    if (state.loadingDiagnostics) return;
    final gen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(loadingDiagnostics: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'tailscale.status',
            params: const {},
            receiveTimeout: const Duration(seconds: 10),
          );
      if (!_isValid(gen) ||
          lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider)) {
        return;
      }
      if (env == null || !env.ok) {
        state = state.copyWith(
          tailscaleStatus: TailscaleStatusInfo(
            known: false,
            error: sanitizeVpnDisplayText(env?.errorMessage ?? '未能读取 Tailscale 状态'),
          ),
        );
        return;
      }
      state = state.copyWith(
        tailscaleStatus: TailscaleStatusInfo.fromJson(env.data),
      );
    } finally {
      if (_isValid(gen) && state.loadingDiagnostics) {
        state = state.copyWith(loadingDiagnostics: false);
      }
    }
  }
}
