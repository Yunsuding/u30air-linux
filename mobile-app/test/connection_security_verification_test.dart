import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';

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

ProviderContainer _makeContainer({
  required InMemorySecureVault vault,
  required _Handler handler,
}) {
  final client = U30ApiClient(dioFactory: (_, __) => _fakeDio(handler));
  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  group('Phase 4A Security Verifications', () {
    test('rejects credential egress over unconfirmed LAN HTTP and public HTTP', () async {
      final calls = <String>[];
      final vault = InMemorySecureVault();
      final container = _makeContainer(
        vault: vault,
        handler: (req) async {
          calls.add('${req.method} ${req.uri}');
          return _json({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': 'dev-safe-001',
          });
        },
      );
      final ctrl = container.read(connectionProvider.notifier);

      // Public plain HTTP must be rejected upfront.
      final badPublic = await ctrl.addDevice(
        name: 'BadPublic',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-pub',
          label: 'PublicHTTP',
          baseUrl: 'http://router.example.com',
          trustLevel: EndpointTrustLevel.manualLanHttp,
          userConfirmedLan: true,
        ),
      );
      expect(badPublic, isNull);
      expect(calls, isEmpty);

      // Unconfirmed LAN HTTP allows anonymous ping, NEVER login/credentials.
      await ctrl.addDevice(
        name: 'LanUnconfirmed',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-lan',
          label: 'Lan',
          baseUrl: 'http://192.168.100.1:8080',
          trustLevel: EndpointTrustLevel.manualLanHttp,
          userConfirmedLan: false,
        ),
      );
      final loginOk = await ctrl.login(username: 'ubuntu', password: 'secret');
      expect(loginOk, isFalse);
      expect(calls.where((c) => c.contains('/api/login')), isEmpty);
      expect(calls.where((c) => c.contains('/api/call')), isEmpty);
    });

    test('verifyCertSha256 rejects any leaf certificate fingerprint change', () {
      final certA = utf8.encode('fake-der-cert-v1');
      final certB = utf8.encode('fake-der-cert-v2');
      final pinA = sha256.convert(certA).toString();
      expect(verifyCertSha256(certA, pinA), isTrue);
      expect(verifyCertSha256(certA, pinA.toUpperCase()), isTrue);
      expect(verifyCertSha256(certB, pinA), isFalse);
      expect(verifyCertSha256(certA, 'not-a-valid-hex-pin'), isFalse);
      expect(verifyCertSha256(certA, ''), isFalse);
    });

    test('device_id conflict blocks login and writes until explicitly rebound', () async {
      final vault = InMemorySecureVault();
      var reportedId = 'dev-original-aaa';
      final loginHits = <String>[];
      final writeHits = <String>[];
      final container = _makeContainer(
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': reportedId,
            });
          }
          if (req.uri.path == '/api/login') {
            loginHits.add(req.uri.toString());
            return _json({'ok': 1, 'token': 'tok-1'});
          }
          if (req.uri.path == '/api/call') {
            writeHits.add((req.data as Map)['method'].toString());
            return _json({'ok': 1, 'msg': 'done'});
          }
          return _json({'ok': 1, 'authenticated': true});
        },
      );
      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.addDevice(
        name: 'Primary',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-1',
          label: 'HTTPS',
          baseUrl: 'https://router.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await ctrl.login(username: 'ubuntu', password: 'pw1'), isTrue);
      expect(loginHits.length, 1);

      // Simulate swapped router returning a different device_id.
      reportedId = 'dev-swapped-bbb';
      await ctrl.probeActiveDevice();
      final stateAfterProbe = container.read(connectionProvider);
      expect(stateAfterProbe.deviceIdMismatchWarning, isNotNull);
      expect(stateAfterProbe.mismatchedNewDeviceId, 'dev-swapped-bbb');

      final writeRes = await ctrl.executeTrackedWrite(
        rpcMethod: 'wifi.power',
        params: {'state': 'off'},
        targetScope: 'hotspot',
      );
      expect(writeRes?.preDispatchRejected, isTrue);
      expect(writeHits, isEmpty);

      // Rebinding explicitly clears old token and lifts mismatch warning.
      await ctrl.acceptNewDeviceIdentity('dev-swapped-bbb');
      final rebound = container.read(connectionProvider);
      expect(rebound.deviceIdMismatchWarning, isNull);
      expect(rebound.bearerToken, isNull);
      expect(rebound.activeDevice?.expectedDeviceId, 'dev-swapped-bbb');
    });

    test('same-device endpoint switch cancels stale in-flight read response', () async {
      final vault = InMemorySecureVault();
      final slowRead = Completer<ResponseBody>();
      final container = _makeContainer(
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'dev-race-001',
            });
          }
          if (req.uri.path == '/api/login') {
            return _json({'ok': 1, 'token': 'tok-race'});
          }
          if (req.uri.path == '/api/call') {
            return slowRead.future;
          }
          return _json({'ok': 1, 'authenticated': true});
        },
      );
      final ctrl = container.read(connectionProvider.notifier);
      final dev = await ctrl.addDevice(
        name: 'RaceDev',
        username: 'ubuntu',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-a',
          label: 'EndpointA',
          baseUrl: 'https://a.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await ctrl.upsertEndpoint(
        dev!.id,
        const ServerEndpoint(
          id: 'ep-b',
          label: 'EndpointB',
          baseUrl: 'https://b.example.com',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await ctrl.login(username: 'ubuntu', password: 'pw'), isTrue);

      final readFuture = ctrl.executeSafeRead(rpcMethod: 'wifi.get');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await ctrl.selectEndpoint('ep-b');
      expect(
        container.read(connectionProvider).sessionVerification,
        SessionVerificationStatus.unverifiedOffline,
      );

      slowRead.complete(_json({'ok': 1, 'ssid': 'stale'}));
      expect(await readFuture, isNull);
    });
  });

  group('Startup SessionVerificationStatus', () {
    test('transient offline keeps token as unverifiedOffline, retry promotes to verified', () async {
      final vault = InMemorySecureVault();
      final dev = DeviceProfile(
        id: 'dev-1',
        name: 'U30',
        username: 'ubuntu',
        expectedDeviceId: 'hw-1',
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
      await vault.writeMetadata('active_device_id_v1', 'dev-1');
      await vault.writeToken('dev-1', 'stored-tok');

      var authFails = true;
      final container = _makeContainer(
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'hw-1',
            });
          }
          if (req.uri.path == '/api/auth/status') {
            if (authFails) {
              throw DioException(
                requestOptions: req,
                type: DioExceptionType.connectionTimeout,
                message: 'offline',
              );
            }
            return _json({'ok': 1, 'authenticated': true, 'username': 'ubuntu'});
          }
          return _json({'ok': 1});
        },
      );
      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.initialize();

      final stOffline = container.read(connectionProvider);
      expect(stOffline.bearerToken, 'stored-tok');
      expect(
        stOffline.sessionVerification,
        SessionVerificationStatus.unverifiedOffline,
      );
      expect(stOffline.sessionVerificationError, isNotNull);

      authFails = false;
      final retried = await ctrl.retrySessionVerification();
      expect(retried, isTrue);
      final stOnline = container.read(connectionProvider);
      expect(stOnline.sessionVerification, SessionVerificationStatus.verified);
      expect(stOnline.sessionVerificationError, isNull);
    });

    test('auth/status returning authenticated=false revokes token fail-safely', () async {
      final vault = InMemorySecureVault();
      final dev = DeviceProfile(
        id: 'dev-2',
        name: 'U30',
        username: 'ubuntu',
        expectedDeviceId: 'hw-2',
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
      await vault.writeMetadata('active_device_id_v1', 'dev-2');
      await vault.writeToken('dev-2', 'expired-tok');

      final container = _makeContainer(
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'hw-2',
            });
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 1, 'authenticated': false});
          }
          return _json({'ok': 1});
        },
      );
      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.initialize();

      final st = container.read(connectionProvider);
      expect(st.authStatus, AuthStatus.unauthenticated);
      expect(st.bearerToken, isNull);
      expect(st.sessionVerification, SessionVerificationStatus.unknown);
      expect(await vault.readToken('dev-2'), isNull);
    });

    test('successful authenticated read promotes unverifiedOffline to verified', () async {
      final vault = InMemorySecureVault();
      final dev = DeviceProfile(
        id: 'dev-3',
        name: 'U30',
        username: 'ubuntu',
        expectedDeviceId: 'hw-3',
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
      await vault.writeMetadata('active_device_id_v1', 'dev-3');
      await vault.writeToken('dev-3', 'tok-3');

      final container = _makeContainer(
        vault: vault,
        handler: (req) async {
          if (req.uri.path == '/api/ping') {
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'hw-3',
            });
          }
          if (req.uri.path == '/api/auth/status') {
            return _json({'ok': 0, 'error': 'temporary'}, status: 503);
          }
          return _json({'ok': 1, 'enabled': true});
        },
      );
      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.initialize();
      expect(
        container.read(connectionProvider).sessionVerification,
        SessionVerificationStatus.unverifiedOffline,
      );
      final readRes = await ctrl.executeSafeRead(rpcMethod: 'wifi.get');
      expect(readRes?.ok, isTrue);
      expect(
        container.read(connectionProvider).sessionVerification,
        SessionVerificationStatus.verified,
      );
    });
  });
}
