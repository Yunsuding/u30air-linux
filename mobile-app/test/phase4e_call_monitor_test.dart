import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/platform/native_bridges.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/push/call_monitor_controller.dart';

final _pin = List.filled(32, 'ab').join();
final _endpoint = ServerEndpoint(
  id: 'primary',
  label: '测试',
  baseUrl: 'https://router.invalid',
  trustLevel: EndpointTrustLevel.pinnedHttps,
  pinnedCertSha256: _pin,
  customHeaders: const {
    ' X-Mode ': ' local ',
    'Authorization': 'ignored',
    'COOKIE': 'ignored',
    'Host': 'ignored',
    'X-Control': 'ignored\r\n',
  },
);

DeviceProfile _profile({String id = 'first', ServerEndpoint? endpoint}) {
  final ep = endpoint ?? _endpoint;
  return DeviceProfile(
    id: id,
    name: '测试设备',
    username: 'test',
    expectedDeviceId: 'board',
    endpoints: [ep],
    activeEndpointId: ep.id,
  );
}

U30ConnectionState _authenticated() => U30ConnectionState(
      initialized: true,
      devices: [_profile(), _profile(id: 'second')],
      activeDeviceId: 'first',
      authStatus: AuthStatus.authenticated,
      sessionEpoch: 1,
      bearerToken: Object().hashCode.toRadixString(16),
    );

class _Connection extends ConnectionController {
  @override
  U30ConnectionState build() => _authenticated();

  void publish(U30ConnectionState next) => state = next;
}

class _Bridge implements CallMonitorBridge {
  @override
  bool isSupported = true;
  int requests = 0;
  int stops = 0;
  bool grant = true;
  bool accept = true;
  Completer<bool>? permission;
  Completer<bool>? starting;
  Completer<CallMonitorStatus>? reading;
  final starts = <CallMonitorConfig>[];
  CallMonitorStatus status = const CallMonitorStatus(supported: true);

  @override
  Future<bool> ensureNotificationPermission() {
    requests++;
    return permission?.future ?? Future.value(grant);
  }

  @override
  Future<bool> start(CallMonitorConfig config) {
    starts.add(config);
    return starting?.future ?? Future.value(accept);
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<CallMonitorStatus> getStatus() =>
      reading?.future ?? Future.value(status);
}

class _AndroidBridge extends MethodChannelCallMonitorBridge {
  @override
  bool get isSupported => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Bridge bridge;
  late _Connection connection;
  late ProviderContainer container;
  CallMonitorController controller() =>
      container.read(callMonitorProvider.notifier);
  CallMonitorState state() => container.read(callMonitorProvider);
  U30ConnectionState session() => container.read(connectionProvider);

  setUp(() {
    bridge = _Bridge();
    connection = _Connection();
    container = ProviderContainer(overrides: [
      connectionProvider.overrideWith(() => connection),
      callMonitorBridgeProvider.overrideWithValue(bridge),
    ]);
    addTearDown(container.dispose);
  });

  test('defaults to private and off, including after login and status sync',
      () async {
    expect(state().enabled, isFalse);
    expect(state().running, isFalse);
    expect(state().lockScreenPrivate, isTrue);
    connection.publish(const U30ConnectionState());
    connection.publish(_authenticated());
    await controller().syncStatus();
    expect(state().enabled, isFalse);
    expect(bridge.requests, 0);
    expect(bridge.starts, isEmpty);
  });

  test('unsupported platform never requests permission', () async {
    bridge.isSupported = false;
    expect((await controller().setEnabled(true)).ok, isFalse);
    expect(state().supported, isFalse);
    expect(bridge.requests, 0);
    expect(bridge.starts, isEmpty);
  });

  test('notification denial fails closed', () async {
    bridge.grant = false;
    final result = await controller().setEnabled(true);
    expect(result.ok, isFalse);
    expect(result.message, contains('通知权限'));
    expect(state().permissionDenied, isTrue);
    expect(state().running, isFalse);
    expect(state().busy, isFalse);
    expect(bridge.starts, isEmpty);
  });

