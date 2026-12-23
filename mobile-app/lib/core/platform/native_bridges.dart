import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'platform_adapters.dart';

bool get _isNativeMobilePlatform =>
    !kIsWeb &&
    (Platform.isAndroid ||
        Platform.isIOS ||
        Platform.operatingSystem == 'ohos');

/// MethodChannel implementation backed by `VoiceAudioBridge.kt` (Android)
/// and `VoiceAudioBridge.swift` (iOS). HarmonyOS NEXT binds OHAudio separately.
class MethodChannelVoiceAudioEngine implements VoiceAudioEngine {
  static const MethodChannel _channel = MethodChannel('io.u30air/voice_audio');

  void Function(AudioRoute route, {required bool paused})? _onRouteChanged;

  @override
  bool get isSupported => _isNativeMobilePlatform;

  AudioRoute _parseRoute(String? raw) {
    switch (raw) {
      case 'speaker':
        return AudioRoute.speaker;
      case 'bluetooth':
        return AudioRoute.bluetooth;
      case 'earpiece':
        return AudioRoute.earpiece;
      default:
        return AudioRoute.unknown;
    }
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (call.method != 'onRouteChanged') return;
    final cb = _onRouteChanged;
    if (cb == null) return;
    final args = call.arguments;
    if (args is Map) {
      final route = _parseRoute(args['route']?.toString());
      final rawPaused = args['paused'];
      final paused =
          rawPaused is bool ? rawPaused : route == AudioRoute.unknown;
      cb(route, paused: paused);
      return;
    }
    if (args is String) {
      final route = _parseRoute(args);
      cb(route, paused: route == AudioRoute.unknown);
      return;
    }
    cb(AudioRoute.unknown, paused: true);
  }

  @override
  void setRouteChangeListener(
    void Function(AudioRoute route, {required bool paused})? listener,
  ) {
    _onRouteChanged = listener;
    if (!isSupported) return;
    if (listener != null) {
      _channel.setMethodCallHandler(_handleNativeCall);
    } else {
      _channel.setMethodCallHandler(null);
    }
  }

  @override
  Future<bool> ensureMicPermission() async {
    if (!isSupported) return false;
    try {
      final granted = await _channel.invokeMethod<bool>('ensureMicPermission');
      return granted == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> openSession(int sampleRateHz) async {
    if (sampleRateHz != 8000 && sampleRateHz != 16000) {
      throw ArgumentError.value(
          sampleRateHz, 'sampleRateHz', '仅支持 8000 或 16000 Hz');
    }
    if (!isSupported) {
      throw UnsupportedError('当前平台未接入原生语音引擎');
    }
    await _channel.invokeMethod<void>(
      'openSession',
      {'sampleRateHz': sampleRateHz},
    );
  }

  @override
  Future<Uint8List> drainMicPcm({int maxBytes = 5120}) async {
    if (!isSupported) return Uint8List(0);
    var limit = maxBytes;
    if (limit < 0) return Uint8List(0);
    if (limit > 5120) limit = 5120;
    limit -= limit % 2;
    final raw = await _channel.invokeMethod<Uint8List>(
      'drainMicPcm',
      {'maxBytes': limit},
    );
    if (limit == 0 || raw == null || raw.isEmpty) return Uint8List(0);
    final usable = raw.length - (raw.length % 2);
    if (usable <= 0) return Uint8List(0);
    return usable == raw.length ? raw : Uint8List.sublistView(raw, 0, usable);
  }

  @override
  Future<void> playDownlinkPcm(Uint8List pcm16Le) async {
    if (!isSupported || pcm16Le.isEmpty || pcm16Le.length.isOdd) return;
    await _channel.invokeMethod<void>('playDownlinkPcm', {'pcm': pcm16Le});
  }

  @override
  Future<bool> flushPlayback() async {
    if (!isSupported) return true;
    try {
      await _channel.invokeMethod<void>('flushPlayback');
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<AudioRoute> setRoute(AudioRoute route) async {
    if (!isSupported) {
      throw UnsupportedError('当前平台未接入原生语音引擎');
    }
    final applied = await _channel.invokeMethod<Object>(
      'setRoute',
      {'route': route == AudioRoute.systemDefault ? 'default' : route.name},
    );
    switch (applied) {
      case 'speaker':
        return AudioRoute.speaker;
      case 'bluetooth':
        return AudioRoute.bluetooth;
      case 'earpiece':
        return AudioRoute.earpiece;
      default:
        throw PlatformException(
          code: 'BAD_ROUTE',
          message: '原生层未确认实际音频路由',
        );
    }
  }

  @override
  Future<AudioRoute> getCurrentRoute() async {
    if (!isSupported) return AudioRoute.unknown;
    try {
      final raw = await _channel.invokeMethod<String>('getCurrentRoute');
      return _parseRoute(raw);
    } on PlatformException {
      return AudioRoute.unknown;
    } on MissingPluginException {
      return AudioRoute.unknown;
    }
  }

  @override
  Future<void> setMuted(bool muted) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('setMuted', {'muted': muted});
    } on MissingPluginException {
      // Ignore safely if channel is not wired.
    }
  }

  @override
  Future<void> closeSession() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('closeSession');
    } on PlatformException {
      // Best-effort teardown.
    } on MissingPluginException {
      // Ignore safely if channel is not wired.
    }
  }
}

