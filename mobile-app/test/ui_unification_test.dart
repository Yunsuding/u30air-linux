import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/esim_models.dart';
import 'package:u30air_app/core/models/overview_models.dart';
import 'package:u30air_app/core/models/sms_models.dart';
import 'package:u30air_app/core/models/vpn_models.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/core/theme/app_theme.dart';
import 'package:u30air_app/core/widgets/u30_ui.dart';
import 'package:u30air_app/features/comm/comm_page.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/esim/esim_controller.dart';
import 'package:u30air_app/features/esim/esim_page.dart';
import 'package:u30air_app/features/more/more_page.dart';
import 'package:u30air_app/features/overview/overview_controller.dart';
import 'package:u30air_app/features/vpn/vpn_controller.dart';
import 'package:u30air_app/features/vpn/vpn_page.dart';

class _TestConn extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(
        initialized: true,
        devices: [
          DeviceProfile(
            id: 'dev1',
            name: 'TestRouter',
            username: 'root',
            endpoints: [
              ServerEndpoint(
                id: 'ep1',
                label: 'HTTPS',
                baseUrl: 'https://router.example.test',
                trustLevel: EndpointTrustLevel.trustedHttps,
              ),
            ],
            activeEndpointId: 'ep1',
          ),
        ],
        activeDeviceId: 'dev1',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok_test_only',
        sessionEpoch: 1,
        sessionVerification: SessionVerificationStatus.verified,
      );
}

class _TestVpnCtrl extends VpnController {
  _TestVpnCtrl(this._initial);
  final VpnState _initial;

  @override
  VpnState build() => _initial;

  @override
  Future<void> loadAll({bool forceLan = false}) async {}
}

class _TestEsimCtrl extends EsimController {
  _TestEsimCtrl(this._initial);
  final EsimState _initial;

  @override
  EsimState build() => _initial;

  @override
  Future<void> loadOverview({bool force = false}) async {}
}

class _TestSmsCtrl extends SmsInboxController {
  @override
  SmsInboxState build() => const SmsInboxState(
        totalCount: 2,
        totalUnread: 1,
        cards: [
          SmsCardBucket(
            key: 'c1',
            label: 'Carrier A',
            cardPhone: '+447000000001',
            iccidMasked: '894416••••••6900',
            lineId: 'l1',
            slot: 2,
            count: 2,
            unread: 1,
          ),
        ],
        threads: [
          SmsThreadSummary(
            threadId: 't1',
            peer: '+15551234567',
            cardLabel: 'Carrier A',
            cardPhone: '+447000000001',
            iccidMasked: '894416••••••6900',
            lineId: 'l1',
            slot: 2,
            channels: ['vowifi'],
            lastDirection: 'in',
            lastKind: 'sms',
            totalCount: 2,
            unreadCount: 1,
            lastTime: '2026-12-23 12:00:00',
            lastText: 'Your verification code is 482910',
            lastOtp: '482910',
          ),
        ],
      );

  @override
  Future<bool> refreshInbox({
    bool forceCellular = false,
    bool resetCursor = false,
    bool bypassCache = false,
    bool isFallbackRetry = false,
  }) async =>
      true;
}

VpnState _sampleVpnState({bool withExitIps = false}) {
  return VpnState(
    status: const VpnStatusInfo(enabled: true, running: true, tunnelUp: true),
    nodesData: const VpnNodesPayload(
      defaultGroup: 'ProxyA',
      groups: [
        VpnGroupInfo(
          name: 'ProxyA',
          selected: 'NodeAlpha',
          nodes: [
            VpnNodeItem(
              name: 'NodeAlpha',
              type: 'vless',
              typeLabel: 'vless / xudp',
              delayMs: 120,
              tested: true,
            ),
          ],
        ),
      ],
    ),
    exitIps: withExitIps
        ? const {
            'ProxyA': VpnGroupExitInfo(
              group: 'ProxyA',
              ip: '198.51.100.10',
              country: 'US',
              isp: 'Example Net',
              ok: true,
            ),
          }
        : const {},
    lanData: const LanPoliciesPayload(
      defaultGroup: 'ProxyA',
      uiMeta: VpnUiMeta(quickGroups: ['ProxyA', 'ProxyB']),
      stations: [
        LanStationClient(
          name: 'MockClient (0001)',
          vendor: 'MockClient',
          mac: '02:00:5e:00:00:01',
          ip: '192.0.2.10',
          policyGroup: 'ProxyA',
          activeConns: 2,
          activeGroup: 'ProxyA',
          activeNode: 'NodeAlpha',
        ),
        LanStationClient(
          name: 'Phone',
          vendor: 'Apple',
          mac: '02:00:5e:00:00:02',
          ip: '192.0.2.11',
          policyGroup: 'DIRECT',
        ),
      ],
      boundRules: [
        LanPolicyRule(
          policyId: 'r1',
          name: 'Desktop',
          ip: '192.0.2.12',
          mac: '02:00:5e:00:00:03',
          group: 'ProxyA',
        ),
      ],
    ),
    subAutoState: const VpnSubAutoState(
      enabled: true,
      lastCheckAt: '2026-12-23 16:00:00',
      nextCheckAt: '2026-12-23 17:00:00',
    ),
    subscriptions: const [
      VpnSubscriptionItem(
        id: 's1',
        name: 'SameName',
        group: 'SameName',
        host: 'sub1.example.test',
        count: 10,
        intervalHours: 24,
      ),
      VpnSubscriptionItem(
        id: 's2',
        name: 'Backup Feed',
        group: 'Fallback',
        host: 'sub2.example.test',
        count: 5,
        intervalHours: 12,
      ),
    ],
  );
}

