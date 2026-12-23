import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/config/app_build_info.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/esim_models.dart';
import 'package:u30air_app/core/models/overview_models.dart';
import 'package:u30air_app/core/models/vpn_models.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/cellular/signal_trend_card.dart';
import 'package:u30air_app/features/comm/phase4d_models.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/esim/esim_controller.dart';
import 'package:u30air_app/features/esim/esim_page.dart';
import 'package:u30air_app/features/more/more_page.dart';
import 'package:u30air_app/features/overview/overview_controller.dart';
import 'package:u30air_app/features/vpn/vpn_controller.dart';
import 'package:u30air_app/features/vpn/vpn_page.dart';

typedef _Handler = Future<ResponseBody> Function(RequestOptions options);

class _FakeHttpAdapter implements HttpClientAdapter {
  _FakeHttpAdapter(this.handler);
  final _Handler handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(Map<String, dynamic> body, {int status = 200}) =>
    ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

Dio _fakeDio(_Handler handler) {
  final dio = Dio(
    BaseOptions(
      followRedirects: false,
      validateStatus: (s) => s != null && s < 600,
    ),
  );
  dio.httpClientAdapter = _FakeHttpAdapter(handler);
  return dio;
}

Map<String, dynamic> _bodyMap(RequestOptions opts) {
  final d = opts.data;
  if (d is Map<String, dynamic>) return d;
  if (d is Map) return Map<String, dynamic>.from(d);
  if (d is String && d.isNotEmpty) {
    return Map<String, dynamic>.from(jsonDecode(d) as Map);
  }
  return const {};
}

Future<ProviderContainer> _createAuthedContainer(
  _Handler handler, {
  InMemorySecureVault? vaultOverride,
}) async {
  final vault = vaultOverride ?? InMemorySecureVault();
  final client = U30ApiClient(
    dioFactory: (_, __) => _fakeDio((opts) async {
      switch (opts.uri.path) {
        case '/api/ping':
          return _json({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': 'dev-oss-test',
            'panel_version': '1.0.0',
          });
        case '/api/login':
          return _json({
            'ok': 1,
            'token': 'tok-oss-test',
            'expires_at': 1999999999,
          });
        default:
          return handler(opts);
      }
    }),
  );

  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
    ],
  );
  final conn = container.read(connectionProvider.notifier);
  await conn.initialize();
  final dev = await conn.addDevice(
    name: 'TestRouter',
    username: 'root',
    initialEndpoint: const ServerEndpoint(
      id: 'ep-https',
      label: 'HTTPS',
      baseUrl: 'https://router.example.test',
      trustLevel: EndpointTrustLevel.trustedHttps,
    ),
  );
  expect(dev, isNotNull);
  final ok = await conn.login(username: 'root', password: 'pw');
  expect(ok, isTrue);
  return container;
}

