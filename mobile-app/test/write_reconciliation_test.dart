import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/vpn_models.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/core/state/pending_writes.dart';
import 'package:u30air_app/features/more/more_page.dart';
import 'package:u30air_app/features/overview/overview_controller.dart';
import 'package:u30air_app/features/overview/overview_page.dart';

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

ResponseBody _json(Map<String, dynamic> body, {int status = 200}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

Dio _fakeDio(_Handler handler) {
  final dio = Dio(
    BaseOptions(
      followRedirects: false,
      validateStatus: (s) => s != null && s < 600,
    ),
  );
  dio.httpClientAdapter = _FakeAdapter(handler);
  return dio;
}

class _StubAuthedConn extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(
        initialized: true,
        devices: [
          DeviceProfile(
            id: 'dev-r1',
            name: 'U30Air Test',
            username: 'ubuntu',
            expectedDeviceId: 'hw-r1',
            endpoints: [
              ServerEndpoint(
                id: 'ep-1',
                label: 'HTTPS',
                baseUrl: 'https://router.example.com',
                trustLevel: EndpointTrustLevel.trustedHttps,
              ),
            ],
            activeEndpointId: 'ep-1',
          ),
        ],
        activeDeviceId: 'dev-r1',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok-r1',
        sessionEpoch: 1,
        sessionVerification: SessionVerificationStatus.verified,
      );
}

class _StubOverviewCtrl extends OverviewController {
  @override
  OverviewState build() => const OverviewState();
}

class _GatedPendingWriteStore extends PendingWriteStore {
  _GatedPendingWriteStore(super.vault);

  Completer<void>? archiveGate;
  final List<String> archivedIds = [];

  @override
  Future<List<PendingWriteRecord>> archiveUserAcknowledged(String id) async {
    archivedIds.add(id);
    final gate = archiveGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.archiveUserAcknowledged(id);
  }
}

Future<ProviderContainer> _bootAuthenticated(
  WidgetTester? tester, {
  required InMemorySecureVault vault,
  required _Handler handler,
}) async {
  final dev = DeviceProfile(
    id: 'dev-r1',
    name: 'U30Air Test',
    username: 'ubuntu',
    expectedDeviceId: 'hw-r1',
    endpoints: const [
      ServerEndpoint(
        id: 'ep-1',
        label: 'HTTPS',
        baseUrl: 'https://router.example.com',
        trustLevel: EndpointTrustLevel.trustedHttps,
      ),
    ],
    activeEndpointId: 'ep-1',
  );
  await vault.writeMetadata('devices_v1', jsonEncode([dev.toJson()]));
  await vault.writeMetadata('active_device_id_v1', 'dev-r1');
  await vault.writeToken('dev-r1', 'tok-r1');
  final client = U30ApiClient(dioFactory: (_, __) => _fakeDio(handler));
  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
    ],
  );
  await container.read(connectionProvider.notifier).initialize();
  return container;
}

