part of 'overview_page.dart';

Color _tempColor(double? temp) {
  if (temp == null) return Colors.grey;
  if (temp >= 62) return const Color(0xFFFB7185);
  if (temp >= 50) return const Color(0xFFFBBF24);
  if (temp >= 40) return const Color(0xFF22D3EE);
  return const Color(0xFF34D399);
}

Widget _buildSpeedCard(
  BuildContext context,
  RealtimeNetSample? rt,
  List<SpeedPoint> history,
) {
  return Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                '实时速率',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(width: 8),
              if (rt != null && rt.iface.isNotEmpty)
                Text(
                  rt.iface,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        fontSize: 11,
                      ),
                ),
              const Spacer(),
              Text(
                '↓ ${formatRate(rt?.rxRateBytesPerSec ?? 0)}',
                style: const TextStyle(
                  color: Color(0xFF22D3EE),
                  fontWeight: FontWeight.w600,
                  fontSize: 12,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                '↑ ${formatRate(rt?.txRateBytesPerSec ?? 0)}',
                style: const TextStyle(
                  color: Color(0xFF818CF8),
                  fontWeight: FontWeight.w600,
                  fontSize: 12,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SpeedSparkline(points: history),
        ],
      ),
    ),
  );
}

Widget _buildTemperatureCard(
  BuildContext context,
  ThermalSummary thermal, {
  required VoidCallback onOpenPowerCpu,
}) {
  final highlights = thermal.overviewHighlights;
  final maxTemp = thermal.maxTemp;
  final maxColor = _tempColor(maxTemp);

  return Card(
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onOpenPowerCpu,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.thermostat_rounded, color: maxColor, size: 18),
                const SizedBox(width: 6),
                const Text(
                  '核心温度',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(width: 8),
                if (maxTemp != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: maxColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '峰值 ${maxTemp.toStringAsFixed(1)}°C · ${thermal.levelText}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: maxColor,
                      ),
                    ),
                  ),
                const Spacer(),
                const Text(
                  '电源/CPU →',
                  style: TextStyle(fontSize: 11, color: Color(0xFF22D3EE)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (highlights.isEmpty)
              Text(
                '暂无传感器读数，下拉刷新或进入电源/CPU 页查看',
                style: Theme.of(context).textTheme.bodySmall,
              )
            else
              Row(
                children: [
                  for (var i = 0; i < highlights.length; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: _tempColor(highlights[i].tempC)
                              .withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: _tempColor(highlights[i].tempC)
                                .withValues(alpha: 0.25),
                          ),
                        ),
                        child: Column(
                          children: [
                            Text(
                              highlights[i].shortLabel,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(fontSize: 11),
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              highlights[i].tempC != null
                                  ? '${highlights[i].tempC!.toStringAsFixed(1)}°C'
                                  : '--',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                                color: _tempColor(highlights[i].tempC),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
          ],
        ),
      ),
    ),
  );
}