EsimState _sampleEsimState({
  EuiccDownloadJob? downloadJob,
  String? lastMessage,
}) {
  return EsimState(
    selectedSlot: 2,
    downloadJob: downloadJob,
    lastMessage: lastMessage,
    overview: EuiccOverviewData.fromJson({
      'slot': 2,
      'active_data_slot': 1,
      'is_euicc': true,
      'profiles_ok': true,
      'notifications_ok': true,
      'chip': {
        'eid': '89086030000000000000000000570579',
        'eid_masked': '89086030••••••570579',
        'free_kb': 1096.4,
        'total_kb_est': 1220.0,
        'tier_label': '1.2MB 大容量芯片 (U6 级)',
        'est_profiles_remaining': 31,
      },
      'profiles': [
        {
          'iccid': '8944160000000006900',
          'iccid_masked': '894416••••••6900',
          'isdp_aid': 'A001',
          'state': 'enabled',
          'enabled': true,
          'provider': 'CarrierOne',
          'nickname': 'UK Line',
          'phone': '+447000000001',
        },
        {
          'iccid': '8944100000000009000',
          'iccid_masked': '894410••••••9000',
          'isdp_aid': 'A002',
          'state': 'disabled',
          'enabled': false,
          'provider': 'CarrierTwo',
          'nickname': 'Backup Line',
        },
      ],
      'notifications': [],
      'download_proxies': [],
    }),
  );
}

