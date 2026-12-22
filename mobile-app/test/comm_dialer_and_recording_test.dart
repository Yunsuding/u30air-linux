import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/vowifi_models.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/comm_page.dart';
import 'package:u30air_app/features/comm/local_call_recorder.dart';
import 'package:u30air_app/features/comm/phase4d_backend/recording_player_controller.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';
import 'package:u30air_app/features/comm/vowifi_controller.dart';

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
    return U30ConnectionState(
      initialized: true,
      devices: const [dev],
      activeDeviceId: 'dev1',
      authStatus: AuthStatus.authenticated,
      bearerToken: Object().hashCode.toRadixString(16),
      sessionEpoch: 1,
      sessionVerification: SessionVerificationStatus.verified,
    );
  }
}

class _FakeVoWifi extends VoWifiController {
  _FakeVoWifi(this._initial);
  final VoWifiState _initial;
  final List<(String callId, String lineId, String digits)> voDtmf = [];
  final List<(int slot, int? callId, String digits)> cellDtmf = [];

  @override
  VoWifiState build() => _initial;

  @override
  Future<bool> refreshStatus() async => true;

  @override
  bool isCallAudioReady(String callId, {String lineId = ''}) => true;

  @override
  Future<({bool ok, String message})> sendVoWifiDtmf({
    required String callId,
    required String lineId,
    required String digits,
  }) async {
    voDtmf.add((callId, lineId, digits));
    return (ok: true, message: 'ok');
  }

  @override
  Future<({bool ok, String message})> sendCellularDtmf({
    required int slot,
    required String digits,
    int? expectedCallId,
  }) async {
    cellDtmf.add((slot, expectedCallId, digits));
    return (ok: true, message: 'ok');
  }
}

class _FakeAudio extends VoWifiAudioController {
  _FakeAudio(this._initial);
  final VoWifiAudioState _initial;
  final List<AudioRoute> routes = [];

  @override
  VoWifiAudioState build() => _initial;

  void emit(VoWifiAudioState next) => state = next;

  @override
  Future<void> toggleMute() async {
    state = state.copyWith(muted: !state.muted);
  }

  @override
  Future<AudioRoute> setRoute(AudioRoute route) async {
    routes.add(route);
    state = state.copyWith(route: route, clearError: true);
    return route;
  }
}

class _FakePlayerBridge implements RecordingPlayerBridge {
  @override
  bool get isSupported => true;
  final List<String> playedPaths = [];
  int stopCalls = 0;

  @override
  Future<RecordingCapabilities> getCapabilities() async =>
      const RecordingCapabilities(wav: true);

  @override
  Future<int> play(String filePath) async {
    playedPaths.add(filePath);
    return 1500;
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  Future<void> seek(int positionMs) async {}

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  void setEventListener(void Function(RecordingPlaybackEvent event)? listener) {}
}

VoWifiStatusBundle _sixLineBundle({
  Map<String, dynamic>? activeCallJson,
  bool voiceCallActive = false,
}) {
  return VoWifiStatusBundle.fromJson({
    'service_active': true,
    'service_enabled': true,
    'env': {
      'ims_go': {'available': true},
    },
    'status': {
      'state': 'online',
      'state_label': 'online',
      'lines': [
        {
          'line_id': '0123456789abcdef01234567',
          'slot': 2,
          'label': 'UK Line 1',
          'msisdn': '+447000000001',
          'state': 'registered',
          'registered': true,
          'voice_call_active': voiceCallActive,
          if (activeCallJson != null) 'active_call': activeCallJson,
        },
        {
          'line_id': '1123456789abcdef01234567',
          'slot': 2,
          'label': 'UK Line 2',
          'msisdn': '+447000000002',
          'state': 'registered',
          'registered': true,
        },
        {
          'line_id': '2123456789abcdef01234567',
          'slot': 2,
          'label': 'US Backup',
          'state': 'idle',
          'registered': false,
        },
        {
          'line_id': '3123456789abcdef01234567',
          'slot': 2,
          'label': 'DE Standby',
          'msisdn': '+491700000004',
          'state': 'registered',
          'registered': true,
        },
      ],
    },
  });
}

Widget _shellApp(Widget comm) => MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('U30Air')),
        body: comm,
        bottomNavigationBar: NavigationBar(
          selectedIndex: 2,
          onDestinationSelected: (_) {},
          destinations: const [
            NavigationDestination(icon: Icon(Icons.dashboard), label: '概览'),
            NavigationDestination(icon: Icon(Icons.shield), label: 'VPN'),
            NavigationDestination(icon: Icon(Icons.forum), label: '通信'),
            NavigationDestination(icon: Icon(Icons.sim_card), label: 'eSIM'),
            NavigationDestination(icon: Icon(Icons.tune), label: '更多'),
          ],
        ),
      ),
    );

