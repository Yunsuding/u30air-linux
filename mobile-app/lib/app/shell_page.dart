import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/device_profile.dart';
import '../core/platform/platform_adapters.dart';
import '../core/routing/deep_link_router.dart';
import '../core/state/connection_controller.dart';
import '../features/cellular/cellular_sim_page.dart';
import '../features/comm/comm_page.dart';
import '../features/comm/sms_controller.dart';
import '../features/comm/vowifi_audio_session.dart';
import '../features/comm/vowifi_controller.dart';
import '../features/config/config_center_sheet.dart';
import '../features/esim/esim_page.dart';
import '../features/more/device_ops_page.dart';
import '../features/more/more_page.dart';
import '../features/overview/overview_page.dart';
import '../features/power/power_page.dart';
import '../features/push/push_center_page.dart';
import '../features/push/push_controller.dart';
import '../features/traffic/traffic_ledger_page.dart';
import '../features/update/update_controller.dart';
import '../features/update/update_sheet.dart';
import '../features/vpn/vpn_page.dart';
import '../features/wifi/wifi_hotspot_page.dart';

class AppShellPage extends ConsumerStatefulWidget {
  const AppShellPage({
    super.key,
    required this.isDark,
    required this.onToggleTheme,
    this.themeMode,
    this.onSelectThemeMode,
  });

  final bool isDark;
  final VoidCallback onToggleTheme;
  final ThemeMode? themeMode;
  final ValueChanged<ThemeMode>? onSelectThemeMode;

  @override
  ConsumerState<AppShellPage> createState() => _AppShellPageState();
}

