import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/device_profile.dart';
import '../../core/models/overview_models.dart';
import '../../core/models/vpn_models.dart';
import '../../core/state/connection_controller.dart';
import 'vpn_state.dart';

export 'vpn_state.dart';

part 'vpn_sub_ops.dart';
part 'vpn_lan_ops.dart';

final NotifierProvider<VpnController, VpnState> vpnProvider =
    NotifierProvider<VpnController, VpnState>(VpnController.new);

const List<String> _vpnConfigPrefixes = [
  'vpn.sub_',
  'vpn.merge',
];

abstract class _VpnControllerBase extends Notifier<VpnState> {
  static const String _swrVaultKey = 'u30_swr_vpn_v1';
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  int _delayRunSeq = 0;
  int _profileVer = 0;
  int _nodesRev = 0;
  int _actionSeq = 0;
  bool _disposed = false;
  bool _hasLiveResult = false;

  bool _isValid(int gen) => !_disposed && gen == _sessionGen;

  bool _hasUnresolvedVpnConfigWrite() {
    final conn = ref.read(connectionProvider);
    return conn.activePendingWrites.any(
      (r) =>
          (r.status == PendingWriteStatus.inFlight ||
              r.status == PendingWriteStatus.needsVerification) &&
          _vpnConfigPrefixes.any((p) => r.action.startsWith(p)),
    );
  }

  Future<void> loadAll({bool forceLan = false});
}

