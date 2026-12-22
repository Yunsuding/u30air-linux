import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_build_info.dart';
import '../../core/models/device_profile.dart';
import '../../core/models/overview_models.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';
import '../overview/overview_controller.dart';
import '../update/update_controller.dart';
import '../update/update_sheet.dart';

class MorePage extends ConsumerStatefulWidget {
  const MorePage({
    super.key,
    required this.isDark,
    required this.onToggleTheme,
    this.themeMode,
    this.onSelectThemeMode,
    required this.onOpenConfig,
    required this.onOpenPowerCpu,
    required this.onOpenDeviceOps,
    this.onOpenWifi,
    this.onOpenTraffic,
    this.onOpenCellular,
    this.onOpenPush,
  });

  final bool isDark;
  final VoidCallback onToggleTheme;
  final ThemeMode? themeMode;
  final ValueChanged<ThemeMode>? onSelectThemeMode;
  final VoidCallback onOpenConfig;
  final VoidCallback onOpenPowerCpu;
  final VoidCallback onOpenDeviceOps;
  final VoidCallback? onOpenWifi;
  final VoidCallback? onOpenTraffic;
  final VoidCallback? onOpenCellular;
  final VoidCallback? onOpenPush;

  @override
  ConsumerState<MorePage> createState() => _MorePageState();
}

class _MorePageState extends ConsumerState<MorePage> {
  bool _changingPassword = false;

