import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/overview_models.dart';
import '../../core/state/connection_controller.dart';
import '../../core/widgets/u30_ui.dart';
import 'power_controller.dart';

part 'power_policy_cards.dart';

class PowerPage extends ConsumerStatefulWidget {
  const PowerPage({super.key});

  @override
  ConsumerState<PowerPage> createState() => _PowerPageState();
}

abstract class _PowerPageStateBase extends ConsumerState<PowerPage> {
  double _chargeTo = 80;
  double _resumeAt = 70;
  double _saverBelow = 20;
  bool _chargeSlidersDirty = false;
  String? _cpuProfile;
  bool? _zramEnabled;
  bool _cpuDirty = false;
  bool _zramDirty = false;
  String? _syncedTargetKey;
  PowerPolicyConfig? _lastPolicyRef;
  String? _lastCpuRef;
  bool? _lastZramRef;

  Color _tempColor(double? temp) {
    if (temp == null) return Colors.grey;
    if (temp >= 62) return const Color(0xFFFB7185);
    if (temp >= 50) return const Color(0xFFFBBF24);
    if (temp >= 40) return const Color(0xFF22D3EE);
    return const Color(0xFF34D399);
  }

  String _formatLastValid(int? epochSec) {
    if (epochSec == null || epochSec <= 0) return '无有效读数';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '上次 ${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  Widget _banner({
    required Color color,
    required String text,
    required VoidCallback onClose,
  }) {
    return U30Banner(
      color: color,
      icon: color == const Color(0xFFFB7185)
          ? Icons.error_outline_rounded
          : (color == const Color(0xFF10B981)
              ? Icons.check_circle_outline_rounded
              : Icons.warning_amber_rounded),
      text: text,
      onDismiss: onClose,
    );
  }
}

