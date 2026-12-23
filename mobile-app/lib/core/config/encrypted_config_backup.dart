import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/device_profile.dart';

const String kConfigBackupPrefix = 'U30CFG2:';
const String kLegacyConfigBackupPrefix = 'U30CFG1:';
const int _pbkdf2Iterations = 200000;
const int _minIterations = 10000;
const int _maxIterations = 2000000;
const int _saltBytes = 16;
const int _nonceBytes = 16;
const int _macBytes = 32;
const int _iterationsHeaderBytes = 4;

class ConfigBackupException implements Exception {
  const ConfigBackupException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Encrypted cross-phone configuration bundle. Never carries login passwords or bearer tokens.
class EncryptedConfigPayload {
  const EncryptedConfigPayload({
    required this.devices,
    this.updateManifestUrl,
    this.themeMode,
    this.bilingualConfig,
    this.exportedAt,
  });

  final List<DeviceProfile> devices;
  final String? updateManifestUrl;
  final String? themeMode;
  final Map<String, dynamic>? bilingualConfig;
  final String? exportedAt;

  Map<String, dynamic> toJson() => {
        'schemaVersion': 1,
        'exportedAt': exportedAt ?? DateTime.now().toUtc().toIso8601String(),
        'devices': devices.map((d) => d.toJson()).toList(),
        if (updateManifestUrl != null && updateManifestUrl!.trim().isNotEmpty)
          'updateManifestUrl': updateManifestUrl!.trim(),
        if (themeMode != null && themeMode!.trim().isNotEmpty)
          'themeMode': themeMode!.trim(),
        if (bilingualConfig != null && bilingualConfig!.isNotEmpty)
          'bilingualConfig': bilingualConfig,
      };