class VpnController extends _VpnControllerBase
    with _VpnSubOpsMixin, _VpnLanOpsMixin {
  @override
  VpnState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
      _loadSeq++;
      _delayRunSeq++;
      _profileVer++;
      _nodesRev++;
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (prev != resumed) _lifecycleGen++;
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
    _lifecycleGen++;
    _loadSeq++;
    _delayRunSeq++;
    _profileVer++;
    _nodesRev++;
    _hasLiveResult = false;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) {
      unawaited(_clearSwrSnapshot());
    }
    return const VpnState();
  }

  Future<void> _clearSwrSnapshot() async {
    try {
      await ref.read(secureVaultProvider).writeMetadata(_VpnControllerBase._swrVaultKey, '');
    } catch (_) {}
  }

  Future<void> _saveSwrSnapshot(
    String deviceId,
    Map<String, dynamic>? statusRaw,
    Map<String, dynamic>? nodesRaw,
  ) async {
    if (deviceId.isEmpty || (statusRaw == null && nodesRaw == null)) return;
    try {
      await ref.read(secureVaultProvider).writeMetadata(
            _VpnControllerBase._swrVaultKey,
            jsonEncode({
              'deviceId': deviceId,
              if (statusRaw != null) 'status': statusRaw,
              if (nodesRaw != null) 'nodes': nodesRaw,
            }),
          );
    } catch (_) {}
  }

  Future<void> _restoreSwrForDevice(String deviceId, int gen) async {
    if (deviceId.isEmpty ||
        !_isValid(gen) ||
        _hasLiveResult ||
        state.status != null ||
        state.nodesData != null) {
      return;
    }
    try {
      final raw = await ref
          .read(secureVaultProvider)
          .readMetadata(_VpnControllerBase._swrVaultKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['deviceId']?.toString() != deviceId) return;
      if (!_isValid(gen) ||
          _hasLiveResult ||
          state.status != null ||
          state.nodesData != null) {
        return;
      }
      final sRaw = decoded['status'];
      final nRaw = decoded['nodes'];
      final sObj = sRaw is Map
          ? VpnStatusInfo.fromJson(Map<String, dynamic>.from(sRaw))
          : null;
      final nObj = nRaw is Map
          ? VpnNodesPayload.fromJson(Map<String, dynamic>.from(nRaw))
          : null;
      if (sObj == null && nObj == null) return;
      state = state.copyWith(
        status: sObj,
        nodesData: nObj,
        selectedGroupName: (nObj != null && nObj.groups.isNotEmpty)
            ? nObj.groups.first.name
            : state.selectedGroupName,
        showingCachedSnapshot: true,
      );
    } catch (_) {}
  }

  @override
  Future<void> loadAll({bool forceLan = false}) async {
    final gen = _sessionGen;
    final seq = ++_loadSeq;
    final devId = ref.read(connectionProvider).activeDeviceId ?? '';
    if (state.status == null && state.nodesData == null) {
      unawaited(_restoreSwrForDevice(devId, gen));
    }
    state = state.copyWith(loading: true, clearRefreshError: true);
    try {
      final conn = ref.read(connectionProvider.notifier);
      final statusEnv = await conn.executeSafeRead(
        rpcMethod: 'vpn.status',
        params: const {},
        receiveTimeout: const Duration(seconds: 12),
      );
      if (!_isValid(gen) || seq != _loadSeq) return;

      VpnStatusInfo? nextStatus = state.status;
      var profileChanged = false;
      if (statusEnv != null && statusEnv.ok) {
        final parsedStatus = VpnStatusInfo.fromJson(statusEnv.data);
        profileChanged = (state.nodesData != null &&
                state.nodesData!.profileId != parsedStatus.profileId) ||
            (state.status != null &&
                state.status!.profileId != parsedStatus.profileId);
        nextStatus = parsedStatus;
        if (profileChanged) {
          _profileVer++;
          _delayRunSeq++;
          _nodesRev++;
          state = state.copyWith(
            status: parsedStatus,
            clearNodesData: true,
            selectedGroupName: '',
            exitIps: const {},
            testingGroupDelay: false,
          );
        }
      }

      final nodesRevBefore = _nodesRev;
      final profileId =
          nextStatus?.profileId ?? state.nodesData?.profileId ?? 'mihomo';
      final results = await Future.wait([
        conn.executeSafeRead(
          rpcMethod: 'vpn.nodes',
          params: {'id': profileId},
          receiveTimeout: const Duration(seconds: 15),
        ),
        conn.executeSafeRead(
          getPath: '/api/wifi/clients',
          query: forceLan ? const {'force': '1'} : null,
          receiveTimeout: const Duration(seconds: 15),
        ),
        conn.executeSafeRead(
          rpcMethod: 'vpn.subs',
          params: const {},
          receiveTimeout: const Duration(seconds: 12),
        ),
        conn.executeSafeRead(
          rpcMethod: 'vpn.sub_auto_status',
          params: const {},
          receiveTimeout: const Duration(seconds: 10),
        ),
      ]);
      if (!_isValid(gen) || seq != _loadSeq) return;

      final nodesEnv = results[0];
      final lanEnv = results[1];
      final subsEnv = results[2];
      final autoEnv = results[3];

      VpnNodesPayload? nextNodes = profileChanged ? null : state.nodesData;
      var nextGroupName = profileChanged ? '' : state.selectedGroupName;
      if (nodesEnv != null && nodesEnv.ok && nodesRevBefore == _nodesRev) {
        nextNodes = VpnNodesPayload.fromJson(nodesEnv.data);
        if (nextNodes.groups.isNotEmpty &&
            !nextNodes.groups.any((g) => g.name == nextGroupName)) {
          nextGroupName = nextNodes.groups.first.name;
        }
      }

      var nextLan = state.lanData;
      if (lanEnv != null && lanEnv.ok) {
        nextLan = LanPoliciesPayload.fromJson(lanEnv.data);
      }

      var nextSubs = state.subscriptions;
      if (subsEnv != null && subsEnv.ok) {
        final list = <VpnSubscriptionItem>[];
        for (final raw in jsonList(subsEnv.data['subscriptions'])) {
          if (raw is Map) {
            list.add(
              VpnSubscriptionItem.fromJson(Map<String, dynamic>.from(raw)),
            );
          }
        }
        nextSubs = List<VpnSubscriptionItem>.unmodifiable(list);
      }

      var nextAuto = state.subAutoState;
      if (autoEnv != null && autoEnv.ok) {
        nextAuto = VpnSubAutoState.fromJson(autoEnv.data);
      }

      final errs = <String>[
        if (statusEnv != null && !statusEnv.ok)
          '状态: ${statusEnv.errorMessage ?? '失败'}',
        if (nodesEnv != null && !nodesEnv.ok)
          '节点: ${nodesEnv.errorMessage ?? '失败'}',
        if (lanEnv != null && !lanEnv.ok) '终端: ${lanEnv.errorMessage ?? '失败'}',
        if (subsEnv != null && !subsEnv.ok) '订阅: ${subsEnv.errorMessage ?? '失败'}',
        if (autoEnv != null && !autoEnv.ok)
          '自动巡检: ${autoEnv.errorMessage ?? '失败'}',
      ];

      if ((statusEnv != null && statusEnv.ok) ||
          (nodesEnv != null && nodesEnv.ok)) {
        _hasLiveResult = true;
        unawaited(_saveSwrSnapshot(
          devId,
          statusEnv != null && statusEnv.ok ? statusEnv.data : null,
          nodesEnv != null && nodesEnv.ok ? nodesEnv.data : null,
        ));
      }

      state = state.copyWith(
        status: nextStatus,
        nodesData: nextNodes,
        clearNodesData: nextNodes == null,
        selectedGroupName: nextGroupName,
        lanData: nextLan,
        subscriptions: nextSubs,
        subAutoState: nextAuto,
        loading: false,
        showingCachedSnapshot: false,
        refreshError: errs.isNotEmpty ? errs.join('；') : null,
        clearRefreshError: errs.isEmpty,
      );
    } finally {
      if (_isValid(gen) && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  void selectGroup(String groupName) {
    state = state.copyWith(selectedGroupName: groupName);
  }

  Future<void> toggleVpnService(bool enable) async {
    if (state.actionBusy) return;
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vpn.service',
                params: {'op': enable ? 'on' : 'off'},
                targetScope: enable ? '启动 VPN' : '停止 VPN',
                receiveTimeout: const Duration(seconds: 30),
              );
      if (!_isValid(gen) || env == null) return;
      if (!env.ok || env.partial) {
        state = state.copyWith(error: env.errorMessage ?? 'VPN 启停未确认成功');
        await loadAll();
        return;
      }
      state = state.copyWith(notice: enable ? '已发送启动 VPN 指令' : '已停止 VPN 服务');
      await loadAll();
    } finally {
      if (_isValid(gen) && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> toggleKillSwitch(bool enable) async {
    if (state.actionBusy) return;
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vpn.killswitch',
                params: {'value': enable ? 'on' : 'off'},
                targetScope: enable ? '开启断网保护' : '关闭断网保护',
                receiveTimeout: const Duration(seconds: 20),
              );
      if (!_isValid(gen) || env == null) return;
      if (!env.ok || env.partial) {
        state = state.copyWith(
          error: env.errorMessage ?? '断网保护未完全生效，正在回查状态',
        );
        await loadAll();
        return;
      }
      state = state.copyWith(notice: enable ? '断网保护已开启' : '断网保护已关闭');
      await loadAll();
    } finally {
      if (_isValid(gen) && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> selectNode(String groupName, String nodeName) async {
    if (state.actionBusy) return;
    final nodesProfile = state.nodesData?.profileId;
    final statusProfile = state.status?.profileId;
    if (nodesProfile == null ||
        (statusProfile != null && statusProfile != nodesProfile)) {
      state = state.copyWith(error: '当前配置已变更，请先刷新节点列表后再切换');
      return;
    }
    final gen = _sessionGen;
    final opSeq = ++_actionSeq;
    final profileVer = _profileVer;
    state = state.copyWith(actionBusy: true, clearError: true, clearNotice: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vpn.node_select',
                params: {
                  'id': nodesProfile,
                  'group': groupName,
                  'node': nodeName,
                },
                targetScope: '[$groupName] → $nodeName',
                receiveTimeout: const Duration(seconds: 90),
              );
      if (!_isValid(gen) || env == null) return;
      if (profileVer != _profileVer || state.nodesData?.profileId != nodesProfile) {
        await loadAll();
        return;
      }
      final applied = env.data['applied'] == true;
      final actual = jsonString(env.data['actual']);
      if (env.ok && !env.partial && applied && actual == nodeName) {
        _nodesRev++;
        state = state.copyWith(
          nodesData: VpnNodesPayload.fromJson(env.data),
          notice: '【$groupName】已切换至 $nodeName',
        );
      } else {
        state = state.copyWith(
          error: env.errorMessage ?? '控制器未确认切换成功，已刷新列表',
        );
        await loadAll();
      }
    } finally {
      if (_isValid(gen) && opSeq == _actionSeq && state.actionBusy) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> testSingleNodeDelay(String groupName, String nodeName) async {
    final gen = _sessionGen;
    final profileVer = _profileVer;
    final profileId =
        state.nodesData?.profileId ?? state.status?.profileId ?? 'mihomo';
    _updateNode(groupName, nodeName, (n) => n.copyWith(testing: true));
    final env = await ref.read(connectionProvider.notifier).executeSingleShotRead(
          rpcMethod: 'vpn.node_delay',
          params: {'id': profileId, 'group': groupName, 'node': nodeName},
          receiveTimeout: const Duration(seconds: 12),
        );
    if (!_isValid(gen) || profileVer != _profileVer) return;
    final delay = (env != null && env.ok) ? jsonInt(env.data['delay']) : null;
    if (delay != null && delay > 0) {
      _updateNode(
        groupName,
        nodeName,
        (n) => n.copyWith(
          delayMs: delay,
          tested: true,
          testing: false,
          delayStatus: VpnNodeDelayStatus.ok,
          clearDelayError: true,
        ),
      );
      return;
    }
    final rawErr = (env != null && env.ok)
        ? (env.data['error']?.toString().trim() ?? '')
        : (env?.errorMessage ?? '').trim();
    final lower = rawErr.toLowerCase();
    final isTimeout = (env != null && env.ok && rawErr.isEmpty) ||
        lower.contains('timeout') ||
        lower.contains('timed out') ||
        rawErr.contains('超时');
    _updateNode(
      groupName,
      nodeName,
      (n) => n.copyWith(
        clearDelay: true,
        tested: true,
        testing: false,
        delayStatus:
            isTimeout ? VpnNodeDelayStatus.timeout : VpnNodeDelayStatus.failed,
        delayError: rawErr.isEmpty ? null : rawErr,
        clearDelayError: rawErr.isEmpty,
      ),
    );
  }

  Future<void> testGroupNodesDelay(String groupName) async {
    final groups = state.nodesData?.groups ?? const [];
    VpnGroupInfo? target;
    for (final g in groups) {
      if (g.name == groupName) {
        target = g;
        break;
      }
    }
    if (target == null || target.nodes.isEmpty || state.testingGroupDelay) {
      return;
    }
    final gen = _sessionGen;
    final profileVer = _profileVer;
    final seq = ++_delayRunSeq;
    state = state.copyWith(testingGroupDelay: true, clearError: true);
    try {
      await runWithConcurrencyLimit<VpnNodeItem>(
        target.nodes,
        maxConcurrent: 4,
        shouldCancel: () =>
            !_isValid(gen) || seq != _delayRunSeq || profileVer != _profileVer,
        task: (node) => testSingleNodeDelay(groupName, node.name),
      );
      if (_isValid(gen) && seq == _delayRunSeq && profileVer == _profileVer) {
        state = state.copyWith(notice: '【$groupName】节点测速完成');
      }
    } finally {
      if (_isValid(gen) && seq == _delayRunSeq) {
        state = state.copyWith(testingGroupDelay: false);
      }
    }
  }

  void _updateNode(
    String groupName,
    String nodeName,
    VpnNodeItem Function(VpnNodeItem) mapper,
  ) {
    final data = state.nodesData;
    if (data == null) return;
    final nextGroups = data.groups.map((g) {
      if (g.name != groupName) return g;
      final nextNodes =
          g.nodes.map((n) => n.name == nodeName ? mapper(n) : n).toList();
      return g.copyWith(nodes: List<VpnNodeItem>.unmodifiable(nextNodes));
    }).toList();
    state = state.copyWith(
      nodesData: data.copyWith(groups: List<VpnGroupInfo>.unmodifiable(nextGroups)),
    );
  }

  Future<void> probeExitIps() async {
    if (state.probingExitIps) return;
    final gen = _sessionGen;
    final profileVer = _profileVer;
    state = state.copyWith(probingExitIps: true, clearError: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeSingleShotRead(
            rpcMethod: 'vpn.group_exit_ips',
            params: const {},
            receiveTimeout: const Duration(seconds: 25),
          );
      if (!_isValid(gen) || profileVer != _profileVer || env == null) return;
      if (!env.ok) {
        state = state.copyWith(error: env.errorMessage ?? '出口 IP 探测失败');
        return;
      }
      final nextMap = <String, VpnGroupExitInfo>{};
      for (final raw in jsonList(env.data['groups'])) {
        if (raw is Map) {
          final info = VpnGroupExitInfo.fromJson(Map<String, dynamic>.from(raw));
          if (info.group.isNotEmpty) nextMap[info.group] = info;
        }
      }
      state = state.copyWith(
        exitIps: Map<String, VpnGroupExitInfo>.unmodifiable(nextMap),
        notice: '策略组出口 IP 探测完成',
      );
    } finally {
      if (_isValid(gen) && state.probingExitIps) {
        state = state.copyWith(probingExitIps: false);
      }
    }
  }

  void clearExitIps() {
    if (state.exitIps.isEmpty) return;
    state = state.copyWith(exitIps: const {});
  }

  void clearMessages() {
    state = state.copyWith(
      clearError: true,
      clearRefreshError: true,
      clearNotice: true,
    );
  }
}
