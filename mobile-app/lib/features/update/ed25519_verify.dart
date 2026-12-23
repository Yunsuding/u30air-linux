import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

// RFC 8032 Section 5.1 constants for Ed25519.
final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
final BigInt _l = (BigInt.one << 252) +
    BigInt.parse('27742317777372353535851937790883648493');
final BigInt _d = _mod((-BigInt.from(121665)) * _modInverse(BigInt.from(121666)));
final BigInt _sqrtM1 = BigInt.from(2).modPow((_p - BigInt.one) ~/ BigInt.from(4), _p);

BigInt _mod(BigInt v) {
  final r = v % _p;
  return r.isNegative ? r + _p : r;
}

BigInt _modInverse(BigInt v) => _mod(v).modPow(_p - BigInt.two, _p);

BigInt _decodeLittleEndian(List<int> bytes) {
  var result = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    result = (result << 8) | BigInt.from(bytes[i] & 0xff);
  }
  return result;
}

class _ExtPoint {
  const _ExtPoint(this.x, this.y, this.z, this.t);
  final BigInt x;
  final BigInt y;
  final BigInt z;
  final BigInt t;

  static final _ExtPoint identity =
      _ExtPoint(BigInt.zero, BigInt.one, BigInt.one, BigInt.zero);

  static final _ExtPoint base = () {
    final by = _mod(BigInt.from(4) * _modInverse(BigInt.from(5)));
    final bx = _recoverX(by, 0)!;
    return _ExtPoint(bx, by, BigInt.one, _mod(bx * by));
  }();
}

BigInt? _recoverX(BigInt y, int sign) {
  if (y < BigInt.zero || y >= _p) return null;
  final y2 = _mod(y * y);
  final num = _mod(y2 - BigInt.one);
  final den = _mod(_d * y2 + BigInt.one);
  final x2 = _mod(num * _modInverse(den));
  if (x2 == BigInt.zero) {
    return sign == 0 ? BigInt.zero : null;
  }
  var x = x2.modPow((_p + BigInt.from(3)) ~/ BigInt.from(8), _p);
  if (_mod(x * x - x2) != BigInt.zero) {
    x = _mod(x * _sqrtM1);
  }
  if (_mod(x * x - x2) != BigInt.zero) return null;
  if ((x.isOdd ? 1 : 0) != sign) {
    x = _p - x;
  }
  return x;
}

_ExtPoint _pointAdd(_ExtPoint p, _ExtPoint q) {
  final a = _mod((p.y - p.x) * (q.y - q.x));
  final b = _mod((p.y + p.x) * (q.y + q.x));
  final c = _mod(BigInt.two * p.t * q.t * _d);
  final d = _mod(BigInt.two * p.z * q.z);
  final e = _mod(b - a);
  final f = _mod(d - c);
  final g = _mod(d + c);
  final h = _mod(b + a);
  return _ExtPoint(
    _mod(e * f),
    _mod(g * h),
    _mod(f * g),
    _mod(e * h),
  );
}

_ExtPoint _pointMul(BigInt scalar, _ExtPoint p) {
  var q = _ExtPoint.identity;
  var addend = p;
  var k = scalar;
  while (k > BigInt.zero) {
    if (k.isOdd) {
      q = _pointAdd(q, addend);
    }
    addend = _pointAdd(addend, addend);
    k >>= 1;
  }
  return q;
}

bool _pointEqual(_ExtPoint p, _ExtPoint q) {
  return _mod(p.x * q.z - q.x * p.z) == BigInt.zero &&
      _mod(p.y * q.z - q.y * p.z) == BigInt.zero;
}

_ExtPoint? _decodePoint(Uint8List bytes) {
  if (bytes.length != 32) return null;
  final raw = _decodeLittleEndian(bytes);
  final sign = ((bytes[31] >> 7) & 1);
  final y = raw & ((BigInt.one << 255) - BigInt.one);
  final x = _recoverX(y, sign);
  if (x == null) return null;
  return _ExtPoint(x, y, BigInt.one, _mod(x * y));
}

/// Strictly verifies a raw RFC 8032 Ed25519 signature (32B pubkey, 64B sig).
bool verifyEd25519({
  required Uint8List publicKey,
  required Uint8List message,
  required Uint8List signature,
}) {
  if (publicKey.length != 32 || signature.length != 64) return false;
  final aPt = _decodePoint(publicKey);
  if (aPt == null) return false;
  final rBytes = Uint8List.sublistView(signature, 0, 32);
  final rPt = _decodePoint(rBytes);
  if (rPt == null) return false;
  final s = _decodeLittleEndian(Uint8List.sublistView(signature, 32, 64));
  if (s >= _l) return false;

  final digestInput = BytesBuilder(copy: false)
    ..add(rBytes)
    ..add(publicKey)
    ..add(message);
  final h = _decodeLittleEndian(sha512.convert(digestInput.toBytes()).bytes) % _l;

  final lhs = _pointMul(s, _ExtPoint.base);
  final rhs = _pointAdd(rPt, _pointMul(h, aPt));
  return _pointEqual(lhs, rhs);
}

Uint8List? tryDecodeHex(String hex) {
  final clean = hex.trim();
  if (clean.isEmpty || clean.length.isOdd) return null;
  if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(clean)) return null;
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

dynamic _canonicalize(dynamic value) {
  if (value is Map) {
    final sortedKeys = value.keys.map((k) => k.toString()).toList()..sort();
    final out = <String, dynamic>{};
    for (final k in sortedKeys) {
      out[k] = _canonicalize(value[k]);
    }
    return out;
  }
  if (value is List) {
    return value.map(_canonicalize).toList();
  }
  return value;
}

/// Encodes [manifest] identically to Python
/// `json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False)`
/// while omitting top-level `"signature"`.
Uint8List canonicalManifestJsonBytes(Map<String, dynamic> manifest) {
  final filtered = <String, dynamic>{};
  for (final entry in manifest.entries) {
    if (entry.key == 'signature') continue;
    filtered[entry.key] = _canonicalize(entry.value);
  }
  final sortedKeys = filtered.keys.toList()..sort();
  final ordered = <String, dynamic>{};
  for (final k in sortedKeys) {
    ordered[k] = filtered[k];
  }
  return Uint8List.fromList(utf8.encode(jsonEncode(ordered)));
}

/// Verifies `manifest["signature"] = {"alg":"ed25519","sig":"<128-hex>"}`.
bool verifySignedManifestJson({
  required Map<String, dynamic> manifest,
  required String publicKeyHex,
}) {
  final pub = tryDecodeHex(publicKeyHex);
  if (pub == null || pub.length != 32) return false;
  final sigNode = manifest['signature'];
  if (sigNode is! Map) return false;
  final alg = sigNode['alg']?.toString().trim().toLowerCase() ?? '';
  if (alg != 'ed25519') return false;
  final sigHex = sigNode['sig']?.toString() ?? '';
  final sig = tryDecodeHex(sigHex);
  if (sig == null || sig.length != 64) return false;
  return verifyEd25519(
    publicKey: pub,
    message: canonicalManifestJsonBytes(manifest),
    signature: sig,
  );
}