  test(
      'start hands only sanitized headers and selected device identity to native',
      () async {
    expect((await controller().setEnabled(true)).ok, isTrue);
    expect(bridge.requests, 1);
    final config = bridge.starts.single;
    expect(config.baseUrl, _endpoint.baseUrl);
    expect(config.bearerToken == session().bearerToken, isTrue);
    expect(config.trustLevel, 'pinnedHttps');
    expect(config.pinnedCertSha256, _pin);
    expect(config.expectedDeviceId, 'board');
    expect(config.deviceName, '测试设备');
    expect(config.customHeaders, {'X-Mode': 'local'});
    expect(config.lockScreenPrivate, isTrue);
    expect(state().enabled && state().running, isTrue);
    expect((await controller().setEnabled(false)).ok, isTrue);
    expect(state().enabled || state().running, isFalse);
    expect(bridge.stops, 1);
  });

  test('rejects unauthenticated, missing, untrusted and mismatched endpoints',
      () async {
    final valid = session();
    for (final invalid in [
      const U30ConnectionState(),
      valid.copyWith(devices: [_profile().copyWith(endpoints: [])]),
      valid.copyWith(devices: [
        _profile(
            endpoint: _endpoint.copyWith(
          trustLevel: EndpointTrustLevel.manualLanHttp,
        ))
      ]),
      valid.copyWith(deviceIdMismatchWarning: '设备不匹配'),
    ]) {
      connection.publish(invalid);
      expect((await controller().setEnabled(true)).ok, isFalse);
      expect(state().running, isFalse);
    }
    expect(bridge.requests, 0);
    expect(bridge.starts, isEmpty);
  });

  final changes = <String, U30ConnectionState Function(U30ConnectionState)>{
    'logout': (s) => s.copyWith(
        authStatus: AuthStatus.unauthenticated, clearBearerToken: true),
    'device switch': (s) => s.copyWith(activeDeviceId: 'second'),
    'epoch': (s) => s.copyWith(sessionEpoch: s.sessionEpoch + 1),
    'identity warning': (s) => s.copyWith(deviceIdMismatchWarning: '设备不匹配'),
    'endpoint origin': (s) => s.copyWith(devices: [
          _profile(
              endpoint: ServerEndpoint(
            id: _endpoint.id,
            label: '测试',
            baseUrl: 'https://other.invalid',
            trustLevel: _endpoint.trustLevel,
            pinnedCertSha256: _pin,
            customHeaders: _endpoint.customHeaders,
          ))
        ]),
    'trust level': (s) => s.copyWith(devices: [
          _profile(
              endpoint: _endpoint.copyWith(
            trustLevel: EndpointTrustLevel.trustedHttps,
          ))
        ]),
    'endpoint ID': (s) => s.copyWith(devices: [
          _profile(
              endpoint: ServerEndpoint(
            id: 'secondary',
            label: '测试',
            baseUrl: _endpoint.baseUrl,
            trustLevel: _endpoint.trustLevel,
            pinnedCertSha256: _pin,
            customHeaders: _endpoint.customHeaders,
          ))
        ]),
  };
  for (final entry in changes.entries) {
    test('immediate stop on ${entry.key}', () async {
      expect((await controller().setEnabled(true)).ok, isTrue);
      connection.publish(entry.value(session()));
      expect(bridge.stops, 1);
      expect(state().running || state().enabled, isFalse);
      expect(bridge.starts, hasLength(1));
    });
  }

  test('privacy restart stops before starting again and fails safe', () async {
    await controller().setEnabled(true);
    await controller().setLockScreenPrivate(false);
    expect(bridge.stops, 1);
    expect(bridge.starts.map((c) => c.lockScreenPrivate), [true, false]);
    expect(state().running, isTrue);
    bridge.accept = false;
    await controller().setLockScreenPrivate(true);
    expect(state().running || state().enabled, isFalse);
    expect(state().lockScreenPrivate, isTrue);
    expect(state().error, isNotNull);
  });