Widget _buildBatteryTile(
  BuildContext context,
  WidgetRef ref,
  BatteryDetails bat,
  bool busy, {
  required VoidCallback onOpenPowerCpu,
}) {
  final cap = bat.capacity;
  final limit = bat.chargeLimit;
  return Card(
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onOpenPowerCpu,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.battery_charging_full_rounded,
                    size: 16, color: Color(0xFF34D399)),
                const SizedBox(width: 4),
                const Text('电池限充', style: TextStyle(fontSize: 12)),
                const Spacer(),
                if (bat.temperatureC != null)
                  Text(
                    '${bat.temperatureC!.toStringAsFixed(1)}°C',
                    style: TextStyle(
                      fontSize: 10,
                      color: _tempColor(bat.temperatureC),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              cap != null ? '$cap%' : '--',
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
            Text(
              bat.isZeroCycleBypass ? '零循环旁路直供' : bat.statusText,
              style: Theme.of(context).textTheme.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: _miniChoiceChip(
                    '60%',
                    selected: limit == 60,
                    onTap: busy
                        ? null
                        : () => ref
                            .read(overviewProvider.notifier)
                            .setChargeLimitPreset(60),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _miniChoiceChip(
                    '80%',
                    selected: limit == 80,
                    onTap: busy
                        ? null
                        : () => ref
                            .read(overviewProvider.notifier)
                            .setChargeLimitPreset(80),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _miniChoiceChip(
  String label, {
  required bool selected,
  VoidCallback? onTap,
}) {
  final color = selected ? const Color(0xFF10B981) : Colors.grey;
  return InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(8),
    child: Container(
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: selected ? 0.2 : 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: selected ? 0.6 : 0.2)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: selected ? const Color(0xFF34D399) : null,
        ),
      ),
    ),
  );
}

Widget _buildTrafficTile(
  BuildContext context,
  TrafficSummary traffic, {
  VoidCallback? onOpenTraffic,
}) {
  final color = traffic.isOverCap
      ? const Color(0xFFFB7185)
      : (traffic.isOverWarn
          ? const Color(0xFFFBBF24)
          : const Color(0xFF22D3EE));
  return Card(
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onOpenTraffic,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.data_usage_rounded,
                    size: 16, color: Color(0xFF22D3EE)),
                const SizedBox(width: 4),
                const Text('流量账本', style: TextStyle(fontSize: 12)),
                const Spacer(),
                if (onOpenTraffic != null)
                  const Icon(Icons.chevron_right_rounded,
                      size: 16, color: Color(0xFF22D3EE)),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              formatBytes(traffic.todayTotalBytes),
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              traffic.capBytes > 0
                  ? '周期 ${formatBytes(traffic.cycleUsedBytes)} / ${formatBytes(traffic.capBytes)}'
                  : '今日用量 · 周期剩 ${traffic.daysLeft} 天',
              style: Theme.of(context).textTheme.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: traffic.capBytes > 0 ? traffic.usageRatio : null,
                minHeight: 6,
                color: color,
                backgroundColor: Colors.grey.withValues(alpha: 0.2),
              ),
            ),
            if (traffic.capBytes > 0) ...[
              const SizedBox(height: 4),
              Text(
                '剩 ${traffic.daysLeft} 天 · ${traffic.usagePercent.toStringAsFixed(1)}%',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 10),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

Widget _buildWifiTile(
  BuildContext context,
  int count, {
  required ValueChanged<int> onJumpTab,
}) {
  return Card(
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => onJumpTab(1),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.devices_rounded,
                    size: 16, color: Color(0xFF818CF8)),
                SizedBox(width: 4),
                Text('局域网终端', style: TextStyle(fontSize: 12)),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '$count 台',
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
            Text(
              '点击管理双栈分流 →',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _buildSystemTile(
  BuildContext context,
  OverviewSnapshot? snap,
  TailscaleSummary ts, {
  required ValueChanged<int> onJumpTab,
}) {
  final memPct = snap != null && snap.memTotalKb > 0
      ? '${(snap.memUsedRatio * 100).round()}%'
      : '--';
  return Card(
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => onJumpTab(2),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.memory_rounded,
                    size: 16, color: Color(0xFF34D399)),
                SizedBox(width: 4),
                Text('运行与通信', style: TextStyle(fontSize: 12)),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              snap != null ? formatUptime(snap.uptimeSec) : '--',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              '内存 $memPct · TS ${ts.running ? '在线' : '未启'}',
              style: Theme.of(context).textTheme.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _buildQuickActions(
  BuildContext context,
  WidgetRef ref,
  OverviewSnapshot? snap,
  bool busy, {
  required VoidCallback onConfirmRedial,
  VoidCallback? onOpenWifi,
  required ValueChanged<int> onJumpTab,
}) {
  final ecoState = snap?.cpuEcoActive;
  final ecoKnown = ecoState != null;
  final ecoOn = ecoState == true;
  return Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      ActionChip(
        avatar: const Icon(Icons.refresh_rounded, size: 16),
        label: const Text('蜂窝重拨'),
        onPressed: busy ? null : onConfirmRedial,
      ),
      ActionChip(
        avatar: Icon(
          ecoOn ? Icons.eco_rounded : Icons.bolt_rounded,
          size: 16,
          color: !ecoKnown
              ? Colors.grey
              : (ecoOn ? const Color(0xFF34D399) : const Color(0xFF22D3EE)),
        ),
        label: Text(!ecoKnown ? 'CPU 档位未知' : (ecoOn ? '切满血 CPU' : 'CPU 节能')),
        onPressed: (busy || !ecoKnown)
            ? null
            : () => ref.read(overviewProvider.notifier).toggleCpuEco(!ecoOn),
      ),
      ActionChip(
        avatar: const Icon(Icons.wifi_tethering_rounded, size: 16),
        label: const Text('Wi-Fi 热点'),
        onPressed: onOpenWifi,
      ),
      ActionChip(
        avatar: const Icon(Icons.qr_code_scanner_rounded, size: 16),
        label: const Text('eSIM 扫码'),
        onPressed: () => onJumpTab(3),
      ),
    ],
  );
}
