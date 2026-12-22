import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../../core/platform/platform_adapters.dart';
import 'bilingual_models.dart';
import 'bilingual_speak_models.dart';

const String _configMetaKey = 'global_bilingual_cfg_v1';
const String _googleApiKeySecret = 'global/bilingual/v1/google/apiKey';
const String _relaySecretPrefix = 'global/bilingual/v1/relay/';

final RegExp _modelSlugRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{1,79}$');
final RegExp _asciiControlRe = RegExp(r'[\x00-\x20\x7f]');

typedef UrlValidationResult = ({
  bool ok,
  String normalized,
  bool isOfficial,
  BilingualErrorKind? errorKind,
  String? errorMessage,
});

/// Validates and normalizes a Gemini Live endpoint origin.
/// Accepts ONLY `wss://` or `https://` (normalized to `wss://`), rejecting plaintext,
/// userinfo, query strings, fragments, non-root paths, localhost, private suffixes,
/// and raw IP literals.
UrlValidationResult validateAndNormalizeBaseUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || _asciiControlRe.hasMatch(trimmed)) {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: sanitizeBilingualError(BilingualErrorKind.invalidUrl),
    );
  }
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || !parsed.hasAuthority || parsed.host.isEmpty) {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: sanitizeBilingualError(BilingualErrorKind.invalidUrl),
    );
  }
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'wss' && scheme != 'https') {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: '仅允许 wss:// 或 https:// 安全地址',
    );
  }
  if (parsed.userInfo.isNotEmpty ||
      parsed.hasQuery ||
      parsed.hasFragment ||
      trimmed.contains('?') ||
      trimmed.contains('#')) {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: '地址禁止包含账号信息、查询参数或片段',
    );
  }
  if (parsed.path.isNotEmpty && parsed.path != '/') {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: '请仅填写服务域名 Origin（不含路径）',
    );
  }
  final host = parsed.host.toLowerCase();
  if (!_isAllowedPublicHostname(host)) {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: '禁止填写本地地址、私网域名或纯 IP 地址',
    );
  }
  if (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) {
    return (
      ok: false,
      normalized: '',
      isOfficial: false,
      errorKind: BilingualErrorKind.invalidUrl,
      errorMessage: sanitizeBilingualError(BilingualErrorKind.invalidUrl),
    );
  }
  final portSuffix =
      (parsed.hasPort && parsed.port != 443) ? ':${parsed.port}' : '';
  final normalized = 'wss://$host$portSuffix';
  return (
    ok: true,
    normalized: normalized,
    isOfficial: normalized == defaultGeminiBaseUrl,
    errorKind: null,
    errorMessage: null,
  );
}

bool _isAllowedPublicHostname(String host) {
  if (host.isEmpty ||
      host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.home.arpa') ||
      !host.contains('.')) {
    return false;
  }
  final bracketStripped =
      host.startsWith('[') && host.endsWith(']')
          ? host.substring(1, host.length - 1)
          : host;
  if (InternetAddress.tryParse(bracketStripped) != null) {
    return false;
  }
  return true;
}

/// Checks resolved IP addresses to defend custom relay domains against DNS rebinding.
bool isDisallowedIpAddress(InternetAddress address) {
  if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
    return true;
  }
  final raw = address.rawAddress;
  if (raw.length == 4) {
    return _isDisallowedIpv4(raw[0], raw[1], raw[2], raw[3]);
  }
  if (raw.length == 16) {
    final isUnspecified = raw.every((b) => b == 0);
    if (isUnspecified) return true;
    // IPv6 ULA fc00::/7
    if ((raw[0] & 0xfe) == 0xfc) return true;
    // IPv4-mapped IPv6 ::ffff:a.b.c.d
    final isV4Mapped = raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (isV4Mapped) {
      return _isDisallowedIpv4(raw[12], raw[13], raw[14], raw[15]);
    }
    return false;
  }
  return true;
}

bool _isDisallowedIpv4(int a, int b, int c, int d) {
  if (a == 0 || a == 10 || a == 127) return true; // 0/8, 10/8, 127/8
  if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT 100.64/10
  if (a == 169 && b == 254) return true; // link-local 169.254/16
  if (a == 172 && b >= 16 && b <= 31) return true; // RFC1918 172.16/12
  if (a == 192 && b == 168) return true; // RFC1918 192.168/16
  if (a == 192 && b == 0 && (c == 0 || c == 2)) return true;
  if (a == 198 && (b == 18 || b == 19)) return true; // benchmark
  if (a >= 224) return true; // multicast / reserved
  return false;
}

bool validateModelSlug(String raw) => _modelSlugRe.hasMatch(raw.trim());

String relayOriginId(String normalizedBaseUrl) {
  final digest = sha256.convert(utf8.encode(normalizedBaseUrl.toLowerCase()));
  return digest.toString().substring(0, 16);
}

