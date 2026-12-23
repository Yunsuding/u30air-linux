import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Plugin-free provider seam for QR scanning.
/// Android/iOS entrypoints override this in `main.dart` with `MobileScannerQrBridge`;
/// HarmonyOS NEXT 7.0 (`ohos/`) overrides it with a ScanKit MethodChannel adapter.
final Provider<QrScannerBridge> qrScannerBridgeProvider =
    Provider<QrScannerBridge>((ref) => const UnsupportedQrScannerBridge());

/// Plugin-free provider seam for low-latency bidirectional VoWiFi audio.
/// Android/iOS entrypoints override this in `main.dart` with `MethodChannelVoiceAudioEngine`;
/// HarmonyOS NEXT 7.0 (`ohos/`) overrides it with an OHAudio adapter.
final Provider<VoiceAudioEngine> voiceAudioEngineProvider =
    Provider<VoiceAudioEngine>((ref) => const UnsupportedVoiceAudioEngine());

/// Plugin-free provider seam for opening the full Web console in the system browser.
final Provider<ExternalBrowserBridge> externalBrowserBridgeProvider =
    Provider<ExternalBrowserBridge>(
  (ref) => const UnsupportedExternalBrowserBridge(),
);

/// Plugin-free provider seam for zero-dependency native recording playback.
/// Android/iOS/HarmonyOS bind `MethodChannelRecordingPlayerBridge` in entrypoints.
final Provider<RecordingPlayerBridge> recordingPlayerBridgeProvider =
    Provider<RecordingPlayerBridge>(
  (ref) => const UnsupportedRecordingPlayerBridge(),
);

/// Plugin-free provider seam for optional experimental local incoming call alerts.
/// Android overrides this with `MethodChannelCallMonitorBridge`; iOS/OHOS remain unsupported.
final Provider<CallMonitorBridge> callMonitorBridgeProvider =
    Provider<CallMonitorBridge>(
  (ref) => const UnsupportedCallMonitorBridge(),
);

/// Plugin-free provider seam for Android in-app APK verification & installation.
/// Android binds `MethodChannelAppUpdateBridge`; iOS/OHOS remain unsupported.
final Provider<AppUpdateBridge> appUpdateBridgeProvider =
    Provider<AppUpdateBridge>(
  (ref) => const UnsupportedAppUpdateBridge(),
);

/// Plugin-free provider seam for sharing local call recordings via system share sheet.
final Provider<FileShareBridge> fileShareBridgeProvider =
    Provider<FileShareBridge>(
  (ref) => const UnsupportedFileShareBridge(),
);

/// Plugin-free provider seam for incoming `u30air://` deep links.
final Provider<DeepLinkBridge> deepLinkBridgeProvider =
    Provider<DeepLinkBridge>(
  (ref) => const UnsupportedDeepLinkBridge(),
);

/// Platform abstraction layer keeping Android, iOS, and HarmonyOS NEXT 7.0 (`ohos/`)
/// cleanly decoupled behind Dart interfaces so native plugins can evolve per platform.

abstract class SecureVault {
  Future<String?> readToken(String deviceId);
  Future<void> writeToken(String deviceId, String token);
  Future<void> deleteToken(String deviceId);
  Future<String?> readMetadata(String key);
  Future<void> writeMetadata(String key, String value);
  Future<String?> readSecret(String key);
  Future<void> writeSecret(String key, String value);
  Future<void> deleteSecret(String key);
}

/// Default vault backed by Android Keystore and iOS Keychain.
/// On HarmonyOS NEXT 7.0 (`ohos/`), bind a HUKS MethodChannel adapter instead.
class FlutterSecureVaultAdapter implements SecureVault {
  FlutterSecureVaultAdapter([FlutterSecureStorage? storage])
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(encryptedSharedPreferences: true),
            );

  final FlutterSecureStorage _storage;

  @override
  Future<String?> readToken(String deviceId) =>
      _storage.read(key: 'u30_tok_$deviceId');

  @override
  Future<void> writeToken(String deviceId, String token) =>
      _storage.write(key: 'u30_tok_$deviceId', value: token);

  @override
  Future<void> deleteToken(String deviceId) =>
      _storage.delete(key: 'u30_tok_$deviceId');

  @override
  Future<String?> readMetadata(String key) => _storage.read(key: 'u30_m_$key');

  @override
  Future<void> writeMetadata(String key, String value) =>
      _storage.write(key: 'u30_m_$key', value: value);

  @override
  Future<String?> readSecret(String key) => _storage.read(key: 'u30_sec_$key');

  @override
  Future<void> writeSecret(String key, String value) =>
      _storage.write(key: 'u30_sec_$key', value: value);

  @override
  Future<void> deleteSecret(String key) =>
      _storage.delete(key: 'u30_sec_$key');
}

/// Pure Dart vault for unit tests and initial bring-up on unsupported targets.
class InMemorySecureVault implements SecureVault {
  final Map<String, String> _data = {};

