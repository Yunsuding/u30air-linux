import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/config/encrypted_config_backup.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/routing/deep_link_router.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/core/state/theme_controller.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual_models.dart';
import 'package:u30air_app/features/esim/esim_controller.dart';
import 'package:u30air_app/features/more/device_ops_controller.dart';
import 'package:u30air_app/features/overview/overview_controller.dart';
import 'package:u30air_app/features/push/call_monitor_controller.dart';
import 'package:u30air_app/features/push/local_call_alert_card.dart';
import 'package:u30air_app/features/update/update_controller.dart';
import 'package:u30air_app/features/update/update_models.dart';
import 'package:u30air_app/features/vpn/vpn_controller.dart';

class _MemAdapter implements HttpClientAdapter {
  _MemAdapter(this._handler);
  final Future<ResponseBody> Function(RequestOptions options) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _handler(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(Map<String, dynamic> body) => ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );

class _FakeConn extends ConnectionController {
  @override
  U30ConnectionState build() {
    const ep = ServerEndpoint(
      id: 'ep1',
      label: 'HTTPS',
      baseUrl: 'https://router.example.test',
      trustLevel: EndpointTrustLevel.trustedHttps,
    );
    const dev = DeviceProfile(
      id: 'dev1',
      name: 'U30Air',
      username: 'root',
      endpoints: [ep],
      activeEndpointId: 'ep1',
    );
    return const U30ConnectionState(
      initialized: true,
      devices: [dev],
      activeDeviceId: 'dev1',
      authStatus: AuthStatus.authenticated,
      bearerToken: 'tok_test_only',
      sessionEpoch: 1,
      sessionVerification: SessionVerificationStatus.verified,
    );
  }
}

class _FakeUpdateBridge implements AppUpdateBridge {
  int clearCalls = 0;

  @override
  bool get isSupported => true;

  @override
  Future<AppNativeInfo?> getAppInfo() async => const AppNativeInfo(
        versionName: '1.2.6',
        buildNumber: 9,
        supportedAbis: ['arm64-v8a'],
        cacheDir: '/tmp/u30_upd',
        canRequestPackageInstalls: true,
      );

  @override
  Future<bool> openInstallPermissionSettings() async => true;

  @override
  Future<InstallApkResult> installApk(String filePath) async =>
      const InstallApkResult(status: InstallApkStatus.launched);