class _AppShellPageState extends ConsumerState<AppShellPage>
    with WidgetsBindingObserver {
  final PageController _pageController = PageController();
  late final DeepLinkBridge _linkBridge;
  int _tabIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _linkBridge = ref.read(deepLinkBridgeProvider);
    Future.microtask(() async {
      if (!mounted) return;
      ref.read(connectionProvider.notifier).initialize();
      ref.read(appUpdateProvider.notifier).initialize();
      _linkBridge.setLinkListener(_handleDeepLink);
      final initial = await _linkBridge.getInitialLink();
      if (initial != null && mounted) {
        _handleDeepLink(initial);
      }
    });
  }

  void _handleDeepLink(String raw) {
    if (!mounted) return;
    final target = parseU30DeepLink(raw);
    if (target == null) return;
    if (target.commSubTab != null) {
      ref.read(commSubTabProvider.notifier).state = target.commSubTab!;
    }
    _selectTab(target.tabIndex);
  }

  @override
  void dispose() {
    // `ref` is already unusable here (Riverpod throws after unmount).
    _linkBridge.setLinkListener(null);
    WidgetsBinding.instance.removeObserver(this);
    _pageController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // `inactive` only means focus was lost (permission dialog, notification
    // shade, app switcher) while still visible; keep the previous value so an
    // ongoing voice session survives. Real backgrounding reports hidden/paused.
    if (state == AppLifecycleState.inactive) return;
    final resumed = state == AppLifecycleState.resumed;
    ref.read(appLifecycleProvider.notifier).state = resumed;
  }

  void _selectTab(int index) {
    setState(() => _tabIndex = index);
    ref.read(activeTabIndexProvider.notifier).state = index;
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _openConfigCenter() {
    showConfigCenterSheet(context);
  }

  void _openPowerCpuPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const PowerPage()),
    );
  }

  void _openDeviceOpsPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DeviceOpsPage(onOpenWifi: _openWifiHotspotPage),
      ),
    );
  }

  void _openWifiHotspotPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const WifiHotspotPage()),
    );
  }

  void _openTrafficLedgerPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const TrafficLedgerPage()),
    );
  }

  void _openCellularSimPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const CellularSimPage()),
    );
  }

  void _openPushCenterPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const PushCenterPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final dev = conn.activeDevice;
    final ep = conn.activeEndpoint;
    final ping = ep != null ? conn.probeResults[ep.id] : null;
    final hasWarning =
        conn.deviceIdMismatchWarning != null || conn.activePendingWrites.isNotEmpty;

    final smsUnreadRaw = ref.watch(smsInboxProvider.select((s) => s.totalUnread));
    final smsUnread = conn.isAuthenticated ? smsUnreadRaw : 0;
    final updateState = ref.watch(appUpdateProvider);
    final showUpdateBanner =
        updateState.hasUnignoredUpdate && !updateState.bannerDismissed;
    final commSubTab = ref.watch(commSubTabProvider);
    final voActionBusy = ref.watch(vowifiProvider.select((s) => s.actionBusy));
    final ringingLine = conn.isAuthenticated
        ? ref.watch(vowifiProvider.select((s) => s.bundle?.actionableRingingLine))
        : null;
    final ringingCount = conn.isAuthenticated
        ? ref.watch(
            vowifiProvider.select(
              (s) => s.bundle?.actionableRingingLines.length ?? 0,
            ),
          )
        : 0;
    final ringingCall = ringingLine?.activeCall;
    final voAudio = ref.watch(vowifiAudioProvider);
    final activeCallLine = conn.isAuthenticated
        ? ref.watch(
            vowifiProvider.select((s) {
              final b = s.bundle;
              if (b == null) return null;
              for (final l in b.lines) {
                final c = l.activeCall;
                if (c != null && !c.isRinging) return l;
              }
              return null;
            }),
          )
        : null;
    final activeCall = activeCallLine?.activeCall;
    final showActiveCallBar =
        (voAudio.isActive || activeCall != null) &&
            !(_tabIndex == 2 && commSubTab == 1);
    final statusColor = conn.isAuthenticated
        ? (ping != null && !ping.ok
            ? const Color(0xFFFBBF24)
            : const Color(0xFF10B981))
        : (dev != null ? const Color(0xFFF59E0B) : const Color(0xFF06B6D4));

    final titleText = dev == null
        ? 'U30Air Linux · 未连接'
        : (conn.isAuthenticated ? dev.name : '${dev.name} · 未登录');

    final subtitleBits = <String>[];
    if (ep != null) {
      subtitleBits.add(
        ep.trustLevel == EndpointTrustLevel.trustedHttps
            ? '域名HTTPS'
            : (ep.trustLevel == EndpointTrustLevel.pinnedHttps
                ? 'TLS钉扎'
                : (ep.trustLevel == EndpointTrustLevel.trustedTailscale
                    ? 'TS-HTTPS'
                    : 'LAN-HTTP')),
      );
      if (ping != null && ping.ok) {
        subtitleBits.add('${ping.latencyMs}ms');
      } else if (ep.lastLatencyMs != null) {
        subtitleBits.add('${ep.lastLatencyMs}ms');
      }
    }

    final pages = [
      OverviewPage(
        onOpenConfig: _openConfigCenter,
        onJumpTab: _selectTab,
        onOpenPowerCpu: _openPowerCpuPage,
        onOpenTraffic: _openTrafficLedgerPage,
        onOpenWifi: _openWifiHotspotPage,
      ),
      VpnPage(onOpenConfig: _openConfigCenter),
      CommPage(
        onOpenConfig: _openConfigCenter,
        onOpenPush: _openPushCenterPage,
      ),
      EsimPage(onOpenConfig: _openConfigCenter),
      MorePage(
        isDark: widget.isDark,
        themeMode: widget.themeMode,
        onSelectThemeMode: widget.onSelectThemeMode,
        onToggleTheme: widget.onToggleTheme,
        onOpenConfig: _openConfigCenter,
        onOpenPowerCpu: _openPowerCpuPage,
        onOpenDeviceOps: _openDeviceOpsPage,
        onOpenWifi: _openWifiHotspotPage,
        onOpenTraffic: _openTrafficLedgerPage,
        onOpenCellular: _openCellularSimPage,
        onOpenPush: _openPushCenterPage,
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        elevation: 0,
        scrolledUnderElevation: 0,
        title: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _openConfigCenter,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: widget.isDark
                  ? const Color(0xFF131B2B)
                  : const Color(0xFFFFFFFF),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: widget.isDark
                    ? const Color(0xFF1F2B44)
                    : const Color(0xFFE2E8F0),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        titleText,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (subtitleBits.isNotEmpty)
                        Text(
                          subtitleBits.join(' · '),
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                fontSize: 10,
                              ),
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(Icons.keyboard_arrow_down_rounded, size: 17),
              ],
            ),
          ),
        ),
        actions: [
          IconButton(
            tooltip: '接口配置中心',
            onPressed: _openConfigCenter,
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                const Icon(Icons.hub_outlined),
                if (hasWarning)
                  Positioned(
                    right: -2,
                    top: -2,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: Color(0xFFFB7185),
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          if (ringingLine != null &&
              ringingCall != null &&
              !(_tabIndex == 2 && commSubTab == 1 && ringingCount <= 1))
            Material(
              color: const Color(0xFF10B981).withValues(alpha: 0.16),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  children: [
                    const Icon(
                      Icons.ring_volume_rounded,
                      size: 18,
                      color: Color(0xFF10B981),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'VoWiFi 来电：${ringingCall.peer.isNotEmpty ? ringingCall.peer : '未知号码'}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        ref.read(focusedVoWifiCallProvider.notifier).state = (
                          callId: ringingCall.callId,
                          lineId: ringingLine.lineId,
                        );
                        ref.read(commSubTabProvider.notifier).state = 1;
                        _selectTab(2);
                      },
                      child: const Text('查看'),
                    ),
                    TextButton(
                      onPressed: voActionBusy
                          ? null
                          : () async {
                              final res = await ref
                                  .read(vowifiProvider.notifier)
                                  .rejectCall(
                                    callId: ringingCall.callId,
                                    lineId: ringingLine.lineId,
                                  );
                              if (!mounted) return;
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(content: Text(res.message)),
                              );
                            },
                      child: const Text(
                        '拒接',
                        style: TextStyle(color: Color(0xFFFB7185)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (showUpdateBanner && updateState.manifest != null)
            Material(
              color: const Color(0xFF06B6D4).withValues(alpha: 0.14),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Row(
                  children: [
                    const Icon(
                      Icons.system_update_rounded,
                      size: 17,
                      color: Color(0xFF06B6D4),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '发现新版本 ${updateState.manifest!.displayVersion}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton(
                      onPressed: () => showAppUpdateSheet(context, ref),
                      child: const Text('查看'),
                    ),
                    TextButton(
                      onPressed: () => ref
                          .read(appUpdateProvider.notifier)
                          .dismissBannerForSession(),
                      child: const Text('稍后'),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: PageView(
              controller: _pageController,
              onPageChanged: (i) {
                setState(() => _tabIndex = i);
                ref.read(activeTabIndexProvider.notifier).state = i;
                if (i == 2 && ref.read(connectionProvider).isAuthenticated) {
                  ref.read(pushCenterProvider.notifier).refresh(silent: true);
                }
              },
              children: pages,
            ),
          ),
          if (showActiveCallBar)
            Material(
              key: const Key('global-active-call-bar'),
              color: const Color(0xFF065F46).withValues(alpha: 0.92),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: Row(
                  children: [
                    const Icon(
                      Icons.phone_in_talk_rounded,
                      size: 16,
                      color: Color(0xFF6EE7B7),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        () {
                          final peer = activeCall?.peer.trim() ?? '';
                          final label = peer.isNotEmpty ? peer : 'VoWiFi 通话中';
                          final audioTag = voAudio.isActive
                              ? (voAudio.muted ? ' · 已静音' : ' · 语音已连')
                              : '';
                          return '$label$audioTag';
                        }(),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (voAudio.isActive)
                      IconButton(
                        tooltip: voAudio.muted ? '取消静音' : '静音',
                        visualDensity: VisualDensity.compact,
                        color: voAudio.muted
                            ? const Color(0xFFFDE68A)
                            : Colors.white,
                        onPressed: () =>
                            ref.read(vowifiAudioProvider.notifier).toggleMute(),
                        icon: Icon(
                          voAudio.muted
                              ? Icons.mic_off_rounded
                              : Icons.mic_rounded,
                          size: 18,
                        ),
                      ),
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFFA7F3D0),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () {
                        if (activeCallLine != null && activeCall != null) {
                          ref.read(focusedVoWifiCallProvider.notifier).state = (
                            callId: activeCall.callId,
                            lineId: activeCallLine.lineId,
                          );
                        }
                        ref.read(commSubTabProvider.notifier).state = 1;
                        _selectTab(2);
                      },
                      child: const Text('回到通话'),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: widget.isDark
                  ? const Color(0xFF1A253B)
                  : const Color(0xFFE2E8F0),
              width: 1,
            ),
          ),
        ),
        child: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: _selectTab,
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.dashboard_outlined),
            selectedIcon: Icon(Icons.dashboard_rounded),
            label: '概览',
          ),
          const NavigationDestination(
            icon: Icon(Icons.shield_outlined),
            selectedIcon: Icon(Icons.shield_rounded),
            label: 'VPN',
          ),
          NavigationDestination(
            icon: smsUnread > 0
                ? Badge.count(
                    count: smsUnread,
                    child: const Icon(Icons.forum_outlined),
                  )
                : const Icon(Icons.forum_outlined),
            selectedIcon: smsUnread > 0
                ? Badge.count(
                    count: smsUnread,
                    child: const Icon(Icons.forum_rounded),
                  )
                : const Icon(Icons.forum_rounded),
            label: '通信',
          ),
          const NavigationDestination(
            icon: Icon(Icons.sim_card_outlined),
            selectedIcon: Icon(Icons.sim_card_rounded),
            label: 'eSIM',
          ),
          NavigationDestination(
            icon: updateState.hasUnignoredUpdate
                ? const Badge(child: Icon(Icons.tune_outlined))
                : const Icon(Icons.tune_outlined),
            selectedIcon: updateState.hasUnignoredUpdate
                ? const Badge(child: Icon(Icons.tune_rounded))
                : const Icon(Icons.tune_rounded),
            label: '更多',
          ),
        ],
      ),
      ),
    );
  }
}
