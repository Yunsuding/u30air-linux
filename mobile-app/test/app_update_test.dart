import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/config/app_build_info.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/more/more_page.dart';
import 'package:u30air_app/features/update/update_controller.dart';
import 'package:u30air_app/features/update/update_models.dart';
import 'package:u30air_app/features/update/update_service.dart';
import 'package:u30air_app/features/update/update_sheet.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this._handler);
  final Future<ResponseBody> Function(RequestOptions options) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _handler(options);

  @override
  void close({bool force = false}) {}
}

class _FakeUpdateBridge implements AppUpdateBridge {
  _FakeUpdateBridge({
    required this.cacheDir,
    this.installStatus = InstallApkStatus.launched,
  });

  final String cacheDir;
  final bool supported = true;
  final List<String> abis = const ['arm64-v8a'];
  InstallApkStatus installStatus;
  final List<String> installedPaths = [];
  int openSettingsCalls = 0;

  @override
  bool get isSupported => supported;

  @override
  Future<AppNativeInfo?> getAppInfo() async => AppNativeInfo(
        versionName: '1.2.4',
        buildNumber: 7,
        supportedAbis: abis,
        cacheDir: cacheDir,
        canRequestPackageInstalls: installStatus != InstallApkStatus.needPermission,
      );

  @override
  Future<bool> openInstallPermissionSettings() async {
    openSettingsCalls++;
    return true;
  }

  @override
  Future<InstallApkResult> installApk(String filePath) async {
    installedPaths.add(filePath);
    return InstallApkResult(
      status: installStatus,
      message: installStatus == InstallApkStatus.needPermission
          ? '请先允许安装未知应用'
          : null,
    );
  }

  @override
  Future<void> clearUpdateCache() async {}
}

class _FakeBrowserBridge implements ExternalBrowserBridge {
  _FakeBrowserBridge({this.enterpriseResult = true});

  bool enterpriseResult;
  final bool openUrlResult = true;
  final List<Uri> enterpriseCalls = [];
  final List<Uri> openUrlCalls = [];

  @override
  bool get isSupported => true;

  @override
  Future<bool> openUrl(Uri uri) async {
    openUrlCalls.add(uri);
    return openUrlResult;
  }

  @override
  Future<bool> openOhosEnterpriseManifest(Uri manifestHttpsUri) async {
    enterpriseCalls.add(manifestHttpsUri);
    return enterpriseResult;
  }
}

class _FakeConn extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(initialized: true);
}

UpdateManifest _sampleManifest({
  String version = '1.3.0',
  int? build,
  String? sha,
  int size = 12,
}) {
  final effectiveBuild = build ?? (AppBuildInfo.buildNumber + 1);
  final validSha = sha ?? sha256.convert(utf8.encode('hello-apk-ok')).toString();
  return UpdateManifest(
    schemaVersion: 1,
    appName: 'U30Air',
    version: version,
    buildNumber: effectiveBuild,
    minSupportedBuild: 1,
    publishedAt: '2026-12-22T15:00:00Z',
    releaseNotes: '1. 新增自动更新\n2. 提升稳定性',
    androidApks: {
      'arm64-v8a': UpdateArtifact(
        url: 'https://updates.example.test/app-updates/u30air-arm64.apk',
        sha256: validSha,
        sizeBytes: size,
        abi: 'arm64-v8a',
      ),
      'universal': UpdateArtifact(
        url: 'https://updates.example.test/app-updates/u30air-universal.apk',
        sha256: validSha,
        sizeBytes: size,
        abi: 'universal',
      ),
    },
    iosIpa: UpdateArtifact(
      url: 'https://updates.example.test/app-updates/u30air.ipa',
      sha256: validSha,
      sizeBytes: 1024,
    ),
    iosSidestoreSourceUrl: 'https://updates.example.test/app-updates/source.json',
    ohosHap: UpdateArtifact(
      url: 'https://updates.example.test/app-updates/u30air.hap',
      sha256: validSha,
      sizeBytes: 2048,
    ),
  );
}

