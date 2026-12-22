import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/platform/ohos_qr_scanner_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('io.u30air/qr_scanner_test');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('OhosQrScannerBridge reports supported and trims valid LPA payload',
      () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'scanLpaCode');
      return '  LPA:1\$smdp.example.com\$MATCHING-ID  ';
    });
    const bridge = OhosQrScannerBridge(channel: channel);
    expect(bridge.isSupported, isTrue);
    expect(
      await bridge.scanLpaCode(),
      'LPA:1\$smdp.example.com\$MATCHING-ID',
    );
  });

  test('OhosQrScannerBridge returns null on cancel or blank string', () async {
    const bridge = OhosQrScannerBridge(channel: channel);

    messenger.setMockMethodCallHandler(channel, (_) async => null);
    expect(await bridge.scanLpaCode(), isNull);

    messenger.setMockMethodCallHandler(channel, (_) async => '   \n\t  ');
    expect(await bridge.scanLpaCode(), isNull);
  });

  test(
      'OhosQrScannerBridge swallows MissingPluginException and PlatformException',
      () async {
    const bridge = OhosQrScannerBridge(channel: channel);

    messenger.setMockMethodCallHandler(channel, (_) async {
      throw MissingPluginException('missing');
    });
    expect(await bridge.scanLpaCode(), isNull);

    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'BUSY', message: 'scanner busy');
    });
    expect(await bridge.scanLpaCode(), isNull);
  });
}