/// MethodChannel bridge for launching the full router Web console in the system browser.
class MethodChannelExternalBrowserBridge implements ExternalBrowserBridge {
  static const MethodChannel _channel =
      MethodChannel('io.u30air/external_browser');

  @override
  bool get isSupported => _isNativeMobilePlatform;

  @override
  Future<bool> openUrl(Uri uri) async {
    if ((uri.scheme != 'https' && uri.scheme != 'http') ||
        !uri.hasAuthority ||
        uri.host.isEmpty) {
      return false;
    }
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'openUrl',
        {'url': uri.toString()},
      );
      return ok == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<bool> openOhosEnterpriseManifest(Uri manifestHttpsUri) async {
    if (kIsWeb || Platform.operatingSystem != 'ohos') {
      return false;
    }
    if (manifestHttpsUri.scheme.toLowerCase() != 'https' ||
        !manifestHttpsUri.hasAuthority ||
        manifestHttpsUri.host.isEmpty ||
        manifestHttpsUri.userInfo.isNotEmpty ||
        !manifestHttpsUri.path.toLowerCase().endsWith('.json5')) {
      return false;
    }
    try {
      final ok = await _channel.invokeMethod<bool>(
        'openEnterpriseManifest',
        {'manifestUrl': manifestHttpsUri.toString()},
      );
      return ok == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}

class MethodChannelCallMonitorBridge implements CallMonitorBridge {
  const MethodChannelCallMonitorBridge();

  static const _channel = MethodChannel('io.u30air/call_monitor');

  @override
  bool get isSupported => !kIsWeb && Platform.isAndroid;

  @override
  Future<bool> ensureNotificationPermission() async =>
      isSupported &&
      await _channel.invokeMethod<bool>('ensureNotificationPermission') == true;

  @override
  Future<bool> start(CallMonitorConfig config) async =>
      isSupported &&
      await _channel.invokeMethod<bool>('start', {
            'baseUrl': config.baseUrl,
            'bearerToken': config.bearerToken,
            'trustLevel': config.trustLevel,
            'pinnedCertSha256': config.pinnedCertSha256,
            'expectedDeviceId': config.expectedDeviceId,
            'deviceName': config.deviceName,
            'customHeaders': config.customHeaders,
            'lockScreenPrivate': config.lockScreenPrivate,
          }) ==
          true;

  @override
  Future<void> stop() async {
    if (isSupported) await _channel.invokeMethod<void>('stop');
  }

  @override
  Future<CallMonitorStatus> getStatus() async {
    if (!isSupported) return const CallMonitorStatus();
    final raw = await _channel.invokeMapMethod<String, dynamic>('getStatus');
    return CallMonitorStatus(
      supported: raw?['supported'] == true,
      running: raw?['running'] == true,
      permissionDenied: raw?['permissionDenied'] == true,
      lockScreenPrivate: raw?['lockScreenPrivate'] != false,
      lastError: raw?['lastError'] as String?,
    );
  }
}

class MethodChannelRecordingPlayerBridge implements RecordingPlayerBridge {
  static const _channel = MethodChannel('io.u30air/recording_player');

  @override
  bool get isSupported => _isNativeMobilePlatform;

  @override
  Future<RecordingCapabilities> getCapabilities() async {
    if (!isSupported) return const RecordingCapabilities();
    final caps =
        await _channel.invokeMapMethod<String, bool>('getCapabilities');
    return RecordingCapabilities(
      wav: caps?['wav'] == true,
      amr: caps?['amr'] == true,
      awb: caps?['awb'] == true,
    );
  }

  @override
  Future<int> play(String filePath) async =>
      await _channel.invokeMethod<int>('play', {'path': filePath}) ?? 0;

  @override
  Future<void> pause() => _channel.invokeMethod<void>('pause');
  @override
  Future<void> resume() => _channel.invokeMethod<void>('resume');
  @override
  Future<void> seek(int positionMs) =>
      _channel.invokeMethod<void>('seek', {'positionMs': positionMs});
  @override
  Future<void> stop() => _channel.invokeMethod<void>('stop');

  @override
  void setEventListener(void Function(RecordingPlaybackEvent event)? listener) {
    if (!isSupported) return;
    if (listener == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      switch (call.method) {
        case 'onProgress':
          listener(RecordingPlaybackEvent(
            positionMs: (args['positionMs'] as num?)?.toInt(),
            durationMs: (args['durationMs'] as num?)?.toInt(),
            playing: args['playing'] as bool?,
          ));
        case 'onCompleted':
          listener(const RecordingPlaybackEvent(completed: true));
        case 'onError':
          listener(RecordingPlaybackEvent(
            errorCode: args['code']?.toString() ?? 'PLAYBACK_ERROR',
            errorMessage: args['message']?.toString(),
          ));
        case 'onAudioBecomingNoisy':
          listener(const RecordingPlaybackEvent(becameNoisy: true));
      }
    });
  }
}

class MethodChannelAppUpdateBridge implements AppUpdateBridge {
  const MethodChannelAppUpdateBridge();

