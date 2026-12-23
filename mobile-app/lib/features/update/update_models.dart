import 'dart:io';

import 'package:flutter/foundation.dart';

enum UpdatePlatformKind { android, ios, ohos, other }

UpdatePlatformKind detectCurrentPlatformKind() {
  if (kIsWeb) return UpdatePlatformKind.other;
  if (Platform.operatingSystem == 'ohos') return UpdatePlatformKind.ohos;
  if (Platform.isAndroid) return UpdatePlatformKind.android;
  if (Platform.isIOS) return UpdatePlatformKind.ios;
  return UpdatePlatformKind.other;
}

final RegExp _sha256HexRe = RegExp(r'^[0-9a-fA-F]{64}$');
final RegExp _semverCoreRe = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)');

bool isValidSha256Hex(String value) => _sha256HexRe.hasMatch(value.trim());

Uri? validateUpdateManifestUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

bool isSameOriginHttps(Uri manifestUri, Uri targetUri) {
  if (manifestUri.scheme.toLowerCase() != 'https' ||
      targetUri.scheme.toLowerCase() != 'https') {
    return false;
  }
  if (!targetUri.hasAuthority ||
      targetUri.host.isEmpty ||
      targetUri.userInfo.isNotEmpty) {
    return false;
  }
  final mPort = manifestUri.hasPort ? manifestUri.port : 443;
  final tPort = targetUri.hasPort ? targetUri.port : 443;
  return manifestUri.host.toLowerCase() == targetUri.host.toLowerCase() &&
      mPort == tPort;
}

bool isSafeArtifactUrl(Uri manifestUri, String rawUrl) {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null) return false;
  return isSameOriginHttps(manifestUri, uri);
}

Uri? buildOhosEnterpriseDeepLink({
  required Uri manifestUri,
  required String enterpriseManifestUrl,
}) {
  final trimmed = enterpriseManifestUrl.trim();
  if (!isSafeArtifactUrl(manifestUri, trimmed)) return null;
  final target = Uri.tryParse(trimmed);
  if (target == null || !target.path.toLowerCase().endsWith('.json5')) {
    return null;
  }
  final encoded = Uri.encodeQueryComponent(trimmed);
  return Uri.parse('store://enterprise/manifest?url=$encoded');
}

int compareSemver(String a, String b) {
  final ma = _semverCoreRe.firstMatch(a.trim());
  final mb = _semverCoreRe.firstMatch(b.trim());
  if (ma == null || mb == null) {
    return a.trim().compareTo(b.trim());
  }
  for (var i = 1; i <= 3; i++) {
    final na = int.parse(ma.group(i)!);
    final nb = int.parse(mb.group(i)!);
    if (na != nb) return na.compareTo(nb);
  }
  return 0;
}

bool isRemoteVersionNewer({
  required String currentVersion,
  required int currentBuild,
  required String remoteVersion,
  required int remoteBuild,
}) {
  if (remoteBuild > currentBuild) return true;
  if (remoteBuild < currentBuild) return false;
  return compareSemver(remoteVersion, currentVersion) > 0;
}

class UpdateArtifact {
  const UpdateArtifact({
    required this.url,
    required this.sha256,
    required this.sizeBytes,
    this.abi,
  });

  final String url;
  final String sha256;
  final int sizeBytes;
  final String? abi;

  String get shortSha256 =>
      sha256.length >= 12 ? sha256.substring(0, 12) : sha256;

  String get fileName {
    final uri = Uri.tryParse(url);
    final seg = uri?.pathSegments.isNotEmpty == true ? uri!.pathSegments.last : '';
    final cleaned = seg.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    return cleaned.isEmpty ? 'u30air-update.bin' : cleaned;
  }

  static UpdateArtifact? fromJson(Object? raw, {String? abi}) {
    if (raw is! Map) return null;
    final url = raw['url']?.toString().trim() ?? '';
    final sha = raw['sha256']?.toString().trim().toLowerCase() ?? '';
    final size = (raw['size'] as num?)?.toInt() ?? 0;
    if (url.isEmpty || !isValidSha256Hex(sha) || size <= 0) {
      return null;
    }
    return UpdateArtifact(
      url: url,
      sha256: sha,
      sizeBytes: size,
      abi: abi,
    );
  }
}

class UpdateManifest {
  const UpdateManifest({
    required this.schemaVersion,
    required this.appName,
    required this.version,
    required this.buildNumber,
    required this.minSupportedBuild,
    required this.publishedAt,
    required this.releaseNotes,
    this.androidApks = const {},
    this.iosIpa,
    this.iosSidestoreSourceUrl,
    this.ohosHap,
    this.ohosEnterpriseManifestUrl,
    this.ohosInstallPageUrl,
  });