class _PowerPageState extends _PowerPageStateBase
    with _PowerPolicyCardsMixin {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted) {
        ref.read(powerProvider.notifier).loadAll();
      }
    });
  }

  void _syncDrafts(PowerCpuSnapshot snap, String targetKey) {
    if (targetKey != _syncedTargetKey) {
      _syncedTargetKey = targetKey;
      _lastPolicyRef = null;
      _lastCpuRef = null;
      _lastZramRef = null;
      _chargeSlidersDirty = false;
      _cpuProfile = null;
      _zramEnabled = null;
      _cpuDirty = false;
      _zramDirty = false;
    }
    final policy = snap.policy;
    if (policy != null && !identical(policy, _lastPolicyRef)) {
      _lastPolicyRef = policy;
      if (!_chargeSlidersDirty) {
        _chargeTo = policy.chargeTo.toDouble().clamp(50, 100);
        _resumeAt = policy.resumeAt.toDouble().clamp(0, math.max(0, _chargeTo - 1));
        _saverBelow = policy.saverBelow.toDouble().clamp(5, 50);
      }
    }
    if (snap.cpuProfile != _lastCpuRef) {
      _lastCpuRef = snap.cpuProfile;
      _cpuProfile = snap.cpuProfile;
      _cpuDirty = false;
    }
    if (snap.zramEnabled != _lastZramRef) {
      _lastZramRef = snap.zramEnabled;
      _zramEnabled = snap.zramEnabled;
      _zramDirty = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final ps = ref.watch(powerProvider);
    final snap = ps.snapshot;
    final targetKey = '${conn.activeDeviceId ?? ''}|${conn.sessionEpoch}';
    _syncDrafts(snap, targetKey);

    final bat = snap.battery;
    final policy = snap.policy;
    final perf = policy?.perf ?? const PerfStatusInfo();

    return Scaffold(
      appBar: AppBar(
        title: const Text('电源、温控与 CPU'),
        actions: [
          IconButton(
            tooltip: '刷新状态',
            onPressed: ps.loading
                ? null
                : () => ref.read(powerProvider.notifier).loadAll(),
            icon: ps.loading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: !conn.isAuthenticated
          ? const Center(child: Text('请先在接口配置中心登录设备'))
          : RefreshIndicator(
              onRefresh: () => ref.read(powerProvider.notifier).loadAll(),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 28),
                children: [
                  if (ps.error != null)
                    _banner(
                      color: const Color(0xFFFB7185),
                      text: ps.error!,
                      onClose: () =>
                          ref.read(powerProvider.notifier).clearMessages(),
                    ),
                  if (ps.refreshError != null)
                    _banner(
                      color: const Color(0xFFF59E0B),
                      text: '部分状态读取失败：${ps.refreshError!}',
                      onClose: () =>
                          ref.read(powerProvider.notifier).clearMessages(),
                    ),
                  if (ps.notice != null)
                    _banner(
                      color: const Color(0xFF10B981),
                      text: ps.notice!,
                      onClose: () =>
                          ref.read(powerProvider.notifier).clearMessages(),
                    ),
                  if (ps.loading && bat == null && policy == null)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 48),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else ...[
                    _buildBatteryCard(context, bat),
                    const SizedBox(height: 10),
                    _buildThermalMatrixCard(context, bat?.thermal),
                    const SizedBox(height: 10),
                    _buildChargePolicyCard(context, policy, ps.saving),
                    const SizedBox(height: 10),
                    _buildCpuCard(context, policy, perf, ps.saving),
                    const SizedBox(height: 10),
                    _buildUnattendedCard(context, policy, snap.ledMode, ps.saving),
                  ],
                ],
              ),
            ),
    );
  }

  Widget _buildBatteryCard(BuildContext context, BatteryDetails? bat) {
    final cap = bat?.capacity;
    final volt = bat?.voltageV;
    final curr = bat?.currentMa;
    final powerW = bat?.powerMw != null ? (bat!.powerMw!.abs() / 1000) : null;
    final source = bat?.plugged == true
        ? '插电${bat!.usbType.isNotEmpty ? ' (${bat.usbType})' : ''}'
        : (bat?.plugged == false ? '内置锂电' : '未知');
    final currText = curr == null
        ? '--'
        : (bat!.isZeroCycleBypass
            ? '0 mA'
            : '${curr > 0 ? '+' : ''}$curr mA');
    final currSub = bat?.isZeroCycleBypass == true
        ? '零循环旁路'
        : (powerW != null ? '${powerW.toStringAsFixed(2)} W' : '--');
    final ilimText = bat?.hizActive == true
        ? 'HIZ 放电中'
        : (bat?.plugged == true && bat?.inputLimitMa != null
            ? '输入 ${bat!.inputLimitMa}mA'
            : (bat?.plugged == true ? 'USB 供电' : '电池放电'));
    final sohText = bat?.sohPct != null ? '${bat!.sohPct}%' : '--';
    final mahText = (bat?.chargeFullMah != null && bat?.chargeDesignMah != null)
        ? '${bat!.chargeFullMah}/${bat.chargeDesignMah}mAh'
        : '--';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.battery_charging_full_rounded,
                    color: Color(0xFF34D399), size: 20),
                const SizedBox(width: 6),
                const Text(
                  '内置锂电池与旁路状态',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF10B981).withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    bat?.statusText ?? '未知',
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFF34D399),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            GridView.count(
              crossAxisCount: 3,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 1.45,
              children: [
                _statBox('电量 SOC', cap != null ? '$cap%' : '--', ''),
                _statBox(
                  '电池电压',
                  volt != null ? '${volt.toStringAsFixed(2)} V' : '--',
                  '',
                  valueColor: const Color(0xFF22D3EE),
                ),
                _statBox(
                  '电芯电流',
                  currText,
                  currSub,
                  valueColor: bat?.isZeroCycleBypass == true
                      ? const Color(0xFF22D3EE)
                      : ((curr ?? 0) >= 0
                          ? const Color(0xFF34D399)
                          : const Color(0xFFFBBF24)),
                ),
                _statBox('供电来源', source, ilimText),
                _statBox(
                  '电芯温度',
                  bat?.temperatureC != null
                      ? '${bat!.temperatureC!.toStringAsFixed(1)}°C'
                      : '--',
                  '',
                  valueColor: _tempColor(bat?.temperatureC),
                ),
                _statBox('健康度 SOH', sohText, mahText),
              ],
            ),
            if (bat != null && bat.detailText.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                bat.detailText,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _statBox(
    String label,
    String value,
    String sub, {
    Color? valueColor,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF0C1322) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isDark ? const Color(0xFF1F2B44) : const Color(0xFFE2E8F0),
        ),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 13,
              fontFamily: 'monospace',
              color: valueColor,
            ),
            overflow: TextOverflow.ellipsis,
          ),
          if (sub.isNotEmpty)
            Text(
              sub,
              style: TextStyle(
                fontSize: 9,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
    );
  }

  Widget _buildThermalMatrixCard(BuildContext context, ThermalSummary? thermal) {
    final sensors = thermal?.sensors ?? const [];
    final maxTemp = thermal?.maxTemp;
    final maxColor = _tempColor(maxTemp);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.thermostat_rounded, color: maxColor, size: 19),
                const SizedBox(width: 6),
                const Text(
                  '全机 8 路硬件温控矩阵',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                if (maxTemp != null)
                  Text(
                    '峰值 ${maxTemp.toStringAsFixed(1)}°C · ${thermal!.levelText}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: maxColor,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (sensors.isEmpty)
              Text(
                '暂无传感器数据',
                style: Theme.of(context).textTheme.bodySmall,
              )
            else
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 2.25,
                ),
                itemCount: sensors.length,
                itemBuilder: (ctx, i) {
                  final s = sensors[i];
                  final t = s.tempC;
                  final c = _tempColor(t);
                  final ratio = t == null ? 0.0 : (t / 85.0).clamp(0.15, 1.0);
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: c.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: c.withValues(alpha: 0.25)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                s.name,
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Text(
                              t != null ? '${t.toStringAsFixed(1)}°C' : '--',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                                color: c,
                              ),
                            ),
                          ],
                        ),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: ratio,
                            minHeight: 4,
                            color: c,
                            backgroundColor: Colors.grey.withValues(alpha: 0.2),
                          ),
                        ),
                        Text(
                          t != null
                              ? (s.sub.isNotEmpty ? s.sub : s.source)
                              : _formatLastValid(s.lastValidAt),
                          style: const TextStyle(fontSize: 9, color: Colors.grey),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