  Future<void> _showChangePasswordDialog() async {
    if (_changingPassword) return;
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    if (!conn.isAuthenticated || devId.isEmpty) return;

    final oldCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String oldPwd = '';
    String newPwd = '';
    String confirmPwd = '';
    bool? submit;
    try {
      var submitting = false;
      String? inlineError;
      submit = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlg) => AlertDialog(
            title: const Text('修改设备登录密码'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '修改后其他设备会话将被撤销。如遇断线请使用新密码（若未生效则用原密码）重新登录，切勿重复提交。',
                    style: TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: oldCtrl,
                    obscureText: true,
                    enabled: !submitting,
                    onChanged: (_) {
                      if (inlineError != null) setDlg(() => inlineError = null);
                    },
                    decoration: const InputDecoration(
                      labelText: '当前密码',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: newCtrl,
                    obscureText: true,
                    enabled: !submitting,
                    onChanged: (_) {
                      if (inlineError != null) setDlg(() => inlineError = null);
                    },
                    decoration: const InputDecoration(
                      labelText: '新密码（6~128 位）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: confirmCtrl,
                    obscureText: true,
                    enabled: !submitting,
                    onChanged: (_) {
                      if (inlineError != null) setDlg(() => inlineError = null);
                    },
                    decoration: const InputDecoration(
                      labelText: '确认新密码',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  if (inlineError != null) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        inlineError!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFFB7185),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: submitting ? null : () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: submitting
                    ? null
                    : () {
                        final cur = oldCtrl.text;
                        final next = newCtrl.text;
                        final confirm = confirmCtrl.text;
                        String? err;
                        if (cur.isEmpty) {
                          err = '请输入当前密码';
                        } else if (next.length < 6 || next.length > 128) {
                          err = '新密码长度需为 6~128 位';
                        } else if (next != confirm) {
                          err = '两次输入的新密码不一致';
                        } else if (next == cur) {
                          err = '新密码不能与当前密码相同';
                        }
                        if (err != null) {
                          setDlg(() => inlineError = err);
                          return;
                        }
                        setDlg(() {
                          inlineError = null;
                          submitting = true;
                        });
                        Navigator.pop(ctx, true);
                      },
                child: const Text('确认修改'),
              ),
            ],
          ),
        ),
      );
      if (submit == true) {
        oldPwd = oldCtrl.text;
        newPwd = newCtrl.text;
        confirmPwd = confirmCtrl.text;
      }
    } finally {
      oldCtrl.clear();
      newCtrl.clear();
      confirmCtrl.clear();
      oldCtrl.dispose();
      newCtrl.dispose();
      confirmCtrl.dispose();
    }

    if (submit != true || !mounted) {
      oldPwd = '';
      newPwd = '';
      confirmPwd = '';
      return;
    }

    final live = ref.read(connectionProvider);
    if (!live.isAuthenticated ||
        live.activeDeviceId != devId ||
        live.sessionEpoch != epoch) {
      oldPwd = '';
      newPwd = '';
      confirmPwd = '';
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消修改密码')),
      );
      return;
    }

    setState(() => _changingPassword = true);
    try {
      final res = await ref.read(connectionProvider.notifier).changePassword(
            oldPassword: oldPwd,
            newPassword: newPwd,
            confirmPassword: confirmPwd,
            expectedDeviceId: devId,
            expectedEpoch: epoch,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message)),
      );
    } finally {
      oldPwd = '';
      newPwd = '';
      confirmPwd = '';
      if (mounted) {
        setState(() => _changingPassword = false);
      } else {
        _changingPassword = false;
      }
    }
  }

  Future<void> _openWebConsole() async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final ep = conn.activeEndpoint;
    final uri = ep?.parsedUri;
    if (ep == null || uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      widget.onOpenConfig();
      return;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前接入地址协议不受支持，请在配置中心修正')),
      );
      return;
    }
    final epId = ep.id;
    final uriText = uri.toString();
    final isPlainHttp = scheme == 'http';
    final isHttpsMetaMismatch =
        scheme == 'https' && ep.trustLevel == EndpointTrustLevel.manualLanHttp;
    if (isPlainHttp || isHttpsMetaMismatch) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(isPlainHttp ? '明文 HTTP 风险提示' : '连接配置元数据不一致'),
          content: Text(
            isPlainHttp
                ? '当前接入地址（$uriText）使用明文 HTTP，将在系统浏览器中打开。确定继续？'
                : '当前接入地址（$uriText）实际使用 HTTPS，但连接配置仍标记为“局域网明文 HTTP”。建议前往配置中心修正，或确认后继续打开。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('继续打开'),
            ),
          ],
        ),
      );
      if (proceed != true || !mounted) return;
      final live = ref.read(connectionProvider);
      final liveEp = live.activeEndpoint;
      final liveUri = liveEp?.parsedUri;
      if (live.activeDeviceId != devId ||
          live.sessionEpoch != epoch ||
          liveEp == null ||
          liveEp.id != epId ||
          liveUri?.toString() != uriText) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('接入地址或设备会话已变化，已取消打开浏览器')),
        );
        return;
      }
    }
    final ok = await ref.read(externalBrowserBridgeProvider).openUrl(uri);
    if (!mounted || ok) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('无法唤起系统浏览器，请手动访问：$uriText')),
    );
  }

  void _showAboutDialog() {
    showAboutDialog(
      context: context,
      applicationName: 'U30Air',
      applicationVersion: AppBuildInfo.displayVersion,
      applicationIcon: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.asset(
          'assets/branding/u30air_icon_1024.png',
          width: 52,
          height: 52,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: const Color(0xFF0B1220),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: const Color(0xFF06B6D4).withValues(alpha: 0.45),
              ),
            ),
            child: const Icon(Icons.router_rounded, color: Color(0xFF22D3EE)),
          ),
        ),
      ),
      children: const [
        Text(
          '专为 ZTE U30 Air (Ubuntu 24.04 ARM64) 打造的轻量原生控制台，支持 HTTPS 指纹钉扎、双卡热切、eSIM 写卡与 VoWiFi 通信。',
          style: TextStyle(fontSize: 12),
        ),
      ],
    );
  }

  Widget _groupHeader(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.bold,
              color: const Color(0xFF06B6D4),
            ),
      ),
    );
  }

  Widget _trailingSummary(
    BuildContext context,
    String? summary, {
    IconData icon = Icons.chevron_right_rounded,
  }) {
    final scheme = Theme.of(context).colorScheme;
    if (summary == null || summary.isEmpty) {
      return Icon(icon, size: icon == Icons.open_in_new_rounded ? 18 : 24);
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 112),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w500,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const SizedBox(width: 2),
        Icon(icon, size: icon == Icons.open_in_new_rounded ? 18 : 22),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final updateState = ref.watch(appUpdateProvider);
    final snap =
        conn.isAuthenticated ? ref.watch(latestOverviewSnapshotProvider) : null;
    final canChangePwd = conn.isAuthenticated && !_changingPassword;
    final cellularSummary = snap == null
        ? null
        : [
            if (snap.activeSimSlot > 0) 'SIM ${snap.activeSimSlot}',
            if (snap.cellularQos.band.isNotEmpty) snap.cellularQos.band,
            if (snap.cellularQos.rsrp != null)
              '${snap.cellularQos.rsrp!.toStringAsFixed(0)}dBm',
          ].join(' · ');
    final batterySummary = (snap != null && snap.battery.capacity != null)
        ? '${snap.battery.capacity}% · 限${snap.battery.chargeLimit}%'
        : null;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        _groupHeader('网络与连接'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.wifi_tethering_rounded, color: Color(0xFF06B6D4)),
                title: const Text('Wi-Fi 热点与终端'),
                subtitle: const Text('SoftAP 频段信道 / 已连接终端踢出与拉黑'),
                trailing: _trailingSummary(
                  context,
                  snap != null ? '${snap.wifiClientsCount} 台在线' : null,
                ),
                onTap: widget.onOpenWifi,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.data_usage_rounded, color: Color(0xFF22D3EE)),
                title: const Text('流量账本与配额'),
                subtitle: const Text('按 ICCID 独立计费 / 月日限额 / 部分同步重试'),
                trailing: _trailingSummary(
                  context,
                  snap != null
                      ? '今日 ${formatBytes(snap.traffic.todayTotalBytes)}'
                      : null,
                ),
                onTap: widget.onOpenTraffic,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.sim_card_outlined, color: Color(0xFF10B981)),
                title: const Text('蜂窝网络与双卡'),
                subtitle: const Text('热切闪切 / 双卡双待 / 分槽 APN / 锁频与飞行模式'),
                trailing: _trailingSummary(context, cellularSummary),
                onTap: widget.onOpenCellular,
              ),
            ],
          ),
        ),
        _groupHeader('电源、通信与维护'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.thermostat_rounded, color: Color(0xFFFBBF24)),
                title: const Text('电源、温控与 CPU 调优'),
                subtitle: const Text('8 路温度矩阵 / 60%·80% 限充 / Eco 档 / RPS / ZRAM'),
                trailing: _trailingSummary(context, batterySummary),
                onTap: widget.onOpenPowerCpu,
              ),
              if (widget.onOpenPush != null) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.notifications_active_outlined, color: Color(0xFF818CF8)),
                  title: const Text('消息转发与推送'),
                  subtitle: const Text('Bark / Webhook / Telegram / PushPlus / SMTP'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: widget.onOpenPush,
                ),
              ],
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.build_circle_outlined, color: Color(0xFF34D399)),
                title: const Text('设备维护'),
                subtitle: const Text('蓝牙服务 / 日志清理 / 释放页缓存 / 终端入口'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: widget.onOpenDeviceOps,
              ),
            ],
          ),
        ),
        _groupHeader('接入、安全与偏好'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.hub_outlined, color: Color(0xFF06B6D4)),
                title: const Text('接口与多设备配置中心'),
                subtitle: const Text('自有域名 HTTPS / :8443 指纹钉扎 / 自定义反代头'),
                trailing: _trailingSummary(
                  context,
                  conn.devices.isNotEmpty ? '${conn.devices.length} 台' : null,
                ),
                onTap: widget.onOpenConfig,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.password_rounded, color: Color(0xFF818CF8)),
                title: const Text('修改设备登录密码'),
                subtitle: Text(
                  _changingPassword
                      ? '正在提交改密请求，请稍候…'
                      : (conn.isAuthenticated ? '单次安全提交，不自动重放' : '需先登录设备'),
                ),
                enabled: canChangePwd,
                onTap: canChangePwd ? _showChangePasswordDialog : null,
              ),
              const Divider(height: 1),
              if (widget.onSelectThemeMode != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            widget.isDark
                                ? Icons.dark_mode_outlined
                                : Icons.light_mode_outlined,
                            size: 20,
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text('外观主题', style: TextStyle(fontSize: 15)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<ThemeMode>(
                          showSelectedIcon: false,
                          segments: const [
                            ButtonSegment(
                              value: ThemeMode.system,
                              label: Text('跟随系统'),
                            ),
                            ButtonSegment(
                              value: ThemeMode.light,
                              label: Text('浅色'),
                            ),
                            ButtonSegment(
                              value: ThemeMode.dark,
                              label: Text('深色'),
                            ),
                          ],
                          selected: {
                            widget.themeMode ??
                                (widget.isDark
                                    ? ThemeMode.dark
                                    : ThemeMode.light),
                          },
                          onSelectionChanged: (s) =>
                              widget.onSelectThemeMode!(s.first),
                        ),
                      ),
                    ],
                  ),
                )
              else
                SwitchListTile(
                  secondary: Icon(
                    widget.isDark
                        ? Icons.dark_mode_outlined
                        : Icons.light_mode_outlined,
                  ),
                  title: const Text('暗黑主题'),
                  subtitle: const Text('默认深空黑青配色，支持浅色切换'),
                  value: widget.isDark,
                  onChanged: (_) => widget.onToggleTheme(),
                ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.open_in_browser_rounded),
                title: const Text('打开完整 Web 控制台（兜底）'),
                subtitle: const Text('访问 AT 终端、备份导入导出等低频高级功能'),
                trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                onTap: _openWebConsole,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(
                  Icons.system_update_rounded,
                  color: Color(0xFF06B6D4),
                ),
                title: const Text('检查更新'),
                subtitle: Text(
                  updateState.hasUpdate && updateState.manifest != null
                      ? '发现新版本 ${updateState.manifest!.displayVersion}'
                      : '当前 ${updateState.displayCurrentVersion}',
                ),
                trailing: updateState.hasUpdate && updateState.manifest != null
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF06B6D4)
                                  .withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '新 ${updateState.manifest!.displayVersion}',
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF06B6D4),
                              ),
                            ),
                          ),
                          const SizedBox(width: 2),
                          const Icon(Icons.chevron_right_rounded, size: 22),
                        ],
                      )
                    : _trailingSummary(
                        context,
                        updateState.displayCurrentVersion,
                      ),
                onTap: () => showAppUpdateSheet(context, ref),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: const Text('关于 U30Air'),
                subtitle: const Text('版本信息与架构说明'),
                trailing: _trailingSummary(context, AppBuildInfo.displayVersion),
                onTap: _showAboutDialog,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
