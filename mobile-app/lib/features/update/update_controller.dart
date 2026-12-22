import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_build_info.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';
import 'update_models.dart';
import 'update_service.dart';

final appUpdateServiceProvider = Provider<AppUpdateService>(
  (ref) => AppUpdateService(),
);

final currentPlatformKindProvider = Provider<UpdatePlatformKind>(
  (ref) => detectCurrentPlatformKind(),
);

enum AppUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  readyToInstall,
  needPermission,
  error,
}

class AppUpdateState {
  const AppUpdateState({
    this.initialized = false,
    this.phase = AppUpdatePhase.idle,
    this.currentVersion = AppBuildInfo.version,
    this.currentBuild = AppBuildInfo.buildNumber,
    this.platformKind = UpdatePlatformKind.other,
    this.customManifestUrl = '',
    this.autoCheckEnabled = true,
    this.ignoredVersionKey = '',
    this.bannerDismissed = false,
    this.manifest,
    this.selectedArtifact,
    this.supportedAbis = const [],
    this.downloadedApkPath,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.statusMessage,
    this.errorMessage,
    this.lastCheckedAt,
  });

  final bool initialized;
  final AppUpdatePhase phase;
  final String currentVersion;
  final int currentBuild;
  final UpdatePlatformKind platformKind;
  final String customManifestUrl;
  final bool autoCheckEnabled;
  final String ignoredVersionKey;
  final bool bannerDismissed;
  final UpdateManifest? manifest;
  final UpdateArtifact? selectedArtifact;
  final List<String> supportedAbis;
  final String? downloadedApkPath;
  final int receivedBytes;
  final int totalBytes;
  final String? statusMessage;
  final String? errorMessage;
  final DateTime? lastCheckedAt;

  String get effectiveManifestUrl => customManifestUrl.trim().isNotEmpty
      ? customManifestUrl.trim()
      : AppBuildInfo.defaultUpdateManifestUrl.trim();

  bool get isUsingCustomUrl => customManifestUrl.trim().isNotEmpty;

  String get displayCurrentVersion =>
      currentVersion.startsWith('v') ? currentVersion : 'v$currentVersion';

  bool get hasUpdate {
    final m = manifest;
    if (m == null) return false;
    return isRemoteVersionNewer(
      currentVersion: currentVersion,
      currentBuild: currentBuild,
      remoteVersion: m.version,
      remoteBuild: m.buildNumber,
    );
  }

  bool get isForcedUpdate {
    final m = manifest;
    if (m == null) return false;
    return hasUpdate && currentBuild < m.minSupportedBuild;
  }

  bool get isCurrentUpdateIgnored {
    final m = manifest;
    if (m == null || !hasUpdate || isForcedUpdate) return false;
    return ignoredVersionKey == m.versionKey;
  }

  bool get hasUnignoredUpdate => hasUpdate && !isCurrentUpdateIgnored;

  double? get downloadProgress {
    if (totalBytes <= 0) return null;
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }

  AppUpdateState copyWith({
    bool? initialized,
    AppUpdatePhase? phase,
    String? currentVersion,
    int? currentBuild,
    UpdatePlatformKind? platformKind,
    String? customManifestUrl,
    bool? autoCheckEnabled,
    String? ignoredVersionKey,
    bool? bannerDismissed,
    UpdateManifest? manifest,
    bool clearManifest = false,
    UpdateArtifact? selectedArtifact,
    bool clearSelectedArtifact = false,
    List<String>? supportedAbis,
    String? downloadedApkPath,
    bool clearDownloadedApkPath = false,
    int? receivedBytes,
    int? totalBytes,
    String? statusMessage,
    bool clearStatusMessage = false,
    String? errorMessage,
    bool clearErrorMessage = false,
    DateTime? lastCheckedAt,
  }) {
    return AppUpdateState(
      initialized: initialized ?? this.initialized,
      phase: phase ?? this.phase,
      currentVersion: currentVersion ?? this.currentVersion,
      currentBuild: currentBuild ?? this.currentBuild,
      platformKind: platformKind ?? this.platformKind,
      customManifestUrl: customManifestUrl ?? this.customManifestUrl,
      autoCheckEnabled: autoCheckEnabled ?? this.autoCheckEnabled,
      ignoredVersionKey: ignoredVersionKey ?? this.ignoredVersionKey,
      bannerDismissed: bannerDismissed ?? this.bannerDismissed,
      manifest: clearManifest ? null : (manifest ?? this.manifest),
      selectedArtifact: clearSelectedArtifact
          ? null
          : (selectedArtifact ?? this.selectedArtifact),
      supportedAbis: supportedAbis ?? this.supportedAbis,
      downloadedApkPath: clearDownloadedApkPath
          ? null
          : (downloadedApkPath ?? this.downloadedApkPath),
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      statusMessage:
          clearStatusMessage ? null : (statusMessage ?? this.statusMessage),
      errorMessage:
          clearErrorMessage ? null : (errorMessage ?? this.errorMessage),
      lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
    );
  }
}

