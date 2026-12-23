import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import '../../core/widgets/u30_ui.dart';
import 'device_ops_controller.dart';

/// Device maintenance L2 page: Wi-Fi terminal shortcut, storage/log cleanup,
/// page-cache drop, and Bluetooth service toggle.
/// SIM switching lives in `CellularSimPage`; full terminal controls live in `WifiHotspotPage`.
class DeviceOpsPage extends ConsumerStatefulWidget {
  const DeviceOpsPage({super.key, this.onOpenWifi});

  final VoidCallback? onOpenWifi;

  @override
  ConsumerState<DeviceOpsPage> createState() => _DeviceOpsPageState();
}

class _DeviceOpsPageState extends ConsumerState<DeviceOpsPage> {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted && ref.read(connectionProvider).isAuthenticated) {
        ref.read(deviceOpsProvider.notifier).refreshAll();
      }
    });
  }

  String _fmtBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Future<({String deviceId, int epoch})?> _confirmForSession(
    String title,
    String body,
  ) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    if (!conn.isAuthenticated || devId.isEmpty) return null;
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    if (res != true || !mounted) return null;
    final live = ref.read(connectionProvider);
    if (!live.isAuthenticated ||
        live.activeDeviceId != devId ||
        live.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消本次操作')),
      );
      return null;
    }
    return (deviceId: devId, epoch: epoch);
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final st = ref.watch(deviceOpsProvider);
    final ctrl = ref.read(deviceOpsProvider.notifier);
    final onlineCount = st.clients.where((c) => c.online && !c.blocked).length;
    final blockedCount = st.clients.where((c) => c.blocked).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('设备维护'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: conn.isAuthenticated ? ctrl.refreshAll : null,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: !conn.isAuthenticated
          ? const Center(child: Text('请先连接并登录设备'))
          : RefreshIndicator(
              onRefresh: ctrl.refreshAll,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(14),
                children: [
                  if (st.error != null)
                    _banner(const Color(0xFFFB7185), Icons.error_outline, st.error!),
                  if (st.staleSections.isNotEmpty)
                    _banner(
                      const Color(0xFFF59E0B),
                      Icons.warning_amber_rounded,
                      '以下状态未能刷新（可能已过期或未知）：${st.staleSections.join('、')}',
                    ),
                  if (st.lastMessage != null)
                    _banner(
                      const Color(0xFF10B981),
                      Icons.check_circle_outline,
                      st.lastMessage!,
                    ),
                  const _SectionTitle('接入 Wi-Fi 终端'),
                  if (st.loading && !st.wifiKnown && st.clients.isEmpty)
                    const Card(
                      child: ListTile(
                        leading: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        title: Text('正在读取 Wi-Fi 终端列表…'),
                      ),
                    )
                  else if (!st.wifiKnown)
                    Card(
                      child: ListTile(
                        leading: const Icon(
                          Icons.help_outline_rounded,
                          color: Color(0xFFF59E0B),
                        ),
                        title: const Text('未能读取 Wi-Fi 终端列表（状态未知），请下拉刷新'),
                        trailing: widget.onOpenWifi != null
                            ? TextButton(
                                onPressed: widget.onOpenWifi,
                                child: const Text('打开热点'),
                              )
                            : null,
                      ),
                    )
                  else
                    Card(
                      child: ListTile(
                        leading: const U30IconBadge(
                          icon: Icons.devices_rounded,
                          color: Color(0xFF22D3EE),
                        ),
                        title: Text('在线 $onlineCount 台 · 黑名单 $blockedCount 台'),
                        subtitle: const Text('踢出、拉黑与热点参数已统一收口至 Wi-Fi 热点管理'),
                        trailing: widget.onOpenWifi != null
                            ? const Icon(Icons.chevron_right_rounded, size: 20)
                            : null,
                        onTap: widget.onOpenWifi,
                      ),
                    ),
                  const SizedBox(height: 10),
                  const _SectionTitle('存储、日志与系统维护'),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (st.storage != null) ...[
                            Text(
                              '根分区：已用 ${_fmtBytes(st.storage!.usedBytes)} / ${_fmtBytes(st.storage!.totalBytes)}（${st.storage!.usedPct.toStringAsFixed(1)}%）',
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 4),
                            LinearProgressIndicator(
                              value: (st.storage!.usedPct / 100).clamp(0.0, 1.0),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '可清理：${_fmtBytes(st.storage!.cleanableBytes)}（Journal ${_fmtBytes(st.storage!.journalBytes)} · Logcat ${_fmtBytes(st.storage!.logcatBytes)} · APT ${_fmtBytes(st.storage!.aptCacheBytes)}）',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            if (!st.storageKnown) ...[
                              const SizedBox(height: 4),
                              const Text(
                                '存储状态未能刷新（可能已过期）',
                                style: TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
                              ),
                            ],
                            const SizedBox(height: 10),
                          ] else if (st.loading && !st.storageKnown) ...[
                            const Padding(
                              padding: EdgeInsets.only(bottom: 10),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  ),
                                  SizedBox(width: 8),
                                  Text('正在读取存储与日志状态…', style: TextStyle(fontSize: 12)),
                                ],
                              ),
                            ),
                          ] else if (!st.storageKnown) ...[
                            const Padding(
                              padding: EdgeInsets.only(bottom: 10),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.help_outline_rounded,
                                    size: 16,
                                    color: Color(0xFFF59E0B),
                                  ),
                                  SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      '未能读取存储与日志状态（状态未知），请下拉刷新',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              FilledButton.tonalIcon(
                                onPressed: st.busy
                                    ? null
                                    : () async {
                                        final target = await _confirmForSession(
                                          '清理设备日志与缓存',
                                          '将轮转并裁剪 journal、logcat 与过期 APT 缓存，是否继续？',
                                        );
                                        if (target == null || !mounted) return;
                                        final r = await ctrl.cleanLogs(
                                          expectedDeviceId: target.deviceId,
                                          expectedEpoch: target.epoch,
                                        );
                                        if (!mounted) return;
                                        ScaffoldMessenger.of(this.context).showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                                icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                                label: const Text('一键清理日志'),
                              ),
                              OutlinedButton.icon(
                                onPressed: st.busy
                                    ? null
                                    : () async {
                                        final c = ref.read(connectionProvider);
                                        final r = await ctrl.dropCaches(
                                          expectedDeviceId: c.activeDeviceId,
                                          expectedEpoch: c.sessionEpoch,
                                        );
                                        if (!mounted) return;
                                        ScaffoldMessenger.of(this.context).showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                                icon: const Icon(Icons.memory_rounded, size: 16),
                                label: const Text('释放页缓存'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const _SectionTitle('核心服务快捷控制'),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _serviceStatusRow(
                            'Mihomo VPN',
                            !st.vpnKnown
                                ? '未知'
                                : (st.vpnRunning
                                    ? '运行中${st.vpnProfile.isNotEmpty ? ' · ${st.vpnProfile}' : ''}'
                                    : '已停止'),
                            !st.vpnKnown
                                ? const Color(0xFFFBBF24)
                                : (st.vpnRunning
                                    ? const Color(0xFF34D399)
                                    : const Color(0xFF94A3B8)),
                          ),
                          const SizedBox(height: 6),
                          _serviceStatusRow(
                            'VoWiFi IMS',
                            !st.vowifiKnown
                                ? '未知'
                                : (st.vowifiRunning
                                    ? '运行中 · ${st.vowifiOnlineLines} 条在线'
                                    : '已停止'),
                            !st.vowifiKnown
                                ? const Color(0xFFFBBF24)
                                : (st.vowifiRunning
                                    ? const Color(0xFF34D399)
                                    : const Color(0xFF94A3B8)),
                          ),
                          const SizedBox(height: 6),
                          _serviceStatusRow(
                            'Tailscale',
                            !st.tailscaleKnown
                                ? '未知'
                                : (st.tailscaleRunning
                                    ? '在线${st.tailscaleIp.isNotEmpty ? ' · ${st.tailscaleIp}' : ''}'
                                    : '已停止'),
                            !st.tailscaleKnown
                                ? const Color(0xFFFBBF24)
                                : (st.tailscaleRunning
                                    ? const Color(0xFF34D399)
                                    : const Color(0xFF94A3B8)),
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              FilledButton.tonalIcon(
                                onPressed: st.busy
                                    ? null
                                    : () async {
                                        final target = await _confirmForSession(
                                          '重启 VPN 服务',
                                          '重启期间代理连接将短暂中断约 2~5 秒，是否继续？',
                                        );
                                        if (target == null || !mounted) return;
                                        final r = await ctrl.restartVpnService(
                                          expectedDeviceId: target.deviceId,
                                          expectedEpoch: target.epoch,
                                        );
                                        if (!mounted) return;
                                        ScaffoldMessenger.of(this.context)
                                            .showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                                icon: const Icon(Icons.restart_alt_rounded, size: 16),
                                label: const Text('重启 VPN'),
                              ),
                              OutlinedButton.icon(
                                onPressed: st.busy
                                    ? null
                                    : () async {
                                        final target = await _confirmForSession(
                                          '重启 VoWiFi IMS 服务',
                                          '重启期间将重新注册 VoWiFi 线路，若正在通话请勿操作。是否继续？',
                                        );
                                        if (target == null || !mounted) return;
                                        final r = await ctrl.restartVoWifiService(
                                          expectedDeviceId: target.deviceId,
                                          expectedEpoch: target.epoch,
                                        );
                                        if (!mounted) return;
                                        ScaffoldMessenger.of(this.context)
                                            .showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                                icon: const Icon(Icons.phone_in_talk_outlined, size: 16),
                                label: const Text('重启 VoWiFi'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Card(
                    child: SwitchListTile(
                      secondary: const Icon(Icons.bluetooth_rounded),
                      title: const Text('设备蓝牙服务'),
                      subtitle: Text(
                        st.loading && !st.btKnown
                            ? '加载中…'
                            : (!st.btKnown
                                ? '状态未知'
                                : (st.btRunning
                                    ? '运行中（${st.btEnabled ? '已自启' : '未自启'}）'
                                    : '已停止')),
                      ),
                      value: st.btKnown ? st.btRunning : false,
                      onChanged: (st.busy || !st.btKnown)
                          ? null
                          : (val) async {
                              final c = ref.read(connectionProvider);
                              final r = await ctrl.toggleBluetooth(
                                val,
                                expectedDeviceId: c.activeDeviceId,
                                expectedEpoch: c.sessionEpoch,
                              );
                              if (!mounted) return;
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(content: Text(r.message)),
                              );
                            },
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  Widget _serviceStatusRow(String label, String status, Color color) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: U30StatusPill(
            text: status,
            color: color,
            fontSize: 10.5,
          ),
        ),
      ],
    );
  }

  Widget _banner(Color color, IconData icon, String text) {
    return U30Banner(
      color: color,
      icon: icon,
      text: text,
      margin: const EdgeInsets.only(bottom: 10),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return U30SectionHeader(
      title: text,
      accentColor: const Color(0xFF22D3EE),
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 8),
    );
  }
}
