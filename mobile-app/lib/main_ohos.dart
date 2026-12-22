import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/u30air_app.dart';
import 'core/platform/native_bridges.dart';
import 'core/platform/ohos_qr_scanner_bridge.dart';
import 'core/platform/ohos_secure_vault_adapter.dart';
import 'core/platform/platform_adapters.dart';
import 'core/state/connection_controller.dart';

/// Dedicated HarmonyOS NEXT 7.0 (`ohos/`) entrypoint.
///
/// Build with:
///   flutter build hap --release -t lib/main_ohos.dart
///
/// Does not import `mobile_scanner_bridge.dart`, ensuring true compile-time
/// isolation from the `mobile_scanner` plugin on HarmonyOS NEXT.
void main() {
  runApp(
    ProviderScope(
      overrides: [
        secureVaultProvider.overrideWithValue(
          OhosMethodChannelSecureVaultAdapter(),
        ),
        qrScannerBridgeProvider.overrideWithValue(
          const OhosQrScannerBridge(),
        ),
        voiceAudioEngineProvider.overrideWithValue(
          MethodChannelVoiceAudioEngine(),
        ),
        externalBrowserBridgeProvider.overrideWithValue(
          MethodChannelExternalBrowserBridge(),
        ),
        recordingPlayerBridgeProvider.overrideWithValue(
          MethodChannelRecordingPlayerBridge(),
        ),
        deepLinkBridgeProvider.overrideWithValue(
          MethodChannelDeepLinkBridge(),
        ),
      ],
      child: const U30AirApp(),
    ),
  );
}
