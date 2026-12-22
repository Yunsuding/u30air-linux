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
import 'package:u30air_app/features/comm/comm_page.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/push/push_center_page.dart';
import 'package:u30air_app/features/push/push_controller.dart';
import 'package:u30air_app/features/vpn/vpn_controller.dart';
import 'package:u30air_app/features/vpn/vpn_page.dart';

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
    headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
  );
}

Dio _fakeDio(_Handler handler) {
  final dio = Dio(BaseOptions(followRedirects: false, validateStatus: (s) => s != null && s < 600));
  dio.httpClientAdapter = _FakeAdapter(handler);
  return dio;
}

Future<ProviderContainer> _bootAuthed(
  InMemorySecureVault vault,
  Future<ResponseBody> Function(String method, Map<String, dynamic> params) rpcHandler,
) async {
  const dev = DeviceProfile(
    id: 'dev-4c',
    name: 'U30Air 4C',
    username: 'ubuntu',
    expectedDeviceId: 'hw-4c',
    endpoints: [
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
  await vault.writeMetadata('active_device_id_v1', 'dev-4c');
  await vault.writeToken('dev-4c', 'tok-4c');
  final client = U30ApiClient(
    dioFactory: (_, __) => _fakeDio((req) async {
      if (req.uri.path == '/api/ping') {
        return _json({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-4c'});
      }
      if (req.uri.path == '/api/auth/status') {
        return _json({'ok': 1, 'authenticated': true});
      }
      if (req.uri.path == '/api/login') {
        return _json({'ok': 1, 'token': 'tok-4c-new'});
      }
      if (req.uri.path == '/api/call') {
        final body = req.data as Map;
        final method = body['method'].toString();
        final params = body['req'] is Map
            ? Map<String, dynamic>.from(body['req'] as Map)
            : <String, dynamic>{};
        return rpcHandler(method, params);
      }
      return _json({'ok': 1});
    }),
  );
  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
    ],
  );
  await container.read(connectionProvider.notifier).initialize();
  return container;
}

class _StubAuthedConn extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(
        initialized: true,
        devices: [
          DeviceProfile(
            id: 'dev-4c',
            name: 'U30Air 4C',
            username: 'ubuntu',
            expectedDeviceId: 'hw-4c',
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
        activeDeviceId: 'dev-4c',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok-4c',
        sessionEpoch: 1,
        sessionVerification: SessionVerificationStatus.verified,
      );
}

class _MutableAuthedConn extends ConnectionController {
  _MutableAuthedConn(this.initial);
  final U30ConnectionState initial;
  @override
  U30ConnectionState build() => initial;
  void setConn(U30ConnectionState next) => state = next;
}

class _StubVpnCtrl extends VpnController {
  _StubVpnCtrl(this.initial);
  final VpnState initial;
  @override
  VpnState build() => initial;
  @override
  Future<void> loadAll({bool forceLan = false}) async {}
  @override
  Future<void> loadTailscaleDiagnostics() async {}
}

class _StubPushCtrl extends PushCenterController {
  _StubPushCtrl(this.initial);
  final PushCenterState initial;
  @override
  PushCenterState build() => initial;
  @override
  Future<bool> refresh({bool silent = false}) async => initial.loaded;
}

class _StubSmsCtrl extends SmsInboxController {
  @override
  SmsInboxState build() => const SmsInboxState();
}

Map<String, dynamic> _pushGetPayload({
  dynamic pending = 2,
  int retrying = 5,
  int failed = 3,
  int expired = 4,
}) =>
    {
      'ok': 1,
      'config': {
        'enabled': true,
        'push_sms': true,
        'push_calls': true,
        'auto_hangup_calls': false,
        'tg_bot_enabled': true,
        'keyword_blocklist': 'ads',
        'bark_configured': true,
        'bark_preview': 'https://api.day.app/***',
        'tg_configured': true,
        'tg_token_set': true,
        'tg_token_preview': '1234***abcd',
        'tg_chat_id': '10001',
        'tg_api_base': '',
        'webhook_configured': false,
        'webhook_preview': '',
        'webhook_secret_set': false,
        'pushplus_configured': false,
        'pushplus_preview': '',
        'smtp_configured': false,
        'smtp_host': '',
        'smtp_port': 465,
        'smtp_user': '',
        'smtp_from': '',
        'smtp_to': '',
        'smtp_tls': 'ssl',
        'smtp_pass_set': false,
        'card_route_count': 1,
        'card_routes': {
          'cid-1': {
            'card_id': 'cid-1',
            'label': '副卡',
            'iccid_masked': '8944••••1234',
            'enabled': true,
            'active': true,
            'webhook_configured': true,
            'webhook_preview': 'https://hook.example.com/***',
            'webhook_secret_set': true,
            'tg_chat_id': '20002',
            'tg_token_set': true,
            'tg_token_preview': '9999***wxyz',
            'tg_configured': true,
          },
        },
      },
      'retry_queue': {
        if (pending != null) 'pending': pending,
        'max_items': 100,
        'oldest_age_s': 10,
        'waiting_sms': 0,
        'retrying': retrying,
        'failed': failed,
        'expired': expired,
      },
      'tg_bot': {'enabled': true, 'configured': true, 'running': true, 'handled_count': 7},
      'card_candidates': [
        {
          'card_id': 'cid-1',
          'label': '副卡',
          'iccid_masked': '8944••••1234',
          'slot': 2,
          'route_configured': true,
          'route': {
            'card_id': 'cid-1',
            'label': '副卡',
            'iccid_masked': '8944••••1234',
            'enabled': true,
            'active': true,
            'webhook_configured': true,
            'webhook_preview': 'https://hook.example.com/***',
            'webhook_secret_set': true,
            'tg_chat_id': '20002',
            'tg_token_set': true,
            'tg_token_preview': '9999***wxyz',
            'tg_configured': true,
          },
        },
      ],
      'events': [
        {'kind': 'test', 'title': '测试推送', 'detail': 'ok', 'time': '2026-12-21 19:00:00', 'ok': true},
      ],
    };

void main() {
  group('VpnController Phase 4C', () {
    test('handles partial sub_refresh, validates sub_add without URL in ledger, blocks last remove, and keeps diagnostics read-only', () async {
      final vault = InMemorySecureVault();
      final sent = <({String method, Map<String, dynamic> params})>[];
      var subCount = 1;
      final container = await _bootAuthed(vault, (method, params) async {
        sent.add((method: method, params: params));
        if (method == 'vpn.status') {
          return _json({'ok': 1, 'status': {'enabled': true, 'running': true, 'profile': {'id': 'mihomo'}}});
        }
        if (method == 'vpn.nodes') return _json({'ok': 1, 'profile': 'mihomo', 'groups': []});
        if (method == 'vpn.subs') {
          return _json({
            'ok': 1,
            'subscriptions': [
              {'id': 'sub-a', 'name': 'Sub A', 'group': 'GroupA', 'host': 'a.example', 'interval': 24, 'count': 3},
              if (subCount >= 2) {'id': 'sub-b', 'name': 'Sub B', 'group': 'GroupB', 'host': 'b.example', 'interval': 12, 'count': 5},
            ],
          });
        }
        if (method == 'vpn.sub_auto_status') return _json({'ok': 1, 'state': {'enabled': true}});
        if (method == 'tailscale.status') return _json({'ok': 1, 'installed': true, 'running': true, 'ip': '100.64.0.10'});
        if (method == 'vpn.sub_refresh') {
          return _json({
            'ok': 0,
            'changed': true,
            'changed_ids': ['sub-a'],
            'unchanged_ids': [],
            'failed_ids': ['sub-b'],
            'results': [
              {'id': 'sub-a', 'ok': 1, 'changed': true, 'count': 4},
              {'id': 'sub-b', 'ok': 0, 'changed': false, 'error': 'HTTP 502'},
            ],
            'merged': {'ok': 1, 'skipped': false, 'msg': '已部分融合'},
          });
        }
        if (method == 'vpn.sub_add') {
          subCount = 2;
          return _json({'ok': 1, 'id': 'sub-b'});
        }
        if (method == 'vpn.sub_remove') return _json({'ok': 1});
        if (method == 'vpn.merge') return _json({'ok': 1, 'msg': '重新合并完成'});
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(vpnProvider.notifier);
      await ctrl.loadAll();

      // Cannot delete last subscription.
      final rmLast = await ctrl.removeSubscription('sub-a');
      expect(rmLast.ok, isFalse);
      expect(sent.where((e) => e.method == 'vpn.sub_remove'), isEmpty);

      // Diagnostics is strictly read-only (never calls vpn.merge).
      await ctrl.loadTailscaleDiagnostics();
      expect(container.read(vpnProvider).tailscaleStatus?.running, isTrue);
      expect(sent.where((e) => e.method == 'vpn.merge'), isEmpty);

      // Validation rejects comma in group and missing URL on add.
      expect((await ctrl.saveSubscription(name: 'Bad', group: 'A,B', url: 'https://s.example/tok', intervalHours: 24)).ok, isFalse);
      expect((await ctrl.saveSubscription(name: 'Bad', group: 'Grp', url: '', intervalHours: 24)).ok, isFalse);

      // Valid sub_add sends URL once and NEVER persists URL into PendingWriteStore.
      final addRes = await ctrl.saveSubscription(name: 'Sub B', group: 'GroupB', url: 'https://secret.example.com/private?token=SECRET_SUB_TOK', intervalHours: 12);
      expect(addRes.ok, isTrue);
      expect(await vault.readMetadata('pending_writes_v1') ?? '', isNot(contains('SECRET_SUB_TOK')));

      // Partial sub_refresh preserves structured per-sub failure report even when ok:0.
      final refRes = await ctrl.refreshSubscriptions();
      expect(refRes.ok, isFalse);
      final rep = container.read(vpnProvider).lastSubRefreshReport!;
      expect(rep.hasPartialFailure, isTrue);
      expect(rep.changedIds, ['sub-a']);
      expect(rep.failedIds, ['sub-b']);
      expect(rep.items.length, 2);
      expect(rep.mergedOk, isTrue);

      // P1-5: unresolved partial vpn.sub_refresh blocks mergeVpnConfig until archived.
      final blockedByPartial = await ctrl.mergeVpnConfig();
      expect(blockedByPartial.ok, isFalse);
      expect(sent.where((e) => e.method == 'vpn.merge'), isEmpty);
      for (final rec in container.read(connectionProvider).activePendingWrites) {
        await container.read(connectionProvider.notifier).archivePendingWrite(rec.id);
      }

      // Explicit merge works once unresolved record is archived.
      final mergeRes = await ctrl.mergeVpnConfig();
      expect(mergeRes.ok, isTrue);
      expect(sent.where((e) => e.method == 'vpn.merge').length, 1);

      // Mutex blocks concurrent config write when an inFlight vpn.sub_refresh exists.
      final store = PendingWriteStore(vault);
      await store.beginWrite(deviceId: 'dev-4c', action: 'vpn.sub_refresh', targetScope: 'vpn:sub_refresh:all');
      await container.read(connectionProvider.notifier).refreshPendingWrites();
      final blocked = await ctrl.mergeVpnConfig();
      expect(blocked.ok, isFalse);
      expect(sent.where((e) => e.method == 'vpn.merge').length, 1);
    });

    test('R1 regressions: empty id rejected, merged.ok:0 & results failures reported, Tailscale strict bool, bg drop, and sanitization', () async {
      final vault = InMemorySecureVault();
      final sent = <({String method, Map<String, dynamic> params})>[];
      var refreshResp = <String, dynamic>{
        'ok': 0,
        'changed': true,
        'changed_ids': ['sub-a'],
        'unchanged_ids': [],
        'failed_ids': [],
        'results': [{'id': 'sub-a', 'ok': 1, 'changed': true, 'count': 4}],
        'merged': {'ok': 0, 'error': 'failed https://secret.example.com/?token=LEAK_URL'},
      };
      var tsResp = <String, dynamic>{'ok': 1};
      Completer<ResponseBody>? holdMerge;
      final container = await _bootAuthed(vault, (method, params) async {
        sent.add((method: method, params: params));
        if (method == 'vpn.status') return _json({'ok': 1, 'status': {'enabled': true, 'running': true, 'profile': {'id': 'mihomo'}}});
        if (method == 'vpn.nodes') return _json({'ok': 1, 'profile': 'mihomo', 'groups': []});
        if (method == 'vpn.subs') return _json({'ok': 1, 'subscriptions': [{'id': 'sub-a', 'name': 'A', 'group': 'G', 'host': 'a.example', 'interval': 24, 'count': 1}, {'id': 'sub-b', 'name': 'B', 'group': 'G', 'host': 'b.example', 'interval': 24, 'count': 1}]});
        if (method == 'vpn.sub_auto_status') return _json({'ok': 1, 'state': {'enabled': true}});
        if (method == 'vpn.sub_refresh') return _json(refreshResp);
        if (method == 'tailscale.status') return _json(tsResp);
        if (method == 'vpn.merge') {
          if (holdMerge != null) return holdMerge.future;
          return _json({'ok': 1, 'msg': 'ok'});
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(vpnProvider.notifier);
      await ctrl.loadAll();

      // P1-1: explicit empty id rejected without calling vpn.sub_refresh.
      final emptyRes = await ctrl.refreshSubscriptions(id: '');
      expect(emptyRes.ok, isFalse);
      expect(sent.where((e) => e.method == 'vpn.sub_refresh'), isEmpty);

      // P1-2 & P1-8: merged.ok:0 with failed_ids:[] reports merge failure and sanitizes URL/token.
      final mergeFail = await ctrl.refreshSubscriptions();
      expect(mergeFail.ok, isFalse);
      expect(mergeFail.message, contains('配置合并失败'));
      expect(mergeFail.message, isNot(contains('失败 0 项')));
      expect(mergeFail.message, isNot(contains('0 项')));
      expect(container.read(vpnProvider).lastSubRefreshReport?.mergedError, isNot(contains('LEAK_URL')));

      // Archive unresolved mergeFail record so next sub_refresh regression executes cleanly.
      for (final rec in container.read(connectionProvider).activePendingWrites) {
        await container.read(connectionProvider.notifier).archivePendingWrite(rec.id);
      }

      // P1-2: failed entry inside results without failed_ids still counts as failure.
      refreshResp = {
        'ok': 0,
        'changed': false,
        'changed_ids': ['sub-a'],
        'unchanged_ids': [],
        'failed_ids': [],
        'results': [
          {'id': 'sub-a', 'ok': 1, 'changed': true, 'count': 2},
          {'id': 'sub-b', 'ok': 0, 'changed': false, 'error': 'err token=XYZ123'},
        ],
        'merged': {'ok': 1},
      };
      final missingFailId = await ctrl.refreshSubscriptions();
      expect(missingFailId.ok, isFalse);
      expect(missingFailId.report?.effectiveFailedIds, ['sub-b']);
      expect(missingFailId.report?.items.last.error, isNot(contains('XYZ123')));

      // P2-3: TailscaleStatusInfo missing bool installed/running sets known=false.
      await ctrl.loadTailscaleDiagnostics();
      expect(container.read(vpnProvider).tailscaleStatus?.known, isFalse);

      // P1-6: background pause during in-flight write drops stale response on resume.
      holdMerge = Completer<ResponseBody>();
      final bgMerge = ctrl.mergeVpnConfig();
      await Future<void>.delayed(Duration.zero);
      container.read(appLifecycleProvider.notifier).state = false;
      container.read(appLifecycleProvider.notifier).state = true;
      holdMerge.complete(_json({'ok': 1, 'msg': 'STALE_MERGE_MSG'}));
      final bgRes = await bgMerge;
      expect(bgRes.ok, isFalse);
      expect(container.read(vpnProvider).notice, isNot('STALE_MERGE_MSG'));
    });
  });

  group('PushCenterController Phase 4C', () {
    test('badge uses strictly retry_queue.pending, enforces 3-state secrets, and never replays test RPCs', () async {
      final vault = InMemorySecureVault();
      final sent = <({String method, Map<String, dynamic> params})>[];
      var getResp = _pushGetPayload(pending: 2, retrying: 5, failed: 3, expired: 4);
      var testThrows = false;
      final container = await _bootAuthed(vault, (method, params) async {
        sent.add((method: method, params: params));
        if (method == 'comm.push_get') return _json(getResp);
        if (method == 'comm.push_set') return _json(_pushGetPayload(pending: 0));
        if (method == 'comm.push_retry_now') return _json(_pushGetPayload(pending: 0));
        if (method == 'comm.push_test' || method == 'comm.tg_test') {
          if (testThrows) {
            throw DioException.connectionTimeout(
              timeout: const Duration(seconds: 1),
              requestOptions: RequestOptions(path: '/api/call'),
            );
          }
          return _json({'ok': 1, 'bot_username': 'u30_bot'});
        }
        if (method == 'comm.card_route_set' || method == 'comm.card_route_delete') {
          return _json(_pushGetPayload(pending: 1));
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(pushCenterProvider.notifier);
      final conn = container.read(connectionProvider);
      final devId = conn.activeDeviceId!;
      final epoch = conn.sessionEpoch;
      await ctrl.refresh();
      // Badge reads ONLY pending=2 (NOT 2+5+3+4=14).
      expect(container.read(pushCenterProvider).badgePendingCount, 2);

      // Missing pending hides badge (never fake 0).
      getResp = _pushGetPayload(pending: null);
      await ctrl.refresh();
      expect(container.read(pushCenterProvider).badgePendingCount, isNull);

      // Reload healthy config.
      getResp = _pushGetPayload(pending: 2);
      await ctrl.refresh();

      // Rejects masked preview write-back.
      final badPreview = await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: true,
        autoHangupCalls: false,
        tgBotEnabled: true,
        keywordBlocklist: '',
        tgBotToken: '1234***abcd',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(badPreview.ok, isFalse);
      expect(sent.where((e) => e.method == 'comm.push_set'), isEmpty);

      // Blank secrets omitted; clear_bark sends clear flag; zero secrets in ledger.
      final okSave = await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: false,
        autoHangupCalls: true,
        tgBotEnabled: true,
        keywordBlocklist: 'spam',
        clearBark: true,
        tgBotToken: 'NEW_RAW_BOT_SECRET_TOKEN',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(okSave.ok, isTrue);
      final savedParams = sent.lastWhere((e) => e.method == 'comm.push_set').params;
      expect(savedParams['clear_bark'], isTrue);
      expect(savedParams.containsKey('bark_url'), isFalse);
      expect(savedParams.containsKey('webhook_secret'), isFalse);
      expect(await vault.readMetadata('pending_writes_v1') ?? '', isNot(contains('NEW_RAW_BOT_SECRET_TOKEN')));

      // comm.push_test & comm.tg_test never auto-retried on timeout and omit token from ledger.
      testThrows = true;
      final tgTimeout = await ctrl.testTgBot(
        draftToken: 'TEMP_TG_TEST_SECRET',
        draftApiBase: 'https://tg.example.com',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(tgTimeout.ok, isFalse);
      expect(sent.where((e) => e.method == 'comm.tg_test').length, 1);
      expect(await vault.readMetadata('pending_writes_v1') ?? '', isNot(contains('TEMP_TG_TEST_SECRET')));
      expect(await vault.readMetadata('pending_writes_v1') ?? '', isNot(contains('tg.example.com')));

      // Retry queue now + card route save/delete.
      testThrows = false;
      expect((await ctrl.retryQueueNow(expectedDeviceId: devId, expectedEpoch: epoch)).ok, isTrue);
      expect(
        (await ctrl.saveCardRoute(
          cardId: 'cid-1',
          enabled: true,
          webhookUrl: 'https://hook.example.com/SECRET_HOOK',
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        ))
            .ok,
        isTrue,
      );
      expect(await vault.readMetadata('pending_writes_v1') ?? '', isNot(contains('SECRET_HOOK')));
      expect((await ctrl.deleteCardRoute('cid-1', expectedDeviceId: devId, expectedEpoch: epoch)).ok, isTrue);
    });

    test('R1 regressions: read/write race, origin device guard, unresolved timeout blocks replay, SMTP whitespace, card TG preview, strict int, sanitize', () async {
      final vault = InMemorySecureVault();
      final sent = <({String method, Map<String, dynamic> params})>[];
      Completer<ResponseBody>? holdGet;
      var getPayload = _pushGetPayload(pending: 2);
      var testThrows = false;
      var tgErr = 'fail https://api.telegram.org/bot123456789:ABCDEFGHIJKLMNOPQRSTUVWXYZ/getMe';
      var returnTgErr = false;
      final container = await _bootAuthed(vault, (method, params) async {
        sent.add((method: method, params: params));
        if (method == 'comm.push_get') {
          if (holdGet != null) return holdGet.future;
          return _json(getPayload);
        }
        if (method == 'comm.push_set') {
          final updated = _pushGetPayload(pending: 0);
          (updated['config'] as Map)['push_calls'] = false;
          return _json(updated);
        }
        if (method == 'comm.push_test' || method == 'comm.tg_test' || method == 'comm.push_retry_now') {
          if (testThrows) {
            throw DioException.connectionTimeout(
              timeout: const Duration(seconds: 1),
              requestOptions: RequestOptions(path: '/api/call'),
            );
          }
          if (returnTgErr) return _json({'ok': 0, 'error': tgErr});
          return _json({'ok': 1, 'bot_username': 'u30_bot'});
        }
        return _json(_pushGetPayload(pending: 0));
      });
      addTearDown(container.dispose);

      final ctrl = container.read(pushCenterProvider.notifier);
      final conn = container.read(connectionProvider);
      final devId = conn.activeDeviceId!;
      final epoch = conn.sessionEpoch;

      // P2-1: string '2' and double 2.0 fail strict int check -> badge hidden.
      getPayload = _pushGetPayload(pending: '2');
      await ctrl.refresh();
      expect(container.read(pushCenterProvider).badgePendingCount, isNull);
      getPayload = _pushGetPayload(pending: 2.0);
      await ctrl.refresh();
      expect(container.read(pushCenterProvider).badgePendingCount, isNull);

      // P2-4: failed refresh clears configKnown & config so stale config cannot be saved.
      getPayload = _pushGetPayload(pending: 1);
      await ctrl.refresh();
      expect(container.read(pushCenterProvider).configKnown, isTrue);
      getPayload = {'ok': 0, 'error': 'boom'};
      await ctrl.refresh();
      expect(container.read(pushCenterProvider).configKnown, isFalse);
      expect(container.read(pushCenterProvider).config, isNull);

      // Restore healthy state.
      getPayload = _pushGetPayload(pending: 1);
      await ctrl.refresh();

      // P1-3: stale in-flight comm.push_get returning AFTER comm.push_set does NOT overwrite saved push_calls=false.
      holdGet = Completer<ResponseBody>();
      final staleGet = ctrl.refresh();
      await Future<void>.delayed(Duration.zero);
      final saveOk = await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: false,
        autoHangupCalls: false,
        tgBotEnabled: true,
        keywordBlocklist: '',
        smtpPass: '   ', // P1-7: pure whitespace omitted.
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(saveOk.ok, isTrue);
      expect(sent.lastWhere((e) => e.method == 'comm.push_set').params.containsKey('smtp_pass'), isFalse);
      holdGet.complete(_json(_pushGetPayload(pending: 9)));
      await staleGet;
      expect(container.read(pushCenterProvider).config?.pushCalls, isFalse);
      expect(container.read(pushCenterProvider).badgePendingCount, isNull);

      // P1-7: non-blank smtpPass preserves leading/trailing whitespace.
      holdGet = null;
      await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: false,
        autoHangupCalls: false,
        tgBotEnabled: true,
        keywordBlocklist: '',
        smtpPass: ' raw ',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(sent.lastWhere((e) => e.method == 'comm.push_set').params['smtp_pass'], ' raw ');

      // P1-7: per-card testTgBot rejects that card's own preview ('9999***wxyz').
      final badCardPrev = await ctrl.testTgBot(
        cardId: 'cid-1',
        draftToken: '9999***wxyz',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(badCardPrev.ok, isFalse);
      expect(sent.where((e) => e.method == 'comm.tg_test'), isEmpty);

      // P1-4: empty/zero or mismatched expectedDeviceId/expectedEpoch rejects writes.
      final emptyId = await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: true,
        autoHangupCalls: false,
        tgBotEnabled: false,
        keywordBlocklist: '',
        expectedDeviceId: '',
        expectedEpoch: 0,
      );
      expect(emptyId.ok, isFalse);
      final devMismatch = await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: true,
        autoHangupCalls: false,
        tgBotEnabled: false,
        keywordBlocklist: '',
        expectedDeviceId: 'other-device',
        expectedEpoch: 99,
      );
      expect(devMismatch.ok, isFalse);
      final routeMismatch = await ctrl.saveCardRoute(
        cardId: 'cid-1',
        enabled: true,
        expectedDeviceId: 'other-device',
        expectedEpoch: epoch,
      );
      expect(routeMismatch.ok, isFalse);

      // P1-8: sanitized error strips URL and TG bot token.
      returnTgErr = true;
      final tgErrRes = await ctrl.testTgBot(expectedDeviceId: devId, expectedEpoch: epoch);
      expect(tgErrRes.ok, isFalse);
      expect(tgErrRes.message, isNot(contains('ABCDEFGHIJKLMNOPQRSTUVWXYZ')));
      expect(tgErrRes.message, isNot(contains('api.telegram.org')));

      // P1-5: timeout on comm.push_test marks needsVerification and blocks repeat click.
      returnTgErr = false;
      testThrows = true;
      final t1 = await ctrl.testPush(channel: 'bark', expectedDeviceId: devId, expectedEpoch: epoch);
      expect(t1.ok, isFalse);
      final cnt1 = sent.where((e) => e.method == 'comm.push_test').length;
      final t2 = await ctrl.testPush(channel: 'bark', expectedDeviceId: devId, expectedEpoch: epoch);
      expect(t2.ok, isFalse);
      expect(t2.message, contains('未核实'));
      expect(sent.where((e) => e.method == 'comm.push_test').length, cnt1);
    });

    test('R2 regressions: write without config drops concurrent read and triggers follow-up refresh; loading clears; silent refresh recovers across lifecycle', () async {
      final vault = InMemorySecureVault();
      var getCount = 0;
      var holdFirstGet = false;
      Completer<ResponseBody>? getGate;
      final container = await _bootAuthed(vault, (method, params) async {
        if (method == 'comm.push_get') {
          getCount++;
          if (holdFirstGet && getGate != null) {
            final g = getGate!;
            getGate = null;
            return g.future;
          }
          final p = _pushGetPayload(pending: getCount == 1 ? 1 : 4);
          (p['config'] as Map)['push_calls'] = getCount >= 3 ? false : true;
          return _json(p);
        }
        if (method == 'comm.push_set') {
          // Intentionally omit `config` to verify P1-3 fix.
          return _json({'ok': 1, 'msg': 'saved'});
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(pushCenterProvider.notifier);
      final conn = container.read(connectionProvider);
      final devId = conn.activeDeviceId!;
      final epoch = conn.sessionEpoch;
      await ctrl.refresh();
      expect(container.read(pushCenterProvider).config?.pushCalls, isTrue);

      // P1-3 + P2-5: start non-silent refresh (sets loading=true), preempt with write lacking `config`.
      holdFirstGet = true;
      final firstGate = Completer<ResponseBody>();
      getGate = firstGate;
      final preemptedGet = ctrl.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(container.read(pushCenterProvider).loading, isTrue);

      final writeFuture = ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: false,
        autoHangupCalls: false,
        tgBotEnabled: true,
        keywordBlocklist: '',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      // Immediately clears loading even before write finishes.
      expect(container.read(pushCenterProvider).loading, isFalse);
      // Complete stale read during/after write -> must NOT apply.
      firstGate.complete(_json(_pushGetPayload(pending: 99)));
      final res = await writeFuture;
      await preemptedGet;
      expect(res.ok, isTrue);
      // Follow-up silent refresh runs and loads updated push_calls=false.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(pushCenterProvider).config?.pushCalls, isFalse);
      expect(container.read(pushCenterProvider).loading, isFalse);
      expect(getCount, greaterThanOrEqualTo(3));

      // P1-3 (Round 3): silent refresh preempted by write lacking `config` MUST NOT swallow post-write silent refresh.
      final countBeforeSilent = getCount;
      final silentGate = Completer<ResponseBody>();
      holdFirstGet = true;
      getGate = silentGate;
      final preemptedSilent = ctrl.refresh(silent: true);
      await Future<void>.delayed(Duration.zero);
      final writeRes2 = await ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: false,
        autoHangupCalls: true,
        tgBotEnabled: true,
        keywordBlocklist: '',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(writeRes2.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(getCount, greaterThanOrEqualTo(countBeforeSilent + 2));
      silentGate.complete(_json(_pushGetPayload(pending: 88)));
      expect(await preemptedSilent, isFalse);
      expect(container.read(pushCenterProvider).badgePendingCount, isNot(88));

      // P2-6: silent refresh in flight across pause/resume does NOT block next foreground silent refresh.
      final lifeGate = Completer<ResponseBody>();
      holdFirstGet = true;
      getGate = lifeGate;
      final staleSilent = ctrl.refresh(silent: true);
      await Future<void>.delayed(Duration.zero);
      container.read(appLifecycleProvider.notifier).state = false;
      container.read(appLifecycleProvider.notifier).state = true;
      final freshSilentOk = await ctrl.refresh(silent: true);
      expect(freshSilentOk, isTrue);
      lifeGate.complete(_json(_pushGetPayload(pending: 77)));
      expect(await staleSilent, isFalse);
    });

    test('R3 P2-5 & P2-9: cross-session write finally does not clobber new session read; sub_refresh failedIds union parity', () async {
      final vault = InMemorySecureVault();
      final writeGate = Completer<ResponseBody>();
      Completer<ResponseBody>? readGate;
      var getCount = 0;
      final container = await _bootAuthed(vault, (method, params) async {
        if (method == 'comm.push_get') {
          getCount++;
          if (readGate != null) {
            final g = readGate!;
            readGate = null;
            return g.future;
          }
          final p = _pushGetPayload(pending: getCount);
          return _json(p);
        }
        if (method == 'comm.push_set') {
          return writeGate.future;
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);

      final ctrl = container.read(pushCenterProvider.notifier);
      final conn = container.read(connectionProvider);
      await ctrl.refresh();
      final oldWrite = ctrl.savePushConfig(
        enabled: true,
        pushSms: true,
        pushCalls: true,
        autoHangupCalls: false,
        tgBotEnabled: false,
        keywordBlocklist: '',
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
      );
      await Future<void>.delayed(Duration.zero);
      // Force session change (logout + login bumps epoch & invalidates sGen).
      await container.read(connectionProvider.notifier).logout();
      await container.read(connectionProvider.notifier).login(username: 'ubuntu', password: 'pw');
      // Start an in-flight read on the new session BEFORE releasing oldWrite.
      final newReadGate = Completer<ResponseBody>();
      readGate = newReadGate;
      final newRead = ctrl.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(container.read(pushCenterProvider).loading, isTrue);

      writeGate.complete(_json({'ok': 1}));
      final oldRes = await oldWrite;
      expect(oldRes.ok, isFalse);

      newReadGate.complete(_json(_pushGetPayload(pending: 3)));
      expect(await newRead, isTrue);
      expect(container.read(pushCenterProvider).configKnown, isTrue);
      expect(container.read(pushCenterProvider).loading, isFalse);
      expect(container.read(pushCenterProvider).busy, isFalse);

      // P2-9: classifyWriteOutcome merges failed_ids and failed results into sorted union.
      final env = parseApiResult(200, {
        'ok': 0,
        'failed_ids': ['sub-b'],
        'results': [
          {'id': 'sub-a', 'ok': 0},
          {'id': 'sub-b', 'ok': 0},
          {'id': 'sub-c', 'ok': 1},
        ],
      });
      final outcome = classifyWriteOutcome(
        env,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: ConnectionController.isDefinitiveWriteResponse,
      );
      expect(outcome.failedIds, ['sub-a', 'sub-b']);

      // P2-9 (Round 4): malformed result missing `ok` is treated fail-closed in ledger too.
      final malformedEnv = parseApiResult(200, {
        'ok': 1,
        'failed_ids': <String>[],
        'results': [
          {'id': 'sub-a'},
        ],
        'merged': {'ok': 1},
      });
      final malformedOutcome = classifyWriteOutcome(
        malformedEnv,
        action: 'vpn.sub_refresh',
        isDefinitiveCheck: ConnectionController.isDefinitiveWriteResponse,
      );
      expect(malformedOutcome.failedIds, ['sub-a']);
      expect(malformedOutcome.kind, isNot(WriteOutcomeKind.succeeded));

      // P2-9 (Round 5): empty-ID failed item still flips UI hasAnyFailure to true.
      final emptyIdReport = VpnSubRefreshReport.fromJson({
        'ok': 1,
        'results': [
          {'id': ''},
        ],
        'failed_ids': <String>[],
        'merged': {'ok': 1},
      });
      expect(emptyIdReport.hasAnyFailure, isTrue);
    });

    test('R2/R3/R4 P1-8: Authorization Bearer, JSON adjacent secrets, compound keys, quoted secrets fully redacted and bot_username allowlisted', () async {
      const sample =
          'Authorization: Bearer SAMPLE_CREDENTIAL '
          'webhook_secret="example value" '
          'tg_bot_token="123456:ABC DEF" '
          'err secret="my top secret" password=\'foo bar baz\' key="alpha beta"';
      const jsonSamples = [
        '{"msg":"Bearer demo","webhook_secret":"first TAIL"}',
        '{"Authorization":"Bearer demo","webhook_secret":"first TAIL"}',
        r'{"msg":"Bearer demo","webhook_secret":"Bearer x\"TAIL"}',
        r'{"msg":"Bearer x\"TAIL","webhook_secret":"first TAIL2"}',
        r'{"msg":"Bearer demo\\","webhook_secret":"first TAIL3"}',
      ];
      for (final out in [sanitizeVpnDisplayText(sample), sanitizePushDisplayText(sample)]) {
        expect(out, isNot(contains('SAMPLE_CREDENTIAL')));
        expect(out, isNot(contains('example value')));
        expect(out, isNot(contains('123456:ABC')));
        expect(out, isNot(contains('ABC DEF')));
        expect(out, isNot(contains('my top secret')));
        expect(out, isNot(contains('top secret')));
        expect(out, isNot(contains('foo bar baz')));
        expect(out, isNot(contains('bar baz')));
        expect(out, isNot(contains('alpha beta')));
        expect(out, isNot(contains('beta')));
      }
      for (final raw in jsonSamples) {
        for (final out in [sanitizeVpnDisplayText(raw), sanitizePushDisplayText(raw)]) {
          expect(out, isNot(contains('demo')));
          expect(out, isNot(contains('first')));
          expect(out, isNot(contains('TAIL')));
          expect(out, isNot(contains('TAIL2')));
          expect(out, isNot(contains('TAIL3')));
        }
      }
      final vault = InMemorySecureVault();
      final container = await _bootAuthed(vault, (method, params) async {
        if (method == 'comm.tg_test') {
          return _json({
            'ok': 1,
            'bot_username': '123456789:ABCDEFGHIJKLMNOPQRSTUVWXYZ evil',
          });
        }
        return _json({'ok': 1});
      });
      addTearDown(container.dispose);
      final conn = container.read(connectionProvider);
      final res = await container.read(pushCenterProvider.notifier).testTgBot(
            expectedDeviceId: conn.activeDeviceId!,
            expectedEpoch: conn.sessionEpoch,
          );
      expect(res.ok, isTrue);
      expect(res.message, 'Telegram Bot 连通正常');
      expect(res.message, isNot(contains('ABCDEFGHIJKLMNOPQRSTUVWXYZ')));
    });
  });

  group('Phase 4C 360x740 widget checks', () {
    void useSmallScreen(WidgetTester tester) {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    testWidgets('VpnPage diagnostics sheet separates read-only and merge write with confirm dialog', (tester) async {
      useSmallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            vpnProvider.overrideWith(() => _StubVpnCtrl(const VpnState(
              status: VpnStatusInfo(enabled: true, running: true, profileId: 'mihomo'),
              tailscaleStatus: TailscaleStatusInfo(known: true, installed: true, running: true, ip: '100.64.0.10'),
              subscriptions: [VpnSubscriptionItem(id: 'sub-a', name: 'Sub A', group: 'Grp', host: 'a.example', intervalHours: 24, count: 3)],
            ))),
          ],
          child: MaterialApp(home: Scaffold(body: VpnPage(onOpenConfig: () {}))),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('网络诊断'));
      await tester.pumpAndSettle();
      expect(find.text('只读诊断'), findsOneWidget);
      expect(find.text('写入维护（需显式确认）'), findsOneWidget);
      await tester.tap(find.text('重新合并配置 (vpn.merge)'));
      await tester.pumpAndSettle();
      expect(find.text('确认重新合并配置'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.tap(find.text('订阅管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加订阅'));
      await tester.pumpAndSettle();
      expect(find.text('HTTP/HTTPS 订阅链接'), findsOneWidget);
    });

    testWidgets('PushCenterPage keeps all 5 channels collapsed by default and separates local vs device', (tester) async {
      useSmallScreen(tester);
      final parsed = PushConfigView.fromJson(Map<String, dynamic>.from(_pushGetPayload()['config'] as Map));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            pushCenterProvider.overrideWith(() => _StubPushCtrl(PushCenterState(
              configKnown: true,
              retryQueueKnown: true,
              config: parsed,
              retryQueue: const PushRetryQueueStats(pending: 2, retrying: 5, failed: 3, expired: 4),
              dataVersion: 1,
            ))),
          ],
          child: const MaterialApp(home: PushCenterPage()),
        ),
      );
      await tester.pump();
      expect(find.text('本机来电提醒（当前平台不支持后台常驻）'), findsOneWidget);
      expect(find.text('仅限 Android'), findsOneWidget);
      expect(find.text('Bark（iOS 推送）'), findsOneWidget);
      expect(find.text('Bark URL（留空保持原值）'), findsNothing);
      expect(find.text('Bot Token（留空保持原值）'), findsNothing);
      expect(find.text('SMTP Host'), findsNothing);
    });

    testWidgets('CommPage bell badge shows exact pending count and hides when unavailable', (tester) async {
      useSmallScreen(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            smsInboxProvider.overrideWith(_StubSmsCtrl.new),
            pushCenterProvider.overrideWith(() => _StubPushCtrl(const PushCenterState(
              configKnown: true,
              retryQueueKnown: true,
              retryQueue: PushRetryQueueStats(pending: 2, retrying: 5, failed: 3, expired: 4),
            ))),
          ],
          child: MaterialApp(home: CommPage(onOpenConfig: () {}, onOpenPush: () {})),
        ),
      );
      await tester.pump();
      expect(find.text('2'), findsOneWidget);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            smsInboxProvider.overrideWith(_StubSmsCtrl.new),
            pushCenterProvider.overrideWith(() => _StubPushCtrl(const PushCenterState(configKnown: false, retryQueueKnown: false))),
          ],
          child: MaterialApp(home: CommPage(onOpenConfig: () {}, onOpenPush: () {})),
        ),
      );
      await tester.pump();
      expect(find.text('0'), findsNothing);
    });

    testWidgets('R2 P1-4: switching devices with identical dataVersion clears secret drafts and resyncs', (tester) async {
      useSmallScreen(tester);
      const devA = DeviceProfile(
        id: 'dev-a',
        name: 'Router A',
        username: 'ubuntu',
        endpoints: [
          ServerEndpoint(
            id: 'ep-a',
            label: 'HTTPS',
            baseUrl: 'https://a.example.com',
            trustLevel: EndpointTrustLevel.trustedHttps,
          ),
        ],
        activeEndpointId: 'ep-a',
      );
      const devB = DeviceProfile(
        id: 'dev-b',
        name: 'Router B',
        username: 'ubuntu',
        endpoints: [
          ServerEndpoint(
            id: 'ep-b',
            label: 'HTTPS',
            baseUrl: 'https://b.example.com',
            trustLevel: EndpointTrustLevel.trustedHttps,
          ),
        ],
        activeEndpointId: 'ep-b',
      );
      final connCtrl = _MutableAuthedConn(const U30ConnectionState(
        initialized: true,
        devices: [devA, devB],
        activeDeviceId: 'dev-a',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok-a',
        sessionEpoch: 1,
        sessionVerification: SessionVerificationStatus.verified,
      ));
      final cfgA = PushConfigView.fromJson(
        Map<String, dynamic>.from(_pushGetPayload()['config'] as Map)
          ..['keyword_blocklist'] = 'alpha',
      );
      final cfgB = PushConfigView.fromJson(
        Map<String, dynamic>.from(_pushGetPayload()['config'] as Map)
          ..['keyword_blocklist'] = 'beta',
      );
      final pushCtrl = _StubPushCtrl(PushCenterState(
        configKnown: true,
        retryQueueKnown: true,
        config: cfgA,
        retryQueue: const PushRetryQueueStats(pending: 1),
        dataVersion: 1,
        boundDeviceId: 'dev-a',
        boundEpoch: 1,
      ));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(() => connCtrl),
            pushCenterProvider.overrideWith(() => pushCtrl),
          ],
          child: const MaterialApp(home: PushCenterPage()),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Bark（iOS 推送）'));
      await tester.pumpAndSettle();
      final barkField = find.widgetWithText(TextField, 'Bark URL（留空保持原值）');
      await tester.enterText(barkField, 'https://api.day.app/DRAFT_SECRET_A');
      expect(find.text('https://api.day.app/DRAFT_SECRET_A'), findsOneWidget);

      // Switch to dev-b with identical dataVersion=1.
      connCtrl.setConn(const U30ConnectionState(
        initialized: true,
        devices: [devA, devB],
        activeDeviceId: 'dev-b',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok-b',
        sessionEpoch: 1,
        sessionVerification: SessionVerificationStatus.verified,
      ));
      pushCtrl.state = PushCenterState(
        configKnown: true,
        retryQueueKnown: true,
        config: cfgB,
        retryQueue: const PushRetryQueueStats(pending: 0),
        dataVersion: 1,
        boundDeviceId: 'dev-b',
        boundEpoch: 1,
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('https://api.day.app/DRAFT_SECRET_A'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('beta'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('beta'), findsOneWidget);
    });

    testWidgets('R2 P2-7: top-level ok:false with empty arrays renders amber warning banner', (tester) async {
      useSmallScreen(tester);
      const report = VpnSubRefreshReport(
        ok: false,
        changed: false,
        error: 'gateway rejected',
      );
      expect(report.hasAnyFailure, isTrue);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConn.new),
            vpnProvider.overrideWith(() => _StubVpnCtrl(const VpnState(
              status: VpnStatusInfo(enabled: true, running: true, profileId: 'mihomo'),
              lastSubRefreshReport: report,
            ))),
          ],
          child: MaterialApp(home: Scaffold(body: VpnPage(onOpenConfig: () {}))),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('订阅管理'));
      await tester.pumpAndSettle();
      final textWidget = tester.widget<Text>(find.textContaining('上次刷新未成功'));
      expect(textWidget.style?.color, const Color(0xFFF59E0B));
    });
  });
}