  test('late permission grant cannot start after logout', () async {
    bridge.permission = Completer<bool>();
    final pending = controller().setEnabled(true);
    expect(state().busy, isTrue);
    connection.publish(const U30ConnectionState());
    expect(bridge.stops, 1);
    bridge.permission!.complete(true);
    expect((await pending).ok, isFalse);
    expect(bridge.starts, isEmpty);
    expect(state().enabled || state().busy, isFalse);
  });

  test('late native start is stopped again after device switch', () async {
    bridge.starting = Completer<bool>();
    final pending = controller().setEnabled(true);
    await Future<void>.delayed(Duration.zero);
    expect(bridge.starts, hasLength(1));
    connection.publish(session().copyWith(activeDeviceId: 'second'));
    expect(bridge.stops, 1);
    bridge.starting!.complete(true);
    expect((await pending).ok, isFalse);
    expect(bridge.stops, 2);
    expect(state().running || state().busy, isFalse);
  });

  test('sync reflects a native shutdown and its safe error', () async {
    await controller().setEnabled(true);
    bridge.status = const CallMonitorStatus(
      supported: true,
      permissionDenied: true,
      lockScreenPrivate: false,
      lastError: '通知权限已撤销',
    );
    await controller().syncStatus();
    expect(state().running || state().enabled, isFalse);
    expect(state().supported && state().permissionDenied, isTrue);
    expect(state().lockScreenPrivate, isTrue);
    expect(state().error, '通知权限已撤销');

    bridge.status = const CallMonitorStatus(
      supported: true,
      running: true,
      lockScreenPrivate: false,
    );
    await controller().syncStatus();
    expect(state().running && state().enabled, isTrue);
    expect(state().lockScreenPrivate, isFalse);
  });

  test('late status cannot restore running state after a stop', () async {
    await controller().setEnabled(true);
    bridge.reading = Completer<CallMonitorStatus>();
    final pending = controller().syncStatus();
    await controller().stopImmediately();
    bridge.reading!
        .complete(const CallMonitorStatus(supported: true, running: true));
    await pending;
    expect(state().enabled || state().running, isFalse);
  });

  test('MethodChannel serializes configuration and decodes status', () async {
    const channel = MethodChannel('io.u30air/call_monitor');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getStatus') {
        return {
          'supported': true,
          'running': false,
          'permissionDenied': true,
          'lockScreenPrivate': false,
          'lastError': '未授权',
        };
      }
      return call.method == 'stop' ? null : true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final native = _AndroidBridge();
    expect(await native.ensureNotificationPermission(), isTrue);
    final config = CallMonitorConfig(
      baseUrl: _endpoint.baseUrl,
      bearerToken: session().bearerToken!,
      trustLevel: 'pinnedHttps',
      pinnedCertSha256: _pin,
      expectedDeviceId: 'board',
      deviceName: '测试设备',
      customHeaders: const {'X-Mode': 'local'},
      lockScreenPrivate: false,
    );
    expect(await native.start(config), isTrue);
    final args = Map<String, dynamic>.from(calls.last.arguments as Map);
    expect(args.remove('bearerToken') == config.bearerToken, isTrue);
    expect(args, {
      'baseUrl': config.baseUrl,
      'trustLevel': 'pinnedHttps',
      'pinnedCertSha256': _pin,
      'expectedDeviceId': 'board',
      'deviceName': '测试设备',
      'customHeaders': {'X-Mode': 'local'},
      'lockScreenPrivate': false,
    });
    final status = await native.getStatus();
    expect(status.supported && status.permissionDenied, isTrue);
    expect(status.running || status.lockScreenPrivate, isFalse);
    expect(status.lastError, '未授权');
    await native.stop();
    expect(calls.map((c) => c.method), [
      'ensureNotificationPermission',
      'start',
      'getStatus',
      'stop',
    ]);
    expect(
        calls
            .where((c) => c.method != 'start')
            .every((c) => c.arguments == null),
        isTrue);
  });
}