String _secretKeyForOrigin(String normalizedBaseUrl) {
  if (normalizedBaseUrl == defaultGeminiBaseUrl) {
    return _googleApiKeySecret;
  }
  return '$_relaySecretPrefix${relayOriginId(normalizedBaseUrl)}/apiKey';
}

String sanitizeBilingualError(BilingualErrorKind kind) {
  switch (kind) {
    case BilingualErrorKind.missingKey:
      return '请先在同传设置中填写当前目标地址的 API Key';
    case BilingualErrorKind.invalidUrl:
      return '服务地址无效：仅支持公网 wss:// 或 https:// 域名 Origin';
    case BilingualErrorKind.invalidModel:
      return '模型名称格式无效（仅支持字母、数字、点、短横线与下划线）';
    case BilingualErrorKind.redirectBlocked:
      return '出于密钥安全策略，已拦截服务端 3xx 重定向';
    case BilingualErrorKind.tlsError:
      return 'TLS 证书校验失败，已拒绝不安全连接';
    case BilingualErrorKind.authFailed:
      return 'API Key 校验失败或无 Live 权限，请检查密钥配置';
    case BilingualErrorKind.networkError:
      return '无法连接 Gemini Live 服务，请检查网络或中转地址';
    case BilingualErrorKind.protocolError:
      return '同传服务协议响应异常，已停止本次会话';
    case BilingualErrorKind.unsupportedAudio:
      return '当前通话采样率不支持同传（仅支持 8k/16kHz）';
    case BilingualErrorKind.sessionExpired:
      return '会话或通话已变化，同传已立即断开并清空缓存';
    case BilingualErrorKind.routeUnverified:
      return '音频输出路由待确认，已暂停下行与耳语播放';
    case BilingualErrorKind.serverGoAway:
      return '服务端即将关闭连接，已受控结束本次同传';
    case BilingualErrorKind.queueOverflowDegraded:
      return '译音缓冲积压过高，已自动降级为仅显示双语字幕';
  }
}

/// Global isolated store keeping Gemini/relay credentials strictly separated
/// from router device tokens inside `SecureVault`.
class BilingualConfigStore {
  BilingualConfigStore(this._vault);

  final SecureVault _vault;