final appUpdateProvider =
    NotifierProvider<AppUpdateController, AppUpdateState>(
  AppUpdateController.new,
);

class AppUpdateController extends Notifier<AppUpdateState> {
  static const _urlKey = 'u30_upd_url';
  static const _autoKey = 'u30_upd_auto';
  static const _ignoredKey = 'u30_upd_ignored';

  CancelToken? _cancelToken;
  bool _initializing = false;

  @override
  AppUpdateState build() {
    ref.onDispose(() {
      _cancelToken?.cancel('disposed');
      _cancelToken = null;
    });
    return AppUpdateState(
      platformKind: ref.read(currentPlatformKindProvider),
    );
  }

  SecureVault get _vault => ref.read(secureVaultProvider);
  AppUpdateBridge get _bridge => ref.read(appUpdateBridgeProvider);
  AppUpdateService get _service => ref.read(appUpdateServiceProvider);

  Future<void> initialize() async {
    if (state.initialized || _initializing) return;
    _initializing = true;
    try {
      final savedUrl = (await _vault.readMetadata(_urlKey))?.trim() ?? '';
      final savedAuto = (await _vault.readMetadata(_autoKey))?.trim();
      final savedIgnored =
          (await _vault.readMetadata(_ignoredKey))?.trim() ?? '';
      final autoEnabled = savedAuto == null || savedAuto.isEmpty || savedAuto == '1';

      var curVer = state.currentVersion;
      var curBuild = state.currentBuild;
      var abis = state.supportedAbis;
      final platform = ref.read(currentPlatformKindProvider);
      if (platform == UpdatePlatformKind.android && _bridge.isSupported) {
        final native = await _bridge.getAppInfo();
        if (native != null) {
          if (native.versionName.isNotEmpty) curVer = native.versionName;
          if (native.buildNumber > 0) curBuild = native.buildNumber;
          if (native.supportedAbis.isNotEmpty) abis = native.supportedAbis;
        }
        if (state.phase != AppUpdatePhase.downloading &&
            state.phase != AppUpdatePhase.verifying) {
          await _bridge.clearUpdateCache();
        }
      }

      state = state.copyWith(
        initialized: true,
        currentVersion: curVer,
        currentBuild: curBuild,
        platformKind: platform,
        customManifestUrl: savedUrl,
        autoCheckEnabled: autoEnabled,
        ignoredVersionKey: savedIgnored,
        supportedAbis: abis,
      );

      if (autoEnabled && state.effectiveManifestUrl.isNotEmpty) {
        await checkForUpdates(silent: true);
      }
    } finally {
      _initializing = false;
    }
  }

  UpdateArtifact? _resolvePlatformArtifact(
    UpdateManifest manifest,
    UpdatePlatformKind kind,
    List<String> abis,
  ) {
    switch (kind) {
      case UpdatePlatformKind.android:
        return selectBestAndroidArtifact(manifest.androidApks, abis);
      case UpdatePlatformKind.ios:
        return manifest.iosIpa;
      case UpdatePlatformKind.ohos:
        return manifest.ohosHap;
      case UpdatePlatformKind.other:
        return null;
    }
  }

