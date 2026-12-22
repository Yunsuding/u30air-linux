import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import '../more/device_ops_controller.dart';
import 'wifi_controller.dart';

class WifiHotspotPage extends ConsumerStatefulWidget {
  const WifiHotspotPage({super.key});

  @override
  ConsumerState<WifiHotspotPage> createState() => _WifiHotspotPageState();
}

class _WifiHotspotPageState extends ConsumerState<WifiHotspotPage> {
  final _ssidCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  bool _obscurePass = true;
  bool _dirty = false;
  int _syncedVersion = -1;
  String _band = '5';
  String _country = 'CN';
  String _channel = 'auto';

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted && ref.read(connectionProvider).isAuthenticated) {
        ref.read(wifiHotspotProvider.notifier).refreshAll();
      }
    });
  }

  @override
  void dispose() {
    _ssidCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  void _syncFromState(WifiHotspotState st) {
    if (!st.wifiKnown || _dirty || st.configVersion == _syncedVersion) return;
    _syncedVersion = st.configVersion;
    _ssidCtrl.text = st.ssid;
    _band = st.band;
    _country = st.country;
    final opts = wifiChannelOptions(_band, _country);
    _channel = opts.any((o) => o.value == st.channel) ? st.channel : 'auto';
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

  Future<void> _onTogglePower(WifiHotspotState st) async {
    final nextOn = !(st.enabled ?? false);
    ({String deviceId, int epoch})? target;
    if (!nextOn) {
      target = await _confirmForSession(
        '关闭 Wi-Fi 热点？',
        '关闭 Wi-Fi 热点会立即断开所有直连终端；若无 Tailscale / 自有域名 HTTPS 等备用入口将无法远程恢复，设备不会自动回滚。确定关闭？',
        danger: true,
      );
      if (target == null) return;
    } else {
      final c = ref.read(connectionProvider);
      target = (deviceId: c.activeDeviceId ?? '', epoch: c.sessionEpoch);
    }
    final res = await ref.read(wifiHotspotProvider.notifier).setPower(
          nextOn,
          expectedDeviceId: target.deviceId,
          expectedEpoch: target.epoch,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
  }

  Future<void> _onSaveConfig() async {
    final target = await _confirmForSession(
      '保存并重启 Wi-Fi 热点？',
      '保存后热点将重启约 3 秒并断开现有连接；若修改 SSID/密码且无其他接入路径需手动重连，设备不会自动回滚且密码无法回读校验。确定保存？',
    );
    if (target == null || !mounted) return;
    final pwd = _passCtrl.text;
    final res = await ref.read(wifiHotspotProvider.notifier).saveConfig(
          ssid: _ssidCtrl.text,
          band: _band,
          channel: _channel,
          country: _country,
          password: pwd,
          expectedDeviceId: target.deviceId,
          expectedEpoch: target.epoch,
        );
    if (!mounted) return;
    if (res.ok) {
      _passCtrl.clear();
      setState(() => _dirty = false);
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final st = ref.watch(wifiHotspotProvider);
    final ops = ref.watch(deviceOpsProvider);
    final ctrl = ref.read(wifiHotspotProvider.notifier);
    final opsCtrl = ref.read(deviceOpsProvider.notifier);
    _syncFromState(st);

    final countryItems = [
      ...kWifiCountryOptions,
      if (!kWifiCountryOptions.any((c) => c.value == _country))
        (value: _country, label: _country),
    ];
    final channelItems = wifiChannelOptions(_band, _country);
    final selectedChannel =
        channelItems.any((o) => o.value == _channel) ? _channel : 'auto';
    final onlineClients = ops.clients.where((c) => !c.blocked).toList();
    final blockedClients = ops.clients.where((c) => c.blocked).toList();
    final enabled = st.enabled == true;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Wi-Fi 热点与终端'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: conn.isAuthenticated ? () => ctrl.refreshAll() : null,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: !conn.isAuthenticated
          ? const Center(child: Text('请先连接并登录设备'))
          : RefreshIndicator(
              onRefresh: () => ctrl.refreshAll(),
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(14),
                children: [
                  if (st.error != null)
                    _banner(const Color(0xFFFB7185), Icons.error_outline, st.error!),
                  if (st.powerOutcomeUnknown)
                    _banner(
                      const Color(0xFFF59E0B),
                      Icons.warning_amber_rounded,
                      '热点状态待核实（设备不会自动回滚），请通过备用路径重连后核对。',
                      actionLabel: '重新读取核对',
                      onAction: () => ctrl.refreshAll(),
                    ),
                  if (st.notice != null)
                    _banner(const Color(0xFF10B981), Icons.check_circle_outline, st.notice!),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        children: [
                          Icon(
                            enabled ? Icons.wifi_tethering_rounded : Icons.wifi_tethering_off_rounded,
                            color: !st.wifiKnown
                                ? const Color(0xFFF59E0B)
                                : (enabled ? const Color(0xFF10B981) : Colors.grey),
                            size: 28,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  !st.wifiKnown
                                      ? '热点状态未知'
                                      : (enabled ? 'Wi-Fi 热点已开启' : 'Wi-Fi 已关闭（5G 蜂窝仍在线）'),
                                  style: const TextStyle(fontWeight: FontWeight.bold),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  !st.wifiKnown
                                      ? '请刷新确认状态后再操作'
                                      : (enabled
                                          ? 'CH ${st.channelLive.isNotEmpty ? st.channelLive : st.channel} · ${st.band}GHz (${st.country})'
                                          : '已休眠省电'),
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                          ),
                          FilledButton.tonal(
                            style: enabled
                                ? FilledButton.styleFrom(
                                    foregroundColor: const Color(0xFFFB7185),
                                  )
                                : null,
                            onPressed: (st.busy || !st.wifiKnown || st.enabled == null)
                                ? null
                                : () => _onTogglePower(st),
                            child: Text(enabled ? '关闭热点' : '开启热点'),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  _sectionTitle('热点参数 (SoftAP)'),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          TextField(
                            controller: _ssidCtrl,
                            onChanged: (_) => setState(() => _dirty = true),
                            decoration: const InputDecoration(
                              labelText: '热点名称 (SSID)',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _passCtrl,
                            obscureText: _obscurePass,
                            onChanged: (_) => setState(() => _dirty = true),
                            decoration: InputDecoration(
                              labelText: 'Wi-Fi 密码',
                              hintText: '保持原密码留空（8~63 位）',
                              border: const OutlineInputBorder(),
                              isDense: true,
                              suffixIcon: IconButton(
                                onPressed: () => setState(() => _obscurePass = !_obscurePass),
                                icon: Icon(_obscurePass ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<String>(
                            value: _band,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: '频段选择',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                            items: const [
                              DropdownMenuItem(value: '5', child: Text('5 GHz（高速抗干扰 · 推荐）')),
                              DropdownMenuItem(value: '2.4', child: Text('2.4 GHz（远距穿墙省电）')),
                            ],
                            onChanged: (v) {
                              if (v == null) return;
                              setState(() {
                                _band = v;
                                _dirty = true;
                                final next = wifiChannelOptions(_band, _country);
                                if (!next.any((o) => o.value == _channel)) _channel = 'auto';
                              });
                            },
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<String>(
                            value: _country,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: '无线国家/地区码',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                            items: countryItems
                                .map((c) => DropdownMenuItem(value: c.value, child: Text(c.label)))
                                .toList(),
                            onChanged: (v) {
                              if (v == null) return;
                              setState(() {
                                _country = v;
                                _dirty = true;
                                final next = wifiChannelOptions(_band, _country);
                                if (!next.any((o) => o.value == _channel)) _channel = 'auto';
                              });
                            },
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<String>(
                            value: selectedChannel,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: '无线信道',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                            items: channelItems
                                .map((c) => DropdownMenuItem(value: c.value, child: Text(c.label)))
                                .toList(),
                            onChanged: (v) {
                              if (v == null) return;
                              setState(() {
                                _channel = v;
                                _dirty = true;
                              });
                            },
                          ),
                          const SizedBox(height: 12),
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              onPressed: (st.busy || !st.wifiKnown) ? null : _onSaveConfig,
                              icon: const Icon(Icons.save_outlined, size: 18),
                              label: const Text('保存并应用热点配置'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  _sectionTitle('已连接终端 (${onlineClients.where((c) => c.online).length} 台在线)'),
                  if (ops.loading && !ops.wifiKnown && ops.clients.isEmpty)
                    const Card(child: ListTile(leading: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)), title: Text('正在读取 Wi-Fi 终端列表…')))
                  else if (!ops.wifiKnown)
                    const Card(child: ListTile(leading: Icon(Icons.help_outline_rounded, color: Color(0xFFF59E0B)), title: Text('未能读取 Wi-Fi 终端列表（状态未知），请下拉刷新')))
                  else if (onlineClients.isEmpty)
                    const Card(child: ListTile(leading: Icon(Icons.devices_other_outlined), title: Text('暂无已连接终端')))
                  else
                    for (final c in onlineClients) _clientCard(c, ops.busy, opsCtrl),
                  const SizedBox(height: 6),
                  Card(
                    child: ExpansionTile(
                      initiallyExpanded: false,
                      leading: const Icon(Icons.block_rounded, color: Color(0xFFFB7185), size: 20),
                      title: Text('黑名单 (${blockedClients.length})', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                      children: blockedClients.isEmpty
                          ? const [Padding(padding: EdgeInsets.all(14), child: Text('暂无被拉黑设备', style: TextStyle(fontSize: 12)))]
                          : [for (final c in blockedClients) _clientCard(c, ops.busy, opsCtrl, inBlocklist: true)],
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  Widget _clientCard(
    WifiClientEntry c,
    bool busy,
    DeviceOpsController opsCtrl, {
    bool inBlocklist = false,
  }) {
    final tile = ListTile(
      leading: Icon(
        c.blocked ? Icons.block_rounded : Icons.wifi_rounded,
        color: c.blocked
            ? const Color(0xFFFB7185)
            : (c.online ? const Color(0xFF10B981) : const Color(0xFF94A3B8)),
      ),
      title: Text(c.displayName, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          c.mac,
          if (c.ip.isNotEmpty) c.ip,
          if (c.signal != null) '${c.signal} dBm',
        ].join(' · '),
        style: const TextStyle(fontSize: 11),
      ),
      trailing: Wrap(
        spacing: 2,
        children: [
          if (!c.blocked && c.online)
            IconButton(
              tooltip: '踢出',
              onPressed: busy ? null : () => _manageClient(opsCtrl, 'kick', c),
              icon: const Icon(Icons.logout_rounded, size: 18),
            ),
          IconButton(
            tooltip: c.blocked ? '解除拉黑' : '拉黑',
            onPressed: busy ? null : () => _manageClient(opsCtrl, c.blocked ? 'unblock' : 'block', c),
            icon: Icon(
              c.blocked ? Icons.lock_open_rounded : Icons.block_rounded,
              size: 18,
              color: c.blocked ? null : const Color(0xFFFB7185),
            ),
          ),
        ],
      ),
    );
    return inBlocklist ? tile : Card(margin: const EdgeInsets.only(bottom: 8), child: tile);
  }

  Future<void> _manageClient(
    DeviceOpsController opsCtrl,
    String action,
    WifiClientEntry c,
  ) async {
    final title = action == 'kick'
        ? '踢出终端'
        : (action == 'unblock' ? '解除拉黑' : '拉黑终端');
    final body = action == 'kick'
        ? '确定断开 ${c.displayName} 的 Wi-Fi 连接？'
        : (action == 'unblock'
            ? '允许 ${c.displayName} 重新接入？'
            : '将 ${c.displayName} 加入黑名单并断开连接？');
    final target = await _confirmForSession(title, body, danger: action == 'block');
    if (target == null || !mounted) return;
    final res = await opsCtrl.manageWifiClient(
      action,
      c.mac,
      expectedDeviceId: target.deviceId,
      expectedEpoch: target.epoch,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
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

  Widget _banner(
    Color color,
    IconData icon,
    String text, {
    String? actionLabel,
    VoidCallback? onAction,
  }) =>
      Container(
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
            if (actionLabel != null && onAction != null)
              TextButton(onPressed: onAction, child: Text(actionLabel, style: const TextStyle(fontSize: 12))),
          ],
        ),
      );
}
