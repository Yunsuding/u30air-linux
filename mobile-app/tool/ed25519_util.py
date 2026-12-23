#!/usr/bin/env python3
"""Pure-Python RFC 8032 Ed25519 signing/verification & canonical manifest JSON.

Zero third-party dependencies so release scripts work identically across Windows,
Linux, and macOS offline checkouts.
"""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import secrets
from typing import Any

# RFC 8032 Section 5.1 constants for Ed25519
_P = 2**255 - 19
_L = 2**252 + 27742317777372353535851937790883648493
_D = (-121665 * pow(121666, _P - 2, _P)) % _P
_SQRT_M1 = pow(2, (_P - 1) // 4, _P)
_Q = _P


def _sha512(data: bytes) -> bytes:
    return hashlib.sha512(data).digest()


def _recover_x(y: int, sign: int) -> int | None:
    if y >= _P:
        return None
    x2 = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P) % _P
    if x2 == 0:
        return 0 if sign == 0 else None
    x = pow(x2, (_P + 3) // 8, _P)
    if (x * x - x2) % _P != 0:
        x = (x * _SQRT_M1) % _P
    if (x * x - x2) % _P != 0:
        return None
    if (x & 1) != sign:
        x = _P - x
    return x


_BY = (4 * pow(5, _P - 2, _P)) % _P
_BX = _recover_x(_BY, 0)
assert _BX is not None
_BASE = (_BX % _P, _BY % _P, 1, (_BX * _BY) % _P)
_IDENT = (0, 1, 1, 0)


def _point_add(p: tuple[int, int, int, int], q: tuple[int, int, int, int]) -> tuple[int, int, int, int]:
    x1, y1, z1, t1 = p
    x2, y2, z2, t2 = q
    a = ((y1 - x1) * (y2 - x2)) % _P
    b = ((y1 + x1) * (y2 + x2)) % _P
    c = (2 * t1 * t2 * _D) % _P
    d = (2 * z1 * z2) % _P
    e = (b - a) % _P
    f = (d - c) % _P
    g = (d + c) % _P
    h = (b + a) % _P
    return ((e * f) % _P, (g * h) % _P, (f * g) % _P, (e * h) % _P)


def _point_mul(s: int, p: tuple[int, int, int, int]) -> tuple[int, int, int, int]:
    q = _IDENT
    addend = p
    k = s
    while k > 0:
        if k & 1:
            q = _point_add(q, addend)
        addend = _point_add(addend, addend)
        k >>= 1
    return q


def _point_equal(p: tuple[int, int, int, int], q: tuple[int, int, int, int]) -> bool:
    if (p[0] * q[2] - q[0] * p[2]) % _P != 0:
        return False
    if (p[1] * q[2] - q[1] * p[2]) % _P != 0:
        return False
    return True


def _point_compress(p: tuple[int, int, int, int]) -> bytes:
    zinv = pow(p[2], _P - 2, _P)
    x = (p[0] * zinv) % _P
    y = (p[1] * zinv) % _P
    return (y | ((x & 1) << 255)).to_bytes(32, "little")


def _point_decompress(s: bytes) -> tuple[int, int, int, int] | None:
    if len(s) != 32:
        return None
    y = int.from_bytes(s, "little")
    sign = (y >> 255) & 1
    y &= (1 << 255) - 1
    x = _recover_x(y, sign)
    if x is None:
        return None
    return (x, y, 1, (x * y) % _P)


def _secret_expand(seed: bytes) -> tuple[int, bytes]:
    if len(seed) != 32:
        raise ValueError(f"Ed25519 seed must be 32 bytes, got {len(seed)}")
    h = _sha512(seed)
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return a, h[32:]


def generate_seed() -> bytes:
    return secrets.token_bytes(32)


def derive_public_key(seed: bytes) -> bytes:
    a, _ = _secret_expand(seed)
    return _point_compress(_point_mul(a, _BASE))


def sign(seed: bytes, message: bytes) -> bytes:
    a, prefix = _secret_expand(seed)
    pub = _point_compress(_point_mul(a, _BASE))
    r = int.from_bytes(_sha512(prefix + message), "little") % _L
    rs = _point_compress(_point_mul(r, _BASE))
    h = int.from_bytes(_sha512(rs + pub + message), "little") % _L
    s = (r + h * a) % _L
    return rs + s.to_bytes(32, "little")


def verify(public_key: bytes, message: bytes, signature: bytes) -> bool:
    if len(public_key) != 32 or len(signature) != 64:
        return False
    a_pt = _point_decompress(public_key)
    if a_pt is None:
        return False
    rs_bytes = signature[:32]
    r_pt = _point_decompress(rs_bytes)
    if r_pt is None:
        return False
    s = int.from_bytes(signature[32:], "little")
    if s >= _L:
        return False
    h = int.from_bytes(_sha512(rs_bytes + public_key + message), "little") % _L
    sb = _point_mul(s, _BASE)
    rhs = _point_add(r_pt, _point_mul(h, a_pt))
    return _point_equal(sb, rhs)


def canonical_manifest_bytes(manifest: dict[str, Any]) -> bytes:
    """Return canonical UTF-8 JSON bytes excluding top-level `signature`."""
    payload = {k: v for k, v in manifest.items() if k != "signature"}
    return json.dumps(
        payload,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode("utf-8")


def sign_manifest(manifest: dict[str, Any], seed: bytes) -> dict[str, Any]:
    signed = {k: v for k, v in manifest.items() if k != "signature"}
    sig = sign(seed, canonical_manifest_bytes(signed))
    signed["signature"] = {"alg": "ed25519", "sig": sig.hex()}
    return signed


def load_seed_hex_file(path: pathlib.Path) -> bytes:
    raw = path.read_text(encoding="utf-8").strip()
    if len(raw) != 64:
        raise ValueError(f"Expected 64-hex Ed25519 seed in {path}")
    return bytes.fromhex(raw)


def load_or_create_seed_file(path: pathlib.Path) -> tuple[bytes, bool]:
    if path.is_file():
        return load_seed_hex_file(path), False
    path.parent.mkdir(parents=True, exist_ok=True)
    seed = generate_seed()
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(seed.hex() + "\n")
    except Exception:
        if path.exists():
            path.unlink()
        raise
    return seed, True
