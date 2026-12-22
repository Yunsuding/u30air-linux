part of 'vpn_controller.dart';

mixin _VpnLanOpsMixin on _VpnControllerBase {
  Future<bool> bindLanClient({
    String? policyId,
    required String mac,
    required String ip,
    required String name,
    required String group,
    bool? staticDhcp,
    bool reconnect = false,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.actionBusy) {
      return false;
    }
    Map<String, dynamic> payload;
    try {
      payload = buildLanBindPayload(
        policyId: policyId,
        mac: mac,
        ip: ip,
        name: name,
        group: group,
        staticDhcp: staticDhcp,
        reconnect: reconnect,
      );
    } on ArgumentError catch (e) {
      state = state.copyWith(error: e.message.toString());
      return false;
    }

    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'lan.bind',
                params: payload,
                targetScope:
                    '${name.isNotEmpty ? name : (ip.isNotEmpty ? ip : mac)} → $group',
                expectedDeviceId: expectedDeviceId,
                expectedEpoch: expectedEpoch,
                receiveTimeout: const Duration(seconds: 120),
              );
      if (gen != _sessionGen || env == null) {
        return false;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '终端分流绑定未完全生效，请核对设备状态',
        );
        await loadAll(forceLan: true);
        return false;
      }
      state = state.copyWith(
        lanData: LanPoliciesPayload.fromJson(env.data),
        notice: jsonString(env.data['msg'], fallback: '分流策略已生效'),
      );
      await loadAll(forceLan: true);
      return true;
    } finally {
      if (gen == _sessionGen && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> unbindLanClient({
    required String policyId,
    String mac = '',
    String ip = '',
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.actionBusy) {
      return;
    }
    Map<String, dynamic> payload;
    try {
      payload = buildLanUnbindPayload(policyId: policyId, mac: mac, ip: ip);
    } on ArgumentError catch (e) {
      state = state.copyWith(error: e.message.toString());
      return;
    }

    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'lan.unbind',
                params: payload,
                targetScope: '解绑终端 ${ip.isNotEmpty ? ip : mac}',
                expectedDeviceId: expectedDeviceId,
                expectedEpoch: expectedEpoch,
                receiveTimeout: const Duration(seconds: 120),
              );
      if (gen != _sessionGen || env == null) {
        return;
      }
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '解除绑定未完全生效，请核对设备状态',
        );
        await loadAll(forceLan: true);
        return;
      }
      state = state.copyWith(
        lanData: LanPoliciesPayload.fromJson(env.data),
        notice: jsonString(env.data['msg'], fallback: '已移除分流绑定'),
      );
      await loadAll(forceLan: true);
    } finally {
      if (gen == _sessionGen && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }
}
