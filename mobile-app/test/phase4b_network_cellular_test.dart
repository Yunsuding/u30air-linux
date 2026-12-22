import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/core/state/pending_writes.dart';
import 'package:u30air_app/features/cellular/cellular_controller.dart';
import 'package:u30air_app/features/cellular/cellular_sim_page.dart';
import 'package:u30air_app/features/comm/vowifi_controller.dart';
import 'package:u30air_app/features/esim/esim_controller.dart';
import 'package:u30air_app/features/more/device_ops_controller.dart';
import 'package:u30air_app/features/more/more_page.dart';
import 'package:u30air_app/features/overview/overview_controller.dart';
import 'package:u30air_app/features/overview/overview_page.dart';
import 'package:u30air_app/features/traffic/traffic_controller.dart';
import 'package:u30air_app/features/wifi/wifi_controller.dart';
import 'package:u30air_app/features/wifi/wifi_hotspot_page.dart';

typedef _Handler = Future<ResponseBody> Function(RequestOptions options);

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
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

class _GatedPendingWriteStore extends PendingWriteStore {
  _GatedPendingWriteStore(super.vault);
  bool failMarkConfirmed = false;
  bool failMarkUnknown = false;
  Completer<void>? markConfirmedGate;
  Completer<void>? onMarkConfirmedEntered;

  @override
  Future<List<PendingWriteRecord>> markConfirmed(String id) async {
    onMarkConfirmedEntered?.complete();
    if (markConfirmedGate != null) {
      await markConfirmedGate!.future;
    }
    if (failMarkConfirmed) {
      throw StateError('simulated ledger write failure');
    }
    return super.markConfirmed(id);
  }

  @override
  Future<List<PendingWriteRecord>> markUnknown(
    String id, {
    String? trackingId,
    String? detailSummary,
  }) async {
    if (failMarkUnknown) {
      throw StateError('simulated ledger markUnknown failure');
    }
    return super.markUnknown(
      id,
      trackingId: trackingId,
      detailSummary: detailSummary,
    );
  }
}

ResponseBody _json(Map<String, dynamic> body, {int status = 200}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
  );
}

Dio _fakeDio(_Handler handler) {
  final dio = Dio(BaseOptions(followRedirects: false, validateStatus: (s) => s != null && s < 600));
  dio.httpClientAdapter = _FakeAdapter(handler);
  return dio;
}

class _StubAuthedConn extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(
        initialized: true,
        devices: [
          DeviceProfile(
            id: 'dev-4b',
            name: 'U30Air 4B',
            username: 'ubuntu',
            expectedDeviceId: 'hw-4b',
            endpoints: [
              ServerEndpoint(id: 'ep-1', label: 'HTTPS', baseUrl: 'https://router.example.com', trustLevel: EndpointTrustLevel.trustedHttps),
            ],
            activeEndpointId: 'ep-1',
          ),
        ],
        activeDeviceId: 'dev-4b',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok-4b',
        sessionEpoch: 1,
        sessionVerification: SessionVerificationStatus.verified,
      );
}

class _StubOverviewCtrl extends OverviewController {
  @override
  OverviewState build() => const OverviewState();
}

class _StubWifiCtrl extends WifiHotspotController {
  _StubWifiCtrl(this.initial);
  final WifiHotspotState initial;
  @override
  WifiHotspotState build() => initial;
  @override
  Future<bool> refreshAll({bool includeClients = true}) async => true;
}

class _StubDeviceOpsCtrl extends DeviceOpsController {
  _StubDeviceOpsCtrl(this.initial);
  final DeviceOpsState initial;
  @override
  DeviceOpsState build() => initial;
  @override
  Future<void> refreshAll() async {}
}

class _StubCellularCtrl extends CellularController {
  _StubCellularCtrl(this.initial);
  final CellularPageState initial;
  @override
  CellularPageState build() => initial;
  @override
  Future<void> refreshAll() async {}
}

class _StubEsimCtrl extends EsimController {
  _StubEsimCtrl(this.initial);
  final EsimState initial;
  @override
  EsimState build() => initial;
  @override
  Future<void> loadOverview({bool force = false}) async {}
}

Future<ProviderContainer> _bootAuthed(
  InMemorySecureVault vault,
  Future<ResponseBody> Function(String method, Map<String, dynamic> params, RequestOptions req) rpcHandler, {
  List<Override> extraOverrides = const [],
}) async {
  final dev = DeviceProfile(
    id: 'dev-4b',
    name: 'U30Air 4B',
    username: 'ubuntu',
    expectedDeviceId: 'hw-4b',
    endpoints: const [
      ServerEndpoint(id: 'ep-1', label: 'HTTPS', baseUrl: 'https://router.example.com', trustLevel: EndpointTrustLevel.trustedHttps),
    ],
    activeEndpointId: 'ep-1',
  );
  await vault.writeMetadata('devices_v1', jsonEncode([dev.toJson()]));
  await vault.writeMetadata('active_device_id_v1', 'dev-4b');
  await vault.writeToken('dev-4b', 'tok-4b');
  final client = U30ApiClient(
    dioFactory: (_, __) => _fakeDio((req) async {
      if (req.uri.path == '/api/ping') return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-4b'});
      if (req.uri.path == '/api/auth/status') return _json({'ok': 1, 'authenticated': true});
      if (req.uri.path == '/api/call') {
        final body = req.data as Map;
        final method = body['method'].toString();
        final params = body['req'] is Map ? Map<String, dynamic>.from(body['req'] as Map) : <String, dynamic>{};
        return rpcHandler(method, params, req);
      }
      return _json({'ok': 1});
    }),
  );
  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
      ...extraOverrides,
    ],
  );
  await container.read(connectionProvider.notifier).initialize();
  return container;
}