void main() {
  group('API allowlist boundaries', () {
    test('Phase 4 read-only RPCs allowed; single-shot and writes blocked', () {
      for (final m in [
        'wifi.get',
        'traffic.get',
        'data.get',
        'lock.get',
        'tailscale.status',
        'comm.push_get',
        'job.status',
      ]) {
        expect(isSafeAutoRetry(m, null), isTrue, reason: '$m should be safe read');
      }
      for (final m in [
        'vowifi.sim_check',
        'vowifi.probe',
        'vowifi.entitlement',
        'wifi.set',
        'wifi.power',
        'sim.card_save',
        'vpn.merge',
        'comm.push_test',
        'comm.tg_test',
        'comm.push_retry_now',
      ]) {
        expect(isSafeAutoRetry(m, null), isFalse, reason: '$m must not auto-retry');
      }
    });
  });

  group('Sanitized ledger & Codex P1-2 partial outcome fixtures', () {
    test('redacts secrets, bearer tokens, URLs, and raw ICCIDs before storing', () async {
      final vault = InMemorySecureVault();
      final store = PendingWriteStore(vault);
      final rec = await store.beginWrite(
        deviceId: 'dev-1',
        action: 'wifi.set',
        targetScope: 'pwd=supersecret https://sub.example.com/tok?k=1 Bearer abc.def',
        trackingId: 'token=rawtok123',
        simSlot: 1,
        iccidMasked: '89860012345678901234',
      );
      await store.markPartial(
        rec.id,
        detailSummary: 'password=myPass Bearer xyz987 https://secret.example.com/a',
        pendingFields: const ['CAP', 'WARN'],
      );
      final raw = await vault.readMetadata('pending_writes_v1') ?? '';
      expect(raw, isNot(contains('supersecret')));
      expect(raw, isNot(contains('sub.example.com')));
      expect(raw, isNot(contains('abc.def')));
      expect(raw, isNot(contains('rawtok123')));
      expect(raw, isNot(contains('myPass')));
      expect(raw, isNot(contains('xyz987')));
      expect(raw, isNot(contains('89860012345678901234')));
      expect(raw, contains('898600••••••1234'));
      expect(raw, contains('[redacted]'));
      expect(raw, contains('[redacted-url]'));
    });

    test('sim.card_save ok:0 + partial:true preserves profileSaved and pending details', () {
      final env = parseApiResult(200, {
        'ok': 0,
        'partial': true,
        'profile_saved': true,
        'traffic_failed': {'cap': 'timeout'},
        'profile': {
          'traffic_pending': ['CAP', 'WARN'],
          'traffic_archive_pending': true,
        },
        'error': 'partial sync error',
      });
      final res = classifyWriteOutcome(
        env,
        action: 'sim.card_save',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(res.kind, WriteOutcomeKind.partial);
      expect(res.phase, WriteLifecyclePhase.partial);
      expect(res.profileSaved, isTrue);
      expect(res.trafficArchivePending, isTrue);
      expect(res.pendingFields, containsAll(['CAP', 'WARN', 'cap', 'ARCHIVE_PENDING']));
      expect(res.detailSummary, contains('档案已保存'));
      expect(res.detailSummary, contains('待同步字段'));
      expect(res.detailSummary, contains('历史流量归档未完成'));
    });

    test('vpn.sub_refresh ok:0 with failed_ids + merged preserves partial batch state', () {
      final env = parseApiResult(200, {
        'ok': 0,
        'changed': true,
        'changed_ids': ['sub1'],
        'unchanged_ids': [],
        'failed_ids': ['sub2'],
        'results': {'sub1': {'ok': 1}, 'sub2': {'ok': 0}},
        'merged': {'ok': 1, 'msg': 'merged sub1'},
        'error': 'sub2 fetch failed',
      });
      final res = classifyWriteOutcome(
        env,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(res.kind, WriteOutcomeKind.partial);
      expect(res.phase, WriteLifecyclePhase.partial);
      expect(res.changedIds, ['sub1']);
      expect(res.failedIds, ['sub2']);
      expect(res.merged?['ok'], 1);
      expect(res.detailSummary, contains('部分订阅更新失败'));
    });

    test('reconcilePendingWrite only executes read-only RPCs and never replays writes', () async {
      final vault = InMemorySecureVault();
      final store = PendingWriteStore(vault);
      final rec = await store.beginWrite(
        deviceId: 'dev-r1',
        action: 'wifi.power',
        targetScope: 'hotspot',
        sessionEpoch: 1,
        endpointVersion: 1,
      );
      final seenMethods = <String>[];
      final container = await _bootAuthenticated(
        null,
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-r1'});
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 1, 'authenticated': true});
          }
          if (req.uri.path == '/api/call') {
            final method = (req.data as Map)['method'].toString();
            seenMethods.add(method);
            return _json({'ok': 1, 'enabled': false});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      // Cold start promotes inFlight -> needsVerification + phase unknown.
      final loaded = container.read(connectionProvider).activePendingWrites;
      expect(loaded.single.status, PendingWriteStatus.needsVerification);
      expect(loaded.single.phase, WriteLifecyclePhase.unknown);

      final result = await container
          .read(connectionProvider.notifier)
          .reconcilePendingWrite(rec.id);
      expect(seenMethods, ['wifi.get']);
      expect(seenMethods, isNot(contains('wifi.power')));
      expect(result.decision, ReconciliationDecision.stillUnknown);
      expect(result.summary, contains('已关闭'));
      expect(result.summary, contains('知情归档'));
      // Record MUST remain until user explicitly archives it.
      expect(container.read(connectionProvider).activePendingWrites.length, 1);

      await container.read(connectionProvider.notifier).archivePendingWrite(rec.id);
      expect(container.read(connectionProvider).activePendingWrites, isEmpty);
    });

    test('sim.card_save reconcile matches slot & iccidMasked strictly and detects partial/synced', () async {
      final vault = InMemorySecureVault();
      final store = PendingWriteStore(vault);
      final rec = await store.beginWrite(
        deviceId: 'dev-r1',
        action: 'sim.card_save',
        targetScope: 'SIM 1',
        simSlot: 1,
        iccidMasked: '898600••••••1234',
      );
      var slotResp = <String, dynamic>{
        'slot': 1,
        'iccid_masked': '898600••••••9999',
        'profile': {'traffic_pending': <String>[], 'traffic_archive_pending': false},
      };
      final container = await _bootAuthenticated(
        null,
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-r1'});
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 1, 'authenticated': true});
          }
          return _json({
            'ok': 1,
            'active_slot': 1,
            'slots': [slotResp],
          });
        },
      );
      addTearDown(container.dispose);

      // Mismatched ICCID must stay unknown (never auto-clear).
      final mismatchRes = await container
          .read(connectionProvider.notifier)
          .reconcilePendingWrite(rec.id);
      expect(mismatchRes.decision, ReconciliationDecision.stillUnknown);

      // Matching ICCID with pending fields returns partial.
      slotResp = {
        'slot': 1,
        'iccid_masked': '898600••••••1234',
        'profile': {
          'traffic_pending': ['CAP'],
          'traffic_archive_pending': true,
        },
      };
      final partialRes = await container
          .read(connectionProvider.notifier)
          .reconcilePendingWrite(rec.id);
      expect(partialRes.decision, ReconciliationDecision.partial);
      expect(partialRes.pendingFields, containsAll(['CAP', 'ARCHIVE_PENDING']));

      // Clean profile without pending flags stays stillUnknown (must NOT auto-clear ledger without target field verification).
      slotResp = {
        'slot': 1,
        'iccid_masked': '898600••••••1234',
        'profile': {
          'traffic_pending': <String>[],
          'traffic_archive_pending': false,
        },
      };
      final okRes = await container
          .read(connectionProvider.notifier)
          .reconcilePendingWrite(rec.id);
      expect(okRes.decision, ReconciliationDecision.stillUnknown);
      expect(okRes.summary, contains('知情归档'));
      expect(container.read(connectionProvider).activePendingWrites.length, 1);

      // Missing simSlot / iccidMasked / profile must always remain stillUnknown.
      final missingRec = const PendingWriteRecord(
        id: 'missing-card',
        deviceId: 'dev-r1',
        action: 'sim.card_save',
        targetScope: 'SIM',
        createdAtEpochSec: 1,
        status: PendingWriteStatus.needsVerification,
      );
      final missRes = await reconcilePendingWriteRecord(
        missingRec,
        (_, __) async => parseApiResult(200, {'ok': 1, 'slots': []}),
      );
      expect(missRes.decision, ReconciliationDecision.stillUnknown);
    });

    test('Codex Round 2 counterexamples: eSIM fail, sim.switch unknown, VPN unchanged+failed, hex trackingId, JSON secret redaction', () async {
      // P1-1: eSIM running:false + ok:false must return failed (NEVER confirmed/succeeded).
      final esimRec = const PendingWriteRecord(
        id: 'e-1',
        deviceId: 'dev-r1',
        action: 'euicc.download',
        targetScope: 'euicc:download:SIM2',
        trackingId: '0123456789abcdef01234567',
        simSlot: 2,
        createdAtEpochSec: 1,
        status: PendingWriteStatus.needsVerification,
      );
      final esimFail = await reconcilePendingWriteRecord(
        esimRec,
        (m, _) async {
          if (m == 'job.status') {
            return parseApiResult(200, {'ok': 1, 'job': {'running': true, 'kind': 'unrelated_backup'}});
          }
          return parseApiResult(200, {
            'ok': 1,
            'download': {
              'operation_id': '0123456789abcdef01234567',
              'slot': 2,
              'running': false,
              'needs_confirmation': false,
              'ok': false,
            },
          });
        },
      );
      expect(esimFail.decision, ReconciliationDecision.failed);
      expect(esimFail.phase, WriteLifecyclePhase.failed);

      // P1-2: sim.switch unrecognized phase or wrong target_slot stays stillUnknown.
      final swRec = const PendingWriteRecord(
        id: 'sw-1',
        deviceId: 'dev-r1',
        action: 'sim.switch',
        targetScope: 'SIM 2',
        simSlot: 2,
        createdAtEpochSec: 1,
        status: PendingWriteStatus.needsVerification,
      );
      final swUnknown = await reconcilePendingWriteRecord(
        swRec,
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'running': false,
          'phase': 'weird_custom_phase',
          'actual_slot': 2,
          'target_slot': 2,
        }),
      );
      expect(swUnknown.decision, ReconciliationDecision.stillUnknown);

      final swOtherSlot = await reconcilePendingWriteRecord(
        swRec,
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'running': false,
          'phase': 'done',
          'actual_slot': 1,
          'target_slot': 1,
        }),
      );
      expect(swOtherSlot.decision, ReconciliationDecision.stillUnknown);

      // P1-4: vpn.sub_refresh with unchanged_ids + failed_ids (no changed_ids) is partial; merged ok:0 is not treated as success.
      final vpnEnv = parseApiResult(200, {
        'ok': 0,
        'changed': false,
        'changed_ids': <String>[],
        'unchanged_ids': ['sub1'],
        'failed_ids': ['sub2'],
        'results': {'sub1': {'ok': 1}, 'sub2': {'ok': 0}},
        'merged': {'ok': 0, 'skipped': true},
      });
      final vpnAssess = classifyWriteOutcome(
        vpnEnv,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(vpnAssess.kind, WriteOutcomeKind.partial);
      expect(vpnAssess.unchangedIds, ['sub1']);
      expect(vpnAssess.failedIds, ['sub2']);
      expect(vpnAssess.detailSummary, contains('跳过合并'));

      // P1-6: 24-char hex trackingId preserved verbatim; JSON-quoted secrets redacted.
      final vault = InMemorySecureVault();
      final store = PendingWriteStore(vault);
      final hexId = '0123456789abcdef01234567';
      final savedRec = await store.beginWrite(
        deviceId: 'dev-r1',
        action: 'euicc.download',
        targetScope: 'SIM 2',
        trackingId: hexId,
        simSlot: 2,
      );
      expect(savedRec.trackingId, hexId);
      await store.markUnknown(
        savedRec.id,
        detailSummary: '{"password":"jsonSecretValue","bark_url":"https://push.example.com/key"}',
      );
      final rawMeta = await vault.readMetadata('pending_writes_v1') ?? '';
      expect(rawMeta, contains(hexId));
      expect(rawMeta, isNot(contains('jsonSecretValue')));
      expect(rawMeta, isNot(contains('push.example.com')));

      // P2-2: Missing fields show 未知 instead of guessing 关闭/在线/自动.
      final wifiMiss = await reconcilePendingWriteRecord(
        const PendingWriteRecord(
          id: 'w-m',
          deviceId: 'dev-r1',
          action: 'wifi.power',
          targetScope: 'hotspot',
          createdAtEpochSec: 1,
          status: PendingWriteStatus.needsVerification,
        ),
        (_, __) async => parseApiResult(200, {'ok': 1}),
      );
      expect(wifiMiss.summary, contains('未知'));

      // P2-3: VpnNodeItem.copyWith preserves failed status when unrelated fields change.
      final failedNode = VpnNodeItem.fromJson({
        'name': 'n-fail',
        'tested': true,
        'delay': 0,
        'delay_error': 'TLS error',
      });
      expect(failedNode.delayStatus, VpnNodeDelayStatus.failed);
      final copied = failedNode.copyWith(clearDelayError: false);
      expect(copied.delayStatus, VpnNodeDelayStatus.failed);
    });

    test('P1-5: archive blocked during verifying and verifying clears on session switch', () async {
      final vault = InMemorySecureVault();
      final store = PendingWriteStore(vault);
      final rec = await store.beginWrite(
        deviceId: 'dev-r1',
        action: 'wifi.power',
        targetScope: 'hotspot',
      );
      final slowGet = Completer<ResponseBody>();
      final container = await _bootAuthenticated(
        null,
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-r1'});
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 1, 'authenticated': true});
          }
          if (req.uri.path == '/api/logout') {
            return _json({'ok': 1});
          }
          return slowGet.future;
        },
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      final reconFuture = ctrl.reconcilePendingWrite(rec.id);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        container.read(connectionProvider).activePendingWrites.single.phase,
        WriteLifecyclePhase.verifying,
      );
      // Archive MUST refuse while reconciling.
      expect(await ctrl.archivePendingWrite(rec.id), isFalse);

      // Logout switches session; reconcile finishes and MUST revert verifying cleanly.
      await ctrl.logout();
      slowGet.complete(_json({'ok': 1, 'enabled': true}));
      await reconFuture;
      final remaining = container
          .read(connectionProvider)
          .pendingWrites
          .where((r) => r.id == rec.id)
          .toList();
      expect(remaining.single.phase, isNot(WriteLifecyclePhase.verifying));
    });

    test('vowifi.sim_check runs as single-shot read without creating ledger entry', () async {
      final vault = InMemorySecureVault();
      var calls = 0;
      final container = await _bootAuthenticated(
        null,
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-r1'});
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 1, 'authenticated': true});
          }
          calls++;
          return _json({'ok': 1, 'epdg_fqdn': 'epdg.example.com'});
        },
      );
      addTearDown(container.dispose);

      final env = await container.read(connectionProvider.notifier).executeSingleShotRead(
            rpcMethod: 'vowifi.sim_check',
            params: const {'slot': 2},
          );
      expect(env?.ok, isTrue);
      expect(calls, 1);
      expect(container.read(connectionProvider).activePendingWrites, isEmpty);
    });
  });

  group('Phase 4A P2 UX fixes', () {
    test('VpnNodeItem distinguishes untested, testing, ok, timeout, and failed', () {
      const untested = VpnNodeItem(name: 'n0');
      const testing = VpnNodeItem(name: 'n1', testing: true);
      const ok = VpnNodeItem(name: 'n2', tested: true, delayMs: 42);
      final timeout = VpnNodeItem.fromJson({'name': 'n3', 'tested': true, 'delay': 0});
      final failed = VpnNodeItem.fromJson({
        'name': 'n4',
        'tested': true,
        'delay': 0,
        'delay_error': 'TLS handshake refused',
      });
      expect(untested.delayStatus, VpnNodeDelayStatus.untested);
      expect(testing.delayStatus, VpnNodeDelayStatus.testing);
      expect(ok.delayStatus, VpnNodeDelayStatus.ok);
      expect(timeout.delayStatus, VpnNodeDelayStatus.timeout);
      expect(failed.delayStatus, VpnNodeDelayStatus.failed);
    });

    testWidgets('change password dialog validates inline without closing', (tester) async {
      final container = ProviderContainer(
        overrides: [
          connectionProvider.overrideWith(_StubAuthedConn.new),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: MorePage(
                isDark: true,
                onToggleTheme: () {},
                onOpenConfig: () {},
                onOpenPowerCpu: () {},
                onOpenDeviceOps: () {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('修改设备登录密码'));
      await tester.pumpAndSettle();

      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'oldpass');
      await tester.enterText(fields.at(1), '123');
      await tester.enterText(fields.at(2), '456');
      await tester.tap(find.text('确认修改'));
      await tester.pumpAndSettle();

      // Dialog stays open with inline error visible.
      expect(find.text('新密码长度需为 6~128 位'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('overview uses accurate cellular redial copy', (tester) async {
      final container = ProviderContainer(
        overrides: [
          connectionProvider.overrideWith(_StubAuthedConn.new),
          overviewProvider.overrideWith(_StubOverviewCtrl.new),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: OverviewPage(
                onOpenConfig: () {},
                onJumpTab: (_) {},
                onOpenPowerCpu: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.scrollUntilVisible(
        find.text('蜂窝重拨'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('蜂窝重拨'), findsOneWidget);
      expect(find.text('重拨换 IP'), findsNothing);
      await tester.tap(find.text('蜂窝重拨'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('重拨蜂窝网络'), findsOneWidget);
      expect(find.textContaining('取决于基站策略'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
    });
  });

  group('Codex Round 3 Go-contract & regression checks', () {
    test('sim.flash_switch & sim.switch enforce strict slots, nested Go contract, and task ID attribution', () async {
      const baseFlash = PendingWriteRecord(
        id: 'fl-1',
        deviceId: 'dev-r1',
        action: 'sim.flash_switch',
        targetScope: 'sim:flash:SIM2',
        simSlot: 2,
        trackingId: 'task-fl-2',
        createdAtEpochSec: 1,
        status: PendingWriteStatus.needsVerification,
      );

      // Missing local simSlot -> stillUnknown even if payload says done/ok:1.
      final missLocalSlot = await reconcilePendingWriteRecord(
        const PendingWriteRecord(
          id: 'fl-noslot',
          deviceId: 'dev-r1',
          action: 'sim.flash_switch',
          targetScope: 'sim:flash',
          trackingId: 'task-fl-2',
          createdAtEpochSec: 1,
          status: PendingWriteStatus.needsVerification,
        ),
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'running': false,
          'phase': 'done',
          'orig_slot': 1,
          'target_slot': 2,
          'actual_slot': 1,
          'operation_id': 'task-fl-2',
        }),
      );
      expect(missLocalSlot.decision, ReconciliationDecision.stillUnknown);

      // Missing actual_slot, missing orig_slot, not restored to orig, or orig==target -> stillUnknown.
      for (final badPayload in <Map<String, dynamic>>[
        {'ok': 1, 'running': false, 'phase': 'done', 'orig_slot': 1, 'target_slot': 2, 'operation_id': 'task-fl-2'},
        {'ok': 1, 'running': false, 'phase': 'done', 'target_slot': 2, 'actual_slot': 1, 'operation_id': 'task-fl-2'},
        {'ok': 1, 'running': false, 'phase': 'done', 'orig_slot': 1, 'target_slot': 2, 'actual_slot': 2, 'operation_id': 'task-fl-2'},
        {'ok': 1, 'running': false, 'phase': 'done', 'orig_slot': 2, 'target_slot': 2, 'actual_slot': 2, 'operation_id': 'task-fl-2'},
      ]) {
        final r = await reconcilePendingWriteRecord(
          baseFlash,
          (_, __) async => parseApiResult(200, badPayload),
        );
        expect(r.decision, ReconciliationDecision.stillUnknown, reason: 'bad payload $badPayload');
      }

      // Real nested Go payload WITHOUT operation_id -> stillUnknown (never auto-deletes ledger).
      final nestedNoTid = await reconcilePendingWriteRecord(
        const PendingWriteRecord(
          id: 'fl-go',
          deviceId: 'dev-r1',
          action: 'sim.flash_switch',
          targetScope: 'sim:flash:SIM2',
          simSlot: 2,
          createdAtEpochSec: 1,
          status: PendingWriteStatus.needsVerification,
        ),
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'active_slot': 1,
          'switch': {'running': false, 'phase': 'idle', 'from_slot': 1, 'target_slot': 1, 'ok': null},
          'flash': {'running': false, 'phase': 'done', 'orig_slot': 1, 'target_slot': 2, 'actual_slot': 1, 'ok': 1},
        }),
      );
      expect(nestedNoTid.decision, ReconciliationDecision.stillUnknown);
      expect(nestedNoTid.summary, contains('SIM 1'));
      expect(nestedNoTid.summary, contains('知情归档'));

      // Real nested Go payload WITH matching operation_id -> confirmed.
      final nestedMatched = await reconcilePendingWriteRecord(
        baseFlash,
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'active_slot': 1,
          'switch': {'running': false, 'phase': 'idle', 'from_slot': 1, 'target_slot': 1, 'ok': null},
          'flash': {
            'running': false,
            'phase': 'done',
            'orig_slot': 1,
            'target_slot': 2,
            'actual_slot': 1,
            'ok': 1,
            'operation_id': 'task-fl-2',
          },
        }),
      );
      expect(nestedMatched.decision, ReconciliationDecision.confirmed);
      expect(nestedMatched.phase, WriteLifecyclePhase.succeeded);

      // Mismatched operation_id or mismatched target_slot -> stillUnknown.
      final wrongTid = await reconcilePendingWriteRecord(
        baseFlash,
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'flash': {
            'running': false,
            'phase': 'done',
            'orig_slot': 1,
            'target_slot': 2,
            'actual_slot': 1,
            'ok': 1,
            'operation_id': 'other-task',
          },
        }),
      );
      expect(wrongTid.decision, ReconciliationDecision.stillUnknown);

      final wrongTarget = await reconcilePendingWriteRecord(
        baseFlash,
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'flash': {
            'running': false,
            'phase': 'done',
            'orig_slot': 2,
            'target_slot': 1,
            'actual_slot': 2,
            'ok': 1,
            'operation_id': 'task-fl-2',
          },
        }),
      );
      expect(wrongTarget.decision, ReconciliationDecision.stillUnknown);

      // Sibling switch.running == true while reconciling sim.flash_switch -> stillPending.
      final siblingBusy = await reconcilePendingWriteRecord(
        baseFlash,
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'switch': {'running': true, 'phase': 'switching'},
          'flash': {'running': false, 'phase': 'idle'},
        }),
      );
      expect(siblingBusy.decision, ReconciliationDecision.stillPending);
    });

    test('vpn.sub_refresh handles List results, merged.ok:0, partial:true, and no_changes', () {
      // All subs succeeded (failed_ids: []) with real Go List results, but merged.ok == 0.
      final mergeFailEnv = parseApiResult(200, {
        'ok': 0,
        'changed': false,
        'changed_ids': ['sub1'],
        'unchanged_ids': <String>[],
        'failed_ids': <String>[],
        'results': [
          {'id': 'sub1', 'ok': 1, 'changed': true},
        ],
        'merged': {'ok': 0, 'error': 'preflight failed'},
      });
      final mergeFailRes = classifyWriteOutcome(
        mergeFailEnv,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(mergeFailRes.kind, WriteOutcomeKind.partial);
      expect(mergeFailRes.changedIds, ['sub1']);
      expect(mergeFailRes.pendingFields, ['MERGE']);
      expect(mergeFailRes.merged?['ok'], 0);
      expect(mergeFailRes.detailSummary, contains('合并失败'));

      // partial: true carrying VPN batch fields must NOT be hijacked by generic partial branch.
      final batchPartialEnv = parseApiResult(200, {
        'ok': 0,
        'partial': true,
        'changed_ids': ['sub1'],
        'unchanged_ids': <String>[],
        'failed_ids': ['sub2'],
        'results': [
          {'id': 'sub1', 'ok': 1},
          {'id': 'sub2', 'ok': 0},
        ],
        'merged': {'ok': 1},
      });
      final batchPartialRes = classifyWriteOutcome(
        batchPartialEnv,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(batchPartialRes.kind, WriteOutcomeKind.partial);
      expect(batchPartialRes.changedIds, ['sub1']);
      expect(batchPartialRes.failedIds, ['sub2']);
      expect(batchPartialRes.merged?['ok'], 1);
      expect(batchPartialRes.detailSummary, contains('部分订阅更新失败'));

      // Real Go no-change response -> succeeded with 无变更跳过合并.
      final noChangeEnv = parseApiResult(200, {
        'ok': 1,
        'changed': false,
        'changed_ids': <String>[],
        'unchanged_ids': ['sub1'],
        'failed_ids': <String>[],
        'results': [
          {'id': 'sub1', 'ok': 1, 'changed': false, 'skipped': true},
        ],
        'merged': {'ok': 1, 'skipped': true, 'reason': 'no_changes'},
      });
      final noChangeRes = classifyWriteOutcome(
        noChangeEnv,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(noChangeRes.kind, WriteOutcomeKind.succeeded);
      expect(noChangeRes.unchangedIds, ['sub1']);
      expect(noChangeRes.detailSummary, contains('无变更跳过合并'));

      // results List item with ok: 0 when failed_ids is omitted -> NOT succeeded.
      final omittedFailedEnv = parseApiResult(200, {
        'ok': 1,
        'changed_ids': ['sub1'],
        'unchanged_ids': <String>[],
        'results': [
          {'id': 'sub1', 'ok': 1},
          {'id': 'sub2', 'ok': 0},
        ],
        'merged': {'ok': 1},
      });
      final omittedFailedRes = classifyWriteOutcome(
        omittedFailedEnv,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(e),
      );
      expect(omittedFailedRes.kind, WriteOutcomeKind.partial);
      expect(omittedFailedRes.failedIds, ['sub2']);
      expect(omittedFailedRes.pendingFields, ['sub2']);
    });

    test('P1-5: archivePendingWrite first blocks concurrent reconcilePendingWrite and checks ownership', () async {
      final vault = InMemorySecureVault();
      final gatedStore = _GatedPendingWriteStore(vault);
      final rec = await gatedStore.beginWrite(
        deviceId: 'dev-r1',
        action: 'wifi.power',
        targetScope: 'hotspot',
      );
      final otherRec = await gatedStore.beginWrite(
        deviceId: 'dev-other',
        action: 'wifi.power',
        targetScope: 'hotspot',
      );
      final dev = DeviceProfile(
        id: 'dev-r1',
        name: 'U30Air Test',
        username: 'ubuntu',
        expectedDeviceId: 'hw-r1',
        endpoints: const [
          ServerEndpoint(
            id: 'ep-1',
            label: 'HTTPS',
            baseUrl: 'https://router.example.com',
            trustLevel: EndpointTrustLevel.trustedHttps,
          ),
        ],
        activeEndpointId: 'ep-1',
      );
      await vault.writeMetadata('devices_v1', jsonEncode([dev.toJson()]));
      await vault.writeMetadata('active_device_id_v1', 'dev-r1');
      await vault.writeToken('dev-r1', 'tok-r1');

      var rpcCalls = 0;
      final client = U30ApiClient(
        dioFactory: (_, __) => _fakeDio((req) async {
          if (req.uri.path == '/api/ping') {
            return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-r1'});
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 1, 'authenticated': true});
          }
          if (req.uri.path == '/api/call') {
            rpcCalls++;
          }
          return _json({'ok': 1});
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
          pendingWriteStoreProvider.overrideWithValue(gatedStore),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.initialize();

      // Start archive FIRST with async gate still pending.
      final gate = Completer<void>();
      gatedStore.archiveGate = gate;
      final archiveFut = ctrl.archivePendingWrite(rec.id);

      // Concurrent reconcile MUST be blocked immediately without network calls.
      final reconRes = await ctrl.reconcilePendingWrite(rec.id);
      expect(reconRes.decision, ReconciliationDecision.stillPending);
      expect(reconRes.summary, contains('归档'));
      expect(rpcCalls, 0);

      gate.complete();
      expect(await archiveFut, isTrue);
      expect(container.read(connectionProvider).activePendingWrites, isEmpty);

      // Nonexistent or other-device record returns false and leaves other device untouched.
      expect(await ctrl.archivePendingWrite('nonexistent-id'), isFalse);
      expect(await ctrl.archivePendingWrite(otherRec.id), isFalse);
      final allStored = await gatedStore.load(promoteInFlight: false);
      expect(allStored.map((r) => r.id), contains(otherRec.id));
    });

    test('P2-1 & P2-2: unified eUICC job matcher and strict lock/wifi scalar formatting', () async {
      expect(isEuiccBackgroundJobKind(null), isTrue);
      expect(isEuiccBackgroundJobKind(''), isTrue);
      expect(isEuiccBackgroundJobKind('euicc_download'), isTrue);
      expect(isEuiccBackgroundJobKind('esim_op'), isTrue);
      expect(isEuiccBackgroundJobKind('unrelated_backup'), isFalse);

      final lockRes = await reconcilePendingWriteRecord(
        const PendingWriteRecord(
          id: 'lk-1',
          deviceId: 'dev-r1',
          action: 'lock.set',
          targetScope: 'lock',
          createdAtEpochSec: 1,
          status: PendingWriteStatus.needsVerification,
        ),
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'nr': {'locked': null},
          'lte': {'locked': ''},
        }),
      );
      expect(lockRes.summary, contains('NR=未知'));
      expect(lockRes.summary, contains('LTE=自动'));

      final wifiRes = await reconcilePendingWriteRecord(
        const PendingWriteRecord(
          id: 'wf-1',
          deviceId: 'dev-r1',
          action: 'wifi.set',
          targetScope: 'wifi',
          createdAtEpochSec: 1,
          status: PendingWriteStatus.needsVerification,
        ),
        (_, __) async => parseApiResult(200, {
          'ok': 1,
          'ssid': 'TestAP',
          'band': <String, dynamic>{},
          'channel': '',
        }),
      );
      expect(wifiRes.summary, contains('频段=未知'));
      expect(wifiRes.summary, contains('信道=未知'));
    });
  });
}
