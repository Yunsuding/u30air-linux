import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/core/state/pending_writes.dart';
import 'package:u30air_app/features/overview/overview_controller.dart';

typedef _Handler = Future<ResponseBody> Function(RequestOptions options);

class _FakeHttpClientAdapter implements HttpClientAdapter {
  _FakeHttpClientAdapter(this.handler);

  final _Handler handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _jsonBody(Map<String, dynamic> body, {int status = 200}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

Dio _makeFakeDio(_Handler handler) {
  final dio = Dio(
    BaseOptions(
      followRedirects: false,
      validateStatus: (s) => s != null && s < 600,
    ),
  );
  dio.httpClientAdapter = _FakeHttpClientAdapter(handler);
  return dio;
}

void main() {
  group('PendingWriteStore', () {
    test('promotes interrupted inFlight records only on cold start and preserves sibling records', () async {
      final vault = InMemorySecureVault();
      final initialStore = PendingWriteStore(vault);
      final r1 = await initialStore.beginWrite(
        deviceId: 'dev-1',
        action: 'sim.switch',
        targetScope: 'SIM 2',
      );
      final r2 = await initialStore.beginWrite(
        deviceId: 'dev-1',
        action: 'cellular.redial',
        targetScope: 'WAN',
      );

      // Normal refresh must NOT promote active inFlight entries.
      final normalRefresh = await initialStore.load(promoteInFlight: false);
      expect(normalRefresh.every((r) => r.status == PendingWriteStatus.inFlight), isTrue);

      // Cold-start recovery promotes both entries.
      final recoveredStore = PendingWriteStore(vault);
      final recovered = await recoveredStore.load(promoteInFlight: true);
      expect(recovered.length, 2);
      expect(recovered.every((r) => r.status == PendingWriteStatus.needsVerification), isTrue);

      // Confirming one entry using the recovered store must keep the sibling intact.
      await recoveredStore.markConfirmed(r1.id);
      final afterReload = await PendingWriteStore(vault).load(promoteInFlight: true);
      expect(afterReload.length, 1);
      expect(afterReload.first.id, r2.id);
      expect(afterReload.first.status, PendingWriteStatus.needsVerification);
    });

    test('never replays persisted pending writes on controller startup', () async {
      final vault = InMemorySecureVault();
      final seedStore = PendingWriteStore(vault);
      await seedStore.beginWrite(
        deviceId: 'dev-1',
        action: 'sim.switch',
        targetScope: 'SIM 2',
      );
      var rpcCalls = 0;
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({'ok': 1, 'service': 'u30air-webui', 'device_id': 'd1'});
          }
          if (opts.uri.path == '/api/call') {
            rpcCalls++;
          }
          throw StateError('unexpected request ${opts.uri}');
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      await container.read(connectionProvider.notifier).initialize();
      expect(rpcCalls, 0);
    });
  });

  group('ConnectionController safety & failover', () {
    test('detects device_id mismatch and blocks credential egress to mismatched endpoint', () async {
      final vault = InMemorySecureVault();
      final credHits = <String>[];
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            final devId = opts.uri.host == 'a.example.com'
                ? 'device-alpha-001'
                : 'device-beta-999';
            return _jsonBody({
              'ok': 1,
              'service': 'u30air-webui',
              'panel_version': '1.0.0',
              'api_level': 1,
              'device_id': devId,
              'tls_enabled': true,
            });
          }
          credHits.add('${opts.uri.host}${opts.uri.path}');
          throw StateError('must not send credentials on mismatch: ${opts.uri}');
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      final dev = await ctrl.addDevice(
        name: 'Test U30',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-a',
          label: 'Primary',
          baseUrl: 'https://a.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await ctrl.upsertEndpoint(
        dev!.id,
        const ServerEndpoint(
          id: 'ep-b',
          label: 'Secondary',
          baseUrl: 'https://b.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );

      final st = container.read(connectionProvider);
      expect(st.deviceIdMismatchWarning, isNotNull);
      final loginOk = await ctrl.login(username: 'ubuntu', password: 'pw');
      expect(loginOk, isFalse);
      expect(credHits, isEmpty);
    });

    test('safe read fails over only to trusted HTTPS and never manualLanHttp', () async {
      final vault = InMemorySecureVault();
      final hits = <String>[];
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          final host = opts.uri.host;
          final path = opts.uri.path;
          hits.add('$host$path');
          if (path == '/api/ping') {
            return _jsonBody({
              'ok': 1,
              'service': 'u30air-webui',
              'panel_version': '1.0.0',
              'api_level': 1,
              'device_id': 'same-dev-id',
              'tls_enabled': host != '192.168.78.1',
            });
          }
          if (path == '/api/login') {
            return _jsonBody({
              'ok': 1,
              'token': 'tok-123',
              'expires_in': 3600,
            });
          }
          if (path == '/api/overview') {
            if (host == 'primary.example.com') {
              throw DioException.connectionError(
                requestOptions: opts,
                reason: 'primary unreachable',
              );
            }
            if (host == 'backup.example.com') {
              return _jsonBody({
                'ok': 1,
                'panel_version': '1.0.0',
                'active_sim_slot': 1,
              });
            }
          }
          throw StateError('unexpected request: $host$path');
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      final dev = await ctrl.addDevice(
        name: 'Primary Router',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-primary',
          label: 'Primary Domain',
          baseUrl: 'https://primary.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await ctrl.upsertEndpoint(
        dev!.id,
        const ServerEndpoint(
          id: 'ep-lan',
          label: 'Manual LAN',
          baseUrl: 'http://192.168.78.1:8080',
          trustLevel: EndpointTrustLevel.manualLanHttp,
          userConfirmedLan: true,
        ),
      );
      expect(await ctrl.login(username: 'ubuntu', password: 'pw'), isTrue);

      hits.clear();
      final resNoTrustedFallback = await ctrl.executeSafeRead(
        getPath: '/api/overview',
      );
      expect(resNoTrustedFallback?.ok, isFalse);
      expect(hits.any((h) => h.startsWith('192.168.78.1')), isFalse);

      await ctrl.upsertEndpoint(
        dev.id,
        const ServerEndpoint(
          id: 'ep-backup',
          label: 'Backup Domain',
          baseUrl: 'https://backup.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      hits.clear();
      final resWithFallback = await ctrl.executeSafeRead(
        getPath: '/api/overview',
      );
      expect(resWithFallback?.ok, isTrue);
      expect(hits, contains('backup.example.com/api/overview'));
      expect(hits.any((h) => h.startsWith('192.168.78.1')), isFalse);
      expect(
        container.read(connectionProvider).activeDevice?.activeEndpointId,
        'ep-backup',
      );
    });

    test('executeSafeRead rejects write RPCs without sending network request', () async {
      final vault = InMemorySecureVault();
      var callHits = 0;
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({'ok': 1, 'service': 'u30air-webui', 'device_id': 'd-r'});
          }
          if (opts.uri.path == '/api/login') {
            return _jsonBody({'ok': 1, 'token': 'tok-r'});
          }
          callHits++;
          throw StateError('unexpected call: ${opts.uri}');
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.addDevice(
        name: 'Guard Test',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-1',
          label: 'Domain',
          baseUrl: 'https://guard.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await ctrl.login(username: 'ubuntu', password: 'pw');

      expect(
        () => ctrl.executeSafeRead(rpcMethod: 'sim.switch', params: const {'slot': 2}),
        throwsArgumentError,
      );
      expect(callHits, 0);
    });

    test('late 401 and late 200 after request entered adapter do not clobber new session', () async {
      final vault = InMemorySecureVault();
      var loginCount = 0;
      var overviewCount = 0;
      final firstStarted = Completer<void>();
      final firstRelease = Completer<ResponseBody>();
      final secondStarted = Completer<void>();
      final secondRelease = Completer<ResponseBody>();

      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({'ok': 1, 'service': 'u30air-webui', 'device_id': 'dev-epoch'});
          }
          if (opts.uri.path == '/api/login') {
            loginCount++;
            return _jsonBody({'ok': 1, 'token': 'tok-$loginCount'});
          }
          if (opts.uri.path == '/api/logout') {
            return _jsonBody({'ok': 1});
          }
          if (opts.uri.path == '/api/overview') {
            overviewCount++;
            if (overviewCount == 1) {
              firstStarted.complete();
              return firstRelease.future;
            }
            secondStarted.complete();
            return secondRelease.future;
          }
          throw StateError('unexpected ${opts.uri}');
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      final dev = await ctrl.addDevice(
        name: 'Epoch Router',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-1',
          label: 'Domain',
          baseUrl: 'https://epoch.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );

      // Session 1 -> late 401
      await ctrl.login(username: 'ubuntu', password: 'pw');
      final stale401Future = ctrl.executeSafeRead(getPath: '/api/overview');
      await firstStarted.future;
      await ctrl.logout();
      await ctrl.login(username: 'ubuntu', password: 'pw');
      firstRelease.complete(_jsonBody({'error': 'expired'}, status: 401));
      expect(await stale401Future, isNull);
      expect(container.read(connectionProvider).isAuthenticated, isTrue);
      expect(await vault.readToken(dev!.id), 'tok-2');

      // Session 2 -> late 200
      final stale200Future = ctrl.executeSafeRead(getPath: '/api/overview');
      await secondStarted.future;
      await ctrl.logout();
      await ctrl.login(username: 'ubuntu', password: 'pw');
      secondRelease.complete(_jsonBody({'ok': 1, 'panel_version': 'old'}));
      expect(await stale200Future, isNull);
      expect(await vault.readToken(dev.id), 'tok-3');
    });

    test('tracked write keeps 5xx/partial/timeout as needsVerification and never replays', () async {
      final vault = InMemorySecureVault();
      var writeCalls = 0;
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({'ok': 1, 'service': 'u30air-webui', 'device_id': 'dev-w'});
          }
          if (opts.uri.path == '/api/login') {
            return _jsonBody({'ok': 1, 'token': 'tok-w'});
          }
          if (opts.uri.path == '/api/call') {
            writeCalls++;
            if (writeCalls == 1) {
              throw DioException.connectionTimeout(
                requestOptions: opts,
                timeout: const Duration(seconds: 10),
              );
            }
            if (writeCalls == 2) {
              return _jsonBody({'ok': 0, 'partial': true, 'error': 'step failed'}, status: 200);
            }
            return _jsonBody({'error': 'service unavailable'}, status: 503);
          }
          throw StateError('unexpected ${opts.uri}');
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.addDevice(
        name: 'Write Router',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-1',
          label: 'Domain',
          baseUrl: 'https://write.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await ctrl.login(username: 'ubuntu', password: 'pw');

      final res1 = await ctrl.executeTrackedWrite(
        rpcMethod: 'sim.switch',
        params: const {'slot': 2, 'wan_wait': 45, 'make_default': false},
        targetScope: 'SIM 2',
      );
      expect(res1?.ok, isFalse);
      expect(writeCalls, 1);

      final res2 = await ctrl.executeTrackedWrite(
        rpcMethod: 'power.control',
        params: const {'action': 'preset_server_60'},
        targetScope: '60%',
      );
      expect(res2?.partial, isTrue);
      expect(writeCalls, 2);

      final res3 = await ctrl.executeTrackedWrite(
        rpcMethod: 'cellular.redial',
        params: const {},
        targetScope: 'WAN',
      );
      expect(res3?.httpStatus, 503);
      expect(writeCalls, 3);

      final pending = container.read(connectionProvider).activePendingWrites;
      expect(pending.length, 3);
      expect(pending.every((p) => p.status == PendingWriteStatus.needsVerification), isTrue);
    });

    test('removeEndpoint leaving only manualLanHttp persists endpointSelectionRequired across reload', () async {
      final vault = InMemorySecureVault();
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({'ok': 1, 'service': 'u30air-webui', 'device_id': 'dev-sel'});
          }
          throw StateError('unexpected ${opts.uri}');
        }),
      );
      final c1 = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      final ctrl1 = c1.read(connectionProvider.notifier);
      final dev = await ctrl1.addDevice(
        name: 'Sel Router',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-https',
          label: 'HTTPS',
          baseUrl: 'https://sel.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await ctrl1.upsertEndpoint(
        dev!.id,
        const ServerEndpoint(
          id: 'ep-lan',
          label: 'LAN',
          baseUrl: 'http://192.168.78.1:8080',
          trustLevel: EndpointTrustLevel.manualLanHttp,
          userConfirmedLan: true,
        ),
      );
      await ctrl1.removeEndpoint(dev.id, 'ep-https');
      expect(c1.read(connectionProvider).endpointSelectionRequired, isTrue);
      c1.dispose();

      final c2 = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(c2.dispose);
      await c2.read(connectionProvider.notifier).initialize();
      expect(c2.read(connectionProvider).endpointSelectionRequired, isTrue);
    });

    test('disposing authenticated overviewProvider immediately cancels polling microtask', () async {
      final vault = InMemorySecureVault();
      var dataHits = 0;
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({'ok': 1, 'service': 'u30air-webui', 'device_id': 'd-disp'});
          }
          if (opts.uri.path == '/api/login') {
            return _jsonBody({'ok': 1, 'token': 'tok-disp'});
          }
          dataHits++;
          return _jsonBody({'ok': 1});
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.addDevice(
        name: 'Disp Router',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-1',
          label: 'Domain',
          baseUrl: 'https://disp.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await ctrl.login(username: 'ubuntu', password: 'pw'), isTrue);
      container.read(appLifecycleProvider.notifier).state = true;
      container.read(activeTabIndexProvider.notifier).state = 0;

      // Read authenticated overviewProvider (schedules microtask) and dispose immediately.
      container.read(overviewProvider);
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(dataHits, 0);
    });
  });
}