void main() {
  for (final size in const [Size(360, 740), Size(390, 844)]) {
    testWidgets(
      'Idle dialer fits 100% on first screen at ${size.width.toInt()}x${size.height.toInt()} with 6 lines',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tempDir = Directory.systemTemp.createTempSync('u30_dial_geom_');
        addTearDown(() => tempDir.deleteSync(recursive: true));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              connectionProvider.overrideWith(_FakeConn.new),
              vowifiProvider.overrideWith(
                () => _FakeVoWifi(VoWifiState(bundle: _sixLineBundle())),
              ),
              localCallRecordingsDirProvider.overrideWithValue(tempDir),
              commSubTabProvider.overrideWith((_) => 1),
            ],
            child: _shellApp(CommPage(onOpenConfig: () {})),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final capsule = tester.getRect(find.byKey(const ValueKey('u30_line_capsule')));
        final callBtn = tester.getRect(find.byType(FloatingActionButton));
        final hashKey = tester.getRect(find.byKey(const ValueKey('u30_dial_key_#')));
        final oneKey = tester.getRect(find.byKey(const ValueKey('u30_dial_key_1')));

        expect(capsule.top, greaterThanOrEqualTo(0));
        expect(oneKey.top, greaterThan(capsule.bottom));
        expect(hashKey.bottom, lessThan(callBtn.top));
        expect(callBtn.bottom, lessThanOrEqualTo(size.height));
        expect(find.text('+ 国际'), findsOneWidget);
        expect(find.text('共 6 路'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('u30_line_capsule')));
        await tester.pumpAndSettle();
        expect(find.text('选择呼出线路'), findsOneWidget);
        expect(find.text('VoWiFi 线路（互联网通话）'), findsOneWidget);
        await tester.tap(find.text('SIM 1 蜂窝'));
        await tester.pumpAndSettle();
        expect(find.text('SIM 1 蜂窝'), findsOneWidget);
      },
    );
  }

  testWidgets('Idle dialer with 1 alert banner still fits on 360x740 first screen', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final tempDir = Directory.systemTemp.createTempSync('u30_dial_banner_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final pending = PendingDialTarget(
      lineId: '0123456789abcdef01234567',
      to: '+447000000099',
      startedAt: DateTime.now().toUtc(),
      timedOut: false,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          vowifiProvider.overrideWith(
            () => _FakeVoWifi(
              VoWifiState(bundle: _sixLineBundle(), pendingDial: pending),
            ),
          ),
          localCallRecordingsDirProvider.overrideWithValue(tempDir),
          commSubTabProvider.overrideWith((_) => 1),
        ],
        child: _shellApp(CommPage(onOpenConfig: () {})),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final callBtn = tester.getRect(find.byType(FloatingActionButton));
    expect(callBtn.bottom, lessThanOrEqualTo(740));
    expect(find.byKey(const ValueKey('u30_dial_key_0')), findsOneWidget);
  });

  testWidgets('In-call stage places Record beside Mute and isolates DTMF on dual calls', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final tempDir = Directory.systemTemp.createTempSync('u30_incall_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    const lineId = '0123456789abcdef01234567';
    const callId = '0123456789abcdef0123456789abcdef';
    final cellSnap = CellularCallsSnapshot(
      slot: 1,
      calls: const [
        CellularCallItem(
          id: 7,
          direction: 'mo',
          mode: 'voice',
          stateCode: 0,
          stateText: '通话中',
          number: '10086',
        ),
      ],
    );
    final voCtrl = _FakeVoWifi(
      VoWifiState(
        bundle: _sixLineBundle(
          activeCallJson: {
            'line_id': lineId,
            'call_id': callId,
            'from': '+447000000099',
            'to': '+447000000001',
            'direction': 'incoming',
            'state': 'active',
            'started_at': '2026-12-22T00:00:00Z',
          },
        ),
        cellularCallsBySlot: {1: cellSnap},
      ),
    );
    final audioCtrl = _FakeAudio(
      const VoWifiAudioState(
        phase: VoWifiAudioPhase.connected,
        callId: callId,
        rate: 8000,
        route: AudioRoute.unknown,
        statusText: '路由待确认',
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          vowifiProvider.overrideWith(() => voCtrl),
          vowifiAudioProvider.overrideWith(() => audioCtrl),
          localCallRecordingsDirProvider.overrideWithValue(tempDir),
          commSubTabProvider.overrideWith((_) => 1),
        ],
        child: _shellApp(CommPage(onOpenConfig: () {})),
      ),
    );
    await tester.pumpAndSettle();

    final recBtn = find.byKey(const ValueKey('u30_call_record_btn'));
    expect(recBtn, findsOneWidget);
    expect(find.text('静音'), findsOneWidget);
    expect(find.text('听筒'), findsOneWidget);
    expect(find.text('免提'), findsOneWidget);
    expect(find.text('蓝牙'), findsOneWidget);
    expect(find.text('跟随系统'), findsOneWidget);
    expect(find.textContaining('fail-closed'), findsOneWidget);

    await tester.tap(recBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.textContaining('● REC'), findsOneWidget);

    ScaffoldMessenger.of(tester.element(recBtn)).clearSnackBars();
    await tester.pumpAndSettle();
    final dtmfBtn = find.text('拨号键盘').first;
    await tester.ensureVisible(dtmfBtn);
    await tester.pumpAndSettle();
    await tester.tap(dtmfBtn);
    await tester.pumpAndSettle();
    expect(find.textContaining('DTMF 目标：'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('u30_dial_key_5')));
    await tester.pumpAndSettle();
    expect(voCtrl.voDtmf, [(callId, lineId, '5')]);
    expect(voCtrl.cellDtmf, isEmpty);
  });

  test('mixPcm16Le saturates, WAV header matches, auto-finalizes, and playback keeps file', () async {
    final up = Uint8List(4);
    final dn = Uint8List(4);
    ByteData.sublistView(up).setInt16(0, 30000, Endian.little);
    ByteData.sublistView(dn).setInt16(0, 10000, Endian.little);
    ByteData.sublistView(up).setInt16(2, -30000, Endian.little);
    ByteData.sublistView(dn).setInt16(2, -10000, Endian.little);
    final mixed = mixPcm16Le(up, dn);
    expect(ByteData.sublistView(mixed).getInt16(0, Endian.little), 32767);
    expect(ByteData.sublistView(mixed).getInt16(2, Endian.little), -32768);

    final hdr = buildWavHeader(sampleRate: 8000, dataBytes: 160);
    expect(String.fromCharCodes(hdr.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(hdr.sublist(8, 12)), 'WAVE');
    expect(ByteData.sublistView(hdr).getUint32(4, Endian.little), 196);
    expect(ByteData.sublistView(hdr).getUint32(40, Endian.little), 160);

    final tempDir = Directory.systemTemp.createTempSync('u30_rec_unit_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final conn = _FakeConn();
    final audio = _FakeAudio(
      const VoWifiAudioState(
        phase: VoWifiAudioPhase.connected,
        callId: 'c1',
        rate: 8000,
      ),
    );
    final bridge = _FakePlayerBridge();
    final container = ProviderContainer(
      overrides: [
        connectionProvider.overrideWith(() => conn),
        vowifiProvider.overrideWith(() => _FakeVoWifi(const VoWifiState())),
        vowifiAudioProvider.overrideWith(() => audio),
        recordingPlayerBridgeProvider.overrideWithValue(bridge),
        localCallRecordingsDirProvider.overrideWithValue(tempDir),
      ],
    );
    addTearDown(container.dispose);

    final recCtrl = container.read(localCallRecorderProvider.notifier);
    final start = await recCtrl.startRecording(
      callId: 'c1',
      peer: '+447000000099',
      lineLabel: 'UK Line 1',
      sampleRate: 8000,
      deviceId: 'dev1',
      epoch: 1,
    );
    expect(start.ok, isTrue);
    recCtrl.appendFrame(callId: 'c1', sampleRate: 8000, uplinkPcm: up, downlinkPcm: dn);
    audio.emit(const VoWifiAudioState());
    for (var i = 0;
        i < 25 && container.read(localCallRecorderProvider).items.isEmpty;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final items = container.read(localCallRecorderProvider).items;
    expect(items, hasLength(1));
    final wav = File(items.single.filePath);
    expect(await wav.exists(), isTrue);
    expect(await wav.length(), 48);

    final playerCtrl = container.read(recordingPlayerProvider.notifier);
    final play = await playerCtrl.togglePlayLocalFile(
      recordingId: items.single.id,
      filePath: items.single.filePath,
    );
    expect(play.ok, isTrue);
    await playerCtrl.stopAndCleanup();
    expect(await wav.exists(), isTrue);

    await recCtrl.deleteRecording(items.single.id);
    expect(await wav.exists(), isFalse);
    expect(container.read(localCallRecorderProvider).items, isEmpty);
  });
}
