#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Cryptographic primitives for Phase 3 VoWiFi (zero third-party pip packages):
- OpenSSL libcrypto ctypes bindings with explicit 64-bit argtypes/restype (AES-ECB/CBC/GCM)
- RFC 4434 / RFC 3566 AES-XCBC-PRF-128 & AES-XCBC-MAC-96
- RFC 7296 IKEv2 PRF, PRF+, and Integrity transforms
- RFC 2409 / 3526 MODP DH (Groups 2, 14, 15, 16) and RFC 5903 ECP (Groups 19, 20)
- RFC 4187 Appendix A FIPS 186-2 SHA-1 PRF (raw single-block compression, no SHA-1 padding)
- RFC 5448 EAP-AKA' KDF (CK', IK', K_encr, K_aut, K_re, MSK, EMSK)
"""

import ctypes
import ctypes.util
import hashlib
import hmac
import os
import secrets
import struct
import sys
from pathlib import Path

_LIBCRYPTO = None
_LIBCRYPTO_PATH = ""
_LIBCRYPTO_ERR = ""

EVP_CTRL_GCM_SET_IVLEN = 0x09
EVP_CTRL_GCM_GET_TAG = 0x10
EVP_CTRL_GCM_SET_TAG = 0x11

# Integrity algorithm key & truncation sizes (RFC 7296 / RFC 4868 / RFC 3566)
INTEG_KEY_LEN = {
    1: 16,   # AUTH_HMAC_MD5_96
    2: 20,   # AUTH_HMAC_SHA1_96
    5: 16,   # AUTH_AES_XCBC_96
    12: 32,  # AUTH_HMAC_SHA2_256_128
    13: 48,  # AUTH_HMAC_SHA2_384_192
    14: 64,  # AUTH_HMAC_SHA2_512_256
}

INTEG_TRUNC_LEN = {
    1: 12,
    2: 12,
    5: 12,
    12: 16,
    13: 24,
    14: 32,
}

PRF_KEY_LEN = {
    1: 16,   # PRF_HMAC_MD5
    2: 20,   # PRF_HMAC_SHA1
    4: 16,   # PRF_AES128_XCBC
    5: 32,   # PRF_HMAC_SHA2_256
    6: 48,   # PRF_HMAC_SHA2_384
    7: 64,   # PRF_HMAC_SHA2_512
}


def _candidate_libcrypto_paths():
    cands = []
    env_p = os.environ.get("MU300_LIBCRYPTO_PATH", "").strip()
    if env_p:
        cands.append(env_p)
    if os.name == "nt":
        for base in dict.fromkeys([Path(sys.base_prefix), Path(sys.exec_prefix), Path(sys.executable).resolve().parent]):
            for sub in ("DLLs", "Library/bin", "."):
                for name in ("libcrypto-3-x64.dll", "libcrypto-3.dll", "libcrypto-1_1-x64.dll", "libcrypto-1_1.dll"):
                    cands.append(str(base / sub / name))
    elif sys.platform == "darwin":
        cands.extend([
            "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib",
            "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib",
            "/usr/lib/libcrypto.42.dylib",
            "/usr/lib/libcrypto.46.dylib",
            "/usr/lib/libcrypto.44.dylib",
        ])
    else:
        cands.extend([
            "/lib/aarch64-linux-gnu/libcrypto.so.3",
            "/usr/lib/aarch64-linux-gnu/libcrypto.so.3",
            "/lib/x86_64-linux-gnu/libcrypto.so.3",
            "/usr/lib/x86_64-linux-gnu/libcrypto.so.3",
            "/lib/aarch64-linux-gnu/libcrypto.so.1.1",
            "/usr/lib/aarch64-linux-gnu/libcrypto.so.1.1",
            "/lib/libcrypto.so.3",
            "/usr/lib/libcrypto.so.3",
        ])
    if sys.platform != "darwin":
        found = ctypes.util.find_library("crypto")
        if found:
            cands.append(found)
    return list(dict.fromkeys(cands))


def _load_libcrypto():
    global _LIBCRYPTO, _LIBCRYPTO_PATH, _LIBCRYPTO_ERR
    if _LIBCRYPTO is not None:
        return _LIBCRYPTO

    last_err = "libcrypto not found"
    for cand in _candidate_libcrypto_paths():
        try:
            if sys.platform != "darwin" and (os.path.sep in cand or "/" in cand) and not os.path.exists(cand):
                continue
            lib = ctypes.CDLL(cand)
            c_vp = ctypes.c_void_p
            c_int = ctypes.c_int
            c_uchar_p = ctypes.POINTER(ctypes.c_ubyte)
            c_int_p = ctypes.POINTER(ctypes.c_int)

            lib.EVP_CIPHER_CTX_new.argtypes = []
            lib.EVP_CIPHER_CTX_new.restype = c_vp

            lib.EVP_CIPHER_CTX_free.argtypes = [c_vp]
            lib.EVP_CIPHER_CTX_free.restype = None

            lib.EVP_CIPHER_CTX_set_padding.argtypes = [c_vp, c_int]
            lib.EVP_CIPHER_CTX_set_padding.restype = c_int

            lib.EVP_CIPHER_CTX_ctrl.argtypes = [c_vp, c_int, c_int, c_vp]
            lib.EVP_CIPHER_CTX_ctrl.restype = c_int

            for fn in (
                "EVP_aes_128_ecb",
                "EVP_aes_128_cbc",
                "EVP_aes_192_cbc",
                "EVP_aes_256_cbc",
                "EVP_aes_128_gcm",
                "EVP_aes_256_gcm",
            ):
                sym = getattr(lib, fn)
                sym.argtypes = []
                sym.restype = c_vp

            lib.EVP_EncryptInit_ex.argtypes = [c_vp, c_vp, c_vp, c_uchar_p, c_uchar_p]
            lib.EVP_EncryptInit_ex.restype = c_int

            lib.EVP_EncryptUpdate.argtypes = [c_vp, c_uchar_p, c_int_p, c_uchar_p, c_int]
            lib.EVP_EncryptUpdate.restype = c_int

            lib.EVP_EncryptFinal_ex.argtypes = [c_vp, c_uchar_p, c_int_p]
            lib.EVP_EncryptFinal_ex.restype = c_int

            lib.EVP_DecryptInit_ex.argtypes = [c_vp, c_vp, c_vp, c_uchar_p, c_uchar_p]
            lib.EVP_DecryptInit_ex.restype = c_int

            lib.EVP_DecryptUpdate.argtypes = [c_vp, c_uchar_p, c_int_p, c_uchar_p, c_int]
            lib.EVP_DecryptUpdate.restype = c_int

            lib.EVP_DecryptFinal_ex.argtypes = [c_vp, c_uchar_p, c_int_p]
            lib.EVP_DecryptFinal_ex.restype = c_int

            _LIBCRYPTO = lib
            _LIBCRYPTO_PATH = cand
            _LIBCRYPTO_ERR = ""
            return lib
        except Exception as exc:
            last_err = f"{cand}: {exc}"

    _LIBCRYPTO_ERR = last_err
    raise RuntimeError(f"Failed to load OpenSSL libcrypto: {last_err}")


def libcrypto_info():
    """Return dict describing libcrypto availability without raising."""
    try:
        _load_libcrypto()
        return {"ok": True, "path": _LIBCRYPTO_PATH, "error": ""}
    except Exception as exc:
        return {"ok": False, "path": "", "error": str(exc)}


def _as_uchar_buf(data: bytes):
    if not data:
        return (ctypes.c_ubyte * 1)(), 0
    buf = (ctypes.c_ubyte * len(data)).from_buffer_copy(data)
    return buf, len(data)


def _select_aes_cbc_cipher(lib, key_len: int):
    if key_len == 16:
        return lib.EVP_aes_128_cbc()
    if key_len == 24:
        return lib.EVP_aes_192_cbc()
    if key_len == 32:
        return lib.EVP_aes_256_cbc()
    raise ValueError(f"Unsupported AES-CBC key length: {key_len}")


def _select_aes_gcm_cipher(lib, key_len: int):
    if key_len == 16:
        return lib.EVP_aes_128_gcm()
    if key_len == 32:
        return lib.EVP_aes_256_gcm()
    raise ValueError(f"Unsupported AES-GCM key length: {key_len}")


def aes_ecb_encrypt(key: bytes, block16: bytes) -> bytes:
    """Encrypt a 16-byte (or multiple of 16) block with AES-128-ECB, no padding."""
    if len(key) != 16:
        raise ValueError("AES-128-ECB requires a 16-byte key")
    if len(block16) == 0 or len(block16) % 16 != 0:
        raise ValueError("AES-ECB input must be a non-empty multiple of 16 bytes")
    lib = _load_libcrypto()
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        key_buf, _ = _as_uchar_buf(key)
        in_buf, in_len = _as_uchar_buf(block16)
        out_buf = (ctypes.c_ubyte * (in_len + 16))()
        out_len = ctypes.c_int(0)
        final_len = ctypes.c_int(0)
        if lib.EVP_EncryptInit_ex(ctx, lib.EVP_aes_128_ecb(), None, key_buf, None) != 1:
            raise RuntimeError("EVP_EncryptInit_ex(aes_128_ecb) failed")
        lib.EVP_CIPHER_CTX_set_padding(ctx, 0)
        if lib.EVP_EncryptUpdate(ctx, out_buf, ctypes.byref(out_len), in_buf, in_len) != 1:
            raise RuntimeError("EVP_EncryptUpdate(aes_128_ecb) failed")
        final_ptr = ctypes.cast(ctypes.addressof(out_buf) + out_len.value, ctypes.POINTER(ctypes.c_ubyte))
        if lib.EVP_EncryptFinal_ex(ctx, final_ptr, ctypes.byref(final_len)) != 1:
            raise RuntimeError("EVP_EncryptFinal_ex(aes_128_ecb) failed")
        return bytes(out_buf[: out_len.value + final_len.value])
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def aes_cbc_encrypt(key: bytes, iv: bytes, data: bytes) -> bytes:
    """Encrypt block-aligned data with AES-CBC (padding disabled)."""
    if len(iv) != 16:
        raise ValueError("AES-CBC requires a 16-byte IV")
    if len(data) % 16 != 0:
        raise ValueError("AES-CBC data must be 16-byte aligned")
    if not data:
        return b""
    lib = _load_libcrypto()
    cipher = _select_aes_cbc_cipher(lib, len(key))
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        key_buf, _ = _as_uchar_buf(key)
        iv_buf, _ = _as_uchar_buf(iv)
        in_buf, in_len = _as_uchar_buf(data)
        out_buf = (ctypes.c_ubyte * (in_len + 16))()
        out_len = ctypes.c_int(0)
        final_len = ctypes.c_int(0)
        if lib.EVP_EncryptInit_ex(ctx, cipher, None, key_buf, iv_buf) != 1:
            raise RuntimeError("EVP_EncryptInit_ex(aes_cbc) failed")
        lib.EVP_CIPHER_CTX_set_padding(ctx, 0)
        if lib.EVP_EncryptUpdate(ctx, out_buf, ctypes.byref(out_len), in_buf, in_len) != 1:
            raise RuntimeError("EVP_EncryptUpdate(aes_cbc) failed")
        final_ptr = ctypes.cast(ctypes.addressof(out_buf) + out_len.value, ctypes.POINTER(ctypes.c_ubyte))
        if lib.EVP_EncryptFinal_ex(ctx, final_ptr, ctypes.byref(final_len)) != 1:
            raise RuntimeError("EVP_EncryptFinal_ex(aes_cbc) failed")
        return bytes(out_buf[: out_len.value + final_len.value])
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def aes_cbc_decrypt(key: bytes, iv: bytes, data: bytes) -> bytes:
    """Decrypt block-aligned data with AES-CBC (padding disabled)."""
    if len(iv) != 16:
        raise ValueError("AES-CBC requires a 16-byte IV")
    if len(data) % 16 != 0:
        raise ValueError("AES-CBC ciphertext must be 16-byte aligned")
    if not data:
        return b""
    lib = _load_libcrypto()
    cipher = _select_aes_cbc_cipher(lib, len(key))
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        key_buf, _ = _as_uchar_buf(key)
        iv_buf, _ = _as_uchar_buf(iv)
        in_buf, in_len = _as_uchar_buf(data)
        out_buf = (ctypes.c_ubyte * (in_len + 16))()
        out_len = ctypes.c_int(0)
        final_len = ctypes.c_int(0)
        if lib.EVP_DecryptInit_ex(ctx, cipher, None, key_buf, iv_buf) != 1:
            raise RuntimeError("EVP_DecryptInit_ex(aes_cbc) failed")
        lib.EVP_CIPHER_CTX_set_padding(ctx, 0)
        if lib.EVP_DecryptUpdate(ctx, out_buf, ctypes.byref(out_len), in_buf, in_len) != 1:
            raise RuntimeError("EVP_DecryptUpdate(aes_cbc) failed")
        final_ptr = ctypes.cast(ctypes.addressof(out_buf) + out_len.value, ctypes.POINTER(ctypes.c_ubyte))
        if lib.EVP_DecryptFinal_ex(ctx, final_ptr, ctypes.byref(final_len)) != 1:
            raise RuntimeError("EVP_DecryptFinal_ex(aes_cbc) failed")
        return bytes(out_buf[: out_len.value + final_len.value])
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def aes_gcm_encrypt(key: bytes, iv12: bytes, aad: bytes, plaintext: bytes, tag_len: int = 16):
    """Encrypt with AES-GCM (12-byte nonce); returns (ciphertext, tag)."""
    if len(iv12) != 12:
        raise ValueError("AES-GCM requires a 12-byte nonce/IV")
    lib = _load_libcrypto()
    cipher = _select_aes_gcm_cipher(lib, len(key))
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        if lib.EVP_EncryptInit_ex(ctx, cipher, None, None, None) != 1:
            raise RuntimeError("EVP_EncryptInit_ex(aes_gcm phase 1) failed")
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, len(iv12), None) != 1:
            raise RuntimeError("EVP_CTRL_GCM_SET_IVLEN failed")
        key_buf, _ = _as_uchar_buf(key)
        iv_buf, _ = _as_uchar_buf(iv12)
        if lib.EVP_EncryptInit_ex(ctx, None, None, key_buf, iv_buf) != 1:
            raise RuntimeError("EVP_EncryptInit_ex(aes_gcm phase 2) failed")

        tmp_len = ctypes.c_int(0)
        if aad:
            aad_buf, aad_len = _as_uchar_buf(aad)
            if lib.EVP_EncryptUpdate(ctx, None, ctypes.byref(tmp_len), aad_buf, aad_len) != 1:
                raise RuntimeError("EVP_EncryptUpdate(aad) failed")

        out_len = ctypes.c_int(0)
        out_buf = (ctypes.c_ubyte * max(1, len(plaintext) + 16))()
        if plaintext:
            in_buf, in_len = _as_uchar_buf(plaintext)
            if lib.EVP_EncryptUpdate(ctx, out_buf, ctypes.byref(out_len), in_buf, in_len) != 1:
                raise RuntimeError("EVP_EncryptUpdate(aes_gcm) failed")

        final_len = ctypes.c_int(0)
        final_ptr = ctypes.cast(ctypes.addressof(out_buf) + out_len.value, ctypes.POINTER(ctypes.c_ubyte))
        if lib.EVP_EncryptFinal_ex(ctx, final_ptr, ctypes.byref(final_len)) != 1:
            raise RuntimeError("EVP_EncryptFinal_ex(aes_gcm) failed")

        tag_buf = (ctypes.c_ubyte * tag_len)()
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, tag_len, ctypes.cast(tag_buf, ctypes.c_void_p)) != 1:
            raise RuntimeError("EVP_CTRL_GCM_GET_TAG failed")
        return bytes(out_buf[: out_len.value + final_len.value]), bytes(tag_buf)
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def aes_gcm_decrypt(key: bytes, iv12: bytes, aad: bytes, ciphertext: bytes, tag: bytes) -> bytes:
    """Decrypt with AES-GCM and verify authentication tag (raises ValueError on mismatch)."""
    if len(iv12) != 12:
        raise ValueError("AES-GCM requires a 12-byte nonce/IV")
    if len(tag) not in (8, 12, 16):
        raise ValueError(f"Unsupported AES-GCM tag length: {len(tag)}")
    lib = _load_libcrypto()
    cipher = _select_aes_gcm_cipher(lib, len(key))
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        if lib.EVP_DecryptInit_ex(ctx, cipher, None, None, None) != 1:
            raise RuntimeError("EVP_DecryptInit_ex(aes_gcm phase 1) failed")
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, len(iv12), None) != 1:
            raise RuntimeError("EVP_CTRL_GCM_SET_IVLEN failed")
        key_buf, _ = _as_uchar_buf(key)
        iv_buf, _ = _as_uchar_buf(iv12)
        if lib.EVP_DecryptInit_ex(ctx, None, None, key_buf, iv_buf) != 1:
            raise RuntimeError("EVP_DecryptInit_ex(aes_gcm phase 2) failed")

        tmp_len = ctypes.c_int(0)
        if aad:
            aad_buf, aad_len = _as_uchar_buf(aad)
            if lib.EVP_DecryptUpdate(ctx, None, ctypes.byref(tmp_len), aad_buf, aad_len) != 1:
                raise RuntimeError("EVP_DecryptUpdate(aad) failed")

        out_len = ctypes.c_int(0)
        out_buf = (ctypes.c_ubyte * max(1, len(ciphertext) + 16))()
        if ciphertext:
            in_buf, in_len = _as_uchar_buf(ciphertext)
            if lib.EVP_DecryptUpdate(ctx, out_buf, ctypes.byref(out_len), in_buf, in_len) != 1:
                raise RuntimeError("EVP_DecryptUpdate(aes_gcm) failed")

        tag_buf, tag_len = _as_uchar_buf(tag)
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, tag_len, ctypes.cast(tag_buf, ctypes.c_void_p)) != 1:
            raise RuntimeError("EVP_CTRL_GCM_SET_TAG failed")

        final_len = ctypes.c_int(0)
        final_ptr = ctypes.cast(ctypes.addressof(out_buf) + out_len.value, ctypes.POINTER(ctypes.c_ubyte))
        if lib.EVP_DecryptFinal_ex(ctx, final_ptr, ctypes.byref(final_len)) != 1:
            raise ValueError("AES-GCM authentication tag mismatch")
        return bytes(out_buf[: out_len.value + final_len.value])
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def _xor16(a: bytes, b: bytes) -> bytes:
    return bytes(x ^ y for x, y in zip(a, b))


def aes_xcbc_prf_128(key: bytes, data: bytes) -> bytes:
    """
    RFC 4434 / RFC 3566 AES-XCBC-PRF-128 (16-byte output).
    Accepts arbitrary key lengths per RFC 4434 Section 2.
    """
    if len(key) == 16:
        k_norm = key
    elif len(key) < 16:
        k_norm = key + b"\x00" * (16 - len(key))
    else:
        k_norm = aes_xcbc_prf_128(b"\x00" * 16, key)

    k1 = aes_ecb_encrypt(k_norm, b"\x01" * 16)
    k2 = aes_ecb_encrypt(k_norm, b"\x02" * 16)
    k3 = aes_ecb_encrypt(k_norm, b"\x03" * 16)

    e = b"\x00" * 16
    if len(data) == 0:
        last_block = b"\x80" + b"\x00" * 15
        return aes_ecb_encrypt(k1, _xor16(_xor16(e, last_block), k3))

    n_full, rem = divmod(len(data), 16)
    if rem == 0:
        n_full -= 1
        last_block = data[n_full * 16:]
        last_key = k2
    else:
        tail = data[n_full * 16:]
        last_block = tail + b"\x80" + b"\x00" * (15 - len(tail))
        last_key = k3

    for i in range(n_full):
        blk = data[i * 16:(i + 1) * 16]
        e = aes_ecb_encrypt(k1, _xor16(e, blk))
    return aes_ecb_encrypt(k1, _xor16(_xor16(e, last_block), last_key))


def aes_xcbc_mac_96(key: bytes, data: bytes) -> bytes:
    """RFC 3566 AES-XCBC-MAC-96 (truncated to 12 bytes)."""
    if len(key) != 16:
        raise ValueError("AES-XCBC-MAC-96 requires a 16-byte key")
    return aes_xcbc_prf_128(key, data)[:12]


def ike_prf(prf_id: int, key: bytes, data: bytes) -> bytes:
    """Compute IKEv2 PRF output for the given RFC 7296 Transform Type 2 ID."""
    if prf_id == 1:
        return hmac.new(key, data, hashlib.md5).digest()
    if prf_id == 2:
        return hmac.new(key, data, hashlib.sha1).digest()
    if prf_id == 4:
        return aes_xcbc_prf_128(key, data)
    if prf_id == 5:
        return hmac.new(key, data, hashlib.sha256).digest()
    if prf_id == 6:
        return hmac.new(key, data, hashlib.sha384).digest()
    if prf_id == 7:
        return hmac.new(key, data, hashlib.sha512).digest()
    raise ValueError(f"Unsupported IKE PRF ID: {prf_id}")


def ike_prf_plus(prf_id: int, key: bytes, seed: bytes, length: int) -> bytes:
    """RFC 7296 Section 2.13 prf+(K, S) key expansion."""
    out = bytearray()
    prev = b""
    counter = 1
    while len(out) < length:
        if counter > 255:
            raise ValueError("ike_prf_plus length limit exceeded")
        prev = ike_prf(prf_id, key, prev + seed + bytes([counter]))
        out.extend(prev)
        counter += 1
    return bytes(out[:length])


def ike_integ(integ_id: int, key: bytes, data: bytes) -> bytes:
    """Compute IKEv2 / ESP Integrity tag (RFC 7296 Transform Type 3)."""
    if integ_id == 1:
        return hmac.new(key, data, hashlib.md5).digest()[:12]
    if integ_id == 2:
        return hmac.new(key, data, hashlib.sha1).digest()[:12]
    if integ_id == 5:
        return aes_xcbc_mac_96(key, data)
    if integ_id == 12:
        return hmac.new(key, data, hashlib.sha256).digest()[:16]
    if integ_id == 13:
        return hmac.new(key, data, hashlib.sha384).digest()[:24]
    if integ_id == 14:
        return hmac.new(key, data, hashlib.sha512).digest()[:32]
    raise ValueError(f"Unsupported IKE Integrity ID: {integ_id}")


# RFC 2409 / RFC 3526 MODP primes (g = 2)
MODP_PRIMES = {
    2: (
        128,
        int(
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381"
            "FFFFFFFFFFFFFFFF",
            16,
        ),
    ),
    14: (
        256,
        int(
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
            "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D"
            "670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9"
            "DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
            "15728E5A8AACAA68FFFFFFFFFFFFFFFF",
            16,
        ),
    ),
    15: (
        384,
        int(
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
            "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D"
            "670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9"
            "DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
            "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64"
            "ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7"
            "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6B"
            "F12FFA06D98A0864D87602733EC86A64521F2B18177B200C"
            "BBE117577A615D6C770988C0BAD946E208E24FA074E5AB31"
            "43DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF",
            16,
        ),
    ),
    16: (
        512,
        int(
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
            "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D"
            "670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9"
            "DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
            "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64"
            "ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7"
            "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6B"
            "F12FFA06D98A0864D87602733EC86A64521F2B18177B200C"
            "BBE117577A615D6C770988C0BAD946E208E24FA074E5AB31"
            "43DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7"
            "88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA"
            "2583E9CA2AD44CE8DBBBC2DB04DE8EF92E8EFC141FBECAA6"
            "287C59474E6BC05D99B2964FA090C3A2233BA186515BE7ED"
            "1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9"
            "93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199"
            "FFFFFFFFFFFFFFFF",
            16,
        ),
    ),
}

# RFC 5903 ECP groups (Weierstrass y^2 = x^3 + ax + b mod p)
ECP_CURVES = {
    19: {
        "coord_len": 32,
        "p": 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF,
        "a": 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC,
        "b": 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B,
        "gx": 0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
        "gy": 0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5,
        "n": 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551,
    },
    20: {
        "coord_len": 48,
        "p": 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFFFF0000000000000000FFFFFFFF,
        "a": 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFFFF0000000000000000FFFFFFFC,
        "b": 0xB3312FA7E23EE7E4988E056BE3F82D19181D9C6EFE8141120314088F5013875AC656398D8A2ED19D2A85C8EDD3EC2AEF,
        "gx": 0xAA87CA22BE8B05378EB1C71EF320AD746E1D3B628BA79B9859F741E082542A385502F25DBF55296C3A545E3872760AB7,
        "gy": 0x3617DE4A96262C6F5D9E98BF9292DC29F8F41DBD289A147CE9DA3113B5F0B8C00A60B1CE1D7E819D7A431D7C90EA0E5F,
        "n": 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFC7634D81F4372DDF581A0DB248B0A77AECEC196ACCC52973,
    },
}


def _ecp_add(curve, p1, p2):
    if p1 is None:
        return p2
    if p2 is None:
        return p1
    p = curve["p"]
    x1, y1 = p1
    x2, y2 = p2
    if x1 == x2:
        if (y1 + y2) % p == 0:
            return None
        lam = ((3 * x1 * x1 + curve["a"]) * pow(2 * y1, p - 2, p)) % p
    else:
        lam = ((y2 - y1) * pow((x2 - x1) % p, p - 2, p)) % p
    x3 = (lam * lam - x1 - x2) % p
    y3 = (lam * (x1 - x3) - y1) % p
    return (x3, y3)


def _ecp_mul(curve, k: int, point):
    res = None
    addend = point
    while k > 0:
        if k & 1:
            res = _ecp_add(curve, res, addend)
        addend = _ecp_add(curve, addend, addend)
        k >>= 1
    return res


def _ecp_on_curve(curve, point) -> bool:
    if point is None:
        return False
    x, y = point
    p = curve["p"]
    if not (0 <= x < p and 0 <= y < p):
        return False
    lhs = (y * y) % p
    rhs = (x * x * x + curve["a"] * x + curve["b"]) % p
    return lhs == rhs


def generate_dh_keypair(group: int):
    """Return (private_scalar, public_bytes) for IKEv2 DH group (2, 14, 15, 16, 19, 20)."""
    g_id = int(group)
    if g_id in MODP_PRIMES:
        size_bytes, prime = MODP_PRIMES[g_id]
        priv = secrets.randbelow(prime - 3) + 2
        pub = pow(2, priv, prime).to_bytes(size_bytes, "big")
        return priv, pub
    if g_id in ECP_CURVES:
        curve = ECP_CURVES[g_id]
        clen = curve["coord_len"]
        priv = secrets.randbelow(curve["n"] - 1) + 1
        pt = _ecp_mul(curve, priv, (curve["gx"], curve["gy"]))
        if pt is None:
            raise RuntimeError("Invalid generated ECP point")
        return priv, pt[0].to_bytes(clen, "big") + pt[1].to_bytes(clen, "big")
    raise ValueError(f"Unsupported DH group: {group}")


def compute_dh_shared(group: int, priv: int, peer_pub_bytes: bytes) -> bytes:
    """Validate peer KE bytes and derive big-endian Diffie-Hellman shared secret."""
    g_id = int(group)
    if g_id in MODP_PRIMES:
        size_bytes, prime = MODP_PRIMES[g_id]
        if len(peer_pub_bytes) != size_bytes:
            raise ValueError(f"Invalid DH-{g_id} KE length {len(peer_pub_bytes)} != {size_bytes}")
        peer_int = int.from_bytes(peer_pub_bytes, "big")
        if not (1 < peer_int < prime - 1):
            raise ValueError(f"Peer DH-{g_id} public value out of range")
        return pow(peer_int, priv, prime).to_bytes(size_bytes, "big")
    if g_id in ECP_CURVES:
        curve = ECP_CURVES[g_id]
        clen = curve["coord_len"]
        if len(peer_pub_bytes) != clen * 2:
            raise ValueError(f"Invalid ECP-{g_id} KE length {len(peer_pub_bytes)} != {clen * 2}")
        px = int.from_bytes(peer_pub_bytes[:clen], "big")
        py = int.from_bytes(peer_pub_bytes[clen:], "big")
        if not _ecp_on_curve(curve, (px, py)):
            raise ValueError(f"Peer ECP-{g_id} point is not on curve")
        shared_pt = _ecp_mul(curve, priv, (px, py))
        if shared_pt is None:
            raise ValueError(f"ECP-{g_id} shared point at infinity")
        return shared_pt[0].to_bytes(clen, "big")
    raise ValueError(f"Unsupported DH group: {group}")


def _rotl32(val: int, bits: int) -> int:
    return ((val << bits) | (val >> (32 - bits))) & 0xFFFFFFFF


def sha1_compress(state: bytes, block64: bytes) -> bytes:
    """
    Raw single-block 64-byte SHA-1 compression function (NO message padding),
    as required by FIPS 186-2 Change Notice 1 / RFC 4187 Appendix A.
    """
    if len(state) != 20 or len(block64) != 64:
        raise ValueError("sha1_compress requires 20-byte state and 64-byte block")
    w = list(struct.unpack("!16I", block64))
    for i in range(16, 80):
        w.append(_rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1))
    a, b, c, d, e = struct.unpack("!5I", state)
    h0, h1, h2, h3, h4 = a, b, c, d, e
    for i in range(80):
        if i < 20:
            f = (b & c) | ((~b) & d)
            k = 0x5A827999
        elif i < 40:
            f = b ^ c ^ d
            k = 0x6ED9EBA1
        elif i < 60:
            f = (b & c) | (b & d) | (c & d)
            k = 0x8F1BBCDC
        else:
            f = b ^ c ^ d
            k = 0xCA62C1D6
        temp = (_rotl32(a, 5) + f + e + k + w[i]) & 0xFFFFFFFF
        e = d
        d = c
        c = _rotl32(b, 30)
        b = a
        a = temp
    return struct.pack(
        "!5I",
        (h0 + a) & 0xFFFFFFFF,
        (h1 + b) & 0xFFFFFFFF,
        (h2 + c) & 0xFFFFFFFF,
        (h3 + d) & 0xFFFFFFFF,
        (h4 + e) & 0xFFFFFFFF,
    )


def fips186_2_prf_aka(xkey_20: bytes, out_bytes: int = 160) -> bytes:
    """
    RFC 4187 Appendix A FIPS 186-2 SHA-1 pseudo-random number generator (b = 160).
    Produces `out_bytes` (default 160 bytes = 1280 bits) from 20-byte seed `MK`.
    """
    if len(xkey_20) != 20:
        raise ValueError("xkey must be 20 bytes (SHA-1 digest)")
    sha1_iv = bytes.fromhex("67452301EFCDAB8998BADCFE10325476C3D2E1F0")
    mod_2_160 = 1 << 160
    xkey = int.from_bytes(xkey_20, "big")
    out = bytearray()
    while len(out) < out_bytes:
        for _ in range(2):
            xval = (xkey + 0) % mod_2_160
            xval_bytes = xval.to_bytes(20, "big")
            block64 = xval_bytes + b"\x00" * 44
            w_bytes = sha1_compress(sha1_iv, block64)
            out.extend(w_bytes)
            w_int = int.from_bytes(w_bytes, "big")
            xkey = (1 + xkey + w_int) % mod_2_160
    return bytes(out[:out_bytes])


def derive_eap_aka_keys(identity_bytes: bytes, ck: bytes, ik: bytes):
    """
    RFC 4187 Section 7 key derivation for EAP-AKA:
    MK = SHA1(Identity | IK | CK)
    K_encr (16), K_aut (16), MSK (64), EMSK (64) from 160-byte FIPS 186-2 PRF.
    """
    mk = hashlib.sha1(identity_bytes + ik + ck).digest()
    stream = fips186_2_prf_aka(mk, 160)
    k_encr = stream[0:16]
    k_aut = stream[16:32]
    msk = stream[32:96]
    emsk = stream[96:160]
    return mk, k_encr, k_aut, msk, emsk


def derive_eap_aka_prime_keys(identity_bytes: bytes, ck: bytes, ik: bytes, network_name_bytes: bytes, sqn_xor_ak: bytes):
    """
    RFC 5448 Section 3.3 / 3GPP TS 33.402 Annex A.2 key derivation for EAP-AKA':
    CK' || IK' = HMAC-SHA-256(CK || IK, FC(0x20) || P0(NetName) || L0 || P1(SQN^AK) || L1)
    MK = prf'(IK' || CK', "EAP-AKA'" || Identity) -> K_encr(16), K_aut(32), K_re(32), MSK(64), EMSK(64)
    """
    if len(ck) != 16 or len(ik) != 16:
        raise ValueError("CK and IK must each be 16 bytes")
    if len(sqn_xor_ak) != 6:
        raise ValueError("SQN ^ AK (AUTN[0:6]) must be 6 bytes")

    p0 = bytes(network_name_bytes or b"")
    l0 = struct.pack(">H", len(p0))
    p1 = bytes(sqn_xor_ak)
    l1 = b"\x00\x06"
    s1 = b"\x20" + p0 + l0 + p1 + l1
    ck_ik_p = hmac.new(bytes(ck) + bytes(ik), s1, hashlib.sha256).digest()
    ck_p = ck_ik_p[0:16]
    ik_p = ck_ik_p[16:32]

    s2 = b"EAP-AKA'" + bytes(identity_bytes)
    key_mat = ike_prf_plus(5, ik_p + ck_p, s2, 208)
    k_encr = key_mat[0:16]
    k_aut = key_mat[16:48]
    k_re = key_mat[48:80]
    msk = key_mat[80:144]
    emsk = key_mat[144:208]
    return ck_p, ik_p, k_encr, k_aut, k_re, msk, emsk