  Future<void> checkForUpdates({bool silent = false}) async {
    if (state.phase == AppUpdatePhase.checking ||
        state.phase == AppUpdatePhase.downloading ||
        state.phase == AppUpdatePhase.verifying) {
      return;
    }
    final rawUrl = state.effectiveManifestUrl;
    final uri = validateUpdateManifestUrl(rawUrl);
    if (uri == null) {
      if (!silent) {
        state = state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: rawUrl.isEmpty
              ? '未配置更新源地址，请在下方填入 HTTPS manifest.json 地址'
              : '更新源地址必须是有效的 HTTPS 链接',
          clearStatusMessage: true,
        );
      }
      return;
    }

    if (!silent) {
      state = state.copyWith(
        phase: AppUpdatePhase.checking,
        clearErrorMessage: true,
        statusMessage: '正在检查新版本…',
      );
    }

    try {
      final manifest = await _service.fetchManifest(uri);
      final artifact = _resolvePlatformArtifact(
        manifest,
        state.platformKind,
        state.supportedAbis,
      );
      final newer = isRemoteVersionNewer(
        currentVersion: state.currentVersion,
        currentBuild: state.currentBuild,
        remoteVersion: manifest.version,
        remoteBuild: manifest.buildNumber,
      );
      state = state.copyWith(
        phase: newer ? AppUpdatePhase.available : AppUpdatePhase.upToDate,
        manifest: manifest,
        selectedArtifact: artifact,
        clearSelectedArtifact: artifact == null,
        bannerDismissed: false,
        lastCheckedAt: DateTime.now(),
        clearErrorMessage: true,
        statusMessage: newer
            ? '发现新版本 ${manifest.displayVersion}（Build ${manifest.buildNumber}）'
            : '当前已是最新版本',
      );
    } on DioException catch (e) {
      if (!silent) {
        state = state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: _describeDioError(e),
          clearStatusMessage: true,
        );
      }
    } catch (e) {
      if (!silent) {
        state = state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: '检查更新失败：$e',
          clearStatusMessage: true,
        );
      }
    }
  }

  Future<({bool ok, String message})> setManifestUrl(String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty && validateUpdateManifestUrl(trimmed) == null) {
      return (ok: false, message: '请输入有效的 https:// manifest.json 地址');
    }
    await _vault.writeMetadata(_urlKey, trimmed);
    state = state.copyWith(
      customManifestUrl: trimmed,
      clearManifest: true,
      clearSelectedArtifact: true,
      clearDownloadedApkPath: true,
      clearErrorMessage: true,
      clearStatusMessage: true,
      phase: AppUpdatePhase.idle,
    );
    return (
      ok: true,
      message: trimmed.isEmpty ? '已清空自定义更新源，恢复默认设置' : '已保存更新源地址',
    );
  }

  Future<void> resetManifestUrl() async {
    await _vault.writeMetadata(_urlKey, '');
    state = state.copyWith(
      customManifestUrl: '',
      clearManifest: true,
      clearSelectedArtifact: true,
      clearDownloadedApkPath: true,
      clearErrorMessage: true,
      clearStatusMessage: true,
      phase: AppUpdatePhase.idle,
    );
  }

  Future<void> setAutoCheckEnabled(bool enabled) async {
    await _vault.writeMetadata(_autoKey, enabled ? '1' : '0');
    state = state.copyWith(autoCheckEnabled: enabled);
  }

  void dismissBannerForSession() {
    state = state.copyWith(bannerDismissed: true);
  }

  Future<void> ignoreAvailableUpdate() async {
    final m = state.manifest;
    if (m == null || !state.hasUpdate || state.isForcedUpdate) return;
    await _vault.writeMetadata(_ignoredKey, m.versionKey);
    state = state.copyWith(
      ignoredVersionKey: m.versionKey,
      bannerDismissed: true,
    );
  }

  Future<void> downloadAndInstallAndroid() async {
    if (state.platformKind != UpdatePlatformKind.android || !_bridge.isSupported) {
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: '当前平台不支持应用内自动安装',
      );
      return;
    }
    final manifestUri = validateUpdateManifestUrl(state.effectiveManifestUrl);
    final artifact = state.selectedArtifact;
    if (manifestUri == null || artifact == null) {
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: '未找到适配当前设备架构的 Android 安装包',
      );
      return;
    }

    final native = await _bridge.getAppInfo();
    final cacheDir = native?.cacheDir ?? '';
    if (cacheDir.isEmpty) {
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: '无法获取应用缓存目录，请尝试浏览器下载安装',
      );
      return;
    }

    final token = CancelToken();
    _cancelToken = token;
    state = state.copyWith(
      phase: AppUpdatePhase.downloading,
      receivedBytes: 0,
      totalBytes: artifact.sizeBytes,
      clearDownloadedApkPath: true,
      clearErrorMessage: true,
      statusMessage: '正在下载安装包…',
    );

    try {
      final path = await _service.downloadAndVerifyApk(
        manifestUri: manifestUri,
        artifact: artifact,
        cacheDir: cacheDir,
        cancelToken: token,
        onProgress: (received, total) {
          state = state.copyWith(
            phase: received >= total && total > 0
                ? AppUpdatePhase.verifying
                : AppUpdatePhase.downloading,
            receivedBytes: received,
            totalBytes: total,
            statusMessage: received >= total && total > 0
                ? '正在校验 SHA-256 完整性…'
                : '正在下载安装包…',
          );
        },
      );
      _cancelToken = null;
      state = state.copyWith(
        phase: AppUpdatePhase.readyToInstall,
        downloadedApkPath: path,
        receivedBytes: artifact.sizeBytes,
        totalBytes: artifact.sizeBytes,
        statusMessage: '校验通过，正在唤起系统安装器…',
        clearErrorMessage: true,
      );
      await installDownloadedApk();
    } on DioException catch (e) {
      _cancelToken = null;
      if (CancelToken.isCancel(e)) {
        state = state.copyWith(
          phase: AppUpdatePhase.available,
          receivedBytes: 0,
          statusMessage: '已取消下载',
          clearErrorMessage: true,
        );
        return;
      }
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: '下载失败：${_describeDioError(e)}',
        clearStatusMessage: true,
      );
    } on UpdateVerificationException catch (e) {
      _cancelToken = null;
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: e.message,
        clearDownloadedApkPath: true,
        clearStatusMessage: true,
      );
    } catch (e) {
      _cancelToken = null;
      state = state.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: '更新失败：$e',
        clearStatusMessage: true,
      );
    }
  }

  void cancelDownload() {
    _cancelToken?.cancel('user_cancelled');
    _cancelToken = null;
  }

  Future<void> installDownloadedApk() async {
    final apkPath = state.downloadedApkPath;
    if (apkPath == null || apkPath.isEmpty) return;
    final res = await _bridge.installApk(apkPath);
    switch (res.status) {
      case InstallApkStatus.launched:
        state = state.copyWith(
          phase: AppUpdatePhase.readyToInstall,
          statusMessage: '已唤起系统安装器，请按提示完成覆盖升级',
          clearErrorMessage: true,
        );
      case InstallApkStatus.needPermission:
        state = state.copyWith(
          phase: AppUpdatePhase.needPermission,
          statusMessage: '安装包已校验完成，请先允许“安装未知应用”权限',
          errorMessage: res.message,
        );
      case InstallApkStatus.unsupported:
      case InstallApkStatus.failed:
        state = state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: res.message ?? '无法唤起系统安装器',
          clearStatusMessage: true,
        );
    }
  }

  Future<bool> openInstallPermissionSettings() =>
      _bridge.openInstallPermissionSettings();

  Future<void> clearDownloadCache() async {
    await _bridge.clearUpdateCache();
    state = state.copyWith(
      clearDownloadedApkPath: true,
      receivedBytes: 0,
      phase: state.hasUpdate ? AppUpdatePhase.available : state.phase,
      statusMessage: '已清理本地更新安装包缓存',
      clearErrorMessage: true,
    );
  }

  String _describeDioError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.sendTimeout:
        return '连接更新服务器超时，请稍后重试';
      case DioExceptionType.badResponse:
        return '更新服务器返回 HTTP ${e.response?.statusCode ?? 0}';
      case DioExceptionType.connectionError:
        return '无法连接到更新服务器，请检查网络或证书';
      default:
        return e.message?.trim().isNotEmpty == true ? e.message!.trim() : '网络请求失败';
    }
  }
}
