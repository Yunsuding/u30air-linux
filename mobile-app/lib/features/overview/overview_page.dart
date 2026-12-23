import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/overview_models.dart';
import '../../core/state/connection_controller.dart';
import '../cellular/signal_trend_card.dart';
import 'overview_controller.dart';
import 'widgets/speed_sparkline.dart';

part 'overview_cards.dart';

class OverviewPage extends ConsumerWidget {
  const OverviewPage({
    super.key,
    required this.onOpenConfig,
    required this.onJumpTab,
    required this.onOpenPowerCpu,
    this.onOpenTraffic,
    this.onOpenWifi,
  });

  final VoidCallback onOpenConfig;
  final ValueChanged<int> onJumpTab;
  final VoidCallback onOpenPowerCpu;
  final VoidCallback? onOpenTraffic;
  final VoidCallback? onOpenWifi;

  Future<void> _confirmSimSwitch(
    BuildContext context,
    WidgetRef ref,
    int targetSlot,
  ) async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('切换至 SIM $targetSlot'),
        content: const Text(
          '切换过程中蜂窝数据会短暂中断；若目标卡在等待上行超时后仍未恢复，设备将自动回滚原卡。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认切换'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) {
      return;
    }
    final after = ref.read(connectionProvider);
    if (after.activeDeviceId != devId || after.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消本次操作')),
      );
      return;
    }
    await ref.read(overviewProvider.notifier).switchSimSlot(
          targetSlot,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
  }

  Future<void> _confirmRedial(BuildContext context, WidgetRef ref) async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重拨蜂窝网络'),
        content: const Text('确定重新建立蜂窝数据连接吗？过程约 5–15 秒（运营商是否分配新公网 IP 取决于基站策略）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('立即重拨'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) {
      return;
    }
    final after = ref.read(connectionProvider);
    if (after.activeDeviceId != devId || after.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消本次操作')),
      );
      return;
    }
    await ref.read(overviewProvider.notifier).redialCellular(
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final conn = ref.watch(connectionProvider);
    final ov = ref.watch(overviewProvider);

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
                  const Row(
                    children: [
                      Icon(Icons.router_rounded,
                          color: Color(0xFF06B6D4), size: 28),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '欢迎使用 U30Air Linux',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    conn.activeDevice == null
                        ? '请先在接口配置中心添加设备地址（支持自有域名 HTTPS 免装 Tailscale、局域网 :8443 证书指纹钉扎）。'
                        : '已选择设备「${conn.activeDevice!.name}」，请先登录以获取实时 5G 信号、温度监控与 VPN 控制权限。',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: onOpenConfig,
                    icon: Icon(
                      conn.activeDevice == null
                          ? Icons.add_link_rounded
                          : Icons.login_rounded,
                    ),
                    label: Text(
                      conn.activeDevice == null ? '配置设备接口' : '打开配置中心登录',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final snap = ov.snapshot;
    final bat = snap?.battery ?? const BatteryDetails();
    final qos = snap?.cellularQos ?? const CellularQosInfo();
    final ip = snap?.cellularIp ?? const CellularIpInfo();
    final thermal = snap?.thermal ?? const ThermalSummary();
    final traffic = snap?.traffic ?? const TrafficSummary();
    final rt = snap?.realtime;
    final ts = snap?.tailscale ?? const TailscaleSummary();
    final rawSlot = snap?.activeSimSlot ?? 0;
    final activeSlot = (rawSlot == 1 || rawSlot == 2) ? rawSlot : 0;
    final nextSlot = activeSlot == 1 ? 2 : (activeSlot == 2 ? 1 : 0);

    return RefreshIndicator(
      onRefresh: () =>
          ref.read(overviewProvider.notifier).refreshOverview(force: true),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
        children: [
          if (ov.showingCachedSnapshot)
            const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.6),
                  ),
                  SizedBox(width: 6),
                  Text(
                    '已显示本地快照 · 正在同步最新状态…',
                    style: TextStyle(fontSize: 11, color: Color(0xFF22D3EE)),
                  ),
                ],
              ),
            ),
          if (conn.sessionVerification == SessionVerificationStatus.verifying ||
              conn.sessionVerification ==
                  SessionVerificationStatus.unverifiedOffline)
            _buildAlertBanner(
              context,
              color: const Color(0xFFF59E0B),
              icon: conn.sessionVerification ==
                      SessionVerificationStatus.verifying
                  ? Icons.sync_rounded
                  : Icons.cloud_off_outlined,
              text: conn.sessionVerification ==
                      SessionVerificationStatus.verifying
                  ? '正在在线验证会话…'
                  : (conn.sessionVerificationError ??
                      '当前会话尚未在线验证（保留本地凭据）'),
              actionLabel: conn.sessionVerification ==
                      SessionVerificationStatus.verifying
                  ? null
                  : '重试',
              onAction: conn.sessionVerification ==
                      SessionVerificationStatus.verifying
                  ? null
                  : () => ref
                      .read(connectionProvider.notifier)
                      .retrySessionVerification(),
            ),
          if (conn.activePendingWrites.isNotEmpty)
            _buildAlertBanner(
              context,
              color: const Color(0xFFF59E0B),
              icon: Icons.pending_actions_rounded,
              text: '有 ${conn.activePendingWrites.length} 项写操作结果待确认，请刷新核对后在配置中心清除。',
              actionLabel: '刷新核对',
              onAction: () => ref
                  .read(overviewProvider.notifier)
                  .refreshOverview(force: true),
            ),
          if (ov.simSwitchStatus != null && ov.simSwitchStatus!.running)
            _buildAlertBanner(
              context,
              color: const Color(0xFF06B6D4),
              icon: Icons.swap_horiz_rounded,
              text:
                  '正在切卡：${ov.simSwitchStatus!.phase}（已耗时 ${ov.simSwitchStatus!.elapsedSec}s）',
            ),
          if (ov.error != null)
            _buildAlertBanner(
              context,
              color: const Color(0xFFFB7185),
              icon: Icons.error_outline_rounded,
              text: ov.error!,
              actionLabel: '关闭',
              onAction: () =>
                  ref.read(overviewProvider.notifier).clearMessages(),
            ),
          if (ov.refreshError != null)
            _buildAlertBanner(
              context,
              color: const Color(0xFFF59E0B),
              icon: Icons.sync_problem_rounded,
              text: '刷新失败：${ov.refreshError!}',
              actionLabel: '关闭',
              onAction: () =>
                  ref.read(overviewProvider.notifier).clearMessages(),
            ),
          if (ov.notice != null)
            _buildAlertBanner(
              context,
              color: const Color(0xFF10B981),
              icon: Icons.check_circle_outline_rounded,
              text: ov.notice!,
              actionLabel: '关闭',
              onAction: () =>
                  ref.read(overviewProvider.notifier).clearMessages(),
            ),

          if (ov.loading && snap == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: Center(child: CircularProgressIndicator()),
            )
          else ...[
            // 1. 5G Signal Hero Card
            _buildSignalHeroCard(
              context,
              ref,
              qos: qos,
              ip: ip,
              activeSlot: activeSlot,
              nextSlot: nextSlot,
              busy: ov.actionBusy,
            ),
            const SizedBox(height: 10),

            // 2. Above-the-fold 2x2 Bento Core Metric Grid
            Row(
              children: [
                Expanded(child: _buildBatteryTile(context, ref, bat, ov.actionBusy, onOpenPowerCpu: onOpenPowerCpu)),
                const SizedBox(width: 10),
                Expanded(
                  child: _buildTrafficTile(
                    context,
                    traffic,
                    onOpenTraffic: onOpenTraffic,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _buildWifiTile(
                    context,
                    snap?.wifiClientsCount ?? 0,
                    onJumpTab: onJumpTab,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(child: _buildSystemTile(context, snap, ts, onJumpTab: onJumpTab)),
              ],
            ),
            const SizedBox(height: 10),

            // 3. Real-time Speed Card
            _buildSpeedCard(context, rt, ov.speedHistory),
            const SizedBox(height: 10),

            // 4. Core Temperature Overview Card (4 key sensors + jump to full 8-zone matrix)
            _buildTemperatureCard(context, thermal, onOpenPowerCpu: onOpenPowerCpu),
            const SizedBox(height: 12),

            // 5. Quick Actions Strip
            _buildQuickActions(
              context,
              ref,
              snap,
              ov.actionBusy,
              onConfirmRedial: () => _confirmRedial(context, ref),
              onOpenWifi: onOpenWifi,
              onJumpTab: onJumpTab,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAlertBanner(
    BuildContext context, {
    required Color color,
    required IconData icon,
    required String text,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 12, color: color),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: onAction,
              child: Text(actionLabel, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Widget _buildSignalHeroCard(
    BuildContext context,
    WidgetRef ref, {
    required CellularQosInfo qos,
    required CellularIpInfo ip,
    required int activeSlot,
    required int nextSlot,
    required bool busy,
  }) {
    final opLabel = qos.operatorName.isNotEmpty ? qos.operatorName : '蜂窝网络';
    final ratBand = [
      if (qos.rat.isNotEmpty) qos.rat,
      if (qos.band.isNotEmpty) qos.band,
    ].join(' · ');

    final quality = classifyCellularSignal(rsrp: qos.rsrp, sinr: qos.sinr);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFF06B6D4).withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.network_cell_rounded,
                    color: Color(0xFF22D3EE),
                    size: 20,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        opLabel,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        ratBand.isNotEmpty ? ratBand : (qos.connected ? '已驻网' : '未驻网'),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: (busy || nextSlot == 0)
                      ? null
                      : () => _confirmSimSwitch(context, ref, nextSlot),
                  icon: const Icon(Icons.sim_card_outlined, size: 15),
                  label: Text(
                    nextSlot == 0 ? '卡槽未知' : 'SIM $activeSlot 切 $nextSlot',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _metricPill('信号', quality.label, quality.color),
                _metricPill(
                  'RSRP',
                  qos.rsrp != null ? '${qos.rsrp!.toStringAsFixed(0)} dBm' : '--',
                  const Color(0xFF22D3EE),
                ),
                _metricPill(
                  'SINR',
                  qos.sinr != null ? '${qos.sinr!.toStringAsFixed(1)} dB' : '--',
                  const Color(0xFF34D399),
                ),
                if (qos.qci != null && qos.qci! > 0)
                  _metricPill('QCI', '${qos.qci}', const Color(0xFF818CF8)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'IPv4: ${ip.publicIpv4.isNotEmpty ? ip.publicIpv4 : (ip.ipv4.isNotEmpty ? ip.ipv4 : '--')}'
              '${ip.ipv6.isNotEmpty ? '\nIPv6: ${ip.ipv6}' : ''}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    fontSize: 11,
                  ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _metricPill(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$label $value',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