Map<String, dynamic> _simOverviewPayload({
  bool standbyActive = false,
  bool standbyEnabled = false,
  String iface = 'sipa_eth0',
  List<String> trafficPending = const [],
  bool archivePending = false,
}) =>
    {
      'ok': 1,
      'active_slot': 1,
      'airplane_mode': false,
      'wan_user_down': false,
      'sim2_standby': {'supported': true, 'enabled': standbyEnabled, 'active': standbyActive, 'radio': 'off', 'state': standbyActive ? 'ready' : 'off'},
      'slots': [
        {
          'slot': 1,
          'iface': iface,
          'active': true,
          'iccid': '89860012345678901234',
          'iccid_masked': '898600••••••1234',
          'carrier': 'CMCC',
          'cpin': 'READY',
          'profile': {'nickname': '主卡', 'reset_day': 1, 'cap_gb': 10, 'daily_gb': 0, 'warn_pct': 80, 'over_limit_action': 'none', 'traffic_pending': trafficPending, 'traffic_archive_pending': archivePending},
        },
        {'slot': 2, 'iface': 'sipa_eth8', 'active': false, 'iccid': '89440099998888777766', 'iccid_masked': '894400••••••7766', 'carrier': 'VOXI', 'cpin': 'READY', 'profile': {'nickname': '副卡'}},
      ],
    };