  @override
  Future<String?> readToken(String deviceId) async => _data['tok:$deviceId'];

  @override
  Future<void> writeToken(String deviceId, String token) async {
    _data['tok:$deviceId'] = token;
  }

  @override
  Future<void> deleteToken(String deviceId) async {
    _data.remove('tok:$deviceId');
  }

  @override
  Future<String?> readMetadata(String key) async => _data['meta:$key'];

  @override
  Future<void> writeMetadata(String key, String value) async {
    _data['meta:$key'] = value;
  }

  @override
  Future<String?> readSecret(String key) async => _data['sec:$key'];

  @override
  Future<void> writeSecret(String key, String value) async {
    _data['sec:$key'] = value;
  }

  @override
  Future<void> deleteSecret(String key) async {
    _data.remove('sec:$key');
  }
}

/// Native QR scanner bridge (Phase 2: mobile_scanner on Android/iOS, ScanKit on HarmonyOS NEXT).
abstract class QrScannerBridge {
  bool get isSupported;
  Future<String?> scanLpaCode();
}

class UnsupportedQrScannerBridge implements QrScannerBridge {
  const UnsupportedQrScannerBridge();

  @override
  bool get isSupported => false;

  @override
  Future<String?> scanLpaCode() async => null;
}

enum AudioRoute { earpiece, speaker, bluetooth, systemDefault, unknown }

/// Native low-latency voice engine (Phase 3: AudioManager / AVAudioSession / OHAudio).
abstract class VoiceAudioEngine {
  bool get isSupported;
  Future<bool> ensureMicPermission();
  Future<void> openSession(int sampleRateHz);
  Future<Uint8List> drainMicPcm({int maxBytes = 5120});
  Future<void> playDownlinkPcm(Uint8List pcm16Le);
  Future<bool> flushPlayback();
  Future<AudioRoute> setRoute(AudioRoute route);
  Future<AudioRoute> getCurrentRoute();
  Future<void> setMuted(bool muted);
  void setRouteChangeListener(
    void Function(AudioRoute route, {required bool paused})? listener,
  );
  Future<void> closeSession();
}

class UnsupportedVoiceAudioEngine implements VoiceAudioEngine {
  const UnsupportedVoiceAudioEngine();

  @override
  bool get isSupported => false;

  @override
  Future<bool> ensureMicPermission() async => false;

  @override
  Future<void> openSession(int sampleRateHz) async {
    throw UnsupportedError('VoiceAudioEngine not attached on this platform');
  }

  @override
  Future<Uint8List> drainMicPcm({int maxBytes = 5120}) async => Uint8List(0);

  @override
  Future<void> playDownlinkPcm(Uint8List pcm16Le) async {}

  @override
  Future<bool> flushPlayback() async => true;

  @override
  Future<AudioRoute> setRoute(AudioRoute route) async => AudioRoute.unknown;

  @override
  Future<AudioRoute> getCurrentRoute() async => AudioRoute.unknown;

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  void setRouteChangeListener(
    void Function(AudioRoute route, {required bool paused})? listener,
  ) {}

  @override
  Future<void> closeSession() async {}
}

/// Reserved extension seam if an optional userspace tunnel plugin is ever added later.
abstract class TransportTunnelAdapter {
  bool get isActive;
  Future<void> ensureConnected();
  Future<void> disconnect();
}

abstract class ExternalBrowserBridge {
  bool get isSupported;
  Future<bool> openUrl(Uri uri);
  Future<bool> openOhosEnterpriseManifest(Uri manifestHttpsUri);
}

class UnsupportedExternalBrowserBridge implements ExternalBrowserBridge {
  const UnsupportedExternalBrowserBridge();

  @override
  bool get isSupported => false;

  @override
  Future<bool> openUrl(Uri uri) async => false;

  @override
  Future<bool> openOhosEnterpriseManifest(Uri manifestHttpsUri) async => false;
}

class RecordingCapabilities {
  const RecordingCapabilities({
    this.wav = false,
    this.amr = false,
    this.awb = false,
  });

  final bool wav;
  final bool amr;
  final bool awb;

  bool supportsExtension(String ext) {
    switch (ext.toLowerCase()) {
      case 'wav':
      case '.wav':
        return wav;
      case 'amr':
      case '.amr':
        return amr;
      case 'awb':
      case '.awb':
        return awb;
      default:
        return false;
    }
  }
}

class RecordingPlaybackEvent {
  const RecordingPlaybackEvent({
    this.positionMs,
    this.durationMs,
    this.playing,
    this.completed = false,
    this.errorCode,
    this.errorMessage,
    this.becameNoisy = false,
  });

  final int? positionMs;
  final int? durationMs;
  final bool? playing;
  final bool completed;
  final String? errorCode;
  final String? errorMessage;
  final bool becameNoisy;
}