void main() {
  test('semver and buildNumber comparison', () {
    expect(compareSemver('1.2.5', '1.2.4'), 1);
    expect(compareSemver('1.2.4', '1.2.4'), 0);
    expect(compareSemver('1.2.3', '1.2.4'), -1);
    expect(
      isRemoteVersionNewer(
        currentVersion: '1.2.5',
        currentBuild: 8,
        remoteVersion: '1.2.5',
        remoteBuild: 9,
      ),
      isTrue,
    );
    expect(
      isRemoteVersionNewer(
        currentVersion: '1.2.5',
        currentBuild: 8,
        remoteVersion: '1.3.0',
        remoteBuild: 8,
      ),
      isTrue,
    );
    expect(
      isRemoteVersionNewer(
        currentVersion: '1.2.5',
        currentBuild: 8,
        remoteVersion: '1.2.4',
        remoteBuild: 7,
      ),
      isFalse,
    );
  });

  test('ABI selection and same-origin HTTPS validation', () {
    final m = _sampleManifest();
    expect(
      selectBestAndroidArtifact(m.androidApks, const ['x86_64', 'arm64-v8a'])?.abi,
      'arm64-v8a',
    );
    expect(
      selectBestAndroidArtifact(m.androidApks, const ['mips'])?.abi,
      'universal',
    );
    final base = Uri.parse('https://updates.example.test/app-updates/manifest.json');
    expect(
      isSafeArtifactUrl(base, 'https://updates.example.test/app-updates/a.apk'),
      isTrue,
    );
    expect(
      isSafeArtifactUrl(base, 'https://evil.example.test/app-updates/a.apk'),
      isFalse,
    );
    expect(
      isSafeArtifactUrl(base, 'http://updates.example.test/app-updates/a.apk'),
      isFalse,
    );
  });

  test('downloadAndVerifyApk verifies SHA-256 and deletes tampered file', () async {
    final tmp = await Directory.systemTemp.createTemp('u30_upd_test_');
    addTearDown(() => tmp.delete(recursive: true));

    final goodBytes = Uint8List.fromList(utf8.encode('hello-apk-ok'));
    final badBytes = Uint8List.fromList(utf8.encode('tampered-apk'));
    final goodSha = sha256.convert(goodBytes).toString();
    final manifestUri = Uri.parse('https://updates.example.test/app-updates/manifest.json');
    final art = UpdateArtifact(
      url: 'https://updates.example.test/app-updates/u30air.apk',
      sha256: goodSha,
      sizeBytes: goodBytes.length,
      abi: 'arm64-v8a',
    );

    final badDio = Dio()
      ..httpClientAdapter = _FakeAdapter(
        (_) async => ResponseBody.fromBytes(badBytes, 200),
      );
    final badSvc = AppUpdateService(dio: badDio);
    await expectLater(
      badSvc.downloadAndVerifyApk(
        manifestUri: manifestUri,
        artifact: art,
        cacheDir: tmp.path,
      ),
      throwsA(isA<UpdateVerificationException>()),
    );
    expect(tmp.listSync(), isEmpty);

    final goodDio = Dio()
      ..httpClientAdapter = _FakeAdapter(
        (_) async => ResponseBody.fromBytes(goodBytes, 200),
      );
    final goodSvc = AppUpdateService(dio: goodDio);
    final path = await goodSvc.downloadAndVerifyApk(
      manifestUri: manifestUri,
      artifact: art,
      cacheDir: tmp.path,
    );
    expect(File(path).existsSync(), isTrue);
    expect(await File(path).readAsBytes(), goodBytes);
  });

  test('controller checks update, downloads APK, handles permission and ignore', () async {
    final tmp = await Directory.systemTemp.createTemp('u30_upd_ctrl_');
    addTearDown(() => tmp.delete(recursive: true));

    final apkBytes = Uint8List.fromList(utf8.encode('hello-apk-ok'));
    final apkSha = sha256.convert(apkBytes).toString();
    final manifestJson = {
      'schemaVersion': 1,
      'appName': 'U30Air',
      'version': '1.3.0',
      'buildNumber': AppBuildInfo.buildNumber + 1,
      'minSupportedBuild': 1,
      'publishedAt': '2026-12-22T15:00:00Z',
      'releaseNotes': 'Update notes',
      'platforms': {
        'android': {
          'apks': {
            'arm64-v8a': {
              'url': 'https://updates.example.test/app-updates/u30air-v1.3.0.apk',
              'sha256': apkSha,
              'size': apkBytes.length,
            },
          },
        },
      },
    };
    final dio = Dio()
      ..httpClientAdapter = _FakeAdapter((opts) async {
        if (opts.uri.path.endsWith('.json')) {
          return ResponseBody.fromString(
            jsonEncode(manifestJson),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        return ResponseBody.fromBytes(apkBytes, 200);
      });
    final bridge = _FakeUpdateBridge(
      cacheDir: tmp.path,
      installStatus: InstallApkStatus.needPermission,
    );
    final vault = InMemorySecureVault();
    await vault.writeMetadata(
      'u30_upd_url',
      'https://updates.example.test/app-updates/manifest.json',
    );

    final container = ProviderContainer(
      overrides: [
        secureVaultProvider.overrideWithValue(vault),
        appUpdateBridgeProvider.overrideWithValue(bridge),
        appUpdateServiceProvider.overrideWithValue(AppUpdateService(dio: dio)),
        currentPlatformKindProvider.overrideWithValue(UpdatePlatformKind.android),
      ],
    );
    addTearDown(container.dispose);

    await container.read(appUpdateProvider.notifier).initialize();
    var st = container.read(appUpdateProvider);
    expect(st.phase, AppUpdatePhase.available);
    expect(st.hasUnignoredUpdate, isTrue);

    await container.read(appUpdateProvider.notifier).downloadAndInstallAndroid();
    st = container.read(appUpdateProvider);
    expect(st.phase, AppUpdatePhase.needPermission);
    expect(bridge.installedPaths.length, 1);

    bridge.installStatus = InstallApkStatus.launched;
    await container.read(appUpdateProvider.notifier).installDownloadedApk();
    st = container.read(appUpdateProvider);
    expect(st.phase, AppUpdatePhase.readyToInstall);

    await container.read(appUpdateProvider.notifier).ignoreAvailableUpdate();
    expect(container.read(appUpdateProvider).hasUnignoredUpdate, isFalse);
  });

  testWidgets('MorePage update entry opens sheet cleanly on 360x740 for iOS and OHOS',
      (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final manifest = _sampleManifest();
    final dio = Dio()
      ..httpClientAdapter = _FakeAdapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({
            'schemaVersion': 1,
            'appName': 'U30Air',
            'version': manifest.version,
            'buildNumber': manifest.buildNumber,
            'minSupportedBuild': 1,
            'publishedAt': manifest.publishedAt,
            'releaseNotes': manifest.releaseNotes,
            'platforms': {
              'ios': {
                'ipa': {
                  'url': manifest.iosIpa!.url,
                  'sha256': manifest.iosIpa!.sha256,
                  'size': manifest.iosIpa!.sizeBytes,
                },
                'sidestoreSourceUrl': manifest.iosSidestoreSourceUrl,
              },
              'ohos': {
                'hap': {
                  'url': manifest.ohosHap!.url,
                  'sha256': manifest.ohosHap!.sha256,
                  'size': manifest.ohosHap!.sizeBytes,
                },
              },
            },
          }),
          200,
        ),
      );
    final vault = InMemorySecureVault();
    await vault.writeMetadata(
      'u30_upd_url',
      'https://updates.example.test/app-updates/manifest.json',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          connectionProvider.overrideWith(_FakeConn.new),
          secureVaultProvider.overrideWithValue(vault),
          appUpdateServiceProvider.overrideWithValue(AppUpdateService(dio: dio)),
          currentPlatformKindProvider.overrideWithValue(UpdatePlatformKind.ios),
        ],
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
      find.text('检查更新'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('检查更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();

    expect(find.text('应用更新'), findsOneWidget);
    expect(find.text('浏览器下载 IPA'), findsOneWidget);
    expect(find.text('复制 SideStore 源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OHOS update sheet shows hdc guidance', (tester) async {
    final m = _sampleManifest();
    final dio = Dio()
      ..httpClientAdapter = _FakeAdapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({
            'schemaVersion': 1,
            'appName': 'U30Air',
            'version': m.version,
            'buildNumber': m.buildNumber,
            'minSupportedBuild': 1,
            'publishedAt': m.publishedAt,
            'releaseNotes': m.releaseNotes,
            'platforms': {
              'ohos': {
                'hap': {
                  'url': m.ohosHap!.url,
                  'sha256': m.ohosHap!.sha256,
                  'size': m.ohosHap!.sizeBytes,
                },
              },
            },
          }),
          200,
        ),
      );
    final vault = InMemorySecureVault();
    await vault.writeMetadata(
      'u30_upd_url',
      'https://updates.example.test/app-updates/manifest.json',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          appUpdateServiceProvider.overrideWithValue(AppUpdateService(dio: dio)),
          currentPlatformKindProvider.overrideWithValue(UpdatePlatformKind.ohos),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (ctx, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () => showAppUpdateSheet(ctx, ref),
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.textContaining('hdc install -r'), findsOneWidget);
    expect(find.text('复制 HAP 链接'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('UpdateManifest parses OHOS enterprise URLs and validates deep link', () {
    final base = Uri.parse('https://updates.example.test/app-updates/manifest.json');
    final parsed = UpdateManifest.fromJson({
      'schemaVersion': 1,
      'appName': 'U30Air',
      'version': '1.2.9',
      'buildNumber': 12,
      'minSupportedBuild': 1,
      'publishedAt': '2026-12-23T00:00:00Z',
      'releaseNotes': 'OTA test',
      'platforms': {
        'ohos': {
          'hap': {
            'url': 'https://updates.example.test/app-updates/u30air.hap',
            'sha256': sha256.convert(utf8.encode('hap')).toString(),
            'size': 2048,
          },
          'enterpriseManifestUrl':
              'https://updates.example.test/app-updates/ohos-manifest.json5',
          'installPageUrl':
              'https://updates.example.test/app-updates/ohos-install.html',
        },
      },
    });
    expect(
      parsed.ohosEnterpriseManifestUrl,
      'https://updates.example.test/app-updates/ohos-manifest.json5',
    );
    expect(
      parsed.ohosInstallPageUrl,
      'https://updates.example.test/app-updates/ohos-install.html',
    );
    final dl = buildOhosEnterpriseDeepLink(
      manifestUri: base,
      enterpriseManifestUrl: parsed.ohosEnterpriseManifestUrl!,
    );
    expect(dl, isNotNull);
    expect(dl!.scheme, 'store');
    expect(dl.host, 'enterprise');
    expect(dl.path, '/manifest');
    expect(
      dl.queryParameters['url'],
      'https://updates.example.test/app-updates/ohos-manifest.json5',
    );
    expect(
      buildOhosEnterpriseDeepLink(
        manifestUri: base,
        enterpriseManifestUrl: 'https://evil.example.test/ohos-manifest.json5',
      ),
      isNull,
    );
    expect(
      buildOhosEnterpriseDeepLink(
        manifestUri: base,
        enterpriseManifestUrl: 'http://updates.example.test/ohos-manifest.json5',
      ),
      isNull,
    );
    expect(
      buildOhosEnterpriseDeepLink(
        manifestUri: base,
        enterpriseManifestUrl: 'https://updates.example.test/app-updates/not-json5.txt',
      ),
      isNull,
    );
  });

  testWidgets(
      'OHOS update sheet launches enterprise manifest and falls back to install page',
      (tester) async {
    final m = _sampleManifest();
    final browser = _FakeBrowserBridge(enterpriseResult: true);
    final dio = Dio()
      ..httpClientAdapter = _FakeAdapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({
            'schemaVersion': 1,
            'appName': 'U30Air',
            'version': m.version,
            'buildNumber': m.buildNumber,
            'minSupportedBuild': 1,
            'publishedAt': m.publishedAt,
            'releaseNotes': m.releaseNotes,
            'platforms': {
              'ohos': {
                'hap': {
                  'url': m.ohosHap!.url,
                  'sha256': m.ohosHap!.sha256,
                  'size': m.ohosHap!.sizeBytes,
                },
                'enterpriseManifestUrl':
                    'https://updates.example.test/app-updates/ohos-manifest.json5',
                'installPageUrl':
                    'https://updates.example.test/app-updates/ohos-install.html',
              },
            },
          }),
          200,
        ),
      );
    final vault = InMemorySecureVault();
    await vault.writeMetadata(
      'u30_upd_url',
      'https://updates.example.test/app-updates/manifest.json',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          appUpdateServiceProvider.overrideWithValue(AppUpdateService(dio: dio)),
          externalBrowserBridgeProvider.overrideWithValue(browser),
          currentPlatformKindProvider.overrideWithValue(UpdatePlatformKind.ohos),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (ctx, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () => showAppUpdateSheet(ctx, ref),
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('立即在线安装更新'), findsOneWidget);
    expect(find.text('浏览器安装页'), findsOneWidget);

    await tester.tap(find.text('立即在线安装更新'));
    await tester.pumpAndSettle();
    expect(browser.enterpriseCalls.length, 1);
    expect(
      browser.enterpriseCalls.first.toString(),
      'https://updates.example.test/app-updates/ohos-manifest.json5',
    );
    expect(browser.openUrlCalls, isEmpty);

    // Simulate deep link failure -> must fall back to opening installPageUrl.
    browser.enterpriseResult = false;
    await tester.tap(find.text('立即在线安装更新'));
    await tester.pumpAndSettle();
    expect(browser.enterpriseCalls.length, 2);
    expect(browser.openUrlCalls.length, 1);
    expect(
      browser.openUrlCalls.first.toString(),
      'https://updates.example.test/app-updates/ohos-install.html',
    );
    expect(tester.takeException(), isNull);
  });
}
