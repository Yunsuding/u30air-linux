import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/ohos_secure_vault_adapter.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions options) handler;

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

class _ThrowingWriteVault extends InMemorySecureVault {
  bool throwOnWriteToken = false;

  @override
  Future<void> writeToken(String deviceId, String token) async {
    if (throwOnWriteToken) {
      throw UnsupportedError('unsupported_platform');
    }
    await super.writeToken(deviceId, token);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OhosMethodChannelSecureVaultAdapter', () {
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    const expectedOptions = <String, String>{
      'encryptedSharedPreferences': 'false',
      'resetOnError': 'false',
      'ohosKeyCipherAlgorithm': 'RSA_ECB_PKCS1Padding',
      'ohosStorageCipherAlgorithm': 'AES_CBC_PKCS7Padding',
      'sharedPreferencesName': '',
      'preferencesKeyPrefix': '',
    };

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('uses exact key prefixes, options map, empty-string delete, and serializes concurrent calls', () async {
      final store = <String, String>{};
      final calls = <MethodCall>[];
      var active = 0;
      var maxActive = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final key = args['key'] as String;
        expect(args['options'], expectedOptions);
        try {
          if (call.method == 'write') {
            store[key] = args['value'] as String;
            return null;
          }
          if (call.method == 'read') {
            return store[key] ?? '';
          }
          if (call.method == 'delete') {
            store.remove(key);
            return null;
          }
          throw MissingPluginException(call.method);
        } finally {
          active--;
        }
      });

      final vault = OhosMethodChannelSecureVaultAdapter();
      await Future.wait([
        vault.writeToken('dev1', 'tok-abc'),
        vault.writeMetadata('devices_v1', '[]'),
      ]);
      expect(maxActive, 1);
      expect(calls[0].method, 'write');
      expect((calls[0].arguments as Map)['key'], 'u30_tok_dev1');
      expect((calls[1].arguments as Map)['key'], 'u30_m_devices_v1');

      expect(await vault.readToken('dev1'), 'tok-abc');
      expect(await vault.readMetadata('devices_v1'), '[]');
      expect(await vault.readToken('missing'), isNull);

      // Writing empty string maps to delete to avoid empty AES CBC PKCS7 encryption.
      await vault.writeMetadata('active_device_id_v1', '');
      expect(calls.last.method, 'delete');
      expect((calls.last.arguments as Map)['key'], 'u30_m_active_device_id_v1');

      await vault.deleteToken('dev1');
      expect(await vault.readToken('dev1'), isNull);
    });

    test('serial queue isolates first native PlatformException so subsequent calls still succeed sequentially', () async {
      var callIdx = 0;
      var active = 0;
      var maxActive = 0;
      final store = <String, String>{};

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        active++;
        if (active > maxActive) maxActive = active;
        callIdx++;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        try {
          if (callIdx == 1) {
            throw PlatformException(code: 'ERR', message: 'simulated native failure');
          }
          final args = Map<String, dynamic>.from(call.arguments as Map);
          if (call.method == 'write') {
            store[args['key'] as String] = args['value'] as String;
            return null;
          }
          if (call.method == 'read') {
            return store[args['key'] as String] ?? '';
          }
          return null;
        } finally {
          active--;
        }
      });

      final vault = OhosMethodChannelSecureVaultAdapter();
      final first = vault.writeToken('dev1', 'tok-fail');
      final second = vault.writeMetadata('devices_v1', '[{"id":"d1"}]');
      await expectLater(first, throwsA(isA<PlatformException>()));
      await second;
      expect(maxActive, 1);
      expect(await vault.readMetadata('devices_v1'), '[{"id":"d1"}]');
    });
  });

  group('ConnectionController.login storage error separation', () {
    test('reports local secure storage error instead of network error when writeToken throws', () async {
      final vault = _ThrowingWriteVault()..throwOnWriteToken = true;
      const dev = DeviceProfile(
        id: 'dev-ohos',
        name: 'U30Air',
        username: 'ubuntu',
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
      await vault.writeMetadata('active_device_id_v1', 'dev-ohos');

      final api = U30ApiClient(
        dioFactory: (_, __) {
          final dio = Dio(BaseOptions(
            followRedirects: false,
            validateStatus: (s) => s != null && s < 600,
          ));
          dio.httpClientAdapter = _FakeAdapter((req) async {
            if (req.uri.path == '/api/ping') {
              return ResponseBody.fromString(
                jsonEncode({'ok': 1, 'service': 'u30air-webui', 'device_id': 'hw-1'}),
                200,
                headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
              );
            }
            if (req.uri.path == '/api/login') {
              return ResponseBody.fromString(
                jsonEncode({'ok': 1, 'token': 'tok-ok'}),
                200,
                headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
              );
            }
            return ResponseBody.fromString(
              jsonEncode({'ok': 1}),
              200,
              headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
            );
          });
          return dio;
        },
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(api),
        ],
      );
      addTearDown(container.dispose);

      await container.read(connectionProvider.notifier).initialize();
      final ok = await container
          .read(connectionProvider.notifier)
          .login(username: 'ubuntu', password: 'pw');
      expect(ok, isFalse);
      final err = container.read(connectionProvider).lastError ?? '';
      expect(err, contains('本地安全存储写入失败'));
      expect(err, isNot(contains('网络请求异常')));
    });
  });
}