void main() {
  void setPhoneSize(WidgetTester tester) {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('VPN exit IP probe result can be dismissed via close button', (tester) async {
    setPhoneSize(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_TestConn.new),
          vpnProvider.overrideWith(() => _TestVpnCtrl(_sampleVpnState(withExitIps: true))),
        ],
        child: MaterialApp(
          theme: U30AppTheme.dark(),
          home: Scaffold(body: VpnPage(onOpenConfig: () {})),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('出口探测结果'), findsOneWidget);
    expect(find.textContaining('198.51.100.10'), findsOneWidget);

    await tester.tap(find.byKey(const Key('vpn_exit_ips_close_btn')));
    await tester.pumpAndSettle();

    expect(find.text('出口探测结果'), findsNothing);
    expect(find.textContaining('198.51.100.10'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('VPN LAN dedupes vendor and Subs dedupes identical name/group without overflow at 360x740', (tester) async {
    setPhoneSize(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_TestConn.new),
          vpnProvider.overrideWith(() => _TestVpnCtrl(_sampleVpnState())),
        ],
        child: MaterialApp(
          theme: U30AppTheme.dark(),
          home: Scaffold(body: VpnPage(onOpenConfig: () {})),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Switch to LAN view
    await tester.tap(find.text('局域网分流'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('MockClient (0001)'), findsOneWidget);
    // Identical vendor pill suppressed when name already contains vendor
    expect(find.text('MockClient'), findsNothing);
    // Distinct vendor pill kept
    expect(find.text('Apple'), findsOneWidget);
    expect(find.text('新增绑定'), findsOneWidget);

    // Switch to Subscriptions view
    await tester.tap(find.text('订阅管理'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('SameName'), findsOneWidget);
    expect(find.textContaining('[SameName]'), findsNothing);
    expect(find.text('Backup Feed'), findsOneWidget);
    expect(find.text('Fallback'), findsOneWidget);
  });

  testWidgets('eSIM deduplicates done banner, allows dismissing done job, hides close when needsConfirmation', (tester) async {
    setPhoneSize(tester);
    const doneMsg = '上次写卡已完成，请查看当前号码及回执';
    const doneJob = EuiccDownloadJob(
      running: false,
      operationId: '0123456789abcdef0123456789abcdef',
      slot: 2,
      smdp: 'smdp.example.test',
      phase: 'done',
      msg: doneMsg,
      apduCount: 164,
      elapsedSec: 67,
      ok: true,
      error: '',
      newIccidMasked: '',
      warning: '',
      needsConfirmation: false,
      compared: false,
      recovered: false,
      logs: [],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_TestConn.new),
          esimProvider.overrideWith(
            () => _TestEsimCtrl(
              _sampleEsimState(downloadJob: doneJob, lastMessage: doneMsg),
            ),
          ),
        ],
        child: MaterialApp(
          theme: U30AppTheme.dark(),
          home: EsimPage(onOpenConfig: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // Deduplicated: appears once in the structured job card, NOT twice!
    expect(find.text(doneMsg), findsOneWidget);
    final closeFinder = find.byKey(const Key('esim_download_job_close_btn'));
    expect(closeFinder, findsOneWidget);
    final closeRect = tester.getRect(closeFinder);
    expect(closeRect.width, greaterThanOrEqualTo(44));
    expect(closeRect.height, greaterThanOrEqualTo(44));

    await tester.tap(closeFinder);
    await tester.pumpAndSettle();
    expect(find.text(doneMsg), findsNothing);
    expect(tester.takeException(), isNull);

    // Distinct warning message containing '写卡已完成' MUST remain visible & NOT be cleared!
    const warnMsg = '上次写卡已完成，但回执上报超时请手动核对';
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          connectionProvider.overrideWith(_TestConn.new),
          esimProvider.overrideWith(
            () => _TestEsimCtrl(
              _sampleEsimState(downloadJob: doneJob, lastMessage: warnMsg),
            ),
          ),
        ],
        child: MaterialApp(
          theme: U30AppTheme.light(),
          home: EsimPage(onOpenConfig: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(warnMsg), findsOneWidget);
    expect(find.text(doneMsg), findsOneWidget);
    await tester.tap(find.byKey(const Key('esim_download_job_close_btn')));
    await tester.pumpAndSettle();
    expect(find.text(doneMsg), findsNothing);
    expect(find.text(warnMsg), findsOneWidget);
    expect(tester.takeException(), isNull);

    // needsConfirmation MUST NOT display dismiss button
    const confirmJob = EuiccDownloadJob(
      running: false,
      operationId: 'abcdef0123456789abcdef0123456789',
      slot: 2,
      smdp: 'smdp.example.test',
      phase: 'unconfirmed',
      msg: '结果待核对',
      apduCount: 80,
      elapsedSec: 30,
      ok: null,
      error: '',
      newIccidMasked: '',
      warning: '',
      needsConfirmation: true,
      compared: false,
      recovered: false,
      logs: [],
    );
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          connectionProvider.overrideWith(_TestConn.new),
          esimProvider.overrideWith(
            () => _TestEsimCtrl(_sampleEsimState(downloadJob: confirmJob)),
          ),
        ],
        child: MaterialApp(
          theme: U30AppTheme.light(),
          home: EsimPage(onOpenConfig: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('esim_download_job_close_btn')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('Light-mode theme buttons and semantic darkened colors meet WCAG AA (>=4.5:1)', () {
    expect(
      U30StatusPill.contrastRatio(U30Colors.primarySolid, Colors.white),
      greaterThanOrEqualTo(4.5),
    );
    for (final c in const [
      U30Colors.accentCyan,
      U30Colors.amber,
      U30Colors.emerald,
      U30Colors.rose,
      U30Colors.indigo,
    ]) {
      final bg = Color.alphaBlend(c.withValues(alpha: 0.11), Colors.white);
      final fg = U30StatusPill.darkenForLight(c, background: bg);
      expect(
        U30StatusPill.contrastRatio(fg, bg),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        U30StatusPill.contrastRatio(fg, Colors.white),
        greaterThanOrEqualTo(4.5),
      );
    }
  });

  testWidgets('VPN LAN handles extremely long vendor and group names at 360x740 without overflow', (tester) async {
    setPhoneSize(tester);
    final state = VpnState(
      status: const VpnStatusInfo(enabled: true, running: true, tunnelUp: true),
      lanData: const LanPoliciesPayload(
        defaultGroup: 'ProxyA',
        uiMeta: VpnUiMeta(quickGroups: ['ProxyA', 'ProxyB']),
        stations: [
          LanStationClient(
            name: 'SuperLongClientDeviceNameForNarrowPhoneTest',
            vendor: 'VeryLongHardwareVendorNameIncorporated',
            mac: '02:00:5e:00:00:10',
            ip: '192.0.2.20',
            policyGroup: 'ProxyA',
          ),
        ],
        boundRules: [
          LanPolicyRule(
            policyId: 'r99',
            name: 'VeryLongSavedRuleClientNameHere',
            ip: '192.0.2.21',
            mac: '02:00:5e:00:00:11',
            group: 'UltraLongStrategyGroupNameExample',
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_TestConn.new),
          vpnProvider.overrideWith(() => _TestVpnCtrl(state)),
        ],
        child: MaterialApp(
          theme: U30AppTheme.light(),
          home: Scaffold(body: VpnPage(onOpenConfig: () {})),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('局域网分流'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('U30 controls expose SemanticsAction.tap and stay disabled when onTap is null', (tester) async {
    final handle = tester.ensureSemantics();
    var segValue = 0;
    var actionHits = 0;
    var iconHits = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: U30AppTheme.light(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => Column(
              children: [
                U30SegmentedBar<int>(
                  items: const [
                    U30SegmentItem(value: 0, label: 'TabA'),
                    U30SegmentItem(value: 1, label: 'TabB'),
                  ],
                  selected: segValue,
                  onChanged: (v) => setState(() => segValue = v),
                ),
                U30CompactActionButton(
                  label: 'DoAction',
                  onTap: () => actionHits++,
                ),
                const U30CompactActionButton(
                  label: 'DisabledAction',
                  onTap: null,
                ),
                U30IconBoxButton(
                  icon: Icons.refresh_rounded,
                  tooltip: 'RefreshBox',
                  onPressed: () => iconHits++,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(tester.getSemantics(find.bySemanticsLabel('TabB')).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(tester.getSemantics(find.bySemanticsLabel('DoAction')).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(tester.getSemantics(find.bySemanticsLabel('DisabledAction')).getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
    expect(tester.getSemantics(find.bySemanticsLabel('RefreshBox')).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

    tester.semantics.performAction(find.semantics.byLabel('TabB'), SemanticsAction.tap);
    tester.semantics.performAction(find.semantics.byLabel('DoAction'), SemanticsAction.tap);
    tester.semantics.performAction(find.semantics.byLabel('RefreshBox'), SemanticsAction.tap);
    await tester.pumpAndSettle();

    expect(segValue, 1);
    expect(actionHits, 1);
    expect(iconHits, 1);
    handle.dispose();
  });

  for (final dark in [true, false]) {
    final modeLabel = dark ? 'dark' : 'light';
    testWidgets('Comm SMS renders cleanly with zero overflow in $modeLabel mode at 360x740', (tester) async {
      setPhoneSize(tester);
      final theme = dark ? U30AppTheme.dark() : U30AppTheme.light();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_TestConn.new),
            smsInboxProvider.overrideWith(_TestSmsCtrl.new),
          ],
          child: MaterialApp(
            theme: theme,
            home: Scaffold(
              body: CommPage(onOpenConfig: () {}, onOpenPush: () {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('+15551234567'), findsOneWidget);
    });

    testWidgets('MorePage renders cleanly with zero overflow in $modeLabel mode at 360x740', (tester) async {
      setPhoneSize(tester);
      final theme = dark ? U30AppTheme.dark() : U30AppTheme.light();

      const snap = OverviewSnapshot(
        activeSimSlot: 1,
        wifiClientsCount: 2,
        cellularQos: CellularQosInfo(band: 'n41', rsrp: -90),
        battery: BatteryDetails(capacity: 60, chargeLimit: 60),
        traffic: TrafficSummary(todayRxBytes: 2048, todayTxBytes: 1024),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_TestConn.new),
            latestOverviewSnapshotProvider.overrideWith((ref) => snap),
          ],
          child: MaterialApp(
            theme: theme,
            home: Scaffold(
              body: MorePage(
                isDark: dark,
                themeMode: dark ? ThemeMode.dark : ThemeMode.light,
                onSelectThemeMode: (_) {},
                onToggleTheme: () {},
                onOpenConfig: () {},
                onOpenPowerCpu: () {},
                onOpenDeviceOps: () {},
                onOpenWifi: () {},
                onOpenTraffic: () {},
                onOpenCellular: () {},
                onOpenPush: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
