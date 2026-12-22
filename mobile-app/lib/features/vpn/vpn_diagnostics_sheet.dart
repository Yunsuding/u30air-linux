part of 'vpn_page.dart';

class _VpnDiagnosticsSheet extends ConsumerStatefulWidget {
  const _VpnDiagnosticsSheet();

  @override
  ConsumerState<_VpnDiagnosticsSheet> createState() =>
      _VpnDiagnosticsSheetState();
}

class _VpnDiagnosticsSheetState extends ConsumerState<_VpnDiagnosticsSheet> {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted) {
        ref.read(vpnProvider.notifier).loadTailscaleDiagnostics();
      }
    });
  }

  Future<void> _confirmMerge() async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认重新合并配置'),
        content: const Text(
          '此操作将执行写入维护（vpn.merge），重新生成融合配置并重载 Mihomo。不会自动触发，请确认当前无重要下载或通话。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFD97706)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认合并'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final res = await ref.read(vpnProvider.notifier).mergeVpnConfig(
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vpn = ref.watch(vpnProvider);
    final st = vpn.status;
    final ts = vpn.tailscaleStatus;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '网络诊断与维护',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            const Text(
              '只读诊断',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Color(0xFF22D3EE),
              ),
            ),
            const SizedBox(height: 6),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Mihomo：${st == null ? '未读取' : (st.running ? '运行中 (${st.tunnelIface})' : '未运行')}',
                    ),
                    const SizedBox(height: 4),
                    Text(
                      ts == null
                          ? 'Tailscale：正在读取...'
                          : (!ts.known
                              ? 'Tailscale：读取失败（${ts.error}）'
                              : (!ts.installed
                                  ? 'Tailscale：未安装'
                                  : (ts.running
                                      ? 'Tailscale：运行中${ts.ip.isNotEmpty ? ' · ${ts.ip}' : ''}'
                                      : 'Tailscale：已安装未运行'))),
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        OutlinedButton.icon(
                          onPressed: vpn.loadingDiagnostics
                              ? null
                              : () => ref
                                  .read(vpnProvider.notifier)
                                  .loadTailscaleDiagnostics(),
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text('刷新 Tailscale'),
                        ),
                        OutlinedButton.icon(
                          onPressed: (vpn.probingExitIps || st?.running != true)
                              ? null
                              : () =>
                                  ref.read(vpnProvider.notifier).probeExitIps(),
                          icon: const Icon(Icons.public_rounded, size: 16),
                          label: const Text('探测出口 IP'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Divider(),
            const SizedBox(height: 6),
            const Text(
              '写入维护（需显式确认）',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Color(0xFFF59E0B),
              ),
            ),
            const SizedBox(height: 6),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '仅在订阅融合异常或策略组滞后时使用，绝不会在只读诊断中自动触发。',
                      style: TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        onPressed: vpn.actionBusy ? null : _confirmMerge,
                        icon: const Icon(Icons.merge_type_rounded, size: 18),
                        label: const Text('重新合并配置 (vpn.merge)'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
