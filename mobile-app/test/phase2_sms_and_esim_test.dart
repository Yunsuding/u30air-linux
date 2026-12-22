import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/esim_models.dart';
import 'package:u30air_app/core/models/sms_models.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/esim/esim_controller.dart';

part 'parts/phase2/retry_and_pending_suite.dart';
part 'parts/phase2/sms_controller_suite.dart';
part 'parts/phase2/esim_core_suite.dart';
part 'parts/phase2/esim_r3_r4a_suite.dart';
part 'parts/phase2/esim_r4b_r5_suite.dart';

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

class _HookVault extends InMemorySecureVault {
  Future<void> Function(String key)? onWrite;

  @override
  Future<void> writeMetadata(String key, String value) async {
    await super.writeMetadata(key, value);
    final cb = onWrite;
    if (cb != null && key != 'pending_sms_trackers_v1') {
      await cb(key);
    }
  }
}

class _FakeQrScannerBridge implements QrScannerBridge {
  _FakeQrScannerBridge({required this.result});

  final String? result;
  int calls = 0;

  @override
  bool get isSupported => true;

  @override
  Future<String?> scanLpaCode() async {
    calls++;
    return result;
  }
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

ResponseBody _rawBody(
  String body, {
  int status = 200,
  String contentType = 'text/plain',
}) {
  return ResponseBody.fromString(
    body,
    status,
    headers: {
      Headers.contentTypeHeader: [contentType],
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

Map<String, dynamic> _decodeBody(RequestOptions options) {
  if (options.data is Map<String, dynamic>) {
    return options.data as Map<String, dynamic>;
  }
  if (options.data is Map) {
    return Map<String, dynamic>.from(options.data as Map);
  }
  if (options.data is String && (options.data as String).isNotEmpty) {
    return Map<String, dynamic>.from(jsonDecode(options.data as String) as Map);
  }
  return const {};
}

Map<String, dynamic> _decodeReq(Map<String, dynamic> body) {
  final raw = body['req'];
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return const {};
}

Future<ProviderContainer> _createAuthedContainer({
  required _Handler rpcHandler,
  QrScannerBridge? qrBridge,
  InMemorySecureVault? vaultOverride,
}) async {
  final vault = vaultOverride ?? InMemorySecureVault();
  final client = U30ApiClient(
    dioFactory: (ep, _) => _makeFakeDio((opts) async {
      if (opts.uri.path == '/api/ping') {
        return _jsonBody({
          'ok': 1,
          'service': 'u30air-webui',
          'device_id': 'dev-uuid-1',
          'panel_version': '1.0.0',
        });
      }
      if (opts.uri.path == '/api/login') {
        return _jsonBody({
          'ok': 1,
          'token': 'tok-phase2-test',
          'expires_at': 1999999999,
        });
      }
      if (opts.uri.path == '/api/call') {
        return rpcHandler(opts);
      }
      return _jsonBody(
        {'ok': 0, 'error': 'unexpected ${opts.uri.path}'},
        status: 404,
      );
    }),
  );

  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
      if (qrBridge != null) qrScannerBridgeProvider.overrideWithValue(qrBridge),
    ],
  );
  final connCtrl = container.read(connectionProvider.notifier);
  await connCtrl.initialize();
  final dev = await connCtrl.addDevice(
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
  final ok = await connCtrl.login(username: 'root', password: 'pw');
  expect(ok, isTrue);
  return container;
}

Map<String, dynamic> _overviewPayload({
  required String eid,
  required String iccid,
  int slot = 2,
  int activeDataSlot = 1,
  bool profilesOk = true,
  bool notificationsOk = true,
  Map<String, dynamic>? download,
  List<Map<String, dynamic>>? proxies,
}) {
  return {
    'ok': 1,
    'slot': slot,
    'active_data_slot': activeDataSlot,
    'is_euicc': true,
    'profiles_ok': profilesOk,
    'notifications_ok': notificationsOk,
    'chip': {
      'eid': eid,
      'eid_masked': '89012345••••••456789',
      'capacity': {
        'free_kb': 400.0,
        'total_kb_est': 480.0,
        'used_kb_est': 80.0,
        'used_pct_est': 16.7,
        'tier_label': '512KB',
        'est_profiles_remaining': 11,
      },
    },
    'profiles': [
      {
        'iccid': iccid,
        'iccid_masked': '894400••••••0123',
        'isdp_aid': 'A0000005591010FFFFFFFF8900000100',
        'state': 'disabled',
        'enabled': false,
        'provider': 'TestCarrier',
      }
    ],
    'notifications': [],
    'download_proxies': proxies ??
        [
          {'id': 'vpn:abc', 'name': 'Proxy1', 'uk': true},
          {'id': 'vpn:abc', 'name': 'Proxy1Dup', 'uk': true},
        ],
    if (download != null) 'download': download,
  };
}


void main() {
  _registerPhase2RetryAndPendingTests();
  _registerPhase2SmsTests();
  group('Phase 2 eSIM models & controller', () {
    _registerPhase2EsimCoreTests();
    _registerPhase2EsimR3R4aTests();
    _registerPhase2EsimR4bR5Tests();
  });
}
