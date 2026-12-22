import 'package:flutter/services.dart';

import 'platform_adapters.dart';

/// HarmonyOS NEXT 7.0 (`ohos/`) QR scanner adapter backed by `@kit.ScanKit`.
///
/// Wired exclusively by the dedicated `lib/main_ohos.dart` entrypoint so
/// Android/iOS (`lib/main.dart`) remain unchanged and `mobile_scanner` is never
/// imported into the HarmonyOS NEXT entrypoint graph.
class OhosQrScannerBridge implements QrScannerBridge {
  const OhosQrScannerBridge({MethodChannel? channel})
      : _channel = channel ?? defaultChannel;

  static const MethodChannel defaultChannel =
      MethodChannel('io.u30air/qr_scanner');

  final MethodChannel _channel;

  @override
  bool get isSupported => true;

  /// Returns trimmed LPA payload, or `null` on cancel / unavailable plugin / error.
  /// Never logs raw QR content to avoid exposing activation codes.
  @override
  Future<String?> scanLpaCode() async {
    try {
      final raw = await _channel.invokeMethod<String>('scanLpaCode');
      final trimmed = raw?.trim() ?? '';
      return trimmed.isEmpty ? null : trimmed;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
