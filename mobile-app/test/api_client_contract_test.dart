import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';

class _ThrowOnWriteMetadataVault extends InMemorySecureVault {
  bool failWrite = false;

  @override
  Future<void> writeMetadata(String key, String value) async {
    if (failWrite) throw StateError('simulated vault failure');
    await super.writeMetadata(key, value);
  }
}

void main() {
  group('Endpoint trust policy', () {
    final validPin = sha256.convert(utf8.encode('demo-cert')).toString();

    test('auto credential failover requires trusted encrypted transport', () {
      const httpsEp = ServerEndpoint(
        id: 'domain',
        label: 'Own Domain',
        baseUrl: 'https://u30.example.com',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );
      expect(httpsEp.allowsAutoCredentialFailover, isTrue);

      const badHttps = ServerEndpoint(
        id: 'bad',
        label: 'Plaintext claiming HTTPS trust',
        baseUrl: 'http://u30.example.com',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );
      expect(badHttps.allowsAutoCredentialFailover, isFalse);

      const tsHttp = ServerEndpoint(
        id: 'ts-http',
        label: 'Unencrypted Tailscale IP',
        baseUrl: 'http://100.64.0.12:8080',
        trustLevel: EndpointTrustLevel.trustedTailscale,
      );
      expect(tsHttp.allowsAutoCredentialFailover, isFalse);
      expect(tsHttp.canSendCredentials, isFalse);

      final pinnedOk = ServerEndpoint(
        id: 'lan-tls',
        label: 'LAN :8443',
        baseUrl: 'https://192.168.0.1:8443',
        trustLevel: EndpointTrustLevel.pinnedHttps,
        pinnedCertSha256: validPin,
      );
      expect(pinnedOk.allowsAutoCredentialFailover, isTrue);

      const pinnedMissing = ServerEndpoint(
        id: 'lan-tls-no-pin',
        label: 'LAN :8443 no pin',
        baseUrl: 'https://192.168.0.1:8443',
        trustLevel: EndpointTrustLevel.pinnedHttps,
      );
      expect(pinnedMissing.allowsAutoCredentialFailover, isFalse);
      expect(pinnedMissing.canSendCredentials, isFalse);

      const manualLan = ServerEndpoint(
        id: 'lan-http',
        label: 'LAN HTTP',
        baseUrl: 'http://192.168.0.1:8080',
        trustLevel: EndpointTrustLevel.manualLanHttp,
      );
      expect(manualLan.allowsAutoCredentialFailover, isFalse);
      expect(manualLan.canSendCredentials, isFalse);
      final confirmedLan = manualLan.copyWith(
        userConfirmedLan: true,
        customHeaders: const {'X-Proxy-Key': 'secret'},
      );
      expect(confirmedLan.allowsAutoCredentialFailover, isFalse);
      expect(confirmedLan.canSendCredentials, isTrue);
      expect(confirmedLan.customHeaders, isNotEmpty);
      // Changing host, port, or scheme must clear confirmation, headers, and pin.
      final changedHost = confirmedLan.copyWith(baseUrl: 'http://192.168.0.2:8080');
      expect(changedHost.canSendCredentials, isFalse);
      expect(changedHost.customHeaders, isEmpty);
      final changedPort = confirmedLan.copyWith(baseUrl: 'http://192.168.0.1:9090');
      expect(changedPort.canSendCredentials, isFalse);
      expect(changedPort.customHeaders, isEmpty);
      final changedScheme = pinnedOk.copyWith(
        baseUrl: 'http://192.168.0.1:8443',
        customHeaders: const {'X-Proxy-Key': 'stale'},
      );
      expect(changedScheme.customHeaders, isEmpty);
      expect(changedScheme.pinnedCertSha256, isNull);
      expect(changedScheme.userConfirmedLan, isFalse);
      final changedWithOldFlags = confirmedLan.copyWith(
        baseUrl: 'http://192.168.0.3:8080',
        userConfirmedLan: true,
        customHeaders: const {'X-Proxy-Key': 'stale'},
      );
      expect(changedWithOldFlags.canSendCredentials, isFalse);
      expect(changedWithOldFlags.customHeaders, isEmpty);
    });

    test('certificate SHA-256 pinning verifies exact leaf DER bytes', () {
      final cert = utf8.encode('demo-cert');
      expect(verifyCertSha256(cert, validPin), isTrue);
      expect(verifyCertSha256(cert, validPin.toUpperCase()), isTrue);
      expect(verifyCertSha256(utf8.encode('other-cert'), validPin), isFalse);
      expect(verifyCertSha256(cert, 'short'), isFalse);
    });

    test('private/tunnel host classification rejects public plaintext hosts', () {
      expect(isPrivateOrTunnelHost('192.168.0.1'), isTrue);
      expect(isPrivateOrTunnelHost('10.0.0.2'), isTrue);
      expect(isPrivateOrTunnelHost('172.16.1.5'), isTrue);
      expect(isPrivateOrTunnelHost('100.64.0.12'), isTrue);
      expect(isPrivateOrTunnelHost('127.0.0.1'), isTrue);
      expect(isPrivateOrTunnelHost('router.local'), isFalse);
      expect(isPrivateOrTunnelHost('u30.example.com'), isFalse);
      expect(isPrivateOrTunnelHost('8.8.8.8'), isFalse);
    });
  });

  group('API client safety contracts', () {
    test('resolveApiUri rejects cross-origin and non-/api/ paths', () {
      const ep = ServerEndpoint(
        id: 'domain',
        label: 'Own Domain',
        baseUrl: 'https://u30.example.com:8443',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );
      expect(
        resolveApiUri(ep, '/api/ping').toString(),
        'https://u30.example.com:8443/api/ping',
      );
      expect(() => resolveApiUri(ep, 'https://evil.example/api/ping'), throwsArgumentError);
      expect(() => resolveApiUri(ep, '//evil.example/api/ping'), throwsArgumentError);
      expect(() => resolveApiUri(ep, '/api/../etc/passwd'), throwsArgumentError);
    });

    test('rejects invalid RPC methods containing slashes', () async {
      final client = U30ApiClient();
      addTearDown(client.dispose);
      const ep = ServerEndpoint(
        id: 'domain',
        label: 'Own Domain',
        baseUrl: 'https://u30.example.com',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );
      expect(
        () => client.callRpc(ep, '/api/lan/bind', const {}),
        throwsArgumentError,
      );
    });

    test('rejects plaintext HTTP to public hosts without network call', () async {
      final client = U30ApiClient();
      addTearDown(client.dispose);
      const ep = ServerEndpoint(
        id: 'pub-http',
        label: 'Public HTTP',
        baseUrl: 'http://u30.example.com',
        trustLevel: EndpointTrustLevel.manualLanHttp,
        userConfirmedLan: true,
      );
      final ping = await client.pingEndpoint(ep);
      expect(ping.ok, isFalse);
      expect(ping.error, contains('明文 HTTP'));
      expect(
        () => client.login(ep, 'ubuntu', 'secret'),
        throwsFormatException,
      );
    });

    test('euicc.overview is retry-safe only with strict no_reset:true and absent/false force', () {
      expect(isSafeAutoRetry('euicc.overview', null), isFalse);
      expect(isSafeAutoRetry('euicc.overview', {'force': true}), isFalse);
      expect(isSafeAutoRetry('euicc.overview', {'no_reset': true, 'force': true}), isFalse);
      expect(isSafeAutoRetry('euicc.overview', {'no_reset': true, 'force': 'false'}), isFalse);
      expect(isSafeAutoRetry('euicc.overview', {'no_reset': true, 'force': null}), isFalse);
      expect(isSafeAutoRetry('euicc.overview', {'no_reset': true, 'force': 0}), isFalse);
      expect(isSafeAutoRetry('euicc.overview', {'no_reset': true, 'force': false}), isTrue);
      expect(isSafeAutoRetry('euicc.overview', {'no_reset': true}), isTrue);
      expect(isSafeAutoRetry('sms.send', {'text': 'hi'}), isFalse);
      expect(isSafeAutoRetry('vowifi.call', {'action': 'dial'}), isFalse);
      expect(isSafeAutoRetry('/api/realtime_net', null), isTrue);
    });

    test('postDirect and callRpc reject unconfirmed LAN HTTP even without Bearer', () async {
      final client = U30ApiClient();
      addTearDown(client.dispose);
      const unconfirmedLan = ServerEndpoint(
        id: 'lan-http',
        label: 'Unconfirmed LAN HTTP',
        baseUrl: 'http://192.168.0.1:8080',
        trustLevel: EndpointTrustLevel.manualLanHttp,
      );
      expect(
        () => client.postDirect(unconfirmedLan, '/api/login?x=1', const {}),
        throwsFormatException,
      );
      expect(
        () => client.callRpc(unconfirmedLan, 'euicc.download', const {'code': 'LPA:1\$x'}),
        throwsFormatException,
      );
      final validPin = sha256.convert(utf8.encode('demo-cert')).toString();
      final pinnedAsHttp = ServerEndpoint(
        id: 'bad-pin-scheme',
        label: 'Pinned HTTP',
        baseUrl: 'http://192.168.0.1:8443',
        trustLevel: EndpointTrustLevel.pinnedHttps,
        pinnedCertSha256: validPin,
      );
      final ping = await client.pingEndpoint(pinnedAsHttp);
      expect(ping.ok, isFalse);
      expect(ping.error, contains('https://'));
    });

    test('probeTimeoutFor uses 8s for public/Tailscale hosts and 2.5s for LAN/loopback', () {
      const pubHttps = ServerEndpoint(
        id: 'pub',
        label: 'Domain HTTPS',
        baseUrl: 'https://router.example.com',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );
      const tsV4 = ServerEndpoint(
        id: 'tsv4',
        label: 'Tailscale v4',
        baseUrl: 'http://100.64.1.2:8080',
        trustLevel: EndpointTrustLevel.manualLanHttp,
        userConfirmedLan: true,
      );
      const tsV6 = ServerEndpoint(
        id: 'tsv6',
        label: 'Tailscale v6',
        baseUrl: 'http://[fd7a:115c:a1e0::1]:8080',
        trustLevel: EndpointTrustLevel.manualLanHttp,
        userConfirmedLan: true,
      );
      const lan = ServerEndpoint(
        id: 'lan',
        label: 'LAN',
        baseUrl: 'http://192.168.78.1:8080',
        trustLevel: EndpointTrustLevel.manualLanHttp,
        userConfirmedLan: true,
      );
      const loopback = ServerEndpoint(
        id: 'lo',
        label: 'Loopback',
        baseUrl: 'http://127.0.0.1:8080',
        trustLevel: EndpointTrustLevel.manualLanHttp,
        userConfirmedLan: true,
      );
      expect(U30ApiClient.probeTimeoutFor(pubHttps), const Duration(seconds: 8));
      expect(U30ApiClient.probeTimeoutFor(tsV4), const Duration(seconds: 8));
      expect(U30ApiClient.probeTimeoutFor(tsV6), const Duration(seconds: 8));
      expect(U30ApiClient.probeTimeoutFor(lan), const Duration(milliseconds: 2500));
      expect(U30ApiClient.probeTimeoutFor(loopback), const Duration(milliseconds: 2500));
    });

    test('formatNetworkError localizes Dio timeouts and preserves only TransportPolicyException', () {
      final timeoutErr = DioException.receiveTimeout(
        timeout: const Duration(milliseconds: 1200),
        requestOptions: RequestOptions(path: '/api/ping'),
      );
      final formatted = formatNetworkError(timeoutErr);
      expect(formatted, contains('超时'));
      expect(formatted, isNot(contains('DioException')));
      expect(formatted, isNot(contains('0:00:01.200000')));
      expect(
        formatNetworkError(const TransportPolicyException('公网地址禁止使用明文 HTTP')),
        '公网地址禁止使用明文 HTTP',
      );
      final rawFmt = formatNetworkError(const FormatException('secret=RAW_VAL'));
      expect(rawFmt, isNot(contains('RAW_VAL')));
      expect(rawFmt, contains('格式异常'));
      final rawState = formatNetworkError(StateError('https://leak.example/token'));
      expect(rawState, isNot(contains('leak.example')));
      expect(rawState, contains('网络请求异常'));
    });

    test('two-layer error parser handles redirects, non-JSON 2xx, HTTP codes, and ok:0', () {
      expect(parseApiResult(302, const {}).errorKind, ApiErrorKind.redirectBlocked);
      expect(parseApiResult(200, '<html>error</html>').ok, isFalse);
      expect(parseApiResult(200, const ['not-obj']).ok, isFalse);
      expect(parseApiResult(401, const {'error': 'unauthorized'}).errorKind, ApiErrorKind.unauthorized);
      expect(parseApiResult(403, const {'error': 'read_only'}).errorKind, ApiErrorKind.forbidden);
      expect(parseApiResult(429, const {}).errorKind, ApiErrorKind.rateLimited);
      expect(parseApiResult(200, const {'ok': 0, 'busy': true, 'error': 'busy'}).busy, isTrue);
      expect(parseApiResult(200, const {'ok': 1, 'authenticated': false}).ok, isTrue);
      expect(parseApiResult(200, const {'ok': 1, 'partial': true}).partial, isTrue);
    });

    test('SessionEpochGuard invalidates stale callbacks across switches', () {
      final guard = SessionEpochGuard(deviceId: 'dev-a', epoch: 1);
      final oldSnap = guard.snapshot();
      expect(guard.isCurrent(oldSnap), isTrue);
      guard.switchTo(newDeviceId: 'dev-a', newEpoch: 2);
      expect(guard.isCurrent(oldSnap), isFalse);
      final newSnap = guard.snapshot();
      guard.switchTo(newDeviceId: 'dev-b', newEpoch: 1);
      expect(guard.isCurrent(newSnap), isFalse);
    });

    test('sanitizeCustomHeaders strips forbidden headers and CRLF', () {
      final cleaned = ServerEndpoint.sanitizeCustomHeaders({
        'Authorization': 'Bearer evil',
        'authorization': 'Bearer evil2',
        'Cookie': 'sid=123',
        'Host': 'spoof.example',
        'X-Evil\r\nInjected': '1',
        'X-Bad-Val': 'ok\r\nInjected: 1',
        'X-Lead-Ctrl': '\r\nok',
        'CF-Access-Client-Id': 'abc123',
        'X-Proxy-Key': ' key-val ',
      });
      expect(cleaned, {
        'CF-Access-Client-Id': 'abc123',
        'X-Proxy-Key': 'key-val',
      });
    });

    test('ServerEndpoint and DeviceProfile JSON round-trips with safe unknown trust fallback', () {
      final validPin = sha256.convert(utf8.encode('pin-cert')).toString();
      final dev = DeviceProfile(
        id: 'dev-1',
        name: 'Router',
        username: 'ubuntu',
        expectedDeviceId: '0123456789abcdef',
        sessionEpoch: 3,
        activeEndpointId: 'ep-1',
        endpoints: [
          ServerEndpoint(
            id: 'ep-1',
            label: 'LAN TLS',
            baseUrl: 'https://192.168.78.1:8443',
            trustLevel: EndpointTrustLevel.pinnedHttps,
            pinnedCertSha256: validPin,
            customHeaders: const {'X-Access': 'tok', 'Authorization': 'drop'},
            lastLatencyMs: 12,
          ),
        ],
      );
      final restored = DeviceProfile.fromJson(dev.toJson());
      expect(restored.id, 'dev-1');
      expect(restored.expectedDeviceId, '0123456789abcdef');
      expect(restored.sessionEpoch, 3);
      expect(restored.activeEndpoint.pinnedCertSha256, validPin);
      expect(restored.activeEndpoint.customHeaders, {'X-Access': 'tok'});
      expect(restored.activeEndpoint.lastLatencyMs, 12);

      final unknownTrust = ServerEndpoint.fromJson({
        'id': 'ep-x',
        'label': 'Unknown',
        'base_url': 'http://192.168.78.1:8080',
        'trust_level': 'future_magic',
        'user_confirmed_lan': true,
      });
      expect(unknownTrust.trustLevel, EndpointTrustLevel.manualLanHttp);
      expect(unknownTrust.userConfirmedLan, isFalse);
      expect(unknownTrust.canSendCredentials, isFalse);
      expect(
        ServerEndpoint.sameOrigin('https://192.168.78.1:8443', 'https://192.168.78.1:8443/api'),
        isTrue,
      );
      expect(
        ServerEndpoint.sameOrigin('https://192.168.78.1:8443', 'https://192.168.78.2:8443'),
        isFalse,
      );
    });

    test('isSafeAutoRetry classifies Phase 1 read and write methods accurately', () {
      for (final m in ['vpn.status', 'vpn.profiles', 'sim.overview', 'sim.switch_status', 'cellular.health', 'cpu.get', 'zram.get', 'led.get']) {
        expect(isSafeAutoRetry(m, const {}), isTrue, reason: '$m should be retry-safe');
      }
      for (final m in ['vpn.group_exit_ips', 'vpn.exit_ip', 'vpn.node_delay', 'vpn.service', 'vpn.killswitch', 'vpn.node_select', 'vpn.sub_refresh', 'lan.bind', 'lan.unbind', 'power.control', 'power.set', 'perf.set', 'cpu.profile', 'zram.set', 'led.set', 'cellular.redial', 'sim.switch']) {
        expect(isSafeAutoRetry(m, const {}), isFalse, reason: '$m must not auto-retry');
      }
    });

    test('probeActiveDevice keeps live results and clears probing when vault write throws', () async {
      final vault = _ThrowOnWriteMetadataVault();
      final client = U30ApiClient(
        dioFactory: (ep, _) {
          final dio = Dio(BaseOptions(validateStatus: (_) => true));
          dio.interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) => handler.resolve(
                Response<dynamic>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'ok': 1,
                    'service': 'u30air-webui',
                    'panel_version': '1.1.0',
                    'api_level': 1,
                    'device_id': 'dev-ohos-probe',
                    'tls_enabled': true,
                  },
                ),
              ),
            ),
          );
          return dio;
        },
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      const ep = ServerEndpoint(
        id: 'ep-domain',
        label: 'Domain HTTPS',
        baseUrl: 'https://u30.example.com',
        trustLevel: EndpointTrustLevel.trustedHttps,
      );
      final ctrl = container.read(connectionProvider.notifier);
      await ctrl.addDevice(name: 'U30Air', username: 'ubuntu', initialEndpoint: ep);
      vault.failWrite = true;

      await ctrl.probeActiveDevice();
      final st = container.read(connectionProvider);
      expect(st.probing, isFalse);
      expect(st.probeResults[ep.id]?.ok, isTrue);
      expect(st.probeResults[ep.id]?.deviceId, 'dev-ohos-probe');
    });
  });
}