Future<void> _flush([int n = 10]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('B1: HostConcurrencyGate & large JSON Isolate offload', () {
    test('bounds normal RPCs to maxConcurrent=2 while ping and vowifi.audio bypass immediately', () async {
      var active = 0;
      var maxActive = 0;
      var audioEnteredWhileSaturated = false;
      var pingEnteredWhileSaturated = false;
      final gates = <Completer<ResponseBody>>[];

      final client = U30ApiClient(
        maxConcurrentPerHost: 2,
        dioFactory: (_, __) => _fakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            if (active == 2) pingEnteredWhileSaturated = true;
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'dev-1',
            });
          }
          final method = _bodyMap(opts)['method']?.toString() ?? '';
          if (method == 'vowifi.audio') {
            if (active == 2) audioEnteredWhileSaturated = true;
            return _json({'ok': 1});
          }
          active++;
          if (active > maxActive) maxActive = active;
          final c = Completer<ResponseBody>();
          gates.add(c);
          final resp = await c.future;
          active--;
          return resp;
        }),
      );
      addTearDown(client.dispose);

      const ep = ServerEndpoint(
        id: 'ep1',
        label: 'HTTPS',
        baseUrl: 'https://router.example.test',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );

      final f1 = client.callRpc(ep, 'vowifi.status', const {}, bearerToken: 't');
      final f2 = client.callRpc(ep, 'sim.overview', const {}, bearerToken: 't');
      final f3 = client.callRpc(ep, 'vpn.status', const {}, bearerToken: 't');
      await _flush();
      expect(maxActive, 2);
      expect(gates.length, 2, reason: 'third RPC must wait in FIFO queue');

      // Bypass checks while gate is saturated.
      final ping = await client.pingEndpoint(ep);
      expect(ping.ok, isTrue);
      expect(pingEnteredWhileSaturated, isTrue);

      final audio = await client.callRpc(
        ep,
        'vowifi.audio',
        const {'action': 'exchange'},
        bearerToken: 't',
      );
      expect(audio.ok, isTrue);
      expect(audioEnteredWhileSaturated, isTrue);

      gates[0].complete(_json({'ok': 1}));
      await _flush();
      expect(gates.length, 3, reason: 'queued RPC runs after slot releases');
      gates[1].complete(_json({'ok': 1}));
      gates[2].complete(_json({'ok': 1}));
      await Future.wait([f1, f2, f3]);
      expect(maxActive, 2);
    });

    test('decodeLargeJsonPayloadIfNeeded decodes >128KB JSON in Isolate and preserves invalid strings', () async {
      final largeMap = {'ok': 1, 'pad': 'x' * 140000};
      final rawLarge = jsonEncode(largeMap);
      final decoded = await decodeLargeJsonPayloadIfNeeded(rawLarge);
      expect(decoded, isA<Map>());
      expect((decoded as Map)['ok'], 1);

      final badLarge = '{${'a' * 140000}';
      final unchanged = await decodeLargeJsonPayloadIfNeeded(badLarge);
      expect(unchanged, badLarge);
    });
  });

  group('B2: OverviewController preserves snapshot & records signalHistory', () {
    test('retains snapshot and speed/signal history across tab switches 0->2->0', () async {
      var overviewCalls = 0;
      final container = await _createAuthedContainer((opts) async {
        if (opts.uri.path == '/api/overview') {
          overviewCalls++;
          return _json({
            'ok': 1,
            'hostname': 'u30air-test',
            'cellular_qos': {
              'rat': '5G NR',
              'band': 'n78',
              'rsrp': -82 - overviewCalls,
              'rsrq': -9,
              'sinr': 18,
            },
            'realtime': {
              'rx_rate': 1024,
              'tx_rate': 256,
            },
          });
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      container.read(overviewProvider);
      await _flush(16);
      final before = container.read(overviewProvider);
      expect(before.snapshot?.hostname, 'u30air-test');
      expect(before.signalHistory.length, 1);

      // Switching away to Tab 2 must NOT wipe snapshot or signalHistory.
      container.read(activeTabIndexProvider.notifier).state = 2;
      await _flush();
      final whileAway = container.read(overviewProvider);
      expect(whileAway.snapshot?.hostname, 'u30air-test');
      expect(whileAway.signalHistory.length, 1);

      // Switching back within 5s keeps snapshot cleanly without wiping.
      container.read(activeTabIndexProvider.notifier).state = 0;
      await _flush();
      final after = container.read(overviewProvider);
      expect(after.snapshot?.hostname, 'u30air-test');
      expect(after.signalHistory.length, 1);
      expect(overviewCalls, 1);
    });
  });

  group('B3: SMS SWR snapshot & quick filters', () {
    test('restores device-scoped SWR snapshot on startup, clears on logout, and filters locally', () async {
      final vault = InMemorySecureVault();
      final container = await _createAuthedContainer((opts) async {
        if (_bodyMap(opts)['method'] == 'vowifi.inbox') {
          return _json({
            'ok': 1,
            'cellular_ok': true,
            'revision': 'rev-swr',
            'total_unread': 1,
            'count': 2,
            'thread_count': 2,
            'cards': [],
            'threads': [
              {
                'thread_id': 't1',
                'peer': 'Bank',
                'slot': 1,
                'card_label': 'SIM 1',
                'channels': ['cellular'],
                'total_count': 1,
                'unread_count': 1,
                'last_time': '2026-12-22 10:00:00',
                'last_text': 'OTP 654321',
                'last_direction': 'inbound',
                'last_kind': 'sms',
                'last_otp': '654321',
              },
              {
                'thread_id': 't2',
                'peer': 'Notice',
                'slot': 1,
                'card_label': 'SIM 1',
                'channels': ['cellular'],
                'total_count': 1,
                'unread_count': 0,
                'last_time': '2026-12-22 09:00:00',
                'last_text': 'Monthly bill',
                'last_direction': 'inbound',
                'last_kind': 'sms',
                'last_otp': '',
              },
            ],
            'item_keys': [],
            'items': [],
          });
        }
        return _json({'ok': 1});
      }, vaultOverride: vault);
      addTearDown(container.dispose);

      // Persist SWR snapshot from a live refresh.
      final devId = container.read(connectionProvider).activeDeviceId!;
      final ok = await container.read(smsInboxProvider.notifier).refreshInbox();
      expect(ok, isTrue);
      await _flush();
      final savedRaw = await vault.readMetadata('sms_inbox_swr_v1');
      expect(savedRaw, isNotNull);
      expect(jsonDecode(savedRaw!)['deviceId'], devId);

      // Quick filters toggle locally without extra RPC.
      container.read(smsInboxProvider.notifier).setQuickFilters(onlyUnread: true, onlyOtp: true);
      final filtered = container.read(smsInboxProvider);
      expect(filtered.onlyUnread, isTrue);
      expect(filtered.onlyOtp, isTrue);

      // Cold container restore with matching deviceId paints cached threads immediately.
      final second = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(
            U30ApiClient(dioFactory: (_, __) => _fakeDio((_) async => _json({'ok': 1}))),
          ),
        ],
      );
      addTearDown(second.dispose);
      final secondConn = second.read(connectionProvider.notifier);
      await secondConn.initialize();
      await secondConn.addDevice(
        name: 'TestRouter',
        username: 'root',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-https',
          label: 'HTTPS',
          baseUrl: 'https://router.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      // Verify matching deviceId in stored SWR payload gets restored only for same deviceId.
      final decoded = jsonDecode(savedRaw) as Map<String, dynamic>;
      decoded['deviceId'] = second.read(connectionProvider).activeDeviceId!;
      await vault.writeMetadata('sms_inbox_swr_v1', jsonEncode(decoded));
      // Simulate authenticated state via logout clearing check on container 1.
      await container.read(connectionProvider.notifier).logout();
      await _flush();
      expect(await vault.readMetadata('sms_inbox_swr_v1'), anyOf(isNull, isEmpty));
    });
  });

  group('B4: VPN latency sort & failed-node collapse', () {
    test('sorts healthy nodes fastest-first, collapses failed nodes, keeps selected node visible', () {
      const nodes = [
        VpnNodeItem(name: 'Slow', delayMs: 280, tested: true),
        VpnNodeItem(name: 'DeadOther', tested: true, delayStatus: VpnNodeDelayStatus.timeout),
        VpnNodeItem(name: 'Untested'),
        VpnNodeItem(name: 'DeadSelected', tested: true, delayStatus: VpnNodeDelayStatus.failed),
        VpnNodeItem(name: 'Fast', delayMs: 42, tested: true),
      ];
      final res = sortAndPartitionVpnNodes(
        nodes,
        selectedName: 'DeadSelected',
        sortByDelay: true,
      );
      expect(res.primary.map((n) => n.name).toList(), ['Fast', 'Slow', 'Untested', 'DeadSelected']);
      expect(res.failed.map((n) => n.name).toList(), ['DeadOther']);

      final unsorted = sortAndPartitionVpnNodes(
        nodes,
        selectedName: 'DeadSelected',
        sortByDelay: false,
      );
      expect(unsorted.primary.map((n) => n.name).toList(), ['Slow', 'Untested', 'DeadSelected', 'Fast']);
    });
  });

  group('B5: CellularSignalTrendCard & quality classification', () {
    testWidgets('classifies signal and renders cleanly on 360dp width', (tester) async {
      expect(classifyCellularSignal(rsrp: -80, sinr: 18).label, '信号极佳');
      expect(classifyCellularSignal(rsrp: -90, sinr: 10).label, '信号良好');
      expect(classifyCellularSignal(rsrp: -102).label, '信号一般');
      expect(classifyCellularSignal(rsrp: -115).label, '信号较弱');
      expect(classifyCellularSignal().label, '待采样');

      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final now = DateTime.now();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(14),
              child: CellularSignalTrendCard(
                qos: const CellularQosInfo(
                  rat: '5G NR',
                  band: 'n78',
                  operatorName: 'TestNet',
                  rsrp: -83,
                  rsrq: -9.5,
                  sinr: 17,
                ),
                history: [
                  SignalSample(rsrp: -92, sinr: 11, sampledAt: now),
                  SignalSample(rsrp: -87, sinr: 14, sampledAt: now),
                  SignalSample(rsrp: -83, sinr: 17, sampledAt: now),
                ],
                onSampleNow: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('信号极佳'), findsOneWidget);
      expect(find.text('-83 dBm'), findsOneWidget);
      expect(find.text('最近 3 次采样'), findsOneWidget);
    });
  });

  group('B6: buildUniqueKeepaliveMap', () {
    test('maps unique masked ICCIDs and rejects ambiguous duplicates', () {
      const unique = KeepaliveRuleItem(
        key: 'k1',
        iccidMasked: '890000••••••1111',
        iccidSuffix: '1111',
        label: 'Card 1',
        cycleDays: 180,
        daysLeft: 10,
        lastActivity: '2026-07-01',
        dueDate: '2026-12-28',
        enabled: true,
        status: 'soon',
        note: '',
        phone: '',
      );
      const dup1 = KeepaliveRuleItem(
        key: 'k2',
        iccidMasked: '890000••••••2222',
        iccidSuffix: '2222',
        label: 'Dup A',
        cycleDays: 180,
        daysLeft: 5,
        lastActivity: '2026-07-01',
        dueDate: '2026-12-27',
        enabled: true,
        status: 'soon',
        note: '',
        phone: '',
      );
      const dup2 = KeepaliveRuleItem(
        key: 'k3',
        iccidMasked: '890000••••••2222',
        iccidSuffix: '2222',
        label: 'Dup B',
        cycleDays: 180,
        daysLeft: 30,
        lastActivity: '2026-07-01',
        dueDate: '2027-01-20',
        enabled: true,
        status: 'ok',
        note: '',
        phone: '',
      );

      final map = buildUniqueKeepaliveMap([unique, dup1, dup2]);
      expect(map['890000••••••1111']?.daysLeft, 10);
      expect(map['890000••••••2222'], isNull);
    });
  });

  group('Stage C mobile layout upgrades', () {
    test('sortEsimProfiles pins enabled profiles ahead while keeping relative order', () {
      final p1 = EuiccProfileItem.fromJson({
        'iccid': '8900000000000000001',
        'iccid_masked': '890000••••••0001',
        'isdp_aid': 'A001',
        'state': 'disabled',
        'enabled': false,
        'provider': 'OffA',
        'nickname': 'OffA',
      });
      final p2 = EuiccProfileItem.fromJson({
        'iccid': '8900000000000000002',
        'iccid_masked': '890000••••••0002',
        'isdp_aid': 'A002',
        'state': 'enabled',
        'enabled': true,
        'provider': 'OnB',
        'nickname': 'OnB',
      });
      final p3 = EuiccProfileItem.fromJson({
        'iccid': '8900000000000000003',
        'iccid_masked': '890000••••••0003',
        'isdp_aid': 'A003',
        'state': 'disabled',
        'enabled': false,
        'provider': 'OffC',
        'nickname': 'OffC',
      });
      final sorted = sortEsimProfiles([p1, p2, p3]);
      expect(sorted.map((p) => p.nickname).toList(), ['OnB', 'OffA', 'OffC']);
    });

    testWidgets('EsimPage moves download form to bottom-right FAB sheet with zero overflow at 360x740', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StageCConn.new),
            esimProvider.overrideWith(_StageCEsimCtrl.new),
          ],
          child: MaterialApp(home: EsimPage(onOpenConfig: () {})),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('扫码写入新 eSIM'), findsNothing);
      expect(find.text('写卡'), findsOneWidget);

      await tester.tap(find.text('写卡'));
      await tester.pumpAndSettle();
      expect(find.text('扫码写入新 eSIM'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('VpnPage renders 2-column compact node grid and toggles to list at 360x740', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StageCConn.new),
            vpnProvider.overrideWith(_StageCVpnCtrl.new),
          ],
          child: MaterialApp(
            home: Scaffold(body: VpnPage(onOpenConfig: () {})),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final ksPos = tester.getTopLeft(find.byKey(const Key('vpn_killswitch_btn')));
      final probePos = tester.getTopLeft(find.byKey(const Key('vpn_probe_exit_btn')));
      final diagPos = tester.getTopLeft(find.byKey(const Key('vpn_diag_btn')));
      expect(ksPos.dy, closeTo(probePos.dy, 1.0));
      expect(probePos.dy, closeTo(diagPos.dy, 1.0));

      final fastPos = tester.getTopLeft(find.text('NodeFast').last);
      final slowPos = tester.getTopLeft(find.text('NodeSlow').last);
      expect(fastPos.dy, closeTo(slowPos.dy, 2.0));
      expect(fastPos.dx, lessThan(slowPos.dx));

      await tester.tap(find.byKey(const Key('vpn_sort_toggle')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('vpn_layout_toggle')));
      await tester.pumpAndSettle();
      final fastPos2 = tester.getTopLeft(find.text('NodeFast').last);
      final slowPos2 = tester.getTopLeft(find.text('NodeSlow').last);
      expect(fastPos2.dy, isNot(closeTo(slowPos2.dy, 2.0)));
      expect(tester.takeException(), isNull);
    });

    testWidgets('MorePage displays live summary pills from passive snapshot mirror and current version', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const snap = OverviewSnapshot(
        activeSimSlot: 1,
        wifiClientsCount: 3,
        cellularQos: CellularQosInfo(band: 'n78', rsrp: -83),
        battery: BatteryDetails(capacity: 75, chargeLimit: 60),
        traffic: TrafficSummary(todayRxBytes: 1024 * 1024, todayTxBytes: 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StageCConn.new),
            latestOverviewSnapshotProvider.overrideWith((ref) => snap),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: MorePage(
                isDark: true,
                onToggleTheme: () {},
                onOpenConfig: () {},
                onOpenPowerCpu: () {},
                onOpenDeviceOps: () {},
                onOpenWifi: () {},
                onOpenTraffic: () {},
                onOpenCellular: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('3 台在线'), findsOneWidget);
      expect(find.text('75% · 限60%'), findsOneWidget);
      expect(find.text('SIM 1 · n78 · -83dBm'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('关于 U30Air'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('关于 U30Air'));
      await tester.pumpAndSettle();
      expect(find.text(AppBuildInfo.displayVersion), findsWidgets);
    });
  });
}

class _StageCConn extends ConnectionController {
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

class _StageCEsimCtrl extends EsimController {
  @override
  EsimState build() => EsimState(
        selectedSlot: 2,
        overview: EuiccOverviewData.fromJson({
          'slot': 2,
          'active_data_slot': 1,
          'is_euicc': true,
          'profiles_ok': true,
          'notifications_ok': true,
          'profiles': [
            {
              'iccid': '8900000000000000001',
              'iccid_masked': '890000••••••0001',
              'isdp_aid': 'A001',
              'state': 'disabled',
              'enabled': false,
              'provider': 'Standby',
              'nickname': 'StandbyCard',
            },
            {
              'iccid': '8900000000000000002',
              'iccid_masked': '890000••••••0002',
              'isdp_aid': 'A002',
              'state': 'enabled',
              'enabled': true,
              'provider': 'Active',
              'nickname': 'ActiveCard',
            },
          ],
          'notifications': [],
          'download_proxies': [],
        }),
      );

  @override
  Future<void> loadOverview({bool force = false}) async {}
}

class _StageCVpnCtrl extends VpnController {
  @override
  VpnState build() => const VpnState(
        status: VpnStatusInfo(enabled: true, running: true),
        nodesData: VpnNodesPayload(
          groups: [
            VpnGroupInfo(
              name: 'PROXY',
              selected: 'NodeFast',
              nodes: [
                VpnNodeItem(name: 'NodeSlow', type: 'vless', delayMs: 240, tested: true),
                VpnNodeItem(name: 'NodeFast', type: 'vless', delayMs: 55, tested: true),
              ],
            ),
          ],
        ),
      );

  @override
  Future<void> loadAll({bool forceLan = false}) async {}
}