  final int schemaVersion;
  final String appName;
  final String version;
  final int buildNumber;
  final int minSupportedBuild;
  final String publishedAt;
  final String releaseNotes;
  final Map<String, UpdateArtifact> androidApks;
  final UpdateArtifact? iosIpa;
  final String? iosSidestoreSourceUrl;
  final UpdateArtifact? ohosHap;
  final String? ohosEnterpriseManifestUrl;
  final String? ohosInstallPageUrl;

  String get versionKey => '$version+$buildNumber';
  String get displayVersion => version.startsWith('v') ? version : 'v$version';

  static UpdateManifest fromJson(Map<String, dynamic> json) {
    final schema = (json['schemaVersion'] as num?)?.toInt() ?? 0;
    if (schema != 1) {
      throw FormatException('不支持的更新清单版本：schemaVersion=$schema');
    }
    final version = json['version']?.toString().trim() ?? '';
    final buildNumber = (json['buildNumber'] as num?)?.toInt() ?? 0;
    if (version.isEmpty || buildNumber < 1) {
      throw const FormatException('更新清单缺少有效的 version 或 buildNumber');
    }
    final platformsRaw = json['platforms'];
    final platforms =
        platformsRaw is Map ? Map<String, dynamic>.from(platformsRaw) : const {};

    final androidMap = <String, UpdateArtifact>{};
    final androidRaw = platforms['android'];
    if (androidRaw is Map && androidRaw['apks'] is Map) {
      final apksRaw = Map<String, dynamic>.from(androidRaw['apks'] as Map);
      for (final entry in apksRaw.entries) {
        final art = UpdateArtifact.fromJson(entry.value, abi: entry.key);
        if (art != null) {
          androidMap[entry.key] = art;
        }
      }
    }

    UpdateArtifact? iosIpa;
    String? sidestoreUrl;
    final iosRaw = platforms['ios'];
    if (iosRaw is Map) {
      iosIpa = UpdateArtifact.fromJson(iosRaw['ipa']);
      final src = iosRaw['sidestoreSourceUrl']?.toString().trim() ?? '';
      if (src.isNotEmpty) {
        sidestoreUrl = src;
      }
    }

    UpdateArtifact? ohosHap;
    String? ohosEnterpriseManifestUrl;
    String? ohosInstallPageUrl;
    final ohosRaw = platforms['ohos'];
    if (ohosRaw is Map) {
      ohosHap = UpdateArtifact.fromJson(ohosRaw['hap']);
      final ent = ohosRaw['enterpriseManifestUrl']?.toString().trim() ?? '';
      if (ent.isNotEmpty) {
        ohosEnterpriseManifestUrl = ent;
      }
      final inst = ohosRaw['installPageUrl']?.toString().trim() ?? '';
      if (inst.isNotEmpty) {
        ohosInstallPageUrl = inst;
      }
    }

    return UpdateManifest(
      schemaVersion: schema,
      appName: json['appName']?.toString().trim() ?? 'U30Air',
      version: version,
      buildNumber: buildNumber,
      minSupportedBuild: ((json['minSupportedBuild'] as num?)?.toInt() ?? 1)
          .clamp(1, 1 << 30),
      publishedAt: json['publishedAt']?.toString().trim() ?? '',
      releaseNotes: json['releaseNotes']?.toString().trim() ?? '',
      androidApks: Map<String, UpdateArtifact>.unmodifiable(androidMap),
      iosIpa: iosIpa,
      iosSidestoreSourceUrl: sidestoreUrl,
      ohosHap: ohosHap,
      ohosEnterpriseManifestUrl: ohosEnterpriseManifestUrl,
      ohosInstallPageUrl: ohosInstallPageUrl,
    );
  }
}

UpdateArtifact? selectBestAndroidArtifact(
  Map<String, UpdateArtifact> apks,
  List<String> supportedAbis,
) {
  if (apks.isEmpty) return null;
  for (final abi in supportedAbis) {
    final trimmed = abi.trim();
    if (trimmed.isNotEmpty && apks.containsKey(trimmed)) {
      return apks[trimmed];
    }
  }
  if (apks.containsKey('universal')) return apks['universal'];
  if (supportedAbis.isEmpty && apks.containsKey('arm64-v8a')) {
    return apks['arm64-v8a'];
  }
  return null;
}

String formatUpdateSize(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
