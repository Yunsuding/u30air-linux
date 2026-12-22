import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/navigator_key.dart';
import 'app/u30air_app.dart';
import 'core/platform/mobile_scanner_bridge.dart';
import 'core/platform/native_bridges.dart';
import 'core/platform/platform_adapters.dart';

void main() {
  runApp(
    ProviderScope(
      overrides: [
        qrScannerBridgeProvider.overrideWithValue(
          MobileScannerQrBridge(navigatorKey: appNavigatorKey),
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
        callMonitorBridgeProvider.overrideWithValue(
          const MethodChannelCallMonitorBridge(),
        ),
        appUpdateBridgeProvider.overrideWithValue(
          const MethodChannelAppUpdateBridge(),
        ),
        fileShareBridgeProvider.overrideWithValue(
          const MethodChannelFileShareBridge(),
        ),
        deepLinkBridgeProvider.overrideWithValue(
          MethodChannelDeepLinkBridge(),
        ),
      ],
      child: const U30AirApp(),
    ),
  );
}
