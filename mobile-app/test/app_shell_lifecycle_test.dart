import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/app/shell_page.dart';
import 'package:u30air_app/app/u30air_app.dart';
import 'package:u30air_app/core/models/vowifi_models.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/sms_controller.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';

class _IdleConnection extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(initialized: true);

  @override
  Future<void> initialize() async {}
}

class _FakeLinkBridge implements DeepLinkBridge {
  void Function(String link)? listener;

  @override
  bool get isSupported => true;

  @override
  Future<String?> getInitialLink() async => null;

  @override
  void setLinkListener(void Function(String link)? next) => listener = next;
}

Future<(_FakeLinkBridge, ProviderContainer)> _pumpShell(WidgetTester t) async {
  final bridge = _FakeLinkBridge();
  await t.pumpWidget(
    ProviderScope(
      overrides: [
        connectionProvider.overrideWith(_IdleConnection.new),
        deepLinkBridgeProvider.overrideWithValue(bridge),
      ],
      child: const U30AirApp(),
    ),
  );
  await t.pump(const Duration(milliseconds: 300));
  return (
    bridge,
    ProviderScope.containerOf(t.element(find.byType(AppShellPage))),
  );
}

class _ActiveVoiceAudio extends VoWifiAudioController {
  bool toggled = false;

  @override
  VoWifiAudioState build() => const VoWifiAudioState(
        phase: VoWifiAudioPhase.connected,
        callId: 'c1',
        streamId: 's1',
        rate: 8000,
        statusText: '语音已连接',
      );

  @override
  Future<void> toggleMute() async {
    toggled = true;
    state = state.copyWith(muted: !state.muted);
  }
}

void main() {
  testWidgets('focus loss keeps the foreground flag, backgrounding clears it', (t) async {
    final (_, container) = await _pumpShell(t);
    addTearDown(
      () => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
    );
    final seen = <bool>[];
    container.listen(appLifecycleProvider, (_, next) => seen.add(next));
    void send(AppLifecycleState s) => t.binding.handleAppLifecycleStateChanged(s);

    // Permission dialog / notification shade: listeners (voice session) see nothing.
    send(AppLifecycleState.inactive);
    send(AppLifecycleState.resumed);
    expect(seen, isEmpty);

    // Home button / screen lock, then return through inactive.
    send(AppLifecycleState.inactive);
    send(AppLifecycleState.hidden);
    expect(seen, [false]);
    send(AppLifecycleState.paused);
    send(AppLifecycleState.hidden);
    send(AppLifecycleState.inactive);
    expect(seen, [false]);
    send(AppLifecycleState.resumed);
    expect(seen, [false, true]);
  });

  testWidgets('warm deep link switches tab and dispose releases the listener', (t) async {
    final (bridge, container) = await _pumpShell(t);
    bridge.listener!('u30air://vpn');
    await t.pump(const Duration(milliseconds: 300));
    expect(container.read(activeTabIndexProvider), 1);
    expect(find.byType(AppShellPage, skipOffstage: false), findsOneWidget);

    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
    expect(bridge.listener, isNull);
  });

  testWidgets('floating active call bar shows outside dialer, toggles mute, jumps back on 360x740', (t) async {
    t.view.physicalSize = const Size(360, 740);
    t.view.devicePixelRatio = 1.0;
    addTearDown(() {
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
    });
    final bridge = _FakeLinkBridge();
    final audio = _ActiveVoiceAudio();
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_IdleConnection.new),
          deepLinkBridgeProvider.overrideWithValue(bridge),
          vowifiAudioProvider.overrideWith(() => audio),
        ],
        child: const U30AirApp(),
      ),
    );
    await t.pump(const Duration(milliseconds: 300));
    final bar = find.byKey(const Key('global-active-call-bar'));
    expect(bar, findsOneWidget);
    expect(find.textContaining('VoWiFi 通话中 · 语音已连'), findsOneWidget);

    await t.tap(find.byTooltip('静音'));
    await t.pump();
    expect(audio.toggled, isTrue);
    expect(find.textContaining('已静音'), findsOneWidget);

    await t.tap(find.text('回到通话'));
    await t.pump(const Duration(milliseconds: 350));
    final container = ProviderScope.containerOf(t.element(find.byType(AppShellPage)));
    expect(container.read(activeTabIndexProvider), 2);
    expect(container.read(commSubTabProvider), 1);
    expect(bar, findsNothing);
    expect(t.takeException(), isNull);
  });
}