  @override
  Future<void> clearUpdateCache() async {
    clearCalls++;
  }
}

Future<void> _flush([int n = 6]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('#1 theme mode persists and restores dark/light/system', () async {
    final vault = InMemorySecureVault();
    final c1 = ProviderContainer(
      overrides: [secureVaultProvider.overrideWithValue(vault)],
    );
    addTearDown(c1.dispose);
    await c1.read(appThemeModeProvider.notifier).setMode(ThemeMode.system);
    expect(c1.read(appThemeModeProvider), ThemeMode.system);

    final c2 = ProviderContainer(
      overrides: [secureVaultProvider.overrideWithValue(vault)],
    );
    addTearDown(c2.dispose);
    await c2.read(appThemeModeProvider.notifier).load();
    expect(c2.read(appThemeModeProvider), ThemeMode.system);
    await c2.read(appThemeModeProvider.notifier).toggleDarkLight();
    expect(c2.read(appThemeModeProvider), ThemeMode.dark);
  });

  test('#3 Overview, VPN, and eSIM restore device-scoped SWR snapshots', () async {
    final vault = InMemorySecureVault();
    await vault.writeMetadata(
      'u30_swr_overview_v1',
      jsonEncode({
        'deviceId': 'dev1',
        'data': {'hostname': 'swr-router', 'active_slot': 1},
      }),
    );
    await vault.writeMetadata(
      'u30_swr_vpn_v1',
      jsonEncode({
        'deviceId': 'dev1',
        'status': {'enabled': true, 'running': true, 'profile_id': 'mihomo'},
        'nodes': {'profile_id': 'mihomo', 'groups': []},
      }),
    );
    await vault.writeMetadata(
      'u30_swr_esim_v1',
      jsonEncode({
        'deviceId': 'dev1',
        'slot': 2,
        'data': {
          'slot': 2,
          'is_euicc': true,
          'profiles_ok': true,
          'profiles': [],
        },
      }),
    );

    final liveGate = Completer<void>();
    final client = U30ApiClient(
      dioFactory: (_, __) => Dio()
        ..httpClientAdapter = _MemAdapter((opts) async {
          await liveGate.future;
          if (opts.uri.path == '/api/overview') {
            return _json({'ok': 1, 'hostname': 'live-router', 'active_slot': 2});
          }
          return _json({'ok': 1});
        }),
    );
    final container = ProviderContainer(
      overrides: [
        secureVaultProvider.overrideWithValue(vault),
        apiClientProvider.overrideWithValue(client),
        connectionProvider.overrideWith(_FakeConn.new),
      ],
    );
    addTearDown(container.dispose);

    container.read(overviewProvider);
    container.read(vpnProvider.notifier).loadAll();
    container.read(esimProvider);
    await _flush(10);

    expect(container.read(overviewProvider).snapshot?.hostname, 'swr-router');
    expect(container.read(overviewProvider).showingCachedSnapshot, isTrue);
    expect(container.read(vpnProvider).status?.profileId, 'mihomo');
    expect(container.read(vpnProvider).showingCachedSnapshot, isTrue);
    expect(container.read(esimProvider).overview?.isEuicc, isTrue);
    expect(container.read(esimProvider).showingCachedSnapshot, isTrue);

    liveGate.complete();
    await _flush(10);
    expect(container.read(overviewProvider).snapshot?.hostname, 'live-router');
    expect(container.read(overviewProvider).showingCachedSnapshot, isFalse);
  });

  test('#4 bilingual transcript summary formats peer and self bubbles cleanly', () {
    final summary = formatBilingualTranscriptSummary(
      peerLabel: '+44 7700 900099',
      bubbles: const [
        BilingualBubble(
          id: 'b1',
          turnId: 1,
          isPeer: true,
          langPair: 'EN → 中',
          originalText: 'Hello there',
          translatedText: '你好',
          timestampMs: 1,
        ),
        BilingualBubble(
          id: 'b2',
          turnId: 2,
          isPeer: false,
          langPair: '中 → EN',
          originalText: '我想查询账单',
          translatedText: 'I would like to check my bill',
          timestampMs: 2,
        ),
      ],
    );
    expect(summary, contains('+44 7700 900099'));
    expect(summary, contains('[对方] Hello there'));
    expect(summary, contains('↳ 你好'));
    expect(summary, contains('[我方] 我想查询账单'));
    expect(summary, contains('↳ I would like to check my bill'));
  });

  test('#5 parseU30DeepLink handles all routes and rejects invalid schemes', () {
    expect(parseU30DeepLink('u30air://comm/dialer')?.tabIndex, 2);
    expect(parseU30DeepLink('u30air://comm/dialer')?.commSubTab, 1);
    expect(parseU30DeepLink('u30air://sms')?.commSubTab, 0);
    expect(parseU30DeepLink('u30air://vowifi')?.commSubTab, 2);
    expect(parseU30DeepLink('u30air://vpn')?.tabIndex, 1);
    expect(parseU30DeepLink('u30air://esim')?.tabIndex, 3);
    expect(parseU30DeepLink('u30air://more')?.tabIndex, 4);
    expect(parseU30DeepLink('https://evil.example.test/comm/dialer'), isNull);
    expect(parseU30DeepLink('u30air://unknown'), isNull);
  });

  testWidgets('#5 LocalCallAlertCard exposes deep link copy chips on non-Android',
      (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          callMonitorProvider.overrideWith(() => _DummyCallMonitor()),
        ],
        child: const MaterialApp(
          home: Scaffold(body: LocalCallAlertCard()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('复制来电直达'), findsOneWidget);
    expect(find.text('复制短信直达'), findsOneWidget);
  });

  test('#7 Android updater clears stale APK cache on startup initialization', () async {
    final bridge = _FakeUpdateBridge();
    final container = ProviderContainer(
      overrides: [
        secureVaultProvider.overrideWithValue(InMemorySecureVault()),
        appUpdateBridgeProvider.overrideWithValue(bridge),
        currentPlatformKindProvider.overrideWithValue(UpdatePlatformKind.android),
      ],
    );
    addTearDown(container.dispose);

    await container.read(appUpdateProvider.notifier).initialize();
    expect(bridge.clearCalls, 1);
  });

  test('#7 DeviceOpsController restarts VPN and VoWiFi services via tracked RPC',
      () async {
    final methods = <String>[];
    final client = U30ApiClient(
      dioFactory: (_, __) => Dio()
        ..httpClientAdapter = _MemAdapter((opts) async {
          final raw = opts.data;
          if (raw is Map && raw['method'] != null) {
            methods.add(raw['method'].toString());
          } else if (raw is String && raw.isNotEmpty) {
            final m = jsonDecode(raw);
            if (m is Map && m['method'] != null) {
              methods.add(m['method'].toString());
            }
          }
          return _json({'ok': 1, 'msg': 'done'});
        }),
    );

    final container = ProviderContainer(
      overrides: [
        secureVaultProvider.overrideWithValue(InMemorySecureVault()),
        apiClientProvider.overrideWithValue(client),
        connectionProvider.overrideWith(_FakeConn.new),
      ],
    );
    addTearDown(container.dispose);

    final r1 = await container.read(deviceOpsProvider.notifier).restartVpnService(
          expectedDeviceId: 'dev1',
          expectedEpoch: 1,
        );
    final r2 = await container.read(deviceOpsProvider.notifier).restartVoWifiService(
          expectedDeviceId: 'dev1',
          expectedEpoch: 1,
        );
    expect(r1.ok, isTrue);
    expect(r2.ok, isTrue);
    expect(methods, contains('vpn.service'));
    expect(methods, contains('vowifi.restart'));
  });

  test('#8 encrypted config backup uses U30CFG2 AAD, reads legacy U30CFG1, rejects tampering',
      () {
    const dev = DeviceProfile(
      id: 'd1',
      name: 'MyRouter',
      username: 'ubuntu',
      endpoints: [
        ServerEndpoint(
          id: 'e1',
          label: 'HTTPS',
          baseUrl: 'https://router.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      ],
      activeEndpointId: 'e1',
    );
    const payload = EncryptedConfigPayload(
      devices: [dev],
      updateManifestUrl: 'https://updates.example.test/app-updates/manifest.json',
      themeMode: 'system',
    );
    final blob = encryptConfigBackup(payload, 'Passw0rd!', iterations: 10000);
    expect(blob.startsWith('U30CFG2:'), isTrue);
    expect(blob, isNot(contains('router.example.test')));

    final decoded = decryptConfigBackup(blob, 'Passw0rd!');
    expect(decoded.devices.single.name, 'MyRouter');
    expect(
      decoded.devices.single.endpoints.single.baseUrl,
      'https://router.example.test',
    );
    expect(decoded.themeMode, 'system');

    expect(
      () => decryptConfigBackup(blob, 'WrongPass'),
      throwsA(isA<ConfigBackupException>()),
    );

    // Tampering ciphertext / MAC byte
    final chars = blob.split('');
    final lastIdx = chars.length - 2;
    chars[lastIdx] = chars[lastIdx] == 'A' ? 'B' : 'A';
    expect(
      () => decryptConfigBackup(chars.join(), 'Passw0rd!'),
      throwsA(isA<ConfigBackupException>()),
    );

    // Tampering iterations header (bytes 0..3 of decoded body) must fail AAD/MAC check
    final raw = Uint8List.fromList(base64Url.decode(blob.substring('U30CFG2:'.length)));
    final badHeader = Uint8List.fromList(raw);
    badHeader[3] ^= 0x01;
    expect(
      () => decryptConfigBackup('U30CFG2:${base64UrlEncode(badHeader)}', 'Passw0rd!'),
      throwsA(isA<ConfigBackupException>()),
    );

    // Out-of-range iterations header rejected immediately
    final hugeIter = Uint8List.fromList(raw);
    ByteData.sublistView(hugeIter, 0, 4).setUint32(0, 9999999, Endian.big);
    expect(
      () => decryptConfigBackup('U30CFG2:${base64UrlEncode(hugeIter)}', 'Passw0rd!'),
      throwsA(isA<ConfigBackupException>()),
    );

    // Legacy U30CFG1 read-only compatibility
    final salt = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
    final nonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 17));
    final legacyPlain = Uint8List.fromList(
      gzip.encode(utf8.encode(jsonEncode(payload.toJson()))),
    );
    // Derive with PBKDF2-HMAC-SHA256 (1 iter) for fast deterministic legacy fixture
    final hmac = Hmac(sha256, utf8.encode('Passw0rd!'));
    final b1 = Uint8List(20)..setRange(0, 16, salt)..[19] = 1;
    final b2 = Uint8List(20)..setRange(0, 16, salt)..[19] = 2;
    final derived = Uint8List.fromList([
      ...hmac.convert(b1).bytes,
      ...hmac.convert(b2).bytes,
    ]);
    final encKey = derived.sublist(0, 32);
    final macKey = derived.sublist(32, 64);
    final cipher = Uint8List(legacyPlain.length);
    var off = 0;
    var ctr = 0;
    final encHmac = Hmac(sha256, encKey);
    while (off < legacyPlain.length) {
      final cb = Uint8List(20)..setRange(0, 16, nonce);
      ByteData.sublistView(cb, 16, 20).setUint32(0, ctr, Endian.big);
      final stream = encHmac.convert(cb).bytes;
      for (var i = 0; i < stream.length && off + i < legacyPlain.length; i++) {
        cipher[off + i] = legacyPlain[off + i] ^ stream[i];
      }
      off += stream.length;
      ctr++;
    }
    final toMac = Uint8List.fromList([...salt, ...nonce, ...cipher]);
    final mac = Hmac(sha256, macKey).convert(toMac).bytes;
    final v1Blob = 'U30CFG1:${base64UrlEncode([...toMac, ...mac])}';
    final v1Decoded = decryptConfigBackup(v1Blob, 'Passw0rd!', iterations: 1);
    expect(v1Decoded.devices.single.name, 'MyRouter');
  });

  test('epoch CancelToken cancels in-flight executeSafeRead on device switch', () async {
    CancelToken? capturedToken;
    final gate = Completer<void>();
    final client = U30ApiClient(
      dioFactory: (_, __) => Dio()
        ..httpClientAdapter = _MemAdapter((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _json({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'real-dev-1',
            });
          }
          capturedToken = opts.cancelToken;
          await gate.future;
          return _json({'ok': 1});
        }),
    );
    final conn = _RealBuildConn();
    final container = ProviderContainer(
      overrides: [
        secureVaultProvider.overrideWithValue(InMemorySecureVault()),
        apiClientProvider.overrideWithValue(client),
        connectionProvider.overrideWith(() => conn),
      ],
    );
    addTearDown(container.dispose);
    container.read(connectionProvider.notifier);
    conn.seedAuthed();

    final fut = container.read(connectionProvider.notifier).executeSafeRead(
          getPath: '/api/overview',
          expectedDeviceId: 'dev1',
          expectedEpoch: 1,
        );
    await _flush(10);
    expect(capturedToken, isNotNull);
    expect(capturedToken!.isCancelled, isFalse);

    conn.state =
        container.read(connectionProvider).copyWith(sessionEpoch: 2);
    expect(capturedToken!.isCancelled, isTrue);

    gate.complete();
    expect(await fut, isNull);
  });
}

class _RealBuildConn extends ConnectionController {
  void seedAuthed() {
    const ep = ServerEndpoint(
      id: 'ep1',
      label: 'HTTPS',
      baseUrl: 'https://router.example.test',
      trustLevel: EndpointTrustLevel.trustedHttps,
    );
    const dev = DeviceProfile(
      id: 'dev1',
      name: 'U30Air',
      username: 'root',
      endpoints: [ep],
      activeEndpointId: 'ep1',
    );
    state = const U30ConnectionState(
      initialized: true,
      devices: [dev],
      activeDeviceId: 'dev1',
      authStatus: AuthStatus.authenticated,
      bearerToken: 'tok_test_only',
      sessionEpoch: 1,
      sessionVerification: SessionVerificationStatus.verified,
    );
  }
}

class _DummyCallMonitor extends CallMonitorController {
  @override
  CallMonitorState build() => const CallMonitorState(supported: false);

  @override
  Future<void> syncStatus() async {}
}
