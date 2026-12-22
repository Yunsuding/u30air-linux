import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/app/shell_page.dart';
import 'package:u30air_app/app/u30air_app.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';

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
}
