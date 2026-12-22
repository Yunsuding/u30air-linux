import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/config/app_build_info.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/more/more_page.dart';
import 'package:u30air_app/features/push/call_monitor_controller.dart';
import 'package:u30air_app/features/push/local_call_alert_card.dart';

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

class _FakeMonitor extends CallMonitorController {
  _FakeMonitor(this._initial, {this.denyEnable = false});
  final CallMonitorState _initial;
  final bool denyEnable;
  bool? lastEnabled;
  bool? lastPrivate;
  int syncCalls = 0;

  @override
  CallMonitorState build() => _initial;

  @override
  Future<void> syncStatus() async {
    syncCalls++;
  }

  @override
  Future<({bool ok, String message})> setEnabled(bool enable) async {
    lastEnabled = enable;
    if (enable && denyEnable) {
      state = state.copyWith(
        enabled: false,
        running: false,
        permissionDenied: true,
        error: '未获得通知权限，请在系统设置中允许通知',
      );
      return (ok: false, message: '未获得通知权限，请在系统设置中允许通知');
    }
    state = state.copyWith(enabled: enable, running: enable);
    return (ok: true, message: enable ? '已开启' : '已关闭');
  }

  @override
  Future<void> setLockScreenPrivate(bool privateMode) async {
    lastPrivate = privateMode;
    state = state.copyWith(lockScreenPrivate: privateMode);
  }
}

void main() {
  testWidgets('MorePage About dialog renders U30Air current version and brand asset', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [connectionProvider.overrideWith(_FakeConn.new)],
        child: MaterialApp(
          home: Scaffold(
            body: MorePage(
              isDark: true,
              onToggleTheme: () {},
              onOpenConfig: () {},
              onOpenPowerCpu: () {},
              onOpenDeviceOps: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('关于 U30Air'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('关于 U30Air'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关于 U30Air'));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byType(AboutDialog),
        matching: find.text('U30Air'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(AboutDialog),
        matching: find.text(AppBuildInfo.displayVersion),
      ),
      findsOneWidget,
    );
    final img = tester.widget<Image>(find.byType(Image));
    expect(img.image, isA<AssetImage>());
    expect((img.image as AssetImage).assetName, 'assets/branding/u30air_icon_1024.png');
  });

  testWidgets('LocalCallAlertCard displays unsupported guidance on iOS/OHOS', (tester) async {
    final mon = _FakeMonitor(const CallMonitorState(supported: false));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          callMonitorProvider.overrideWith(() => mon),
        ],
        child: const MaterialApp(
          home: Scaffold(body: LocalCallAlertCard()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('仅限 Android'), findsOneWidget);
    expect(find.textContaining('APNs/PushKit'), findsOneWidget);
    expect(mon.syncCalls, 1);
  });

  testWidgets('LocalCallAlertCard supports default-OFF toggle, privacy switch, and permission warning', (tester) async {
    final mon = _FakeMonitor(
      const CallMonitorState(
        supported: true,
        enabled: false,
        running: false,
        permissionDenied: true,
        lockScreenPrivate: true,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          callMonitorProvider.overrideWith(() => mon),
        ],
        child: const MaterialApp(
          home: Scaffold(body: LocalCallAlertCard()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('缺通知权限'), findsOneWidget);
    expect(find.textContaining('POST_NOTIFICATIONS'), findsOneWidget);

    final switches = find.byType(Switch);
    expect(switches, findsNWidgets(2));
    await tester.tap(switches.first);
    await tester.pumpAndSettle();
    expect(mon.lastEnabled, isTrue);

    await tester.tap(switches.last);
    await tester.pumpAndSettle();
    expect(mon.lastPrivate, isFalse);
  });

  testWidgets('LocalCallAlertCard syncs on resume and keeps toggle OFF when permission denied', (tester) async {
    final mon = _FakeMonitor(
      const CallMonitorState(
        supported: true,
        enabled: false,
        running: false,
        permissionDenied: false,
        lockScreenPrivate: true,
      ),
      denyEnable: true,
    );
    final container = ProviderContainer(
      overrides: [
        connectionProvider.overrideWith(_FakeConn.new),
        callMonitorProvider.overrideWith(() => mon),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: LocalCallAlertCard()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(mon.syncCalls, 1);

    container.read(appLifecycleProvider.notifier).state = false;
    await tester.pump();
    expect(mon.syncCalls, 1);
    container.read(appLifecycleProvider.notifier).state = true;
    await tester.pump();
    expect(mon.syncCalls, 2);

    final firstSwitch = find.byType(Switch).first;
    await tester.tap(firstSwitch);
    await tester.pumpAndSettle();
    expect(mon.lastEnabled, isTrue);
    expect(tester.widget<Switch>(firstSwitch).value, isFalse);
    expect(find.text('缺通知权限'), findsOneWidget);
  });
}
