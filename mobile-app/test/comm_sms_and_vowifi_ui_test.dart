import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/vowifi_models.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/comm/vowifi_controller.dart';
import 'package:u30air_app/features/comm/vowifi_panel.dart';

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

Future<ProviderContainer> _createAuthedContainer(_Handler rpcHandler) async {
  final vault = InMemorySecureVault();
  final client = U30ApiClient(
    dioFactory: (_, __) => _fakeDio((opts) async {
      switch (opts.uri.path) {
        case '/api/ping':
          return _json({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': 'dev-sms-test',
            'panel_version': '1.0.0',
          });
        case '/api/login':
          return _json({
            'ok': 1,
            'token': 'tok-sms-test',
            'expires_at': 1999999999,
          });
        case '/api/call':
          return rpcHandler(opts);
        default:
          return _json({'ok': 0, 'error': 'unexpected path'}, status: 404);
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
  await conn.addDevice(
    name: 'TestRouter',
    username: 'root',
    initialEndpoint: const ServerEndpoint(
      id: 'ep-https',
      label: 'HTTPS',
      baseUrl: 'https://router.example.test',
      trustLevel: EndpointTrustLevel.trustedHttps,
    ),
  );
  final ok = await conn.login(username: 'root', password: 'pw');
  expect(ok, isTrue);
  return container;
}

Map<String, dynamic> _sampleInboxResponse() => {
      'ok': 1,
      'unchanged': false,
      'cellular_ok': true,
      'revision': 'rev-1',
      'total_unread': 1,
      'count': 1,
      'thread_count': 1,
      'thread_id': 't1',
      'cards': [
        {
          'key': 'line-a',
          'line_id': 'aaaaaaaaaaaaaaaaaaaaaaaa',
          'label': 'Carrier A',
          'slot': 2,
          'count': 1,
          'unread': 1,
        }
      ],
      'threads': [
        {
          'thread_id': 't1',
          'peer': 'Service',
          'slot': 2,
          'line_id': 'aaaaaaaaaaaaaaaaaaaaaaaa',
          'card_label': 'Carrier A',
          'channels': ['vowifi'],
          'total_count': 1,
          'unread_count': 1,
          'last_time': '2026-12-22 10:00:00',
          'last_text': 'Code 123456',
          'last_direction': 'inbound',
          'last_kind': 'sms',
          'last_otp': '123456',
        }
      ],
      'item_keys': ['k1'],
      'items': [
        {
          'id': 'm1',
          'read_key': 'rk1',
          'slot': 2,
          'line_id': 'aaaaaaaaaaaaaaaaaaaaaaaa',
          'channel': 'vowifi',
          'peer': 'Service',
          'text': 'Code 123456',
          'kind': 'sms',
          'direction': 'inbound',
          'time': '2026-12-22 10:00:00',
          'delivery_status': 'delivered',
          'unread': true,
          'card_label': 'Carrier A',
          'otp_code': '123456',
        }
      ],
    };

Future<void> _flushAsync([int ticks = 8]) async {
  for (var i = 0; i < ticks; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

VoWifiLineStatus _line({
  required String id,
  required String carrier,
  required int slot,
  String state = 'stopped',
  String stateLabel = '',
  bool registered = false,
  bool voiceOtpArmed = false,
  int voiceOtpRemainingSec = 0,
  bool voiceCallActive = false,
  VoWifiCallSnapshot? activeCall,
  String lastError = '',
  String epdgIp = '',
  String routeMode = '',
  List<String> capabilities = const [],
}) =>
    VoWifiLineStatus(
      lineId: id,
      slot: slot,
      state: state,
      stateLabel: stateLabel,
      carrier: carrier,
      iccidMasked: '890000••••••000$slot',
      msisdn: '',
      registered: registered,
      voiceOtpArmed: voiceOtpArmed,
      voiceOtpRemainingSec: voiceOtpRemainingSec,
      voiceCallActive: voiceCallActive,
      multiBlocked: false,
      capabilities: capabilities,
      lastError: lastError,
      epdgHost: '',
      epdgIp: epdgIp,
      innerIp4: '',
      innerIp6: '',
      routeMode: routeMode,
      activeCall: activeCall,
    );

class _StubAuthedConn extends ConnectionController {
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

class _StubVoWifiCtrl extends VoWifiController {
  _StubVoWifiCtrl(this._initial);
  final VoWifiState _initial;

  @override
  VoWifiState build() => _initial;
}

void main() {
  group('SMS instant fetch & deferred send-lines', () {
    test('fetches immediately on tab switch 0->2 and defers sim.overview until inbox settles', () async {
      var inboxCalls = 0;
      var simOverviewCalls = 0;
      final firstInbox = Completer<ResponseBody>();

      final container = await _createAuthedContainer((opts) async {
        final method = _bodyMap(opts)['method']?.toString() ?? '';
        if (method == 'vowifi.inbox') {
          inboxCalls++;
          if (inboxCalls == 1) return firstInbox.future;
          return _json(_sampleInboxResponse());
        }
        if (method == 'sim.overview') {
          simOverviewCalls++;
          return _json({'ok': 1, 'slots': []});
        }
        if (method == 'vowifi.status') {
          return _json({'ok': 1, 'service_active': true, 'status': {'lines': []}});
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      // Simulate AppShellPage watching smsInboxProvider while on Tab 0.
      container.read(smsInboxProvider);
      await _flushAsync();
      expect(inboxCalls, 0);
      expect(simOverviewCalls, 0);

      // Switching to Communication tab (default SMS sub-tab 0) triggers immediate inbox fetch.
      container.read(activeTabIndexProvider.notifier).state = 2;
      await _flushAsync();
      expect(inboxCalls, 1);
      expect(simOverviewCalls, 0, reason: 'loadSendLines must wait for initial inbox read');
      expect(container.read(smsInboxProvider).loading, isTrue);

      firstInbox.complete(_json(_sampleInboxResponse()));
      await _flushAsync(16);

      final st = container.read(smsInboxProvider);
      expect(st.loading, isFalse);
      expect(st.threads.length, 1);
      expect(simOverviewCalls, 1, reason: 'deferred loadSendLines should run after inbox completes');
    });

    test('fetches on sub-tab switch 1->0, retries after initial error, and fetches on resume', () async {
      var inboxCalls = 0;
      var failNext = true;

      final container = await _createAuthedContainer((opts) async {
        final method = _bodyMap(opts)['method']?.toString() ?? '';
        if (method == 'vowifi.inbox') {
          inboxCalls++;
          if (failNext) {
            return _json({'ok': 0, 'error': 'busy'});
          }
          return _json(_sampleInboxResponse());
        }
        if (method == 'vowifi.status') {
          return _json({'ok': 1, 'service_active': true, 'status': {'lines': []}});
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      // Start on Communication -> Dialer (subTab = 1); SMS should not fetch yet.
      container.read(commSubTabProvider.notifier).state = 1;
      container.read(activeTabIndexProvider.notifier).state = 2;
      container.read(smsInboxProvider);
      await _flushAsync();
      expect(inboxCalls, 0);

      // Switch sub-tab 1 -> 0: immediate fetch (returns failure).
      container.read(commSubTabProvider.notifier).state = 0;
      await _flushAsync(12);
      expect(inboxCalls, 1);
      expect(container.read(smsInboxProvider).error, isNotNull);

      // Because first attempt failed (_lastRefreshAt == null), switching away and back retries immediately.
      failNext = false;
      container.read(commSubTabProvider.notifier).state = 1;
      await _flushAsync();
      container.read(commSubTabProvider.notifier).state = 0;
      await _flushAsync(12);
      expect(inboxCalls, 2);
      expect(container.read(smsInboxProvider).threads.length, 1);

      // Pause -> resume with fresh timestamp should skip redundant immediate refetch,
      // while switching after failure still retries (tested above). Also check fresh lifecycle
      // transition triggers call path cleanly without error.
      container.read(appLifecycleProvider.notifier).state = false;
      await _flushAsync();
      container.read(appLifecycleProvider.notifier).state = true;
      await _flushAsync(12);
      expect(inboxCalls, 2, reason: 'freshly loaded inbox within 5s should not double-fetch on quick resume');
    });
  });

  group('VoWiFi sorting & redesigned panel UI', () {
    test('sortVoWifiLines enforces urgency, slot, and original index stability', () {
      final offlineSim2 = _line(
        id: '111111111111111111111111',
        carrier: 'Offline2',
        slot: 2,
        lastError: 'timeout',
      );
      final registeredSim2 = _line(
        id: '222222222222222222222222',
        carrier: 'Reg2',
        slot: 2,
        registered: true,
      );
      final armedSim2 = _line(
        id: '333333333333333333333333',
        carrier: 'Armed2',
        slot: 2,
        registered: true,
        voiceOtpArmed: true,
        voiceOtpRemainingSec: 120,
      );
      final activeCallSim2 = _line(
        id: '444444444444444444444444',
        carrier: 'Active2',
        slot: 2,
        registered: true,
        activeCall: const VoWifiCallSnapshot(
          lineId: '444444444444444444444444',
          callId: '0123456789abcdef0123456789abcdef',
          from: '+1000',
          to: '+2000',
          direction: 'incoming',
          state: 'ringing',
          startedAt: '',
        ),
      );
      final connectingSim2 = _line(
        id: '555555555555555555555555',
        carrier: 'Conn2',
        slot: 2,
        state: 'connecting',
      );
      final registeredSim1 = _line(
        id: '666666666666666666666666',
        carrier: 'Reg1',
        slot: 1,
        registered: true,
      );

      final sorted = sortVoWifiLines([
        offlineSim2,
        registeredSim2,
        armedSim2,
        activeCallSim2,
        connectingSim2,
        registeredSim1,
      ]);

      expect(
        sorted.map((l) => l.carrier).toList(),
        ['Active2', 'Armed2', 'Reg1', 'Reg2', 'Conn2', 'Offline2'],
      );
    });

    testWidgets('VoWifiControlPanel renders cleanly on 360x780 in priority order with collapsible mutex dialog', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final bundle = VoWifiStatusBundle(
        serviceEnabled: true,
        serviceActiveExplicit: true,
        engineAvailable: true,
        sim2StandbyActive: true,
        sim2StandbyRadio: 'ready',
        multiBlocked: false,
        statusState: 'running',
        statusLabel: '运行中',
        lastError: '',
        messageCount: 12,
        lines: [
          _line(
            id: '111111111111111111111111',
            carrier: 'Offline Carrier',
            slot: 2,
            stateLabel: '注册失败',
            lastError: 'IKEv2 timeout',
            routeMode: 'direct',
          ),
          _line(
            id: '222222222222222222222222',
            carrier: 'Online Carrier',
            slot: 2,
            registered: true,
            epdgIp: '198.51.100.10',
            routeMode: 'socks5',
            capabilities: const ['browser_audio'],
          ),
          _line(
            id: '333333333333333333333333',
            carrier: 'Armed Carrier',
            slot: 2,
            registered: true,
            voiceOtpArmed: true,
            voiceOtpRemainingSec: 185,
            capabilities: const ['browser_audio'],
          ),
        ],
        multiCandidates: const [],
        config: const VoWifiConfigSummary(
          multiEnabled: true,
          multiProfiles: [
            '111111111111111111111111',
            '222222222222222222222222',
            '333333333333333333333333',
          ],
          busyCallMode: 'reject',
          slot: 2,
          preset: 'auto',
          routeMode: 'direct',
          callMode: 'reject',
          rejectCalls: true,
          voiceMaxDuration: 35,
          voiceSilenceHangup: 5,
          voiceAutoDisarm: true,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            vowifiProvider.overrideWith(
              () => _StubVoWifiCtrl(
                VoWifiState(
                  bundle: bundle,
                  lastUssdResult: 'Balance: 10.00',
                ),
              ),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(body: VoWifiControlPanel(onOpenConfig: () {})),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('mu300-vowifi 运行中'), findsOneWidget);
      expect(find.text('多号策略'), findsOneWidget);
      expect(find.text('链路诊断'), findsOneWidget);
      expect(find.text('保号规则'), findsOneWidget);
      expect(find.text('待机线路'), findsOneWidget);
      expect(find.text('IKEv2 timeout'), findsOneWidget);
      expect(find.text('实时语音'), findsNWidgets(2));

      final armedY = tester.getTopLeft(find.text('Armed Carrier')).dy;
      final onlineY = tester.getTopLeft(find.text('Online Carrier')).dy;
      final offlineY = tester.getTopLeft(find.text('Offline Carrier')).dy;
      expect(armedY, lessThan(onlineY));
      expect(onlineY, lessThan(offlineY));

      // Mutex detail text is hidden initially behind the info button.
      expect(find.textContaining('voice_call_active'), findsNothing);
      await tester.tap(find.text('互斥说明'));
      await tester.pumpAndSettle();
      expect(find.textContaining('voice_call_active'), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();

      // Scroll down to verify the lazy ListView USSI result card renders cleanly.
      await tester.scrollUntilVisible(
        find.text('最近 USSI/USSD 返回'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('最近 USSI/USSD 返回'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