/// Zero-dependency native recording player bridge (`io.u30air/recording_player`).
abstract class RecordingPlayerBridge {
  bool get isSupported;
  Future<RecordingCapabilities> getCapabilities();
  Future<int> play(String filePath);
  Future<void> pause();
  Future<void> resume();
  Future<void> seek(int positionMs);
  Future<void> stop();
  void setEventListener(void Function(RecordingPlaybackEvent event)? listener);
}

class UnsupportedRecordingPlayerBridge implements RecordingPlayerBridge {
  const UnsupportedRecordingPlayerBridge();

  @override
  bool get isSupported => false;

  @override
  Future<RecordingCapabilities> getCapabilities() async =>
      const RecordingCapabilities();

  @override
  Future<int> play(String filePath) async {
    throw UnsupportedError('RecordingPlayerBridge not attached on this platform');
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  Future<void> seek(int positionMs) async {}

  @override
  Future<void> stop() async {}

  @override
  void setEventListener(
    void Function(RecordingPlaybackEvent event)? listener,
  ) {}
}

class CallMonitorStatus {
  const CallMonitorStatus({
    this.supported = false,
    this.running = false,
    this.permissionDenied = false,
    this.lockScreenPrivate = true,
    this.lastError,
  });

  final bool supported;
  final bool running;
  final bool permissionDenied;
  final bool lockScreenPrivate;
  final String? lastError;
}

/// Ephemeral in-memory config handed across the native MethodChannel boundary.
/// MUST NOT be persisted to SharedPreferences, Intent extras, or logs.
class CallMonitorConfig {
  const CallMonitorConfig({
    required this.baseUrl,
    required this.bearerToken,
    required this.trustLevel,
    this.pinnedCertSha256,
    this.expectedDeviceId,
    this.deviceName = 'U30Air',
    this.customHeaders = const {},
    this.lockScreenPrivate = true,
  });

  final String baseUrl;
  final String bearerToken;
  final String trustLevel;
  final String? pinnedCertSha256;
  final String? expectedDeviceId;
  final String deviceName;
  final Map<String, String> customHeaders;
  final bool lockScreenPrivate;
}

abstract class CallMonitorBridge {
  bool get isSupported;
  Future<bool> ensureNotificationPermission();
  Future<bool> start(CallMonitorConfig config);
  Future<void> stop();
  Future<CallMonitorStatus> getStatus();
}

class UnsupportedCallMonitorBridge implements CallMonitorBridge {
  const UnsupportedCallMonitorBridge();

  @override
  bool get isSupported => false;

  @override
  Future<bool> ensureNotificationPermission() async => false;

  @override
  Future<bool> start(CallMonitorConfig config) async => false;

  @override
  Future<void> stop() async {}

  @override
  Future<CallMonitorStatus> getStatus() async => const CallMonitorStatus();
}

enum InstallApkStatus {
  launched,
  needPermission,
  unsupported,
  failed,
}

class InstallApkResult {
  const InstallApkResult({required this.status, this.message});

  final InstallApkStatus status;
  final String? message;
}

class AppNativeInfo {
  const AppNativeInfo({
    this.versionName = '',
    this.buildNumber = 0,
    this.supportedAbis = const [],
    this.cacheDir = '',
    this.canRequestPackageInstalls = false,
  });

  final String versionName;
  final int buildNumber;
  final List<String> supportedAbis;
  final String cacheDir;
  final bool canRequestPackageInstalls;
}

abstract class AppUpdateBridge {
  bool get isSupported;
  Future<AppNativeInfo?> getAppInfo();
  Future<bool> openInstallPermissionSettings();
  Future<InstallApkResult> installApk(String filePath);
  Future<void> clearUpdateCache();
}

class UnsupportedAppUpdateBridge implements AppUpdateBridge {
  const UnsupportedAppUpdateBridge();

  @override
  bool get isSupported => false;

  @override
  Future<AppNativeInfo?> getAppInfo() async => null;

  @override
  Future<bool> openInstallPermissionSettings() async => false;

  @override
  Future<InstallApkResult> installApk(String filePath) async =>
      const InstallApkResult(
        status: InstallApkStatus.unsupported,
        message: '当前平台不支持应用内覆盖安装',
      );

  @override
  Future<void> clearUpdateCache() async {}
}

abstract class FileShareBridge {
  bool get isSupported;
  Future<bool> shareFile({
    required String filePath,
    String mimeType = 'audio/wav',
    String? title,
  });
}

class UnsupportedFileShareBridge implements FileShareBridge {
  const UnsupportedFileShareBridge();

  @override
  bool get isSupported => false;

  @override
  Future<bool> shareFile({
    required String filePath,
    String mimeType = 'audio/wav',
    String? title,
  }) async =>
      false;
}

abstract class DeepLinkBridge {
  bool get isSupported;
  Future<String?> getInitialLink();
  void setLinkListener(void Function(String link)? listener);
}

class UnsupportedDeepLinkBridge implements DeepLinkBridge {
  const UnsupportedDeepLinkBridge();

  @override
  bool get isSupported => false;

  @override
  Future<String?> getInitialLink() async => null;

  @override
  void setLinkListener(void Function(String link)? listener) {}
}
