import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/sms_models.dart';
import 'package:u30air_app/core/models/vowifi_models.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/comm_page.dart';
import 'package:u30air_app/features/comm/phase4d_backend/recording_player_controller.dart';
import 'package:u30air_app/features/comm/phase4d_backend/vowifi_diagnostics_controller.dart';
import 'package:u30air_app/features/comm/phase4d_backend/vowifi_keepalive_controller.dart';
import 'package:u30air_app/features/comm/phase4d_models.dart';
import 'package:u30air_app/features/comm/phase4d_ui/comm_recording_bar.dart';
import 'package:u30air_app/features/comm/phase4d_ui/vowifi_diagnostics_sheet.dart';
import 'package:u30air_app/features/comm/phase4d_ui/vowifi_keepalive_editor_page.dart';
import 'package:u30air_app/features/comm/phase4d_ui/vowifi_keepalive_sheet.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';
import 'package:u30air_app/features/comm/vowifi_controller.dart';
import 'package:u30air_app/features/comm/vowifi_panel.dart';

class _FakeConn extends ConnectionController {
  @override
  U30ConnectionState build() {
    const ep = ServerEndpoint(
      id: 'ep1',
      label: 'LAN',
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
      sessionEpoch: 7,
      sessionVerification: SessionVerificationStatus.verified,
    );
  }
}

class _FakeVoWifi extends VoWifiController {
  _FakeVoWifi(this._initial);
  final VoWifiState _initial;
  @override
  VoWifiState build() => _initial;
}

class _FakeAudio extends VoWifiAudioController {
  _FakeAudio(this._initial);
  final VoWifiAudioState _initial;
  final List<AudioRoute> requestedRoutes = [];

  @override
  VoWifiAudioState build() => _initial;

  @override
  Future<AudioRoute> setRoute(AudioRoute route) async {
    requestedRoutes.add(route);
    return route == AudioRoute.systemDefault ? AudioRoute.earpiece : route;
  }
}

class _FakeDiag extends VoWifiDiagnosticsController {
  _FakeDiag(this._initial);
  final VoWifiDiagnosticsState _initial;
  int simCheckCalls = 0;
  int probeCalls = 0;
  int entitlementCalls = 0;

  @override
  VoWifiDiagnosticsState build() => _initial;

  @override
  Future<void> loadProbeStatus({bool silent = false}) async {}

  @override
  Future<({bool ok, String message})> runSimCheck({int? slot}) async {
    simCheckCalls++;
    return (ok: true, message: 'SIM $slot 核查完成');
  }

  @override
  Future<({bool ok, String message})> startProbe({
    String? host,
    String? preset,
    List<String>? modes,
    List<int>? ports,
    String? ipFamily,
    int? dhGroup,
    double? timeoutSec,
  }) async {
    probeCalls++;
    return (ok: true, message: '探活已发起');
  }

  @override
  Future<({bool ok, String message})> runEntitlement({
    required String lineId,
  }) async {
    entitlementCalls++;
    return (ok: true, message: '资格查询完成');
  }
}

class _FakeKeepalive extends VoWifiKeepaliveController {
  _FakeKeepalive(this._initial);
  final KeepaliveListState _initial;
  String? touchedKey;
  String? savedKey;
  int? savedCycle;

  @override
  KeepaliveListState build() => _initial;

  @override
  Future<void> refresh({bool silent = false}) async {}