  static EncryptedConfigPayload fromJson(Map<String, dynamic> json) {
    final schema = (json['schemaVersion'] as num?)?.toInt() ?? 0;
    if (schema != 1) {
      throw ConfigBackupException('不支持的备份版本：schemaVersion=$schema');
    }
    final devices = <DeviceProfile>[];
    final rawDevices = json['devices'];
    if (rawDevices is List) {
      for (final item in rawDevices) {
        if (item is Map) {
          devices.add(DeviceProfile.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final rawBilingual = json['bilingualConfig'];
    return EncryptedConfigPayload(
      devices: List<DeviceProfile>.unmodifiable(devices),
      updateManifestUrl: json['updateManifestUrl']?.toString(),
      themeMode: json['themeMode']?.toString(),
      bilingualConfig: rawBilingual is Map
          ? Map<String, dynamic>.from(rawBilingual)
          : null,
      exportedAt: json['exportedAt']?.toString(),
    );
  }
}

Uint8List _pbkdf2HmacSha256({
  required List<int> password,
  required List<int> salt,
  required int iterations,
  required int dkLen,
}) {
  final hmac = Hmac(sha256, password);
  const hLen = 32;
  final blocks = (dkLen + hLen - 1) ~/ hLen;
  final out = BytesBuilder(copy: false);

  for (var block = 1; block <= blocks; block++) {
    final blockInput = Uint8List(salt.length + 4);
    blockInput.setRange(0, salt.length, salt);
    blockInput[salt.length] = (block >> 24) & 0xff;
    blockInput[salt.length + 1] = (block >> 16) & 0xff;
    blockInput[salt.length + 2] = (block >> 8) & 0xff;
    blockInput[salt.length + 3] = block & 0xff;

    var u = Uint8List.fromList(hmac.convert(blockInput).bytes);
    final t = Uint8List.fromList(u);
    for (var i = 1; i < iterations; i++) {
      u = Uint8List.fromList(hmac.convert(u).bytes);
      for (var j = 0; j < hLen; j++) {
        t[j] ^= u[j];
      }
    }
    out.add(t);
  }
  return Uint8List.fromList(out.toBytes().sublist(0, dkLen));
}

Uint8List _xorHmacCtr({
  required List<int> data,
  required List<int> encKey,
  required List<int> nonce,
}) {
  final hmac = Hmac(sha256, encKey);
  final out = Uint8List(data.length);
  var offset = 0;
  var counter = 0;
  final ctrBuf = Uint8List(nonce.length + 4);
  ctrBuf.setRange(0, nonce.length, nonce);

  while (offset < data.length) {
    ctrBuf[nonce.length] = (counter >> 24) & 0xff;
    ctrBuf[nonce.length + 1] = (counter >> 16) & 0xff;
    ctrBuf[nonce.length + 2] = (counter >> 8) & 0xff;
    ctrBuf[nonce.length + 3] = counter & 0xff;
    final stream = hmac.convert(ctrBuf).bytes;
    final chunk = min(stream.length, data.length - offset);
    for (var i = 0; i < chunk; i++) {
      out[offset + i] = data[offset + i] ^ stream[i];
    }
    offset += chunk;
    counter++;
  }
  return out;
}

bool _constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

void _validatePassphrase(String passphrase) {
  if (passphrase.length < 6 || passphrase.length > 64) {
    throw const ConfigBackupException('口令长度需在 6~64 位之间');
  }
}

/// Encrypts a config payload using `U30CFG2:` (PBKDF2-HMAC-SHA256 + HKDF-style
/// domain-separated HMAC-CTR + Encrypt-then-MAC over magic, version, iterations,
/// salt, nonce, and ciphertext).
String encryptConfigBackup(
  EncryptedConfigPayload payload,
  String passphrase, {
  int iterations = _pbkdf2Iterations,
}) {
  _validatePassphrase(passphrase);
  if (iterations < 1 || iterations > _maxIterations) {
    throw ConfigBackupException('迭代次数超出允许范围: $iterations');
  }
  final rng = Random.secure();
  final salt = Uint8List.fromList(List<int>.generate(_saltBytes, (_) => rng.nextInt(256)));
  final nonce = Uint8List.fromList(List<int>.generate(_nonceBytes, (_) => rng.nextInt(256)));
  final plain = utf8.encode(jsonEncode(payload.toJson()));
  final compressed = gzip.encode(plain);

  final master = _pbkdf2HmacSha256(
    password: utf8.encode(passphrase),
    salt: salt,
    iterations: iterations,
    dkLen: 32,
  );
  final encKey = Uint8List.fromList(
    Hmac(sha256, master).convert(utf8.encode('u30cfg2-enc')).bytes,
  );
  final macKey = Uint8List.fromList(
    Hmac(sha256, master).convert(utf8.encode('u30cfg2-mac')).bytes,
  );

  final cipher = _xorHmacCtr(data: compressed, encKey: encKey, nonce: nonce);
  final iterBuf = ByteData(_iterationsHeaderBytes)..setUint32(0, iterations, Endian.big);
  final headerAndBody = BytesBuilder(copy: false)
    ..add(utf8.encode(kConfigBackupPrefix))
    ..add(iterBuf.buffer.asUint8List())
    ..add(salt)
    ..add(nonce)
    ..add(cipher);
  final macInput = headerAndBody.toBytes();
  final mac = Hmac(sha256, macKey).convert(macInput).bytes;

  final full = BytesBuilder(copy: false)
    ..add(iterBuf.buffer.asUint8List())
    ..add(salt)
    ..add(nonce)
    ..add(cipher)
    ..add(mac);
  return '$kConfigBackupPrefix${base64UrlEncode(full.toBytes())}';
}

/// Verifies integrity and decrypts a `U30CFG2:...` (AAD-bound) or legacy
/// `U30CFG1:...` backup blob.
EncryptedConfigPayload decryptConfigBackup(
  String blob,
  String passphrase, {
  int iterations = 100000,
  bool allowCustomLowIterations = false,
}) {
  _validatePassphrase(passphrase);
  final trimmed = blob.trim().replaceAll(RegExp(r'\s+'), '');
  final isV2 = trimmed.startsWith(kConfigBackupPrefix);
  final isV1 = !isV2 && trimmed.startsWith(kLegacyConfigBackupPrefix);
  if (!isV2 && !isV1) {
    throw const ConfigBackupException('备份格式无效（应以 U30CFG2: 或 U30CFG1: 开头）');
  }
  final prefix = isV2 ? kConfigBackupPrefix : kLegacyConfigBackupPrefix;
  final Uint8List raw;
  try {
    raw = Uint8List.fromList(
      base64Url.decode(trimmed.substring(prefix.length)),
    );
  } on FormatException {
    throw const ConfigBackupException('备份内容编码已损坏');
  }

  final headerLen = isV2
      ? (_iterationsHeaderBytes + _saltBytes + _nonceBytes)
      : (_saltBytes + _nonceBytes);
  if (raw.length <= headerLen + _macBytes) {
    throw const ConfigBackupException('备份数据长度不足或已截断');
  }

  final int effectiveIterations;
  final Uint8List salt;
  final Uint8List nonce;
  final int macOffset = raw.length - _macBytes;
  final cipher = raw.sublist(headerLen, macOffset);
  final expectedMac = raw.sublist(macOffset);
  final Uint8List encKey;
  final Uint8List macKey;
  final Uint8List toMac;

  if (isV2) {
    effectiveIterations = ByteData.sublistView(raw, 0, _iterationsHeaderBytes)
        .getUint32(0, Endian.big);
    final minIter = allowCustomLowIterations ? 1 : _minIterations;
    if (effectiveIterations < minIter || effectiveIterations > _maxIterations) {
      throw const ConfigBackupException('备份迭代参数异常或超出安全范围');
    }
    salt = raw.sublist(_iterationsHeaderBytes, _iterationsHeaderBytes + _saltBytes);
    nonce = raw.sublist(_iterationsHeaderBytes + _saltBytes, headerLen);
    final master = _pbkdf2HmacSha256(
      password: utf8.encode(passphrase),
      salt: salt,
      iterations: effectiveIterations,
      dkLen: 32,
    );
    encKey = Uint8List.fromList(
      Hmac(sha256, master).convert(utf8.encode('u30cfg2-enc')).bytes,
    );
    macKey = Uint8List.fromList(
      Hmac(sha256, master).convert(utf8.encode('u30cfg2-mac')).bytes,
    );
    final aad = BytesBuilder(copy: false)
      ..add(utf8.encode(kConfigBackupPrefix))
      ..add(raw.sublist(0, macOffset));
    toMac = aad.toBytes();
  } else {
    effectiveIterations = iterations;
    salt = raw.sublist(0, _saltBytes);
    nonce = raw.sublist(_saltBytes, _saltBytes + _nonceBytes);
    final derived = _pbkdf2HmacSha256(
      password: utf8.encode(passphrase),
      salt: salt,
      iterations: effectiveIterations,
      dkLen: 64,
    );
    encKey = derived.sublist(0, 32);
    macKey = derived.sublist(32, 64);
    toMac = raw.sublist(0, macOffset);
  }

  final actualMac = Hmac(sha256, macKey).convert(toMac).bytes;
  if (!_constantTimeEquals(actualMac, expectedMac)) {
    throw const ConfigBackupException('口令错误或备份数据已被篡改');
  }

  final compressed = _xorHmacCtr(data: cipher, encKey: encKey, nonce: nonce);
  try {
    final plain = utf8.decode(gzip.decode(compressed));
    final decoded = jsonDecode(plain);
    if (decoded is! Map) {
      throw const ConfigBackupException('解密后的配置格式无效');
    }
    return EncryptedConfigPayload.fromJson(Map<String, dynamic>.from(decoded));
  } on ConfigBackupException {
    rethrow;
  } catch (_) {
    throw const ConfigBackupException('解密后的备份内容解析失败');
  }
}