  Future<BilingualConfig> load() async {
    final raw = await _vault.readMetadata(_configMetaKey);
    String baseUrl = defaultGeminiBaseUrl;
    String modelSlug = defaultGeminiLiveModel;
    String peerLanguage = 'auto';
    String nativeLanguage = 'zh-Hans';
    double duckingRatio = 0.25;
    String speakTargetLanguage = defaultSpeakTargetLanguage;
    bool speakManualActivity = true;
    String relayAuthOrigin = '';

    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final urlCheck =
              validateAndNormalizeBaseUrl(decoded['baseUrl']?.toString() ?? '');
          if (urlCheck.ok) baseUrl = urlCheck.normalized;
          final m = decoded['modelSlug']?.toString().trim() ?? '';
          if (validateModelSlug(m)) modelSlug = m;
          final p = decoded['peerLanguage']?.toString() ?? 'auto';
          if (p.isNotEmpty && p.length <= 24) peerLanguage = p;
          final n = decoded['nativeLanguage']?.toString() ?? 'zh-Hans';
          if (n == 'zh-Hans' || n == 'zh-Hant') nativeLanguage = n;
          final d = decoded['duckingRatio'];
          if (d is num && d.isFinite) {
            duckingRatio = d.toDouble().clamp(0.10, 0.50);
          }
          final st = decoded['speakTargetLanguage']?.toString();
          if (st != null && isValidSpeakTargetLanguage(st)) {
            speakTargetLanguage = st.trim();
          }
          final sm = decoded['speakManualActivity'];
          if (sm is bool) speakManualActivity = sm;
          final authOrig = decoded['relayAuthorizedOrigin']?.toString() ?? '';
          if (authOrig.isNotEmpty) {
            final authCheck = validateAndNormalizeBaseUrl(authOrig);
            if (authCheck.ok && !authCheck.isOfficial) {
              relayAuthOrigin = authCheck.normalized;
            }
          }
        }
      } on FormatException {
        // Fall back to safe defaults on corrupted metadata.
      }
    }

    final gKey = await _vault.readSecret(_googleApiKeySecret);
    String? rKey;
    if (baseUrl != defaultGeminiBaseUrl && relayAuthOrigin == baseUrl) {
      rKey = await _vault.readSecret(_secretKeyForOrigin(baseUrl));
    }

    return BilingualConfig(
      baseUrl: baseUrl,
      modelSlug: modelSlug,
      peerLanguage: peerLanguage,
      nativeLanguage: nativeLanguage,
      duckingRatio: duckingRatio,
      speakTargetLanguage: speakTargetLanguage,
      speakManualActivity: speakManualActivity,
      hasGoogleKey: gKey != null && gKey.isNotEmpty,
      hasRelayKey: rKey != null && rKey.isNotEmpty,
      relayAuthorizedOrigin:
          (rKey != null && rKey.isNotEmpty) ? relayAuthOrigin : '',
    );
  }

  Future<({bool ok, BilingualConfig? config, String? errorMessage})> save({
    required String baseUrl,
    required String modelSlug,
    required String peerLanguage,
    required String nativeLanguage,
    required double duckingRatio,
    String? speakTargetLanguage,
    bool? speakManualActivity,
    String? newApiKey,
  }) async {
    final urlCheck = validateAndNormalizeBaseUrl(baseUrl);
    if (!urlCheck.ok) {
      return (ok: false, config: null, errorMessage: urlCheck.errorMessage);
    }
    final cleanModel = modelSlug.trim();
    if (!validateModelSlug(cleanModel)) {
      return (
        ok: false,
        config: null,
        errorMessage: sanitizeBilingualError(BilingualErrorKind.invalidModel),
      );
    }
    final cleanNative =
        nativeLanguage == 'zh-Hant' ? 'zh-Hant' : 'zh-Hans';
    final cleanPeer = peerLanguage.trim().isEmpty ? 'auto' : peerLanguage.trim();
    final cleanDuck = duckingRatio.clamp(0.10, 0.50);
    final current = await load();
    final cleanSpeakTarget = speakTargetLanguage != null
        ? normalizeSpeakTargetLanguage(speakTargetLanguage)
        : current.speakTargetLanguage;
    final cleanSpeakManual = speakManualActivity ?? current.speakManualActivity;
    final trimmedKey = newApiKey?.trim() ?? '';

    String relayAuthOrigin = '';
    if (urlCheck.isOfficial) {
      if (trimmedKey.isNotEmpty) {
        await _vault.writeSecret(_googleApiKeySecret, trimmedKey);
      }
    } else {
      final relayKeySlot = _secretKeyForOrigin(urlCheck.normalized);
      if (trimmedKey.isNotEmpty) {
        await _vault.writeSecret(relayKeySlot, trimmedKey);
        relayAuthOrigin = urlCheck.normalized;
      } else {
        final existingRelay = await _vault.readSecret(relayKeySlot);
        if (existingRelay != null && existingRelay.isNotEmpty) {
          relayAuthOrigin = urlCheck.normalized;
        }
      }
    }

    await _vault.writeMetadata(
      _configMetaKey,
      jsonEncode({
        'baseUrl': urlCheck.normalized,
        'modelSlug': cleanModel,
        'peerLanguage': cleanPeer,
        'nativeLanguage': cleanNative,
        'duckingRatio': cleanDuck,
        'speakTargetLanguage': cleanSpeakTarget,
        'speakManualActivity': cleanSpeakManual,
        'relayAuthorizedOrigin': relayAuthOrigin,
      }),
    );

    final loaded = await load();
    return (ok: true, config: loaded, errorMessage: null);
  }

  /// Resolves the credential strictly bound to `config.baseUrl`.
  /// Never returns Google's key for a custom relay or another relay's key.
  Future<String?> resolveApiKeyForTarget(BilingualConfig config) async {
    final check = validateAndNormalizeBaseUrl(config.baseUrl);
    if (!check.ok) return null;
    if (check.isOfficial) {
      final k = await _vault.readSecret(_googleApiKeySecret);
      return (k != null && k.isNotEmpty) ? k : null;
    }
    if (config.relayAuthorizedOrigin != check.normalized) {
      return null;
    }
    final k = await _vault.readSecret(_secretKeyForOrigin(check.normalized));
    return (k != null && k.isNotEmpty) ? k : null;
  }

  Future<BilingualConfig> clearKeyForOrigin(String baseUrl) async {
    final check = validateAndNormalizeBaseUrl(baseUrl);
    if (check.ok) {
      await _vault.deleteSecret(_secretKeyForOrigin(check.normalized));
      if (!check.isOfficial) {
        final current = await load();
        if (current.relayAuthorizedOrigin == check.normalized) {
          await _vault.writeMetadata(
            _configMetaKey,
            jsonEncode({
              'baseUrl': current.baseUrl,
              'modelSlug': current.modelSlug,
              'peerLanguage': current.peerLanguage,
              'nativeLanguage': current.nativeLanguage,
              'duckingRatio': current.duckingRatio,
              'speakTargetLanguage': current.speakTargetLanguage,
              'speakManualActivity': current.speakManualActivity,
              'relayAuthorizedOrigin': '',
            }),
          );
        }
      }
    }
    return load();
  }
}
