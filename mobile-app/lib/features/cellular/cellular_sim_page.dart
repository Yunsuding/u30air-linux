import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import '../../core/widgets/u30_ui.dart';
import '../more/device_ops_controller.dart';
import '../overview/overview_controller.dart';
import 'cellular_controller.dart';
import 'signal_trend_card.dart';

part 'cellular_radio_sections.dart';

class CellularSimPage extends ConsumerStatefulWidget {
  const CellularSimPage({super.key});

  @override
  ConsumerState<CellularSimPage> createState() => _CellularSimPageState();
}

class _CellularSimPageState extends ConsumerState<CellularSimPage> {
  final _apnCtrl = TextEditingController();
  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  String _pdp = 'IPV4V6';
  String _auth = 'none';
  bool _roaming = true;
  bool _apnDirty = false;
  int _syncedApnVer = -1;

  String _mode = 'auto';
  final Set<String> _nrSelected = {'41', '78', '28', '1'};
  final Set<String> _lteSelected = {'1', '3', '5', '8', '34', '39', '40', '41'};
  int _syncedLockVer = -1;
  Timer? _signalTimer;

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted && ref.read(connectionProvider).isAuthenticated) {
        ref.read(cellularProvider.notifier).refreshAll();
        ref.read(overviewProvider.notifier).refreshOverview();
        _signalTimer?.cancel();
        _signalTimer = Timer.periodic(const Duration(seconds: 4), (_) {
          if (mounted &&
              ref.read(connectionProvider).isAuthenticated &&
              ref.read(appLifecycleProvider)) {
            ref.read(overviewProvider.notifier).refreshOverview();
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _signalTimer?.cancel();
    _signalTimer = null;
    _apnCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  void _syncForms(CellularPageState st) {
    if (st.apn.isComplete && !_apnDirty && st.apnVersion != _syncedApnVer) {
      _syncedApnVer = st.apnVersion;
      _apnCtrl.text = st.apn.apn;
      _userCtrl.text = st.apn.user;
      _passCtrl.clear();
      _pdp = st.apn.pdp!;
      _auth = st.apn.auth!;
      _roaming = st.apn.roaming!;
    }
    if (st.bandLock.known && st.bandLockVersion != _syncedLockVer) {
      _syncedLockVer = st.bandLockVersion;
      if (st.bandLock.modeKnown) _mode = st.bandLock.mode;
      _nrSelected
        ..clear()
        ..addAll(st.bandLock.nrLocked.isEmpty
            ? kNrBandOptions.map((e) => e.value)
            : st.bandLock.nrLocked.split(',').where((e) => e.isNotEmpty));
      _lteSelected
        ..clear()
        ..addAll(st.bandLock.lteLocked.isEmpty
            ? kLteBandOptions.map((e) => e.value)
            : st.bandLock.lteLocked.split(',').where((e) => e.isNotEmpty));
    }
  }

  Future<({String deviceId, int epoch})?> _confirmForSession(
    String title,
    String body, {
    bool danger = false,
  }) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    if (!conn.isAuthenticated || devId.isEmpty) return null;
    final ok = await showDialog<bool>(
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
            style: danger
                ? FilledButton.styleFrom(backgroundColor: const Color(0xFFEF4444))
                : null,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return null;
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

  void _updateUi(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final ops = ref.watch(deviceOpsProvider);
    final st = ref.watch(cellularProvider);
    final sigData = ref.watch(
      overviewProvider.select(
        (s) => (qos: s.snapshot?.cellularQos, history: s.signalHistory),
      ),
    );
    final ctrl = ref.read(cellularProvider.notifier);
    final opsCtrl = ref.read(deviceOpsProvider.notifier);
    _syncForms(st);

    final anyBusy = ops.busy || st.busy;
    final sb = ops.sim2Standby;
    final apnSlot = st.selectedApnSlot;
    final apnLocked = apnSlot == 2 && ops.sim2StandbyProtected != false;

    return Scaffold(
      appBar: AppBar(
        title: const Text('蜂窝网络与双卡'),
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
                    _cellBanner(const Color(0xFFFB7185), Icons.error_outline, st.error!),
                  if (ops.error != null)
                    _cellBanner(const Color(0xFFFB7185), Icons.error_outline, ops.error!),
                  if (st.notice != null)
                    _cellBanner(const Color(0xFF10B981), Icons.check_circle_outline, st.notice!),
                  if (ops.switchRunning)
                    _buildSwitchBanner(ops, opsCtrl, anyBusy)
                  else if (ops.switchStatusUnknown)
                    _cellBanner(
                      const Color(0xFFF59E0B),
                      Icons.warning_amber_rounded,
                      '未能确认切卡状态，已暂时禁用切卡与探测，正在自动重试查询…',
                    ),
                  CellularSignalTrendCard(
                    qos: sigData.qos,
                    history: sigData.history,
                    onSampleNow: conn.isAuthenticated
                        ? () => ref
                            .read(overviewProvider.notifier)
                            .refreshOverview(force: true)
                        : null,
                  ),
                  _cellSectionTitle('双卡热切与探测 (SIM)'),
                  if (ops.sim2StandbyProtected != false)
                    _cellBanner(
                      const Color(0xFFF59E0B),
                      Icons.shield_outlined,
                      ops.sim2StandbyProtected == true
                          ? 'SIM 2 处于双待保护模式，已暂停切卡、闪切与副卡 APN 修改。'
                          : '未能确认 SIM 2 双待保护状态，已暂停切卡与副卡修改，请刷新核实。',
                    ),
                  if (ops.loading && ops.simSlots.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(16),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (!ops.simKnown && ops.simSlots.isEmpty)
                    const Card(
                      child: ListTile(
                        leading: Icon(Icons.help_outline_rounded, color: Color(0xFFF59E0B)),
                        title: Text('未能读取 SIM 卡状态（状态未知），请下拉刷新'),
                      ),
                    )
                  else
                    for (final s in ops.simSlots) _buildSimCard(s, ops, opsCtrl, anyBusy),
                  const SizedBox(height: 8),
                  _buildStandbyCard(sb, ctrl, anyBusy),
                  const SizedBox(height: 10),
                  _cellSectionTitle('移动数据与分卡槽 APN'),
                  _buildDataAndApnCard(st, ctrl, apnSlot, apnLocked, anyBusy),
                  const SizedBox(height: 10),
                  _buildHighRiskRadioSection(context, ops, st, ctrl, anyBusy),
                ],
              ),
            ),
    );
  }

  Widget _buildSwitchBanner(
    DeviceOpsState ops,
    DeviceOpsController opsCtrl,
    bool anyBusy,
  ) {
    return Card(
      color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
      child: ListTile(
        leading: const SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        title: Text(
          ops.switchStatusUnknown
              ? '切卡状态待核实 · ${ops.switchPhase}'
              : '切卡进行中 · ${ops.switchPhase}',
        ),
        subtitle: Text(
          ops.switchStatusUnknown
              ? '暂时无法查询切卡进度，切勿重复切卡或断电'
              : (ops.switchMsg.isNotEmpty ? ops.switchMsg : '请勿断电或拔卡'),
        ),
        trailing: ops.switchIsFlash
            ? TextButton(
                onPressed: (anyBusy || ops.switchStatusUnknown)
                    ? null
                    : () async {
                        final c = ref.read(connectionProvider);
                        final r = await opsCtrl.cancelFlashSwitch(
                          expectedDeviceId: c.activeDeviceId,
                          expectedEpoch: c.sessionEpoch,
                        );
                        _snack(r.message);
                      },
                child: const Text('提前切回'),
              )
            : null,
      ),
    );
  }

  Widget _buildSimCard(
    SimSlotSummary s,
    DeviceOpsState ops,
    DeviceOpsController opsCtrl,
    bool anyBusy,
  ) {
    final disabledSwitch = anyBusy ||
        ops.switchRunning ||
        ops.switchStatusUnknown ||
        ops.sim2StandbyProtected != false;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                U30IconBadge(
                  icon: s.active
                      ? Icons.sim_card_rounded
                      : Icons.sim_card_outlined,
                  color: s.active
                      ? const Color(0xFF34D399)
                      : const Color(0xFF94A3B8),
                  size: 32,
                  iconSize: 17,
                  radius: 9,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    s.title,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (s.active)
                  const U30StatusPill(
                    text: '当前数据卡',
                    color: Color(0xFF34D399),
                    fontSize: 10.5,
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              [
                if (s.iface.isNotEmpty) s.iface,
                if (s.cpin.isNotEmpty) 'CPIN ${s.cpin}',
                if (s.iccidMasked.isNotEmpty) s.iccidMasked,
                if (s.isEuicc) 'eUICC',
              ].join(' · '),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton(
                  onPressed: (!s.isValidSlot || anyBusy || ops.switchRunning || ops.switchStatusUnknown)
                      ? null
                      : () async {
                          final c = ref.read(connectionProvider);
                          final r = await opsCtrl.probeSimSlot(
                            s.slot!,
                            expectedDeviceId: c.activeDeviceId,
                            expectedEpoch: c.sessionEpoch,
                          );
                          _snack(r.message);
                        },
                  child: const Text('无损探测'),
                ),
                if (!s.active && s.isValidSlot) ...[
                  FilledButton.tonal(
                    onPressed: disabledSwitch
                        ? null
                        : () async {
                            final t = await _confirmForSession(
                              '切换数据卡至 SIM ${s.slot}',
                              '切换期间蜂窝网络将短暂中断，若 60 秒内未恢复将自动回滚原卡。是否继续？',
                            );
                            if (t == null) return;
                            final r = await opsCtrl.switchSim(
                              s.slot!,
                              expectedDeviceId: t.deviceId,
                              expectedEpoch: t.epoch,
                            );
                            _snack(r.message);
                          },
                    child: const Text('热切为主卡'),
                  ),
                  OutlinedButton(
                    onPressed: disabledSwitch
                        ? null
                        : () async {
                            final t = await _confirmForSession(
                              '闪切接码（SIM ${s.slot}）',
                              '临时切至 SIM ${s.slot} 接收短信后自动切回主卡。是否继续？',
                            );
                            if (t == null) return;
                            final r = await opsCtrl.switchSim(
                              s.slot!,
                              flash: true,
                              expectedDeviceId: t.deviceId,
                              expectedEpoch: t.epoch,
                            );
                            _snack(r.message);
                          },
                    child: const Text('闪切接码'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStandbyCard(
    Sim2StandbyInfo? sb,
    CellularController ctrl,
    bool anyBusy,
  ) {
    final currentText = sb?.active == null
        ? '未知'
        : (sb!.active! ? '双卡双待（保护中）' : '普通单卡数据');
    final nextText = sb?.enabled == null
        ? '未知'
        : (sb!.enabled! ? '双卡双待' : '普通模式');
    final canToggle = sb?.canToggle == true && !anyBusy;
    final willEnable = !(sb?.enabled ?? false);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('双卡双待（下次开机生效）', style: TextStyle(fontWeight: FontWeight.bold)),
                ),
                FilledButton.tonal(
                  onPressed: !canToggle
                      ? null
                      : () async {
                          final t = await _confirmForSession(
                            willEnable ? '下次开机启用双卡双待？' : '下次开机关闭双卡双待？',
                            willEnable
                                ? '将固定 SIM 1 上网，SIM 2 只驻网不拨号。保存时不会切卡或重启，将在下次正常开机生效。'
                                : '保存时不会切卡或重启，将在下次正常开机恢复普通模式。',
                          );
                          if (t == null) return;
                          final r = await ctrl.setSim2Standby(willEnable);
                          _snack(r.message);
                        },
                  child: Text(willEnable ? '下次启用' : '下次关闭'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text('本次开机（当前生效）：$currentText', style: const TextStyle(fontSize: 12)),
            Text('下次开机（已保存设定）：$nextText', style: const TextStyle(fontSize: 12)),
            if (sb != null) ...[
              const SizedBox(height: 4),
              Text(
                'SIM 2 射频：${sb.radioLabel} · 注册：${sb.registrationLabel} · ${sb.stateLabel}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