  @override
  Future<({bool ok, String message})> touchRule({
    required String key,
    String? lastActivity,
    String? note,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    touchedKey = key;
    return (ok: true, message: '已打卡');
  }

  @override
  Future<({bool ok, String message})> saveRule({
    required String key,
    required String label,
    required int cycleDays,
    required String lastActivity,
    required bool enabled,
    required String note,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    savedKey = key;
    savedCycle = cycleDays;
    return (ok: true, message: '已保存');
  }
}

class _FakeRec extends RecordingPlayerController {
  _FakeRec(this._initial);
  final RecordingPlayerState _initial;
  String? playedAudioId;
  String? retranscribedMsgId;

  @override
  RecordingPlayerState build() => _initial;

  @override
  Future<({bool ok, String message})> togglePlay({
    required String messageId,
    required String audioId,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    playedAudioId = audioId;
    return (ok: true, message: '播放中');
  }

  @override
  Future<({bool ok, String message})> retranscribe({
    required String messageId,
    required String audioId,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    retranscribedMsgId = messageId;
    return (ok: true, message: '已提交识别');
  }
}

VoWifiStatusBundle _bundle({VoWifiCallSnapshot? activeCall}) {
  final line = VoWifiLineStatus(
    lineId: '0123456789abcdef01234567',
    slot: 2,
    state: 'registered',
    stateLabel: '已注册',
    carrier: 'TestCarrier',
    iccidMasked: '8944****1234',
    msisdn: '+447000000001',
    registered: true,
    voiceOtpArmed: false,
    voiceOtpRemainingSec: 0,
    voiceCallActive: false,
    multiBlocked: false,
    capabilities: const ['browser_audio'],
    lastError: '',
    epdgHost: 'epdg.example.test',
    epdgIp: '198.51.100.1',
    innerIp4: '192.0.2.10',
    innerIp6: '',
    routeMode: 'direct',
    activeCall: activeCall,
  );
  return VoWifiStatusBundle(
    serviceEnabled: true,
    serviceActiveExplicit: true,
    engineAvailable: true,
    sim2StandbyActive: true,
    sim2StandbyRadio: 'online',
    multiBlocked: false,
    statusState: 'registered',
    statusLabel: '已注册',
    lastError: '',
    messageCount: 1,
    lines: [line],
    multiCandidates: const [],
    config: const VoWifiConfigSummary(
      multiEnabled: false,
      multiProfiles: [],
      busyCallMode: 'reject',
      slot: 2,
      preset: 'auto',
      routeMode: 'direct',
      callMode: 'manual',
      rejectCalls: false,
      voiceMaxDuration: 35,
      voiceSilenceHangup: 5,
      voiceAutoDisarm: true,
    ),
  );
}

SmsMessageItem _smsMsg({required String id, required String audioId}) {
  return SmsMessageItem(
    id: id,
    readKey: id,
    slot: 2,
    lineId: '0123456789abcdef01234567',
    iccidMasked: '8944****1234',
    iccidSuffix: '1234',
    channel: 'vowifi',
    peer: '+447000000099',
    text: '语音留言',
    kind: 'voice',
    direction: 'inbound',
    time: '2026-12-22 10:00',
    deliveryStatus: '',
    error: '',
    unread: false,
    cardLabel: 'SIM 2',
    cardPhone: '',
    otpCode: '',
    audioId: audioId,
    durationSec: 12,
  );
}

void main() {
  testWidgets('VoWifiPanel opens Diagnostics sheet and displays ambiguous probe warning', (tester) async {
    final diag = _FakeDiag(
      const VoWifiDiagnosticsState(
        simCheck: VoWifiSimCheckResult(
          slot: 2,
          activeDataSlot: 1,
          usimAid: 'A000',
          isimAid: '',
          iccidMasked: '8944****1234',
          imsiMasked: '23415••••••1234',
          mcc: '234',
          mnc: '15',
          epdgFqdn: 'epdg.example.test',
          imsDomain: 'ims.example.test',
          blankSeed: false,
          readyForVoWifi: true,
          reason: '已读取副卡资料',
          networkIdentity: '',
        ),
        probeCorrelationAmbiguous: true,
        probeAmbiguousMessage: '归属无法唯一确认，仅供参考',
        probeSnapshot: VoWifiProbeSnapshot(
          startedAt: '2026-12-22T00:00:00Z',
          result: VoWifiProbeResult(
            host: 'epdg.example.test',
            summary: '已收到 ePDG 回复',
            anyReplied: true,
            bestRoute: null,
            results: [
              VoWifiProbeRouteItem(
                ok: true,
                routeMode: 'direct',
                port: 500,
                resolvedIp: '198.51.100.2',
                status: 'ok',
                rttMs: 42.5,
                detail: '',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          vowifiProvider.overrideWith(() => _FakeVoWifi(VoWifiState(bundle: _bundle()))),
          vowifiDiagnosticsProvider.overrideWith(() => diag),
          vowifiKeepaliveProvider.overrideWith(() => _FakeKeepalive(const KeepaliveListState())),
        ],
        child: MaterialApp(
          home: Scaffold(body: VoWifiControlPanel(onOpenConfig: () {})),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('链路诊断'), findsOneWidget);
    expect(find.text('保号规则'), findsOneWidget);
    await tester.tap(find.text('链路诊断'));
    await tester.pumpAndSettle();

    expect(find.byType(VoWifiDiagnosticsSheet), findsOneWidget);
    expect(find.textContaining('归属无法唯一确认'), findsOneWidget);
    expect(find.textContaining('direct · UDP 500 · 198.51.100.2 · ok · 42.5ms'), findsOneWidget);

    await tester.tap(find.text('执行核查'));
    await tester.pumpAndSettle();
    expect(diag.simCheckCalls, 1);
  });

  testWidgets('Keepalive sheet triggers quick touch and opens full-screen editor', (tester) async {
    const item = KeepaliveRuleItem(
      key: '8944****1234',
      iccidMasked: '8944****1234',
      iccidSuffix: '1234',
      label: 'Test Card',
      cycleDays: 180,
      daysLeft: 12,
      lastActivity: '2026-07-01',
      dueDate: '2026-12-28',
      enabled: true,
      status: 'soon',
      note: 'keep note',
      phone: '+447000000001',
    );
    final keep = _FakeKeepalive(const KeepaliveListState(items: [item]));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          vowifiProvider.overrideWith(() => _FakeVoWifi(VoWifiState(bundle: _bundle()))),
          vowifiKeepaliveProvider.overrideWith(() => keep),
        ],
        child: const MaterialApp(
          home: Scaffold(body: VoWifiKeepaliveSheet()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Test Card'), findsOneWidget);
    await tester.tap(find.text('今日打卡'));
    await tester.pumpAndSettle();
    expect(keep.touchedKey, '8944****1234');

    await tester.tap(find.text('新增规则'));
    await tester.pumpAndSettle();
    expect(find.text('新增保号规则'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('保存保号规则'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('保存保号规则'), findsOneWidget);
  });

  testWidgets('CommRecordingBar hides retranscribe for busy-voice and respects call mutex', (tester) async {
    final rec = _FakeRec(const RecordingPlayerState(blockedByCall: false));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          recordingPlayerProvider.overrideWith(() => rec),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                CommRecordingBar(
                  message: _smsMsg(id: 'm1', audioId: 'otp_1234.wav'),
                  expectedDeviceId: 'dev1',
                  expectedEpoch: 7,
                ),
                CommRecordingBar(
                  message: _smsMsg(id: 'm2', audioId: 'busy-voice-9999.wav'),
                  expectedDeviceId: 'dev1',
                  expectedEpoch: 7,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('重新识别'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_circle_fill_rounded).first);
    await tester.pumpAndSettle();
    expect(rec.playedAudioId, 'otp_1234.wav');
    await tester.tap(find.text('重新识别'));
    await tester.pumpAndSettle();
    expect(rec.retranscribedMsgId, 'm1');
  });

  testWidgets('CommRecordingBar disables play button while call is active', (tester) async {
    final rec = _FakeRec(const RecordingPlayerState(blockedByCall: true));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [recordingPlayerProvider.overrideWith(() => rec)],
        child: MaterialApp(
          home: Scaffold(
            body: CommRecordingBar(
              message: _smsMsg(id: 'm3', audioId: 'otp_5555.wav'),
              expectedDeviceId: 'dev1',
              expectedEpoch: 7,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('通话中，暂禁播放'), findsOneWidget);
    final btn = tester.widget<IconButton>(find.byType(IconButton).first);
    expect(btn.onPressed, isNull);
  });

  testWidgets('Call card renders 4 explicit audio routes and fail-closed unknown warning', (tester) async {
    final audio = _FakeAudio(
      const VoWifiAudioState(
        phase: VoWifiAudioPhase.connected,
        callId: '0123456789abcdef0123456789abcdef',
        route: AudioRoute.unknown,
        statusText: '路由待确认',
      ),
    );
    final call = const VoWifiCallSnapshot(
      lineId: '0123456789abcdef01234567',
      callId: '0123456789abcdef0123456789abcdef',
      from: '+447000000099',
      to: '+447000000001',
      direction: 'incoming',
      state: 'active',
      startedAt: '2026-12-22T00:00:00Z',
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          vowifiProvider.overrideWith(() => _FakeVoWifi(VoWifiState(bundle: _bundle(activeCall: call)))),
          vowifiAudioProvider.overrideWith(() => audio),
          commSubTabProvider.overrideWith((_) => 1),
        ],
        child: MaterialApp(
          home: CommPage(onOpenConfig: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('听筒'), findsOneWidget);
    expect(find.text('免提'), findsOneWidget);
    expect(find.text('蓝牙'), findsOneWidget);
    expect(find.text('跟随系统'), findsOneWidget);
    expect(find.textContaining('fail-closed'), findsOneWidget);

    await tester.tap(find.text('跟随系统'));
    await tester.pumpAndSettle();
    expect(audio.requestedRoutes, [AudioRoute.systemDefault]);
  });

  testWidgets('KeepaliveEditorPage hides old form when session changes', (tester) async {
    const item = KeepaliveRuleItem(
      key: '8944****1234',
      iccidMasked: '8944****1234',
      iccidSuffix: '1234',
      label: 'Secret Card',
      cycleDays: 180,
      daysLeft: 12,
      lastActivity: '2026-07-01',
      dueDate: '2026-12-28',
      enabled: true,
      status: 'soon',
      note: 'secret note',
      phone: '',
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          vowifiProvider.overrideWith(() => _FakeVoWifi(VoWifiState(bundle: _bundle()))),
          vowifiKeepaliveProvider.overrideWith(() => _FakeKeepalive(const KeepaliveListState())),
        ],
        child: const MaterialApp(
          home: VoWifiKeepaliveEditorPage(
            expectedDeviceId: 'other-dev',
            expectedEpoch: 99,
            initialRule: item,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('设备会话已切换'), findsOneWidget);
    expect(find.text('Secret Card'), findsNothing);
    expect(find.text('secret note'), findsNothing);
  });

  testWidgets('CommRecordingBar shows paused disconnect warning', (tester) async {
    final rec = _FakeRec(
      const RecordingPlayerState(
        phase: RecordingPlaybackPhase.paused,
        messageId: 'm4',
        audioId: 'otp_4444.wav',
        durationMs: 10000,
        positionMs: 2000,
        error: '音频设备已断开，播放已暂停',
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [recordingPlayerProvider.overrideWith(() => rec)],
        child: MaterialApp(
          home: Scaffold(
            body: CommRecordingBar(
              message: _smsMsg(id: 'm4', audioId: 'otp_4444.wav'),
              expectedDeviceId: 'dev1',
              expectedEpoch: 7,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('音频设备已断开，播放已暂停'), findsOneWidget);
  });
}