  static const _channel = MethodChannel('io.u30air/app_updater');

  @override
  bool get isSupported => !kIsWeb && Platform.isAndroid;

  @override
  Future<AppNativeInfo?> getAppInfo() async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getAppInfo');
      if (raw == null) return null;
      final abisRaw = raw['supportedAbis'];
      final abis = abisRaw is List
          ? abisRaw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
          : const <String>[];
      return AppNativeInfo(
        versionName: raw['versionName']?.toString() ?? '',
        buildNumber: (raw['buildNumber'] as num?)?.toInt() ?? 0,
        supportedAbis: abis,
        cacheDir: raw['cacheDir']?.toString() ?? '',
        canRequestPackageInstalls: raw['canRequestPackageInstalls'] == true,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<bool> openInstallPermissionSettings() async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>('openInstallPermissionSettings') ==
          true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<InstallApkResult> installApk(String filePath) async {
    if (!isSupported) {
      return const InstallApkResult(
        status: InstallApkStatus.unsupported,
        message: '当前平台不支持应用内覆盖安装',
      );
    }
    try {
      final ok = await _channel.invokeMethod<bool>(
        'installApk',
        {'path': filePath},
      );
      if (ok == true) {
        return const InstallApkResult(status: InstallApkStatus.launched);
      }
      return const InstallApkResult(
        status: InstallApkStatus.failed,
        message: '未能唤起系统安装器',
      );
    } on PlatformException catch (e) {
      if (e.code == 'NEED_INSTALL_PERMISSION') {
        return InstallApkResult(
          status: InstallApkStatus.needPermission,
          message: e.message ?? '请先允许安装未知应用',
        );
      }
      return InstallApkResult(
        status: InstallApkStatus.failed,
        message: e.message ?? '安装失败（${e.code}）',
      );
    } on MissingPluginException {
      return const InstallApkResult(
        status: InstallApkStatus.unsupported,
        message: '原生安装通道未绑定',
      );
    }
  }

  @override
  Future<void> clearUpdateCache() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('clearUpdateCache');
    } on PlatformException {
      // Best-effort cleanup.
    } on MissingPluginException {
      // Best-effort cleanup.
    }
  }
}

class MethodChannelFileShareBridge implements FileShareBridge {
  const MethodChannelFileShareBridge();

  static const _channel = MethodChannel('io.u30air/file_share');

  @override
  bool get isSupported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  @override
  Future<bool> shareFile({
    required String filePath,
    String mimeType = 'audio/wav',
    String? title,
  }) async {
    if (!isSupported || filePath.trim().isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'shareFile',
            {
              'path': filePath,
              'mimeType': mimeType,
              if (title != null && title.isNotEmpty) 'title': title,
            },
          ) ==
          true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}

class MethodChannelDeepLinkBridge implements DeepLinkBridge {
  static const _channel = MethodChannel('io.u30air/deep_link');

  @override
  bool get isSupported => _isNativeMobilePlatform;

  @override
  Future<String?> getInitialLink() async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeMethod<String>('getInitialLink');
      return (raw != null && raw.trim().isNotEmpty) ? raw.trim() : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  void setLinkListener(void Function(String link)? listener) {
    if (!isSupported) return;
    if (listener == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onLink') {
        final raw = call.arguments?.toString().trim() ?? '';
        if (raw.isNotEmpty) {
          listener(raw);
        }
      }
    });
  }
}
