import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/vpn_models.dart';
import '../../core/state/connection_controller.dart';
import 'vpn_controller.dart';

part 'vpn_tab_views.dart';
part 'vpn_lan_dialog.dart';
part 'vpn_sub_sheets.dart';
part 'vpn_diagnostics_sheet.dart';

class VpnPage extends ConsumerStatefulWidget {
  const VpnPage({super.key, required this.onOpenConfig});

  final VoidCallback onOpenConfig;

  @override
  ConsumerState<VpnPage> createState() => _VpnPageState();
}

abstract class _VpnPageStateBase extends ConsumerState<VpnPage> {
  int _subView = 0; // 0 = 节点, 1 = 局域网分流, 2 = 订阅
  int _loadedEpoch = -1;
  bool _sortNodesByDelay = true;
  bool _showFailedNodes = false;
  bool _gridNodeView = true;

  Color _delayColor(VpnNodeItem node) {
    switch (node.delayStatus) {
      case VpnNodeDelayStatus.testing:
        return const Color(0xFF22D3EE);
      case VpnNodeDelayStatus.ok:
        final d = node.delayMs ?? 0;
        return d < 150 ? const Color(0xFF34D399) : const Color(0xFFFBBF24);
      case VpnNodeDelayStatus.timeout:
        return const Color(0xFFF59E0B);
      case VpnNodeDelayStatus.failed:
        return const Color(0xFFFB7185);
      case VpnNodeDelayStatus.untested:
        return Colors.grey;
    }
  }

  String _delayText(VpnNodeItem node) {
    switch (node.delayStatus) {
      case VpnNodeDelayStatus.testing:
        return '测速中...';
      case VpnNodeDelayStatus.ok:
        final d = node.delayMs;
        return (d != null && d > 0) ? '$d ms' : '超时';
      case VpnNodeDelayStatus.timeout:
        return '超时';
      case VpnNodeDelayStatus.failed:
        return '失败';
      case VpnNodeDelayStatus.untested:
        return '未测';
    }
  }

  Future<void> _openLanBindDialog({
    required LanPoliciesPayload lanData,
    LanPolicyRule? existingRule,
    LanStationClient? station,
    String? preselectedGroup,
  }) async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final rawInitial = preselectedGroup ??
        (existingRule?.group.isNotEmpty == true
            ? existingRule!.group
            : (station?.policyGroup.isNotEmpty == true
                ? station!.policyGroup
                : lanData.defaultGroup));
    final initialGroup = rawInitial.isNotEmpty ? rawInitial : 'DIRECT';
    final groups = <String>{
      ...lanData.availableGroups,
      initialGroup,
      'DIRECT',
    }.toList();

    final result = await showDialog<_LanBindDraft>(
      context: context,
      builder: (_) => _LanBindDialog(
        groups: groups,
        initialGroup: initialGroup,
        initialName: existingRule?.name ?? station?.name ?? '',
        initialMac: existingRule?.mac ?? station?.mac ?? '',
        initialIp: existingRule?.ip ?? station?.ip ?? '',
        staticDhcp: existingRule?.staticDhcp ?? true,
        isEdit: existingRule != null,
      ),
    );
    if (result == null || !mounted) {
      return;
    }
    final after = ref.read(connectionProvider);
    if (after.activeDeviceId != devId || after.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消本次操作')),
      );
      return;
    }
    await ref.read(vpnProvider.notifier).bindLanClient(
          policyId: existingRule?.policyId,
          mac: result.mac,
          ip: result.ip,
          name: result.name,
          group: result.group,
          staticDhcp: result.staticDhcp,
          reconnect: result.reconnect,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
  }

  Future<void> _confirmUnbind(LanPolicyRule rule) async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除终端分流绑定'),
        content: Text(
          '确定移除「${rule.name}」（${rule.ip.isNotEmpty ? rule.ip : rule.mac}）的绑定吗？移除后恢复默认策略组。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFE11D48),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) {
      return;
    }
    final after = ref.read(connectionProvider);
    if (after.activeDeviceId != devId || after.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消本次操作')),
      );
      return;
    }
    await ref.read(vpnProvider.notifier).unbindLanClient(
          policyId: rule.policyId,
          mac: rule.mac,
          ip: rule.ip,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
  }

  Future<void> _openDiagnosticsSheet(BuildContext context);

  Widget _buildSubViewBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    const labels = ['代理节点', '局域网分流', '订阅管理'];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: isDark
            ? const Color(0xFF111928)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isDark
              ? const Color(0xFF1F2B44)
              : scheme.outlineVariant.withValues(alpha: 0.65),
        ),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++) ...[
            if (i > 0) const SizedBox(width: 4),
            Expanded(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _subView = i),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    decoration: BoxDecoration(
                      color: _subView == i
                          ? (isDark
                              ? const Color(0xFF1D3447)
                              : scheme.primaryContainer)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          labels[i],
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: _subView == i
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: _subView == i
                                ? (isDark
                                    ? const Color(0xFF67E8F9)
                                    : scheme.onPrimaryContainer)
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _banner({
    required Color color,
    required String text,
    required VoidCallback onClose,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 12, color: color)),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: onClose,
            icon: Icon(Icons.close_rounded, size: 16, color: color),
          ),
        ],
      ),
    );
  }
}

class _VpnPageState extends _VpnPageStateBase
    with _VpnTabViewsMixin, _VpnSubSheetsMixin {
  void _ensureLoaded(U30ConnectionState conn) {
    if (!conn.isAuthenticated) {
      _loadedEpoch = -1;
      return;
    }
    if (_loadedEpoch != conn.sessionEpoch) {
      _loadedEpoch = conn.sessionEpoch;
      Future.microtask(() {
        if (mounted) {
          ref.read(vpnProvider.notifier).loadAll();
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    _ensureLoaded(conn);

    if (!conn.isAuthenticated) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'VPN 与双栈分流',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  const Text('请先连接并登录 U30Air 设备以管理 Mihomo 节点与局域网分流规则。'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: widget.onOpenConfig,
                    icon: const Icon(Icons.login_rounded),
                    label: const Text('打开配置中心'),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final vpn = ref.watch(vpnProvider);

    return RefreshIndicator(
      onRefresh: () => ref.read(vpnProvider.notifier).loadAll(forceLan: true),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
        children: [
          if (vpn.error != null)
            _banner(
              color: const Color(0xFFFB7185),
              text: vpn.error!,
              onClose: () => ref.read(vpnProvider.notifier).clearMessages(),
            ),
          if (vpn.refreshError != null)
            _banner(
              color: const Color(0xFFF59E0B),
              text: '部分数据刷新失败：${vpn.refreshError!}',
              onClose: () => ref.read(vpnProvider.notifier).clearMessages(),
            ),
          if (vpn.notice != null)
            _banner(
              color: const Color(0xFF10B981),
              text: vpn.notice!,
              onClose: () => ref.read(vpnProvider.notifier).clearMessages(),
            ),

          // Core status card
          _buildStatusCard(context, vpn),
          const SizedBox(height: 10),

          // Clean pill sub-view switcher (zero checkmarks, no swipe conflict with outer PageView)
          _buildSubViewBar(context),
          const SizedBox(height: 10),

          if (vpn.loading && vpn.status == null && vpn.nodesData == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_subView == 0)
            _buildNodesView(context, vpn)
          else if (_subView == 1)
            _buildLanView(context, vpn)
          else
            _buildSubsView(context, vpn),
        ],
      ),
    );
  }
}
