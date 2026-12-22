import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/overview_models.dart';
import '../../core/state/connection_controller.dart';
import 'traffic_controller.dart';

class TrafficLedgerPage extends ConsumerStatefulWidget {
  const TrafficLedgerPage({super.key});

  @override
  ConsumerState<TrafficLedgerPage> createState() => _TrafficLedgerPageState();
}

class _TrafficLedgerPageState extends ConsumerState<TrafficLedgerPage> {
  final _resetCtrl = TextEditingController();
  final _capCtrl = TextEditingController();
  final _dailyCtrl = TextEditingController();
  final _warnCtrl = TextEditingController();
  String _overAction = 'none';
  int _syncedVersion = -1;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted && ref.read(connectionProvider).isAuthenticated) {
        ref.read(trafficLedgerProvider.notifier).refreshAll();
      }
    });
  }

  @override
  void dispose() {
    _resetCtrl.dispose();
    _capCtrl.dispose();
    _dailyCtrl.dispose();
    _warnCtrl.dispose();
    super.dispose();
  }

  void _syncFromCard(TrafficLedgerState st) {
    final c = st.card;
    if (c == null || _dirty || st.dataVersion == _syncedVersion) return;
    _syncedVersion = st.dataVersion;
    _resetCtrl.text = c.resetDay.toString();
    _capCtrl.text = c.capGb == c.capGb.roundToDouble()
        ? c.capGb.toStringAsFixed(0)
        : c.capGb.toString();
    _dailyCtrl.text = c.dailyGb == c.dailyGb.roundToDouble()
        ? c.dailyGb.toStringAsFixed(0)
        : c.dailyGb.toString();
    _warnCtrl.text = c.warnPct.toString();
    _overAction = c.overLimitAction;
  }

  int _dirtyCount(TrafficCardBinding? c) {
    if (c == null) return 0;
    var n = 0;
    final r = int.tryParse(_resetCtrl.text.trim());
    final cap = double.tryParse(_capCtrl.text.trim());
    final day = double.tryParse(_dailyCtrl.text.trim());
    final warn = int.tryParse(_warnCtrl.text.trim());
    if (r != null && r != c.resetDay) n++;
    if (cap != null && (cap - c.capGb).abs() > 0.001) n++;
    if (day != null && (day - c.dailyGb).abs() > 0.001) n++;
    if (warn != null && warn != c.warnPct) n++;
    if (_overAction != c.overLimitAction) n++;
    return n;
  }

  Future<void> _submitDirty(TrafficCardBinding c) async {
    final r = int.tryParse(_resetCtrl.text.trim());
    final cap = double.tryParse(_capCtrl.text.trim());
    final day = double.tryParse(_dailyCtrl.text.trim());
    final warn = int.tryParse(_warnCtrl.text.trim());
    if (r == null || cap == null || day == null || warn == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请检查输入的数字格式')),
      );
      return;
    }
    final conn = ref.read(connectionProvider);
    final res = await ref.read(trafficLedgerProvider.notifier).saveQuota(
          resetDay: r != c.resetDay ? r : null,
          capGb: (cap - c.capGb).abs() > 0.001 ? cap : null,
          dailyGb: (day - c.dailyGb).abs() > 0.001 ? day : null,
          warnPct: warn != c.warnPct ? warn : null,
          overLimitAction: _overAction != c.overLimitAction ? _overAction : null,
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
        );
    if (!mounted) return;
    if (res.ok) setState(() => _dirty = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final st = ref.watch(trafficLedgerProvider);
    final ctrl = ref.read(trafficLedgerProvider.notifier);
    _syncFromCard(st);
    final c = st.card;
    final hasPartial = c != null &&
        (c.trafficPending.isNotEmpty ||
            c.trafficArchivePending ||
            st.partialNotice != null);
    final dirtyN = _dirtyCount(c);
    final standbyBlocked = st.sim2StandbyProtected != false;

    return Scaffold(
      appBar: AppBar(
        title: const Text('流量账本与配额'),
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
                  if (st.notice != null)
                    _banner(const Color(0xFF10B981), Icons.check_circle_outline, st.notice!),
                  if (st.loading && c == null)
                    const Padding(
                      padding: EdgeInsets.all(32),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (c != null) ...[
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              c.displayTitle,
                              style: const TextStyle(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '今日 ${formatBytes(c.todayBytes)}',
                                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                  ),
                                ),
                                Text(
                                  c.capBytes > 0
                                      ? '周期 ${formatBytes(c.cycleBytes)} / ${formatBytes(c.capBytes)}'
                                      : '周期 ${formatBytes(c.cycleBytes)}（不限）',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: LinearProgressIndicator(
                                value: c.capBytes > 0 ? c.usageRatio : null,
                                minHeight: 7,
                                color: c.capBytes > 0 && c.cycleBytes >= c.capBytes
                                    ? const Color(0xFFFB7185)
                                    : const Color(0xFF22D3EE),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '重置日：每月 ${c.resetDay} 日 · 周期剩余 ${c.daysLeft} 天',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (!st.bindingVerified)
                      _banner(
                        const Color(0xFFF59E0B),
                        Icons.warning_amber_rounded,
                        '当前网卡与活动 SIM 账本未确认一致，已禁用保存以免写错卡片配额。',
                      ),
                    if (hasPartial)
                      Card(
                        color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Row(
                                children: [
                                  Icon(Icons.sync_problem_rounded,
                                      size: 18, color: Color(0xFFF59E0B)),
                                  SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      '部分配额策略待同步（勿整表重复覆盖）',
                                      style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                        color: Color(0xFFF59E0B),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (st.partialNotice != null) ...[
                                const SizedBox(height: 4),
                                Text(st.partialNotice!, style: const TextStyle(fontSize: 12)),
                              ],
                              if (c.retryablePending.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: [
                                    for (final f in c.retryablePending)
                                      Chip(
                                        visualDensity: VisualDensity.compact,
                                        label: Text('待同步: $f', style: const TextStyle(fontSize: 11)),
                                      ),
                                  ],
                                ),
                              ],
                              if (c.unsupportedPending.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: [
                                    for (final f in c.unsupportedPending)
                                      Chip(
                                        visualDensity: VisualDensity.compact,
                                        label: Text('需核对(Web): $f', style: const TextStyle(fontSize: 11)),
                                      ),
                                  ],
                                ),
                              ],
                              if (c.trafficArchivePending) ...[
                                const SizedBox(height: 6),
                                const Text(
                                  '• 历史流量归档未完成（超额自动切卡已暂停）',
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
                                ),
                              ],
                              const SizedBox(height: 8),
                              if (c.retryablePending.isNotEmpty)
                                OutlinedButton.icon(
                                  onPressed: (st.busy || !st.bindingVerified)
                                      ? null
                                      : () async {
                                          final r = await ctrl.saveQuota(retryPendingOnly: true);
                                          if (!mounted) return;
                                          ScaffoldMessenger.of(this.context)
                                              .showSnackBar(SnackBar(content: Text(r.message)));
                                        },
                                  icon: const Icon(Icons.replay_rounded, size: 16),
                                  label: const Text('仅重试待同步项'),
                                )
                              else
                                const Text(
                                  '当前无可直接重提的表单字段，请刷新或在 Web 控制台核对归档/非表单项。',
                                  style: TextStyle(fontSize: 11),
                                ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                    _sectionTitle('配额与保护策略（仅提交修改项）'),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: _resetCtrl,
                                    keyboardType: TextInputType.number,
                                    onChanged: (_) => setState(() => _dirty = true),
                                    decoration: const InputDecoration(
                                      labelText: '每月重置日 (1~31)',
                                      border: OutlineInputBorder(),
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: TextField(
                                    controller: _warnCtrl,
                                    keyboardType: TextInputType.number,
                                    onChanged: (_) => setState(() => _dirty = true),
                                    decoration: const InputDecoration(
                                      labelText: '预警阈值 (%)',
                                      border: OutlineInputBorder(),
                                      isDense: true,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: _capCtrl,
                                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                    onChanged: (_) => setState(() => _dirty = true),
                                    decoration: const InputDecoration(
                                      labelText: '月度限额 GB (0不限)',
                                      border: OutlineInputBorder(),
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: TextField(
                                    controller: _dailyCtrl,
                                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                    onChanged: (_) => setState(() => _dirty = true),
                                    decoration: const InputDecoration(
                                      labelText: '单日限额 GB (0不限)',
                                      border: OutlineInputBorder(),
                                      isDense: true,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            DropdownButtonFormField<String>(
                              value: _overAction,
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: '超额执行动作',
                                helperText: standbyBlocked
                                    ? '双待保护期间或状态未知时不可启用自动切卡'
                                    : null,
                                border: const OutlineInputBorder(),
                                isDense: true,
                              ),
                              items: [
                                const DropdownMenuItem(
                                  value: 'none',
                                  child: Text('仅预警（不断网）'),
                                ),
                                const DropdownMenuItem(
                                  value: 'cut_data',
                                  child: Text('超额自动断开移动数据'),
                                ),
                                DropdownMenuItem(
                                  value: 'switch_sim',
                                  enabled: !standbyBlocked || _overAction == 'switch_sim',
                                  child: Text(
                                    standbyBlocked ? '超额切备用卡（双待保护禁用）' : '超额自动切至备用 SIM',
                                  ),
                                ),
                              ],
                              onChanged: (v) {
                                if (v == null) return;
                                setState(() {
                                  _overAction = v;
                                  _dirty = true;
                                });
                              },
                            ),
                            const SizedBox(height: 12),
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                onPressed: (st.busy || !st.bindingVerified || dirtyN == 0)
                                    ? null
                                    : () => _submitDirty(c),
                                icon: const Icon(Icons.save_outlined, size: 18),
                                label: Text(
                                  dirtyN > 0 ? '保存已修改项 ($dirtyN)' : '暂无修改',
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  _sectionTitle('历史每日用量'),
                  Card(
                    child: st.days.isEmpty
                        ? const Padding(
                            padding: EdgeInsets.all(16),
                            child: Center(child: Text('暂无历史流量记录')),
                          )
                        : Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              children: [
                                const Row(
                                  children: [
                                    Expanded(flex: 3, child: Text('日期', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold))),
                                    Expanded(flex: 2, child: Text('下行', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold))),
                                    Expanded(flex: 2, child: Text('上行', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold))),
                                    Expanded(flex: 2, child: Text('总计', textAlign: TextAlign.end, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold))),
                                  ],
                                ),
                                const Divider(),
                                for (final d in st.days)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 4),
                                    child: Row(
                                      children: [
                                        Expanded(flex: 3, child: Text(d.date, style: const TextStyle(fontSize: 12))),
                                        Expanded(flex: 2, child: Text(formatBytes(d.rxBytes), style: const TextStyle(fontSize: 11, color: Color(0xFF22D3EE)))),
                                        Expanded(flex: 2, child: Text(formatBytes(d.txBytes), style: const TextStyle(fontSize: 11, color: Color(0xFF818CF8)))),
                                        Expanded(flex: 2, child: Text(formatBytes(d.totalBytes), textAlign: TextAlign.end, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFF34D399)))),
                                      ],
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

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.bold,
                color: const Color(0xFF06B6D4),
              ),
        ),
      );

  Widget _banner(Color color, IconData icon, String text) => Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: const TextStyle(fontSize: 12))),
          ],
        ),
      );
}