void main() {
  group('DeviceOpsController nested Go sim.switch_status & standby race', () {
    test('parses flash/switch/idle/contradictory/missing fail-closed and blocks stale standby overwrite', () async {
      final vault = InMemorySecureVault();
      var swPayload = <String, dynamic>{
        'ok': 1,
        'switch': {'running': false, 'phase': 'idle', 'finished_at': 10},
        'flash': {'running': true, 'phase': 'listening', 'msg': '等待短信'},
      };
      Completer<ResponseBody>? slowOverview;
      final container = await _bootAuthed(vault, (method, _, __) async {
        if (method == 'sim.overview') {
          if (slowOverview != null) return slowOverview.future;
          return _json(_simOverviewPayload());
        }
        if (method == 'sim.switch_status') return _json(swPayload);
        return _json({'ok': 1, 'running': false, 'enabled': false});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(deviceOpsProvider.notifier);
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchIsFlash, isTrue);

      swPayload = {'ok': 1, 'switch': {'running': true}, 'flash': {'running': true}};
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);

      swPayload = {'ok': 1, 'switch': {'running': false}};
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);

      // P1-7: stale refreshAll cannot overwrite newer updateStandbyFromRpc.
      slowOverview = Completer<ResponseBody>();
      final staleRefresh = ctrl.refreshAll();
      await Future<void>.delayed(Duration.zero);
      ctrl.updateStandbyFromRpc(
        {'supported': true, 'enabled': true, 'active': false, 'state': 'pending'},
        expectedDeviceId: 'dev-4b',
        expectedEpoch: 1,
      );
      slowOverview.complete(_json(_simOverviewPayload(standbyEnabled: false, standbyActive: false)));
      await staleRefresh;
      expect(container.read(deviceOpsProvider).sim2Standby?.enabled, isTrue);
    });
  });

  group('WifiHotspotController P1-3/P1-4 & write_reconciliation P1-9', () {
    test('retains ledger across background/mismatch, validates wifi.get strictly, and omits SSID from persisted ledger', () async {
      expect(wifiChannelOptions('2.4', 'CN').map((e) => e.value), containsAll(['auto', '1', '6', '11', '13']));
      expect(wifiChannelOptions('5', 'JP').map((e) => e.value), ['auto', '36', '40', '44', '48']);

      final vault = InMemorySecureVault();
      final sent = <({String method, Map<String, dynamic> params})>[];
      var getResp = <String, dynamic>{'ok': 1, 'enabled': true, 'ssid': 'OldAP', 'band': '5', 'country': 'CN', 'channel': '149'};
      var powerThrows = false;
      final container = await _bootAuthed(
        vault,
        (method, params, _) async {
          sent.add((method: method, params: params));
          if (method == 'wifi.get') return _json(getResp);
          if (method == 'wifi.power') {
            if (powerThrows) {
              throw DioException.connectionTimeout(timeout: const Duration(seconds: 1), requestOptions: RequestOptions(path: '/api/call'));
            }
            return _json({'ok': 1});
          }
          if (method == 'wifi.set') return _json({'ok': 1});
          return _json({'ok': 1, 'running': false, 'enabled': false});
        },
        extraOverrides: [
          wifiHotspotProvider.overrideWith(() => WifiHotspotController(readbackPowerDelay: const Duration(milliseconds: 60), readbackConfigDelay: Duration.zero)),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(wifiHotspotProvider.notifier);

      // P1-4: invalid band/channel/missing ssid marks wifiKnown=false and blocks saveConfig.
      getResp = {'ok': 1, 'enabled': true, 'ssid': 'OldAP', 'band': '6', 'country': 'CN', 'channel': '999'};
      await ctrl.refreshAll(includeClients: false);
      expect(container.read(wifiHotspotProvider).wifiKnown, isFalse);
      expect((await ctrl.saveConfig(ssid: 'NewAP', band: '5', channel: '149')).ok, isFalse);

      // Valid wifi.get -> wifiKnown=true.
      getResp = {'ok': 1, 'enabled': true, 'ssid': 'OldAP', 'band': '5', 'country': 'CN', 'channel': '149'};
      await ctrl.refreshAll(includeClients: false);
      expect(container.read(wifiHotspotProvider).wifiKnown, isTrue);

      // P1-4: wifi.set readback returning OLD SSID fails and marks ledger unknown (never drops ledger).
      final mismatchRes = await ctrl.saveConfig(ssid: 'NewAP', band: '5', channel: '149', password: 'superSecretPass123');
      expect(mismatchRes.ok, isFalse);
      expect(container.read(wifiHotspotProvider).powerOutcomeUnknown, isTrue);
      final rawAfterMismatch = await vault.readMetadata('pending_writes_v1') ?? '';
      expect(rawAfterMismatch, contains('wifi.set'));
      expect(rawAfterMismatch, isNot(contains('superSecretPass123')));
      expect(rawAfterMismatch, isNot(contains('OldAP')));
      expect(rawAfterMismatch, isNot(contains('NewAP')));

      // Matching readback resolves ledger and states password cannot be read back verified.
      getResp = {'ok': 1, 'enabled': true, 'ssid': 'NewAP', 'band': '5', 'country': 'CN', 'channel': '149'};
      await ctrl.refreshAll(includeClients: false);
      final okWithPwd = await ctrl.saveConfig(ssid: 'NewAP', band: '5', channel: '149', password: 'superSecretPass123');
      expect(okWithPwd.ok, isTrue);
      expect(okWithPwd.message, contains('密码不可回读验证'));

      // P1-3: wifi.power {ok:1} then background pause BEFORE readback keeps pending ledger on disk.
      final pwrFut = ctrl.setPower(false);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      container.read(appLifecycleProvider.notifier).state = false;
      final bgRes = await pwrFut;
      expect(bgRes.ok, isFalse);
      expect(await vault.readMetadata('pending_writes_v1') ?? '', contains('wifi.power'));
      container.read(appLifecycleProvider.notifier).state = true;

      // P1-9: reconcilePendingWriteRecord for wifi.set NEVER persists raw SSID.
      final store = PendingWriteStore(vault);
      final rec = await store.beginWrite(deviceId: 'dev-4b', action: 'wifi.set', targetScope: 'wifi:set:5GHz:ch=149');
      final recon = await reconcilePendingWriteRecord(
        rec,
        (_, __) async => parseApiResult(200, {'ok': 1, 'ssid': 'MyPrivateHomeSSID', 'band': '5', 'channel': '149'}),
      );
      expect(recon.summary, isNot(contains('MyPrivateHomeSSID')));
      expect(recon.summary, contains('已配置'));
      await store.markNeedsVerification(rec.id, detailSummary: recon.summary);
      expect(await vault.readMetadata('pending_writes_v1') ?? '', isNot(contains('MyPrivateHomeSSID')));

      // Timeout marks unknown and never replays.
      powerThrows = true;
      getResp = {'ok': 1, 'enabled': true, 'ssid': 'NewAP', 'band': '5', 'country': 'CN', 'channel': '149'};
      await ctrl.refreshAll(includeClients: false);
      final beforeCnt = sent.where((e) => e.method == 'wifi.power').length;
      final tRes = await ctrl.setPower(false);
      expect(tRes.ok, isFalse);
      expect(tRes.message, contains('不会自动回滚'));
      expect(sent.where((e) => e.method == 'wifi.power').length, beforeCnt + 1);
    });

    test('P1-3 & P2: blocks empty SSID/invalid channel, handles ledger fail, and guards device switch during ledger await', () async {
      final vault = InMemorySecureVault();
      final gatedStore = _GatedPendingWriteStore(vault);
      final dev2 = const DeviceProfile(
        id: 'dev-2',
        name: 'U30Air 2',
        username: 'ubuntu',
        expectedDeviceId: 'hw-2',
        endpoints: [
          ServerEndpoint(id: 'ep-2', label: 'HTTPS', baseUrl: 'https://router2.example.com', trustLevel: EndpointTrustLevel.trustedHttps),
        ],
        activeEndpointId: 'ep-2',
      );
      final sent = <({String method, Map<String, dynamic> params})>[];
      var getResp = <String, dynamic>{'ok': 1, 'enabled': true, 'ssid': '   ', 'band': '5', 'country': 'JP', 'channel': '36'};
      final container = await _bootAuthed(
        vault,
        (method, params, _) async {
          sent.add((method: method, params: params));
          if (method == 'wifi.get') return _json(getResp);
          if (method == 'wifi.power') return _json({'ok': 1});
          if (method == 'wifi.set') return _json({'ok': 1});
          return _json({'ok': 1, 'running': false, 'enabled': false});
        },
        extraOverrides: [
          pendingWriteStoreProvider.overrideWithValue(gatedStore),
          wifiHotspotProvider.overrideWith(() => WifiHotspotController(readbackPowerDelay: Duration.zero, readbackConfigDelay: Duration.zero)),
        ],
      );
      addTearDown(container.dispose);

      // Seed a second device into ConnectionController so selectDevice switches cleanly.
      final dev1 = container.read(connectionProvider).devices.first;
      await vault.writeMetadata('devices_v1', jsonEncode([dev1.toJson(), dev2.toJson()]));
      await container.read(connectionProvider.notifier).initialize();

      final ctrl = container.read(wifiHotspotProvider.notifier);

      // P2: whitespace-only SSID fails closed.
      await ctrl.refreshAll(includeClients: false);
      expect(container.read(wifiHotspotProvider).wifiKnown, isFalse);

      // P2: invalid JP 5GHz channel (149) rejected without dispatching wifi.set.
      getResp = {'ok': 1, 'enabled': true, 'ssid': 'JpAP', 'band': '5', 'country': 'JP', 'channel': '36'};
      await ctrl.refreshAll(includeClients: false);
      expect(container.read(wifiHotspotProvider).wifiKnown, isTrue);
      final setBefore = sent.where((e) => e.method == 'wifi.set').length;
      final badCh = await ctrl.saveConfig(ssid: 'JpAP', band: '5', country: 'JP', channel: '149');
      expect(badCh.ok, isFalse);
      expect(sent.where((e) => e.method == 'wifi.set').length, setBefore);

      // P1-3: markConfirmed returning false/throwing marks powerOutcomeUnknown & reports ledger failure.
      gatedStore.failMarkConfirmed = true;
      getResp = {'ok': 1, 'enabled': false, 'ssid': 'JpAP', 'band': '5', 'country': 'JP', 'channel': '36'};
      var flipGet = true;
      final failContainer = await _bootAuthed(
        vault,
        (method, params, _) async {
          if (method == 'wifi.get') {
            final res = flipGet
                ? {'ok': 1, 'enabled': true, 'ssid': 'JpAP', 'band': '5', 'country': 'JP', 'channel': '36'}
                : {'ok': 1, 'enabled': false, 'ssid': 'JpAP', 'band': '5', 'country': 'JP', 'channel': '36'};
            return _json(res);
          }
          if (method == 'wifi.power') {
            flipGet = false;
            return _json({'ok': 1});
          }
          if (method == 'wifi.set') return _json({'ok': 1});
          return _json({'ok': 1, 'running': false, 'enabled': false});
        },
        extraOverrides: [
          pendingWriteStoreProvider.overrideWithValue(gatedStore),
          wifiHotspotProvider.overrideWith(() => WifiHotspotController(readbackPowerDelay: Duration.zero, readbackConfigDelay: Duration.zero)),
        ],
      );
      addTearDown(failContainer.dispose);
      final failCtrl = failContainer.read(wifiHotspotProvider.notifier);
      await failCtrl.refreshAll(includeClients: false);
      final ledgerFailRes = await failCtrl.setPower(false);
      expect(ledgerFailRes.ok, isFalse);
      expect(ledgerFailRes.message, contains('本地写入账本消账失败'));
      expect(failContainer.read(wifiHotspotProvider).powerOutcomeUnknown, isTrue);

      // P1-3: mismatched readback + markUnknown failure reports ledger mark failure.
      gatedStore.failMarkConfirmed = false;
      gatedStore.failMarkUnknown = true;
      flipGet = true;
      await failCtrl.refreshAll(includeClients: false);
      final markFailRes = await failCtrl.saveConfig(ssid: 'OtherAP', band: '5', country: 'JP', channel: '36');
      expect(markFailRes.ok, isFalse);
      expect(markFailRes.message, contains('本地账本标记失败'));

      // P1-3: switching device while markConfirmed is awaiting MUST NOT overwrite new device state.
      gatedStore.failMarkUnknown = false;
      gatedStore.onMarkConfirmedEntered = Completer<void>();
      gatedStore.markConfirmedGate = Completer<void>();
      var swFlip = true;
      final swVault = InMemorySecureVault();
      final swStore = _GatedPendingWriteStore(swVault)
        ..onMarkConfirmedEntered = Completer<void>()
        ..markConfirmedGate = Completer<void>();
      await swVault.writeMetadata('devices_v1', jsonEncode([dev1.toJson(), dev2.toJson()]));
      await swVault.writeMetadata('active_device_id_v1', 'dev-4b');
      await swVault.writeToken('dev-4b', 'tok-4b');
      final swClient = U30ApiClient(
        dioFactory: (_, __) => _fakeDio((req) async {
          if (req.uri.path == '/api/ping') {
            return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-4b'});
          }
          if (req.uri.path == '/api/auth/status') return _json({'ok': 1, 'authenticated': true});
          if (req.uri.path == '/api/call') {
            final method = (req.data as Map)['method'].toString();
            if (method == 'wifi.get') {
              return _json({'ok': 1, 'enabled': swFlip, 'ssid': 'JpAP', 'band': '5', 'country': 'JP', 'channel': '36'});
            }
            if (method == 'wifi.power') {
              swFlip = false;
              return _json({'ok': 1});
            }
          }
          return _json({'ok': 1});
        }),
      );
      final swContainer = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(swVault),
          apiClientProvider.overrideWithValue(swClient),
          pendingWriteStoreProvider.overrideWithValue(swStore),
          wifiHotspotProvider.overrideWith(() => WifiHotspotController(readbackPowerDelay: Duration.zero, readbackConfigDelay: Duration.zero)),
        ],
      );
      addTearDown(swContainer.dispose);
      await swContainer.read(connectionProvider.notifier).initialize();
      final swCtrl = swContainer.read(wifiHotspotProvider.notifier);
      await swCtrl.refreshAll(includeClients: false);
      final pendingPower = swCtrl.setPower(false);
      await swStore.onMarkConfirmedEntered!.future;
      await swContainer.read(connectionProvider.notifier).selectDevice('dev-2');
      swStore.markConfirmedGate!.complete();
      final swRes = await pendingPower;
      expect(swRes.ok, isFalse);
      expect(swContainer.read(wifiHotspotProvider).notice, isNull);
      expect(swContainer.read(wifiHotspotProvider).wifiKnown, isFalse);
    });
  });

  group('TrafficLedgerController P1-1/P1-2/P2-1', () {
    test('updates saved target values on partial sync, preserves PLAN/traffic_failed, and never fabricates reset_day', () async {
      final vault = InMemorySecureVault();
      var trafficDev = 'sipa_eth8';
      final savedReqs = <Map<String, dynamic>>[];
      var saveResp = <String, dynamic>{
        'ok': 0,
        'partial': true,
        'profile_saved': true,
        'traffic_failed': {'cap': 'timeout', 'daily': 'timeout', 'archive': 'io error'},
        'profile': {'cap_gb': 30, 'daily_gb': 5, 'traffic_pending': ['CAP', 'PLAN'], 'traffic_archive_pending': true},
      };
      var ovPayload = _simOverviewPayload();
      var saveStatus = 200;
      final container = await _bootAuthed(vault, (method, params, _) async {
        if (method == 'sim.overview') return _json(ovPayload);
        if (method == 'traffic.get') {
          return _json({
            'ok': 1,
            'traffic': {
              'device': trafficDev,
              'reset_day': 1,
              'cap': {'bytes': 10737418240, 'warn': 80},
              'daily': {'bytes': 0},
              'cycle': {'used': 1000, 'days_left': 12},
              'today': {'rx': 400, 'tx': 100},
              'days': [{'date': '2026-12-21', 'rx': 400, 'tx': 100}],
            },
          });
        }
        if (method == 'sim.card_save') {
          savedReqs.add(params);
          return _json(saveResp, status: saveStatus);
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(trafficLedgerProvider.notifier);
      await ctrl.refreshAll();
      expect(container.read(trafficLedgerProvider).bindingVerified, isFalse);
      expect((await ctrl.saveQuota(capGb: 30)).ok, isFalse);

      trafficDev = 'sipa_eth0';
      await ctrl.refreshAll();
      expect(container.read(trafficLedgerProvider).card?.capGb, 10.0);

      // P1-1 & P1-2: 10 GB -> 30 GB partial failure MUST update card.capGb to 30.0 & union traffic_failed + PLAN.
      final partial = await ctrl.saveQuota(capGb: 30, dailyGb: 5);
      expect(partial.ok, isFalse);
      final afterPartial = container.read(trafficLedgerProvider).card!;
      expect(afterPartial.capGb, 30.0);
      expect(afterPartial.dailyGb, 5.0);
      expect(afterPartial.trafficPending, ['CAP', 'DAILY', 'PLAN']);
      expect(afterPartial.retryablePending, ['CAP', 'DAILY']);
      expect(afterPartial.unsupportedPending, ['PLAN']);
      expect(afterPartial.trafficArchivePending, isTrue);

      // Retry MUST send cap_gb=30.0 (NEVER old 10.0!).
      saveResp = {'ok': 1, 'msg': 'ok'};
      await ctrl.saveQuota(retryPendingOnly: true);
      expect(savedReqs.last['cap_gb'], 30.0);
      expect(savedReqs.last['daily_gb'], 5.0);
      expect(savedReqs.last.containsKey('reset_day'), isFalse);

      // P1-2: Archive-only + PLAN pending MUST NOT fabricate reset_day write.
      ovPayload = _simOverviewPayload(trafficPending: ['PLAN'], archivePending: true);
      await ctrl.refreshAll();
      final countBefore = savedReqs.length;
      final archOnly = await ctrl.saveQuota(retryPendingOnly: true);
      expect(archOnly.ok, isFalse);
      expect(savedReqs.length, countBefore);

      // P2-1: acceptedPending (HTTP 202) returns ok=true with 已受理.
      ovPayload = _simOverviewPayload();
      await ctrl.refreshAll();
      saveStatus = 202;
      saveResp = {'ok': 1, 'pending': true};
      final acc = await ctrl.saveQuota(capGb: 40);
      expect(acc.ok, isTrue);
      expect(acc.message, contains('已受理'));
    });

    test('P1-1: partial profile omitting pending target field sets bindingVerified=false and blocks stale retry', () async {
      final vault = InMemorySecureVault();
      final savedReqs = <Map<String, dynamic>>[];
      final container = await _bootAuthed(vault, (method, params, _) async {
        if (method == 'sim.overview') return _json(_simOverviewPayload());
        if (method == 'traffic.get') {
          return _json({
            'ok': 1,
            'traffic': {
              'device': 'sipa_eth0',
              'reset_day': 1,
              'cap': {'bytes': 10737418240, 'warn': 80},
              'daily': {'bytes': 0},
              'cycle': {'used': 1000, 'days_left': 12},
              'today': {'rx': 400, 'tx': 100},
              'days': const [],
            },
          });
        }
        if (method == 'sim.card_save') {
          savedReqs.add(params);
          return _json({
            'ok': 0,
            'partial': true,
            'profile_saved': true,
            'profile': {'traffic_pending': ['CAP']},
          });
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(trafficLedgerProvider.notifier);
      await ctrl.refreshAll();
      expect(container.read(trafficLedgerProvider).bindingVerified, isTrue);
      expect(container.read(trafficLedgerProvider).card?.capGb, 10.0);

      final partial = await ctrl.saveQuota(capGb: 30);
      expect(partial.ok, isFalse);
      expect(container.read(trafficLedgerProvider).bindingVerified, isFalse);
      final reqCountAfterPartial = savedReqs.length;

      final retry = await ctrl.saveQuota(retryPendingOnly: true);
      expect(retry.ok, isFalse);
      expect(savedReqs.length, reqCountAfterPartial);
    });
  });

  group('CellularController P1-5/P1-6/P1-7/P1-8/P2-2/P2-3', () {
    test('enforces APN strictness, cross-module mutex, standby confirm guard, LTE unknown, and NR baseline verify', () async {
      final vault = InMemorySecureVault();
      final sent = <({String method, Map<String, dynamic> params})>[];
      var lockNrCurrent = '41';
      var modeValue = 'auto';
      ResponseBody lockNrResp() => _json({'ok': 1});
      var lockLteResp = () => _json({'ok': 0, 'error': 'lte rejected'});
      ResponseBody standbyResp(Map<String, dynamic> p) => _json({'ok': 0, 'error': 'rejected', 'sim2_standby': {'supported': true, 'enabled': true, 'active': false}});
      var voResp = <String, dynamic>{
        'ok': 1,
        'service_active': false,
        'status': {'state': 'stopped', 'pid': 0, 'multi_blocked': false, 'voice_otp_armed': false},
      };
      var dlResp = <String, dynamic>{'ok': 1, 'download': {'running': false, 'phase': 'idle'}};
      var opResp = <String, dynamic>{'ok': 1, 'matched': true, 'op': {'running': false, 'phase': 'idle'}};
      var jobResp = <String, dynamic>{'ok': 1, 'job': {'kind': '', 'state': 'none'}};
      var dataResp = <String, dynamic>{'ok': 1, 'slot': 1, 'state': 'up', 'iface': 'sipa_eth0', 'apn': 'cmnet', 'pdp': 'IPV4V6', 'auth': 'none', 'user': '', 'password_set': false, 'roaming': true};

      final container = await _bootAuthed(
        vault,
        (method, params, _) async {
          sent.add((method: method, params: params));
          if (method == 'sim.overview') return _json(_simOverviewPayload());
          if (method == 'sim.switch_status') return _json({'ok': 1, 'switch': {'running': false, 'phase': 'idle'}, 'flash': {'running': false, 'phase': 'idle'}});
          if (method == 'data.get') return _json(dataResp);
          if (method == 'vowifi.status') return _json(voResp);
          if (method == 'euicc.download_status') return _json(dlResp);
          if (method == 'euicc.op_status') return _json(opResp);
          if (method == 'job.status') return _json(jobResp);
          if (method == 'lock.get') return _json({'ok': 1, 'data': {'nr': {'locked': lockNrCurrent}, 'lte': {'locked': ''}, 'mode': {'value': modeValue}}});
          if (method == 'lock.set') return params['kind'] == 'nr' ? lockNrResp() : lockLteResp();
          if (method == 'sim.standby_set') return standbyResp(params);
          return _json({'ok': 1, 'running': false, 'enabled': false});
        },
        extraOverrides: [
          esimProvider.overrideWith(() => _StubEsimCtrl(const EsimState())),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(cellularProvider.notifier);
      // P2-2: invalid mode keeps bandLock.known=true, modeKnown=false; stopped idle VoWiFi (omitted lines) is known & idle.
      modeValue = 'weird_mode';
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).bandLock.known, isTrue);
      expect(container.read(cellularProvider).bandLock.modeKnown, isFalse);
      expect(container.read(cellularProvider).voStatusKnown, isTrue);
      expect(container.read(cellularProvider).voBusy, isFalse);
      expect(container.read(cellularProvider).jobStatusKnown, isTrue);
      expect(container.read(cellularProvider).euJobRunning, isFalse);

      // P1-5: missing roaming / invalid pdp / wrong slot -> isComplete=false and blocks saveApn.
      dataResp = {'ok': 1, 'slot': 1, 'apn': 'cmnet', 'pdp': 'IPV4V6', 'auth': 'none'};
      await ctrl.loadApnForSlot(1);
      expect(container.read(cellularProvider).apn.isComplete, isFalse);
      expect((await ctrl.saveApn(slot: 1, apn: 'cmnet', pdp: 'IPV4V6', auth: 'none', user: '', password: '', roaming: true)).ok, isFalse);

      dataResp = {'ok': 1, 'slot': 2, 'apn': 'cmnet', 'pdp': 'IPV4V6', 'auth': 'none', 'roaming': true};
      await ctrl.loadApnForSlot(1);
      expect(container.read(cellularProvider).apn.isComplete, isFalse);

      // P1-6: real nested multi_blocked / active_call / euicc.download_status / euicc.op_status / job.status state='running' block writes.
      voResp = {'ok': 1, 'service_active': false, 'status': {'state': 'stopped', 'multi_blocked': true}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).voStatusKnown, isTrue);
      expect(container.read(cellularProvider).voBusy, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      voResp = {'ok': 1, 'service_active': true, 'status': {'state': 'registered', 'active_call': {'call_id': 'c1', 'state': 'confirmed'}}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).voStatusKnown, isTrue);
      expect(container.read(cellularProvider).voBusy, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      voResp = {'ok': 1, 'service_active': false, 'status': {'state': 'stopped', 'pid': 0, 'multi_blocked': false, 'voice_otp_armed': false}};
      await container.read(vowifiProvider.notifier).refreshStatus();
      dlResp = {'ok': 1, 'download': {'running': true, 'phase': 'downloading'}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).euJobRunning, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      dlResp = {'ok': 1, 'download': {'running': false, 'needs_confirmation': true, 'phase': 'unknown'}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).euJobRunning, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      dlResp = {'ok': 1, 'download': {'running': false, 'phase': 'idle'}};
      opResp = {'ok': 1, 'matched': true, 'op': {'running': true, 'phase': 'running'}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).euJobRunning, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      opResp = {'ok': 1, 'matched': true, 'op': {'running': false, 'phase': 'idle'}};
      jobResp = {'ok': 1, 'job': {'kind': 'backup-import', 'state': 'running'}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).euJobRunning, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      jobResp = {'ok': 1, 'job': {'kind': '', 'state': 'none'}};
      await ctrl.refreshAll();
      expect(container.read(cellularProvider).euJobRunning, isFalse);

      // P1-7: failed setSim2Standby MUST NOT overwrite deviceOps.sim2Standby.
      final sbFail = await ctrl.setSim2Standby(true);
      expect(sbFail.ok, isFalse);
      expect(container.read(deviceOpsProvider).sim2Standby?.enabled, isFalse);

      // P1-8: LTE timeout/unknown sets lteOutcomeUnknown=true and blocks restorePreviousNrBand.
      lockLteResp = () => throw DioException.connectionTimeout(timeout: const Duration(seconds: 1), requestOptions: RequestOptions(path: '/api/call'));
      final unk = await ctrl.applyBandLock(nrVal: '78', lteVal: '3');
      expect(unk.ok, isFalse);
      expect(container.read(cellularProvider).bandLockHalfApplied?.lteOutcomeUnknown, isTrue);
      expect((await ctrl.restorePreviousNrBand()).ok, isFalse);

      // P1-8: definitive LTE failure allows restore ONLY if live NR == appliedNr.
      lockLteResp = () => _json({'ok': 0, 'error': 'lte rejected'});
      await ctrl.applyBandLock(nrVal: '78', lteVal: '3');
      lockNrCurrent = '28'; // Changed externally!
      final aborted = await ctrl.restorePreviousNrBand();
      expect(aborted.ok, isFalse);
      expect(aborted.message, contains('已取消恢复'));
      expect(container.read(cellularProvider).bandLockHalfApplied, isNull);

      // Matching appliedNr permits restore.
      lockNrCurrent = '41';
      await ctrl.applyBandLock(nrVal: '78', lteVal: '3');
      lockNrCurrent = '78';
      sent.clear();
      final restored = await ctrl.restorePreviousNrBand();
      expect(restored.ok, isTrue);
      expect(sent.where((e) => e.method == 'lock.set').single.params, {'kind': 'nr', 'val': '41'});

      // Airplane polarity check.
      await ctrl.setAirplaneMode(true);
      expect(sent.last.params, {'slot': 'all', 'state': 'off'});
      await ctrl.setAirplaneMode(false);
      expect(sent.last.params, {'slot': 'all', 'state': 'on'});

      // P1-6: eSIM busy/downloadLocked blocks cellular writes.
      final esimLockedContainer = await _bootAuthed(
        InMemorySecureVault(),
        (method, _, __) async {
          if (method == 'sim.overview') return _json(_simOverviewPayload());
          if (method == 'sim.switch_status') return _json({'ok': 1, 'switch': {'running': false}, 'flash': {'running': false}});
          if (method == 'vowifi.status') return _json({'ok': 1, 'service_active': false, 'status': {'state': 'stopped', 'pid': 0}});
          if (method == 'euicc.download_status') return _json({'ok': 1, 'download': {'running': false}});
          if (method == 'euicc.op_status') return _json({'ok': 1, 'op': {'running': false}});
          if (method == 'job.status') return _json({'ok': 1, 'job': {'kind': '', 'state': 'none'}});
          if (method == 'lock.get') return _json({'ok': 1, 'data': {'nr': {'locked': ''}, 'lte': {'locked': ''}, 'mode': {'value': 'auto'}}});
          return _json({'ok': 1, 'running': false, 'enabled': false});
        },
        extraOverrides: [
          esimProvider.overrideWith(() => _StubEsimCtrl(const EsimState(busy: true))),
        ],
      );
      addTearDown(esimLockedContainer.dispose);
      final esimCellCtrl = esimLockedContainer.read(cellularProvider.notifier);
      await esimCellCtrl.refreshAll();
      expect((await esimCellCtrl.setAirplaneMode(true)).ok, isFalse);
    });

    test('R3 P1/P2 & real mu300-api auth: rejects empty line [{}], slot:1.0 without throw, and maps auth:"" to none', () async {
      final vault = InMemorySecureVault();
      var dataResp = <String, dynamic>{'ok': 1, 'state': 'up', 'iface': 'sipa_eth0', 'apn': 'cmnet', 'pdp': 'IPV4V6', 'auth': 'none', 'roaming': true};
      var voResp = <String, dynamic>{'ok': 1, 'service_active': true, 'status': {'state': 'registered', 'lines': [{}]}};
      var dlResp = <String, dynamic>{'ok': 1, 'download': {'running': false}};
      var opResp = <String, dynamic>{'ok': 1, 'op': {'running': false}};
      var jobResp = <String, dynamic>{'ok': 1, 'job': <String, dynamic>{}};
      final container = await _bootAuthed(
        vault,
        (method, _, __) async {
          if (method == 'sim.overview') return _json(_simOverviewPayload());
          if (method == 'sim.switch_status') return _json({'ok': 1, 'switch': {'running': false}, 'flash': {'running': false}});
          if (method == 'data.get') return _json(dataResp);
          if (method == 'vowifi.status') return _json(voResp);
          if (method == 'euicc.download_status') return _json(dlResp);
          if (method == 'euicc.op_status') return _json(opResp);
          if (method == 'job.status') return _json(jobResp);
          if (method == 'lock.get') return _json({'ok': 1, 'data': {'nr': {'locked': ''}, 'lte': {'locked': ''}, 'mode': {'value': 'auto'}}});
          return _json({'ok': 1, 'running': false, 'enabled': false});
        },
        extraOverrides: [
          esimProvider.overrideWith(() => _StubEsimCtrl(const EsimState())),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(cellularProvider.notifier);

      // R3 P1: nested lines:[{}] and malformed job:{} missing state both fail closed.
      await ctrl.refreshAll();
      var st = container.read(cellularProvider);
      expect(st.voStatusKnown, isFalse);
      expect(st.jobStatusKnown, isFalse);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      // R3 P1: top-level legacy {'ok': 1, 'lines': [{}]} also fails closed.
      voResp = {'ok': 1, 'lines': [{}]};
      jobResp = {'ok': 1, 'job': {'kind': '', 'state': 'none'}};
      await ctrl.refreshAll();
      st = container.read(cellularProvider);
      expect(st.voStatusKnown, isFalse);
      expect(st.jobStatusKnown, isTrue);
      expect((await ctrl.toggleMobileData(false)).ok, isFalse);

      // P1-5: missing slot echo blocks saveApn.
      expect(st.apn.isComplete, isFalse);
      expect((await ctrl.saveApn(slot: 1, apn: 'cmnet', pdp: 'IPV4V6', auth: 'none', user: '', password: '', roaming: true)).ok, isFalse);

      // P1-5: explicit null slot echo blocks saveApn.
      dataResp = {'ok': 1, 'slot': null, 'apn': 'cmnet', 'pdp': 'IPV4V6', 'auth': 'none', 'roaming': true};
      await ctrl.loadApnForSlot(1);
      expect(container.read(cellularProvider).apn.isComplete, isFalse);

      // R3 P2: slot: 1.0 (double) must NOT throw TypeError and must fail closed.
      dataResp = {'ok': 1, 'slot': 1.0, 'apn': 'cmnet', 'pdp': 'IPV4V6', 'auth': 'none', 'roaming': true};
      await ctrl.loadApnForSlot(1);
      expect(container.read(cellularProvider).apn.isComplete, isFalse);

      // Real mu300-api auth:"" maps to 'none' with roaming.slots=[true, false].
      dataResp = {'ok': 1, 'slot': 1, 'apn': 'cmnet', 'pdp': 'IP', 'auth': '', 'roaming': {'slots': [true, false]}};
      await ctrl.loadApnForSlot(1);
      expect(container.read(cellularProvider).apn.isComplete, isTrue);
      expect(container.read(cellularProvider).apn.auth, 'none');

      // Missing auth, null auth, or unrecognized auth still fail closed.
      for (final bad in [
        {'ok': 1, 'slot': 1, 'apn': 'cmnet', 'pdp': 'IP', 'roaming': true},
        {'ok': 1, 'slot': 1, 'apn': 'cmnet', 'pdp': 'IP', 'auth': null, 'roaming': true},
        {'ok': 1, 'slot': 1, 'apn': 'cmnet', 'pdp': 'IP', 'auth': 'weird', 'roaming': true},
      ]) {
        dataResp = bad;
        await ctrl.loadApnForSlot(1);
        expect(container.read(cellularProvider).apn.isComplete, isFalse);
      }
    });
  });

  group('Phase 4B 360x740 widget checks', () {
    void useSmallScreen(WidgetTester tester) {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    testWidgets('MorePage renders 3 approved groups without overflow', (tester) async {
      useSmallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [connectionProvider.overrideWith(_StubAuthedConn.new)],
          child: MaterialApp(home: Scaffold(body: MorePage(isDark: true, onToggleTheme: () {}, onOpenConfig: () {}, onOpenPowerCpu: () {}, onOpenDeviceOps: () {}, onOpenWifi: () {}, onOpenTraffic: () {}, onOpenCellular: () {}))),
        ),
      );
      await tester.pump();
      expect(find.text('网络与连接'), findsOneWidget);
      expect(find.text('Wi-Fi 热点与终端'), findsOneWidget);
      expect(find.text('流量账本与配额'), findsOneWidget);
      expect(find.text('蜂窝网络与双卡'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('关于 U30Air'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('接入、安全与偏好'), findsOneWidget);
    });

    testWidgets('OverviewPage has Wi-Fi hotspot chip and tappable Traffic tile', (tester) async {
      useSmallScreen(tester);
      var trafficOpened = 0;
      var wifiOpened = 0;
      final container = ProviderContainer(overrides: [connectionProvider.overrideWith(_StubAuthedConn.new), overviewProvider.overrideWith(_StubOverviewCtrl.new)]);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(home: Scaffold(body: OverviewPage(onOpenConfig: () {}, onJumpTab: (_) {}, onOpenPowerCpu: () {}, onOpenTraffic: () => trafficOpened++, onOpenWifi: () => wifiOpened++))),
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(find.text('流量账本'), 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(find.text('流量账本'));
      await tester.pump();
      expect(trafficOpened, 1);
      await tester.scrollUntilVisible(find.text('Wi-Fi 热点'), 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(find.text('Wi-Fi 热点'));
      await tester.pump();
      expect(wifiOpened, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
    });

    testWidgets('CellularSimPage keeps high-risk radio ExpansionTile collapsed by default', (tester) async {
      useSmallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            deviceOpsProvider.overrideWith(() => _StubDeviceOpsCtrl(const DeviceOpsState(simKnown: true, sim2StandbyProtected: false))),
            cellularProvider.overrideWith(() => _StubCellularCtrl(const CellularPageState())),
          ],
          child: const MaterialApp(home: CellularSimPage()),
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(find.textContaining('高危射频与基带操作'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('保存 NR + LTE 锁频'), findsNothing);
    });

    testWidgets('WifiHotspotPage disconnect confirm explicitly states no auto-rollback', (tester) async {
      useSmallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            deviceOpsProvider.overrideWith(() => _StubDeviceOpsCtrl(const DeviceOpsState(wifiKnown: true))),
            wifiHotspotProvider.overrideWith(() => _StubWifiCtrl(const WifiHotspotState(wifiKnown: true, enabled: true, ssid: 'TestAP'))),
          ],
          child: const MaterialApp(home: WifiHotspotPage()),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('关闭热点'));
      await tester.pumpAndSettle();
      expect(find.textContaining('不会自动回滚'), findsOneWidget);
    });
  });
}
