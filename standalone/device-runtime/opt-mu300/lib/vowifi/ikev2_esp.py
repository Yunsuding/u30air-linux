#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
SWu IKEv2 (RFC 7296) + RFC 7383 IKE fragmentation + EAP-AKA (RFC 4187) /
EAP-AKA' (RFC 5448) + RFC 4303 Tunnel-Mode ESP + TS 33.203 Gm Transport-Mode ESP.
Includes `probe_epdg()` multi-route UDP 500/4500 diagnostics.
"""

import hashlib
import hmac
import ipaddress
import os
import re
import secrets
import socket
import struct
import time

from .crypto import (
    INTEG_KEY_LEN,
    INTEG_TRUNC_LEN,
    PRF_KEY_LEN,
    aes_cbc_decrypt,
    aes_cbc_encrypt,
    aes_gcm_decrypt,
    aes_gcm_encrypt,
    compute_dh_shared,
    derive_eap_aka_keys,
    derive_eap_aka_prime_keys,
    generate_dh_keypair,
    ike_integ,
    ike_prf,
    ike_prf_plus,
)
from .transport import UdpEndpointTransport, resolve_host_udp

IKE_HDR_LEN = 28
IKE_VERSION = 0x20

# Exchange types
EXCH_IKE_SA_INIT = 34
EXCH_IKE_AUTH = 35
EXCH_CREATE_CHILD_SA = 36
EXCH_INFORMATIONAL = 37

# Flags
FLAG_INITIATOR = 0x08
FLAG_VERSION = 0x10
FLAG_RESPONSE = 0x20

# Payload types
PL_NONE = 0
PL_SA = 33
PL_KE = 34
PL_IDi = 35
PL_IDr = 36
PL_CERT = 37
PL_CERTREQ = 38
PL_AUTH = 39
PL_NONCE = 40
PL_N = 41
PL_D = 42
PL_V = 43
PL_TSi = 44
PL_TSr = 45
PL_SK = 46
PL_CP = 47
PL_EAP = 48
PL_SKF = 53

# Notify message types
N_UNSUPPORTED_CRITICAL_PAYLOAD = 1
N_INVALID_SYNTAX = 7
N_NO_PROPOSAL_CHOSEN = 14
N_INVALID_KE_PAYLOAD = 17
N_AUTHENTICATION_FAILED = 24
N_SINGLE_PAIR_REQUIRED = 34
N_NO_ADDITIONAL_SAS = 35
N_INTERNAL_ADDRESS_FAILURE = 36
N_FAILED_CP_REQUIRED = 37
N_TS_UNACCEPTABLE = 38
N_INITIAL_CONTACT = 16384
N_NAT_DETECTION_SOURCE_IP = 16388
N_NAT_DETECTION_DESTINATION_IP = 16389
N_COOKIE = 16390
N_USE_TRANSPORT_MODE = 16391
N_MOBIKE_SUPPORTED = 16396
N_EAP_ONLY_AUTHENTICATION = 16417
N_IKEV2_FRAGMENTATION_SUPPORTED = 16430
N_SIGNATURE_HASH_ALGORITHMS = 16431

# 3GPP TS 24.302 SWu private/status notify types
N_PDN_CONNECTION_REJECTION = 8192
N_MAX_CONNECTION_REACHED = 8193
N_NON_3GPP_ACCESS_TO_EPC_NOT_ALLOWED = 9000
N_USER_UNKNOWN = 9001
N_NO_APN_SUBSCRIPTION = 9002
N_AUTHORIZATION_REJECTED = 9003
N_ILLEGAL_ME = 9006
N_NETWORK_FAILURE = 10500
N_RAT_TYPE_NOT_ALLOWED = 11001
N_IMEI_NOT_ACCEPTED = 11005
N_PLMN_NOT_ALLOWED = 11011
N_PDN_TYPE_IPV4_ONLY_ALLOWED = 41050
N_PDN_TYPE_IPV6_ONLY_ALLOWED = 41051
N_DEVICE_IDENTITY = 41101
N_PCSCF_RESELECTION_SUPPORT = 41304

FATAL_IKE_AUTH_NOTIFIES = (
    N_UNSUPPORTED_CRITICAL_PAYLOAD,
    N_INVALID_SYNTAX,
    N_NO_PROPOSAL_CHOSEN,
    N_AUTHENTICATION_FAILED,
    N_SINGLE_PAIR_REQUIRED,
    N_NO_ADDITIONAL_SAS,
    N_INTERNAL_ADDRESS_FAILURE,
    N_FAILED_CP_REQUIRED,
    N_TS_UNACCEPTABLE,
    N_PDN_CONNECTION_REJECTION,
    N_MAX_CONNECTION_REACHED,
    N_NON_3GPP_ACCESS_TO_EPC_NOT_ALLOWED,
    N_USER_UNKNOWN,
    N_NO_APN_SUBSCRIPTION,
    N_AUTHORIZATION_REJECTED,
    N_ILLEGAL_ME,
    N_NETWORK_FAILURE,
    N_RAT_TYPE_NOT_ALLOWED,
    N_IMEI_NOT_ACCEPTED,
    N_PLMN_NOT_ALLOWED,
)

# Transform types & IDs
TT_ENCR = 1
TT_PRF = 2
TT_INTEG = 3
TT_DH = 4
TT_ESN = 5

ENCR_3DES = 3
ENCR_AES_CBC = 12
ENCR_AES_GCM_16 = 20

PRF_HMAC_MD5 = 1
PRF_HMAC_SHA1 = 2
PRF_AES128_XCBC = 4
PRF_HMAC_SHA2_256 = 5
PRF_HMAC_SHA2_384 = 6
PRF_HMAC_SHA2_512 = 7

INTEG_NONE = 0
INTEG_HMAC_MD5_96 = 1
INTEG_HMAC_SHA1_96 = 2
INTEG_AES_XCBC_96 = 5
INTEG_HMAC_SHA2_256_128 = 12
INTEG_HMAC_SHA2_384_192 = 13
INTEG_HMAC_SHA2_512_256 = 14

# EAP & EAP-AKA constants
EAP_REQUEST = 1
EAP_RESPONSE = 2
EAP_SUCCESS = 3
EAP_FAILURE = 4

EAP_TYPE_IDENTITY = 1
EAP_TYPE_NOTIFICATION = 2
EAP_TYPE_NAK = 3
EAP_TYPE_AKA = 23
EAP_TYPE_AKA_PRIME = 50

AKA_SUB_CHALLENGE = 1
AKA_SUB_AUTH_REJECT = 2
AKA_SUB_SYNCH_FAILURE = 4
AKA_SUB_IDENTITY = 5
AKA_SUB_NOTIFICATION = 12
AKA_SUB_REAUTHENTICATION = 13
AKA_SUB_CLIENT_ERROR = 14

AT_RAND = 1
AT_AUTN = 2
AT_RES = 3
AT_AUTS = 4
AT_PADDING = 6
AT_PERMANENT_ID_REQ = 10
AT_MAC = 11
AT_NOTIFICATION = 12
AT_ANY_ID_REQ = 13
AT_IDENTITY = 14
AT_FULLAUTH_ID_REQ = 17
AT_CLIENT_ERROR_CODE = 22
AT_KDF_INPUT = 23
AT_KDF = 24

# Config Payload attributes (RFC 7296 + 3GPP TS 24.302)
CP_CFG_REQUEST = 1
CP_CFG_REPLY = 2
CP_CFG_SET = 3
CP_CFG_ACK = 4
CP_ATTR_IP4_ADDR = 1
CP_ATTR_IP4_DNS = 3
CP_ATTR_IP6_ADDR = 8
CP_ATTR_IP6_DNS = 10
CP_ATTR_PCSCF_IP4 = 20
CP_ATTR_PCSCF_IP6 = 21
CP_ATTR_LIVENESS_TIMEOUT = 24

NOTIFY_NAMES = {
    1: "UNSUPPORTED_CRITICAL_PAYLOAD",
    7: "INVALID_SYNTAX",
    14: "NO_PROPOSAL_CHOSEN",
    17: "INVALID_KE_PAYLOAD",
    24: "AUTHENTICATION_FAILED",
    34: "SINGLE_PAIR_REQUIRED",
    35: "NO_ADDITIONAL_SAS",
    36: "INTERNAL_ADDRESS_FAILURE",
    37: "FAILED_CP_REQUIRED",
    38: "TS_UNACCEPTABLE",
    8192: "PDN_CONNECTION_REJECTION",
    8193: "MAX_CONNECTION_REACHED",
    9000: "NON_3GPP_ACCESS_TO_EPC_NOT_ALLOWED",
    9001: "USER_UNKNOWN",
    9002: "NO_APN_SUBSCRIPTION",
    9003: "AUTHORIZATION_REJECTED",
    9006: "ILLEGAL_ME",
    10500: "NETWORK_FAILURE",
    11001: "RAT_TYPE_NOT_ALLOWED",
    11005: "IMEI_NOT_ACCEPTED",
    11011: "PLMN_NOT_ALLOWED",
    16388: "NAT_DETECTION_SOURCE_IP",
    16389: "NAT_DETECTION_DESTINATION_IP",
    16390: "COOKIE",
    16417: "EAP_ONLY_AUTHENTICATION",
    16430: "IKEV2_FRAGMENTATION_SUPPORTED",
    41050: "PDN_TYPE_IPV4_ONLY_ALLOWED",
    41051: "PDN_TYPE_IPV6_ONLY_ALLOWED",
    41101: "DEVICE_IDENTITY",
    41304: "PCSCF_RESELECTION_SUPPORT",
}


def encode_device_identity_notify(imei: str, id_type: int = 1) -> bytes:
    """Encode 3GPP TS 24.302 Section 8.2.2.1 DEVICE_IDENTITY notify payload data."""
    digits = re.sub(r"[^0-9]", "", str(imei or ""))
    if not (14 <= len(digits) <= 16):
        raise ValueError(f"Invalid IMEI digit length for DEVICE_IDENTITY: {len(digits)}")
    if len(digits) % 2 == 1:
        digits += "F"
    tbcd = bytearray()
    for i in range(0, len(digits), 2):
        lo = int(digits[i]) & 0x0F
        hi = 0x0F if digits[i + 1] == "F" else (int(digits[i + 1]) & 0x0F)
        tbcd.append((hi << 4) | lo)
    return struct.pack("!HB", 1 + len(tbcd), int(id_type) & 0xFF) + bytes(tbcd)

KEY_PAD_IKEV2 = b"Key Pad for IKEv2"


def pack_payload(next_p: int, body: bytes, critical: int = 0) -> bytes:
    return struct.pack("!BBH", next_p, (0x80 if critical else 0), 4 + len(body)) + body


def pack_payload_chain(items) -> tuple:
    """items: list of (payload_type, body_bytes). Returns (first_payload_type, raw_bytes)."""
    if not items:
        return PL_NONE, b""
    buf = bytearray()
    for idx, (ptype, body) in enumerate(items):
        nxt = items[idx + 1][0] if idx + 1 < len(items) else PL_NONE
        buf.extend(pack_payload(nxt, body))
    return items[0][0], bytes(buf)


def parse_payload_chain(first_ptype: int, data: bytes) -> list:
    """Parse chained RFC 7296 payloads -> list of (ptype, flags, body_bytes)."""
    out = []
    cur = first_ptype
    pos = 0
    while cur != PL_NONE and pos < len(data):
        if pos + 4 > len(data):
            raise ValueError("Truncated IKEv2 payload header")
        nxt, flags, plen = struct.unpack("!BBH", data[pos:pos + 4])
        if plen < 4 or pos + plen > len(data):
            raise ValueError(f"Invalid IKEv2 payload length: {plen}")
        body = data[pos + 4:pos + plen]
        out.append((cur, flags, body))
        cur = nxt
        pos += plen
    return out


def pack_notify(ptype: int, data: bytes = b"", proto_id: int = 0, spi: bytes = b"") -> tuple:
    body = struct.pack("!BBH", proto_id, len(spi), ptype) + spi + data
    return (PL_N, body)


def pack_transform(is_last: bool, ttype: int, tid: int, key_bits: int = None) -> bytes:
    attrs = struct.pack("!HH", 0x800E, int(key_bits)) if key_bits else b""
    return struct.pack("!BBHBBH", 0 if is_last else 3, 0, 8 + len(attrs), ttype, 0, tid) + attrs


def build_ike_sa_payload(dh_groups=(14,), include_gcm: bool = True, broaden: bool = False) -> bytes:
    """
    Build IKE_SA_INIT SA proposal(s):
    Proposal 1: AES-CBC-256/128 + PRF(SHA2-256, SHA1, AES128-XCBC) + INTEG(SHA2-256, SHA1, AES-XCBC) + DH
    Proposal 2 (optional): AES-GCM-16-256/128 + PRF(SHA2-256, SHA1) + DH
    """
    dhs = list(dict.fromkeys([int(g) for g in dh_groups])) or [14]
    proposals = []

    def _mk_prop(prop_num: int, is_last_prop: bool, transforms: list) -> bytes:
        tr_bytes = b"".join(
            pack_transform(idx == len(transforms) - 1, ttype, tid, kbits)
            for idx, (ttype, tid, kbits) in enumerate(transforms)
        )
        return struct.pack(
            "!BBHBBBB",
            0 if is_last_prop else 2,
            0,
            8 + len(tr_bytes),
            prop_num,
            1,  # IKE
            0,  # SPI size 0 for initial exchange
            len(transforms),
        ) + tr_bytes

    cbc_tr = [
        (TT_ENCR, ENCR_AES_CBC, 256),
        (TT_ENCR, ENCR_AES_CBC, 128),
        (TT_PRF, PRF_HMAC_SHA2_256, None),
        (TT_PRF, PRF_HMAC_SHA1, None),
        (TT_PRF, PRF_AES128_XCBC, None),
        (TT_INTEG, INTEG_HMAC_SHA2_256_128, None),
        (TT_INTEG, INTEG_HMAC_SHA1_96, None),
        (TT_INTEG, INTEG_AES_XCBC_96, None),
    ]
    if broaden:
        cbc_tr.append((TT_INTEG, INTEG_HMAC_SHA2_384_192, None))
        cbc_tr.append((TT_PRF, PRF_HMAC_SHA2_384, None))
    for g in dhs:
        cbc_tr.append((TT_DH, g, None))

    proposals.append((1, cbc_tr))

    if include_gcm:
        gcm_tr = [
            (TT_ENCR, ENCR_AES_GCM_16, 256),
            (TT_ENCR, ENCR_AES_GCM_16, 128),
            (TT_PRF, PRF_HMAC_SHA2_256, None),
            (TT_PRF, PRF_HMAC_SHA1, None),
        ]
        for g in dhs:
            gcm_tr.append((TT_DH, g, None))
        proposals.append((2, gcm_tr))

    out = bytearray()
    for idx, (pnum, trs) in enumerate(proposals):
        out.extend(_mk_prop(pnum, idx == len(proposals) - 1, trs))
    return bytes(out)


def build_child_sa_payload(spi_bytes: bytes, include_gcm: bool = True) -> bytes:
    """Build Child SA proposal for ESP (AES-CBC / AES-GCM, ESN=0)."""
    def _mk(pnum, last_p, trs):
        tr_bytes = b"".join(pack_transform(i == len(trs) - 1, tt, tid, kb) for i, (tt, tid, kb) in enumerate(trs))
        return struct.pack("!BBHBBBB", 0 if last_p else 2, 0, 8 + len(spi_bytes) + len(tr_bytes), pnum, 3, len(spi_bytes), len(trs)) + spi_bytes + tr_bytes

    cbc_tr = [
        (TT_ENCR, ENCR_AES_CBC, 256),
        (TT_ENCR, ENCR_AES_CBC, 128),
        (TT_INTEG, INTEG_HMAC_SHA2_256_128, None),
        (TT_INTEG, INTEG_HMAC_SHA1_96, None),
        (TT_INTEG, INTEG_AES_XCBC_96, None),
        (TT_ESN, 0, None),
    ]
    if not include_gcm:
        return _mk(1, True, cbc_tr)
    gcm_tr = [
        (TT_ENCR, ENCR_AES_GCM_16, 256),
        (TT_ENCR, ENCR_AES_GCM_16, 128),
        (TT_ESN, 0, None),
    ]
    return _mk(1, False, cbc_tr) + _mk(2, True, gcm_tr)


def parse_sa_payload(sa_body: bytes) -> dict:
    """Parse responder SA payload -> dict with encr, key_bits, prf, integ, dh, esn, spi."""
    if len(sa_body) < 8:
        raise ValueError("Truncated SA payload")
    _last, _res, plen, prop_num, proto_id, spi_size, num_tr = struct.unpack("!BBHBBBB", sa_body[:8])
    if plen < 8 + spi_size or plen > len(sa_body):
        raise ValueError(f"Invalid SA proposal length: {plen} (body={len(sa_body)}, spi_size={spi_size})")
    pos = 8
    spi = sa_body[pos:pos + spi_size]
    pos += spi_size
    out = {
        "proposal_num": prop_num,
        "proto_id": proto_id,
        "spi": spi,
        "encr": None,
        "key_bits": 128,
        "prf": None,
        "integ": INTEG_NONE,
        "dh": None,
        "esn": None,
        "multi_proposal": (_last != 0),
        "duplicate_ttypes": False,
    }
    seen_ttypes = set()
    for _ in range(num_tr):
        if pos + 8 > plen:
            raise ValueError("Truncated SA transform header")
        _tlast, _tres, tlen, ttype, _tres2, tid = struct.unpack("!BBHBBH", sa_body[pos:pos + 8])
        if tlen < 8 or pos + tlen > plen:
            raise ValueError(f"Invalid SA transform length: {tlen}")
        if ttype in seen_ttypes:
            out["duplicate_ttypes"] = True
        seen_ttypes.add(ttype)
        attr_bytes = sa_body[pos + 8:pos + tlen]
        key_bits = None
        apos = 0
        while apos < len(attr_bytes):
            if apos + 4 > len(attr_bytes):
                raise ValueError("Truncated SA transform attribute header")
            atype, aval = struct.unpack("!HH", attr_bytes[apos:apos + 4])
            if atype & 0x8000:
                if (atype & 0x7FFF) == 14:
                    key_bits = aval
                apos += 4
            else:
                if apos + 4 + aval > len(attr_bytes):
                    raise ValueError("Truncated SA TLV transform attribute")
                apos += 4 + aval
        if ttype == TT_ENCR:
            out["encr"] = tid
            if key_bits is not None:
                out["key_bits"] = key_bits
        elif ttype == TT_PRF:
            out["prf"] = tid
        elif ttype == TT_INTEG:
            out["integ"] = tid
        elif ttype == TT_DH:
            out["dh"] = tid
        elif ttype == TT_ESN:
            out["esn"] = tid
        pos += tlen
    if out["esn"] is None:
        out["esn"] = 0
    return out


def validate_selected_ike_sa(sa: dict, expected_dh: int, include_gcm: bool = True, broaden: bool = True):
    """Verify responder selected a single valid IKE SA transform suite from our proposal."""
    if not isinstance(sa, dict):
        raise ValueError("Missing responder IKE SA selection")
    if sa.get("multi_proposal") or sa.get("duplicate_ttypes"):
        raise ValueError("Responder returned multiple proposals or duplicate transform types in IKE SA")
    if sa.get("proto_id") != 1:
        raise ValueError(f"Unexpected IKE SA protocol ID: {sa.get('proto_id')}")
    if sa.get("key_bits") not in (128, 256):
        raise ValueError(f"Unproposed IKE SA key length: {sa.get('key_bits')}")
    if sa.get("dh") != int(expected_dh):
        raise ValueError(f"Responder selected DH group {sa.get('dh')} != expected {expected_dh}")

    encr = sa.get("encr")
    prf = sa.get("prf")
    integ = sa.get("integ", INTEG_NONE)
    if encr == ENCR_AES_CBC:
        allowed_prfs = {PRF_HMAC_SHA2_256, PRF_HMAC_SHA1, PRF_AES128_XCBC}
        allowed_integs = {INTEG_HMAC_SHA2_256_128, INTEG_HMAC_SHA1_96, INTEG_AES_XCBC_96}
        if broaden:
            allowed_prfs.add(PRF_HMAC_SHA2_384)
            allowed_integs.add(INTEG_HMAC_SHA2_384_192)
        if prf not in allowed_prfs:
            raise ValueError(f"Unproposed IKE PRF transform: {prf}")
        if integ not in allowed_integs:
            raise ValueError(f"Unproposed or missing IKE integrity transform for AES-CBC: {integ}")
    elif encr == ENCR_AES_GCM_16 and include_gcm:
        allowed_prfs = {PRF_HMAC_SHA2_256, PRF_HMAC_SHA1}
        if prf not in allowed_prfs:
            raise ValueError(f"Unproposed IKE PRF transform for AES-GCM: {prf}")
        if integ not in (INTEG_NONE, None):
            raise ValueError(f"AEAD IKE SA must not select non-NONE integrity transform: {integ}")
    else:
        raise ValueError(f"Unproposed IKE encryption transform: {encr}")


def validate_selected_child_sa(sa: dict, include_gcm: bool = True):
    """Verify responder selected a single valid ESP Child SA suite from our proposal."""
    if not isinstance(sa, dict):
        raise ValueError("Missing responder Child SA selection")
    if sa.get("multi_proposal") or sa.get("duplicate_ttypes"):
        raise ValueError("Responder returned multiple proposals or duplicate transform types in Child SA")
    if sa.get("proto_id") != 3:
        raise ValueError(f"Unexpected Child SA protocol ID: {sa.get('proto_id')}")
    spi = sa.get("spi") or b""
    if len(spi) != 4 or struct.unpack("!I", spi)[0] == 0:
        raise ValueError("Invalid or zero responder ESP SPI in Child SA")
    if sa.get("key_bits") not in (128, 256):
        raise ValueError(f"Unproposed Child SA key length: {sa.get('key_bits')}")
    if sa.get("esn", 0) != 0:
        raise ValueError(f"Unproposed Child SA ESN value: {sa.get('esn')}")
    if sa.get("dh") is not None:
        raise ValueError(f"Unproposed DH transform in initial Child SA: {sa.get('dh')}")

    encr = sa.get("encr")
    integ = sa.get("integ", INTEG_NONE)
    if encr == ENCR_AES_CBC:
        allowed_integs = {INTEG_HMAC_SHA2_256_128, INTEG_HMAC_SHA1_96, INTEG_AES_XCBC_96}
        if integ not in allowed_integs:
            raise ValueError(f"Non-AEAD Child SA missing or unproposed integrity transform: {integ}")
    elif encr == ENCR_AES_GCM_16 and include_gcm:
        if integ not in (INTEG_NONE, None):
            raise ValueError(f"AEAD Child SA must not select non-NONE integrity transform: {integ}")
    else:
        raise ValueError(f"Unproposed Child SA encryption transform: {encr}")


def compute_nat_detection_hash(spi_i: bytes, spi_r: bytes, ip_str: str, port: int) -> bytes:
    ip_bytes = ipaddress.ip_address(ip_str).packed
    return hashlib.sha1(spi_i + spi_r + ip_bytes + struct.pack("!H", int(port))).digest()


def build_ike_sa_init_packet(
    spi_i: bytes,
    dh_group: int = 14,
    dh_pub_bytes: bytes = None,
    nonce_i: bytes = None,
    src_ip: str = "10.0.0.1",
    src_port: int = 45000,
    dst_ip: str = "127.0.0.1",
    dst_port: int = 500,
    cookie: bytes = None,
    dh_fallbacks=None,
    force_natt: bool = True,
    broaden: bool = False,
):
    """Build RFC 7296 IKE_SA_INIT request packet -> (pkt_bytes, dh_priv, nonce_i)."""
    priv = None
    if dh_pub_bytes is None:
        priv, dh_pub_bytes = generate_dh_keypair(dh_group)
    if nonce_i is None:
        nonce_i = os.urandom(32)

    items = []
    if cookie:
        items.append(pack_notify(N_COOKIE, cookie))
    groups = dh_fallbacks if (broaden and dh_fallbacks) else (dh_group,)
    items.append((PL_SA, build_ike_sa_payload(dh_groups=groups, include_gcm=True, broaden=broaden)))
    items.append((PL_KE, struct.pack("!HH", int(dh_group), 0) + dh_pub_bytes))
    items.append((PL_NONCE, nonce_i))

    # When force_natt=True, intentionally hash an unroutable decoy IP so the ePDG
    # always treats us as behind NAT and accepts UDP/4500 encapsulation.
    nat_src_ip = "192.0.2.1" if force_natt else src_ip
    items.append(pack_notify(N_NAT_DETECTION_SOURCE_IP, compute_nat_detection_hash(spi_i, b"\x00" * 8, nat_src_ip, src_port)))
    items.append(pack_notify(N_NAT_DETECTION_DESTINATION_IP, compute_nat_detection_hash(spi_i, b"\x00" * 8, dst_ip, dst_port)))
    items.append(pack_notify(N_IKEV2_FRAGMENTATION_SUPPORTED))
    # SHA-256 (2), SHA-384 (3), SHA-512 (4)
    items.append(pack_notify(N_SIGNATURE_HASH_ALGORITHMS, struct.pack("!HHH", 2, 3, 4)))

    first_p, body = pack_payload_chain(items)
    hdr = spi_i + b"\x00" * 8 + struct.pack("!BBBBII", first_p, IKE_VERSION, EXCH_IKE_SA_INIT, FLAG_INITIATOR, 0, IKE_HDR_LEN + len(body))
    return hdr + body, priv, nonce_i


def parse_ike_header(raw: bytes) -> dict:
    if len(raw) < IKE_HDR_LEN:
        raise ValueError("Truncated IKEv2 header")
    spi_i = raw[0:8]
    spi_r = raw[8:16]
    first_p, ver, exch, flags, msg_id, total_len = struct.unpack("!BBBBII", raw[16:28])
    if total_len < IKE_HDR_LEN or total_len > len(raw):
        raise ValueError(f"Invalid IKEv2 total length: {total_len} vs {len(raw)}")
    return {
        "spi_i": spi_i,
        "spi_r": spi_r,
        "first_payload": first_p,
        "version": ver,
        "exchange": exch,
        "flags": flags,
        "msg_id": msg_id,
        "length": total_len,
        "payload_bytes": raw[IKE_HDR_LEN:total_len],
    }


def parse_ike_sa_init_reply(raw: bytes) -> dict:
    """Parse responder IKE_SA_INIT message."""
    hdr = parse_ike_header(raw)
    payloads = parse_payload_chain(hdr["first_payload"], hdr["payload_bytes"])
    out = {
        "spi_i": hdr["spi_i"],
        "spi_r": hdr["spi_r"],
        "exchange": hdr["exchange"],
        "flags": hdr["flags"],
        "msg_id": hdr["msg_id"],
        "sa": None,
        "ke_group": None,
        "ke_data": b"",
        "nonce": b"",
        "notifies": {},
        "cookie": b"",
        "suggested_dh": None,
        "error_notify": None,
        "nat_src_mismatch": False,
        "nat_dst_mismatch": False,
        "frag_supported": False,
    }
    for ptype, _flags, body in payloads:
        if ptype == PL_SA:
            out["sa"] = parse_sa_payload(body)
        elif ptype == PL_KE and len(body) >= 4:
            out["ke_group"] = struct.unpack("!H", body[:2])[0]
            out["ke_data"] = body[4:]
        elif ptype == PL_NONCE:
            out["nonce"] = body
        elif ptype == PL_N and len(body) >= 4:
            _proto, spi_sz, ntype = struct.unpack("!BBH", body[:4])
            ndata = body[4 + spi_sz:]
            out["notifies"][ntype] = ndata
            if ntype == N_COOKIE:
                out["cookie"] = ndata
            elif ntype == N_INVALID_KE_PAYLOAD and len(ndata) >= 2:
                out["suggested_dh"] = struct.unpack("!H", ndata[:2])[0]
                out["error_notify"] = ntype
            elif ntype in (N_NO_PROPOSAL_CHOSEN, N_AUTHENTICATION_FAILED, N_INVALID_SYNTAX, N_UNSUPPORTED_CRITICAL_PAYLOAD):
                out["error_notify"] = ntype
            elif ntype == N_IKEV2_FRAGMENTATION_SUPPORTED:
                out["frag_supported"] = True
    return out


def probe_epdg(
    host: str,
    route_modes=("default", "direct"),
    ports=(500, 4500),
    family: str = "ipv4",
    dh_group: int = 14,
    timeout: float = 2.5,
    socks5_cfg: dict = None,
) -> dict:
    """
    Send genuine RFC 7296 IKE_SA_INIT probes across requested route modes & ports
    and return structured diagnostic matrix + Chinese summary.
    """
    t0 = time.time()
    modes = [str(m).strip().lower() for m in (route_modes or ("default", "direct")) if str(m).strip()]
    if "auto" in modes:
        modes = ["default", "direct"]
    if socks5_cfg and socks5_cfg.get("socks5_host") and "socks5" not in modes:
        modes.append("socks5")

    port_list = [int(p) for p in (ports or (500, 4500))]
    results = []
    any_replied = False
    best_route = None

    priv, pub = generate_dh_keypair(dh_group)
    del priv
    for mode in modes:
        try:
            ips = resolve_host_udp(host, family=family, route_mode=mode if mode != "socks5" else "default", timeout=timeout)
        except Exception as exc:
            for port in port_list:
                results.append({
                    "route_mode": mode,
                    "port": port,
                    "ok": False,
                    "resolved_ip": "",
                    "rtt_ms": None,
                    "reply_len": 0,
                    "status": "dns_error",
                    "detail": f"DNS 解析失败: {exc}",
                    "suggested_dh": None,
                })
            continue

        if not ips:
            for port in port_list:
                results.append({
                    "route_mode": mode,
                    "port": port,
                    "ok": False,
                    "resolved_ip": "",
                    "rtt_ms": None,
                    "reply_len": 0,
                    "status": "dns_error",
                    "detail": "DNS 未返回有效 IP 地址",
                    "suggested_dh": None,
                })
            continue

        target_ip = ips[0]
        for port in port_list:
            entry = {
                "route_mode": mode,
                "port": port,
                "ok": False,
                "resolved_ip": target_ip,
                "rtt_ms": None,
                "reply_len": 0,
                "status": "timeout",
                "detail": "",
                "suggested_dh": None,
                "selected_proposal": None,
            }
            tr = None
            try:
                tr = UdpEndpointTransport(route_mode=mode, family="ipv6" if ":" in target_ip else "ipv4", socks5_cfg=socks5_cfg, timeout=timeout)
                local_ip, local_port = tr.local_addr(target_ip)
                spi_i = os.urandom(8)
                pkt, _, _ = build_ike_sa_init_packet(
                    spi_i=spi_i,
                    dh_group=dh_group,
                    dh_pub_bytes=pub,
                    src_ip=local_ip,
                    src_port=local_port,
                    dst_ip=target_ip,
                    dst_port=port,
                    dh_fallbacks=[14, 2, 19, 20],
                    force_natt=True,
                    broaden=True,
                )
                wire_pkt = (b"\x00\x00\x00\x00" + pkt) if port == 4500 else pkt
                send_ts = time.time()
                tr.sendto(wire_pkt, (target_ip, port))
                raw_rep, _src = tr.recvfrom(4096)
                rtt = round((time.time() - send_ts) * 1000.0, 1)
                entry["rtt_ms"] = rtt
                entry["reply_len"] = len(raw_rep)

                ike_raw = raw_rep[4:] if (port == 4500 and raw_rep.startswith(b"\x00\x00\x00\x00")) else raw_rep
                rep = parse_ike_sa_init_reply(ike_raw)
                if rep["spi_i"] != spi_i:
                    entry["status"] = "unexpected_spi"
                    entry["detail"] = "收到对端响应但 SPI_I 不匹配"
                elif rep["cookie"]:
                    entry["ok"] = True
                    entry["status"] = "cookie"
                    entry["detail"] = f"ePDG 在线并要求 RFC 7296 COOKIE 防重放 ({len(rep['cookie'])}B)"
                elif rep["suggested_dh"]:
                    entry["ok"] = True
                    entry["status"] = "invalid_ke"
                    entry["suggested_dh"] = rep["suggested_dh"]
                    entry["detail"] = f"ePDG 在线，建议使用 DH Group {rep['suggested_dh']}"
                elif rep["error_notify"]:
                    nname = NOTIFY_NAMES.get(rep["error_notify"], str(rep["error_notify"]))
                    entry["ok"] = True
                    entry["status"] = nname.lower()
                    entry["detail"] = f"ePDG 在线但返回通知 {nname}"
                elif rep["sa"]:
                    entry["ok"] = True
                    entry["status"] = "replied_sa"
                    sa = rep["sa"]
                    entry["selected_proposal"] = {
                        "encr": sa["encr"],
                        "key_bits": sa["key_bits"],
                        "prf": sa["prf"],
                        "integ": sa["integ"],
                        "dh": sa["dh"],
                    }
                    entry["detail"] = f"IKE_SA_INIT 协商成功 (ENCR={sa['encr']}/{sa['key_bits']}, PRF={sa['prf']}, INTEG={sa['integ']}, DH={sa['dh']})"
                else:
                    entry["ok"] = True
                    entry["status"] = "replied"
                    entry["detail"] = f"收到 IKEv2 响应 ({len(ike_raw)} 字节)"

                if entry["ok"] and not any_replied:
                    any_replied = True
                    best_route = {"route_mode": mode, "port": port, "ip": target_ip, "rtt_ms": rtt}
            except socket.timeout:
                entry["status"] = "timeout"
                entry["detail"] = f"UDP {port} 等待回包超时 ({timeout:.1f}s)"
            except Exception as exc:
                entry["status"] = "error"
                entry["detail"] = str(exc)
            finally:
                if tr:
                    tr.close()
            results.append(entry)

    if any_replied:
        summary = (
            f"已收到 ePDG 响应！推荐链路：{best_route['route_mode']} -> "
            f"{best_route['ip']}:{best_route['port']} (RTT {best_route['rtt_ms']} ms)。"
        )
    else:
        summary = (
            "所有探测路径均超时无应答（蜂窝运营商可能拦截公网 UDP 500/4500，或当前代理节点未开启 UDP 转发）。"
            "写入目标运营商 eSIM 后，建议切到支持 UDP 的对应归属地代理节点，或在配置中启用 SOCKS5 UDP 代理后重试。"
        )

    return {
        "ok": 1,
        "host": host,
        "any_replied": any_replied,
        "best_route": best_route,
        "results": results,
        "summary": summary,
        "elapsed_ms": round((time.time() - t0) * 1000.0, 1),
    }


class IkeFragmentReassembler:
    """RFC 7383 IKEv2 Encrypted Fragment (SKF, type 53) reassembler."""

    MAX_FRAGS = 64
    MAX_BUCKETS = 8
    TTL_SEC = 30.0

    def __init__(self, max_frags: int = MAX_FRAGS, max_buckets: int = MAX_BUCKETS, ttl_sec: float = TTL_SEC):
        self.max_frags = int(max_frags)
        self.max_buckets = int(max_buckets)
        self.ttl_sec = float(ttl_sec)
        self._buckets = {}

    def _evict_stale(self, now: float):
        stale = [mid for mid, b in self._buckets.items() if (now - float(b.get("ts") or 0.0)) > self.ttl_sec]
        for mid in stale:
            del self._buckets[mid]

    def add_fragment(self, msg_id: int, frag_num: int, total_frags: int, first_payload: int, plain_chunk: bytes, now: float = None):
        """
        Store one decrypted SKF fragment plaintext per RFC 7383 Section 2.5.
        Returns `(inner_first_payload, reassembled_plaintext)` once all fragments arrive, else None.
        """
        ts = time.time() if now is None else float(now)
        self._evict_stale(ts)
        if frag_num < 1 or total_frags < 1 or frag_num > total_frags or total_frags > self.max_frags:
            raise ValueError(f"Invalid SKF fragment indices {frag_num}/{total_frags} (max={self.max_frags})")
        if msg_id in self._buckets:
            bucket = self._buckets[msg_id]
            if bucket["total"] != total_frags:
                del self._buckets[msg_id]
                raise ValueError(f"Conflicting SKF total_frags {total_frags} != {bucket['total']}")
        else:
            if len(self._buckets) >= self.max_buckets:
                oldest_mid = min(self._buckets, key=lambda k: self._buckets[k]["ts"])
                del self._buckets[oldest_mid]
            bucket = {"total": total_frags, "parts": {}, "first_payload": 0, "ts": ts}
            self._buckets[msg_id] = bucket
        bucket["parts"][frag_num] = plain_chunk
        if frag_num == 1:
            bucket["first_payload"] = first_payload
        if len(bucket["parts"]) == total_frags:
            assembled = b"".join(bucket["parts"][i] for i in range(1, total_frags + 1))
            fp = bucket["first_payload"]
            del self._buckets[msg_id]
            return fp, assembled
        return None


def _compute_ike_sk_keys(prf_id: int, encr_id: int, key_bits: int, integ_id: int, skeyseed: bytes, ni: bytes, nr: bytes, spi_i: bytes, spi_r: bytes):
    encr_len = key_bits // 8
    if encr_id == ENCR_AES_GCM_16:
        encr_len_with_salt = encr_len + 4
        integ_len = 0
    else:
        encr_len_with_salt = encr_len
        integ_len = INTEG_KEY_LEN.get(integ_id, 0)
    prf_len = PRF_KEY_LEN.get(prf_id, 32)
    total = prf_len + 2 * integ_len + 2 * encr_len_with_salt + 2 * prf_len
    mat = ike_prf_plus(prf_id, skeyseed, ni + nr + spi_i + spi_r, total)
    pos = 0
    sk_d = mat[pos:pos + prf_len]; pos += prf_len
    sk_ai = mat[pos:pos + integ_len]; pos += integ_len
    sk_ar = mat[pos:pos + integ_len]; pos += integ_len
    sk_ei = mat[pos:pos + encr_len_with_salt]; pos += encr_len_with_salt
    sk_er = mat[pos:pos + encr_len_with_salt]; pos += encr_len_with_salt
    sk_pi = mat[pos:pos + prf_len]; pos += prf_len
    sk_pr = mat[pos:pos + prf_len]; pos += prf_len
    return {
        "sk_d": sk_d,
        "sk_ai": sk_ai,
        "sk_ar": sk_ar,
        "sk_ei": sk_ei,
        "sk_er": sk_er,
        "sk_pi": sk_pi,
        "sk_pr": sk_pr,
    }


def _encrypt_ike_sk(sa_cfg: dict, sk_e: bytes, sk_a: bytes, hdr_prefix: bytes, next_payload: int, inner_plain: bytes) -> bytes:
    """Encrypt & authenticate RFC 7296 SK payload (returns full IKE packet)."""
    encr_id = sa_cfg["encr"]
    integ_id = sa_cfg["integ"]
    pad_len = (16 - ((len(inner_plain) + 1) % 16)) % 16
    padded = inner_plain + (b"\x00" * pad_len) + bytes([pad_len])

    if encr_id == ENCR_AES_GCM_16:
        key = sk_e[:-4]
        salt = sk_e[-4:]
        iv8 = os.urandom(8)
        total_len = IKE_HDR_LEN + 4 + 8 + len(padded) + 16
        hdr = hdr_prefix[:16] + bytes([PL_SK]) + hdr_prefix[17:24] + struct.pack("!I", total_len)
        sk_hdr = struct.pack("!BBH", next_payload, 0, 4 + 8 + len(padded) + 16)
        aad = hdr + sk_hdr
        ct, tag = aes_gcm_encrypt(key, salt + iv8, aad, padded, tag_len=16)
        return hdr + sk_hdr + iv8 + ct + tag

    iv16 = os.urandom(16)
    ct = aes_cbc_encrypt(sk_e, iv16, padded)
    trunc_len = INTEG_TRUNC_LEN[integ_id]
    sk_len = 4 + 16 + len(ct) + trunc_len
    total_len = IKE_HDR_LEN + sk_len
    hdr = hdr_prefix[:16] + bytes([PL_SK]) + hdr_prefix[17:24] + struct.pack("!I", total_len)
    sk_hdr = struct.pack("!BBH", next_payload, 0, sk_len)
    auth_input = hdr + sk_hdr + iv16 + ct
    icv = ike_integ(integ_id, sk_a, auth_input)
    return auth_input + icv


def _decrypt_ike_sk_body(sa_cfg: dict, sk_e: bytes, sk_a: bytes, full_pkt: bytes, is_skf: bool = False) -> tuple:
    """
    Verify ICV & decrypt one RFC 7296 SK (or RFC 7383 SKF) payload.
    Returns `(inner_first_payload, plaintext_bytes)` (for SKF also returns `(frag_num, total_frags)` in 3rd tuple slot when is_skf=True).
    """
    hdr = parse_ike_header(full_pkt)
    expected_pt = PL_SKF if is_skf else PL_SK
    if hdr["first_payload"] != expected_pt:
        raise ValueError(f"Expected payload {expected_pt}, got {hdr['first_payload']}")
    body = hdr["payload_bytes"]
    sub_hdr_len = 8 if is_skf else 4
    if len(body) < sub_hdr_len:
        raise ValueError("Truncated SK/SKF payload")
    inner_first, _flags, _sk_len = struct.unpack("!BBH", body[:4])
    frag_meta = struct.unpack("!HH", body[4:8]) if is_skf else None

    encr_id = sa_cfg["encr"]
    integ_id = sa_cfg["integ"]

    if encr_id == ENCR_AES_GCM_16:
        if len(body) < sub_hdr_len + 8 + 16:
            raise ValueError("Truncated GCM SK/SKF payload")
        iv8 = body[sub_hdr_len:sub_hdr_len + 8]
        ct = body[sub_hdr_len + 8:-16]
        tag = body[-16:]
        key = sk_e[:-4]
        salt = sk_e[-4:]
        aad = full_pkt[:IKE_HDR_LEN + sub_hdr_len]
        plain = aes_gcm_decrypt(key, salt + iv8, aad, ct, tag)
    else:
        trunc_len = INTEG_TRUNC_LEN[integ_id]
        if len(body) < sub_hdr_len + 16 + trunc_len:
            raise ValueError("Truncated CBC SK/SKF payload")
        icv_rx = body[-trunc_len:]
        icv_calc = ike_integ(integ_id, sk_a, full_pkt[:-trunc_len])
        if not hmac.compare_digest(icv_rx, icv_calc):
            raise ValueError("IKEv2 SK/SKF integrity check failed")
        iv16 = body[sub_hdr_len:sub_hdr_len + 16]
        ct = body[sub_hdr_len + 16:-trunc_len]
        plain = aes_cbc_decrypt(sk_e, iv16, ct)

    if not plain:
        raise ValueError("Empty decrypted IKEv2 payload")
    pad_len = plain[-1]
    if pad_len + 1 > len(plain):
        raise ValueError("Invalid IKEv2 padding length")
    plain_unpadded = plain[: len(plain) - 1 - pad_len]
    if is_skf:
        return inner_first, plain_unpadded, frag_meta
    return inner_first, plain_unpadded


def _decrypt_ike_sk(sa_cfg: dict, sk_e: bytes, sk_a: bytes, full_pkt: bytes) -> tuple:
    """Verify ICV & decrypt RFC 7296 SK payload -> (inner_first_payload, plaintext_bytes)."""
    return _decrypt_ike_sk_body(sa_cfg, sk_e, sk_a, full_pkt, is_skf=False)


# ---------------------------------------------------------------------------
# EAP-AKA (RFC 4187) & EAP-AKA' (RFC 5448)
# ---------------------------------------------------------------------------

def parse_eap_packet(raw: bytes) -> dict:
    if len(raw) < 4:
        raise ValueError("Truncated EAP packet")
    code, eap_id, length = struct.unpack("!BBH", raw[:4])
    if length < 4 or length > len(raw):
        raise ValueError("Invalid EAP packet length")
    eap_type = raw[4] if length >= 5 else None
    subtype = raw[5] if (eap_type in (EAP_TYPE_AKA, EAP_TYPE_AKA_PRIME) and length >= 8) else None
    attrs = []
    if subtype is not None:
        pos = 8
        while pos + 2 <= length:
            atype = raw[pos]
            alen_words = raw[pos + 1]
            alen_bytes = alen_words * 4
            if alen_words == 0 or pos + alen_bytes > length:
                raise ValueError(f"Invalid EAP-AKA attribute length at {pos}")
            attrs.append((atype, raw[pos + 2:pos + alen_bytes]))
            pos += alen_bytes
    return {
        "code": code,
        "id": eap_id,
        "length": length,
        "type": eap_type,
        "subtype": subtype,
        "attrs": attrs,
        "raw": raw[:length],
    }


def _pack_eap_attr(atype: int, payload_after_header: bytes) -> bytes:
    """Pack EAP-AKA attribute padded to a 4-byte multiple (includes 2-byte header)."""
    total = 2 + len(payload_after_header)
    pad = (4 - (total % 4)) % 4
    words = (total + pad) // 4
    return bytes([atype, words]) + payload_after_header + (b"\x00" * pad)


def build_eap_aka_packet(
    code: int,
    eap_id: int,
    eap_type: int,
    subtype: int,
    attrs: list,
    k_aut: bytes = None,
) -> bytes:
    """
    Build EAP-AKA / EAP-AKA' packet.
    If k_aut is provided, automatically appends AT_MAC (11) and computes MAC over packet.
    """
    attr_bytes = bytearray()
    for atype, aval in attrs:
        attr_bytes.extend(_pack_eap_attr(atype, aval))
    if k_aut is not None:
        mac_offset = 8 + len(attr_bytes) + 4
        attr_bytes.extend(_pack_eap_attr(AT_MAC, b"\x00\x00" + b"\x00" * 16))
    total_len = 8 + len(attr_bytes)
    pkt = bytearray(struct.pack("!BBHBBH", code, eap_id, total_len, eap_type, subtype, 0) + attr_bytes)
    if k_aut is not None:
        if eap_type == EAP_TYPE_AKA_PRIME:
            mac_val = hmac.new(k_aut, bytes(pkt), hashlib.sha256).digest()[:16]
        else:
            mac_val = hmac.new(k_aut, bytes(pkt), hashlib.sha1).digest()[:16]
        pkt[mac_offset:mac_offset + 16] = mac_val
    return bytes(pkt)


def verify_eap_aka_mac(raw_eap: bytes, eap_type: int, k_aut: bytes) -> bool:
    """Verify AT_MAC inside a received EAP-AKA / EAP-AKA' packet in constant time."""
    if len(raw_eap) < 8:
        return False
    pos = 8
    mac_pos = None
    rx_mac = None
    while pos + 2 <= len(raw_eap):
        atype = raw_eap[pos]
        alen = raw_eap[pos + 1] * 4
        if alen == 0 or pos + alen > len(raw_eap):
            return False
        if atype == AT_MAC and alen == 20:
            mac_pos = pos + 4
            rx_mac = raw_eap[mac_pos:mac_pos + 16]
            break
        pos += alen
    if mac_pos is None or rx_mac is None:
        return False
    zeroed = bytearray(raw_eap)
    zeroed[mac_pos:mac_pos + 16] = b"\x00" * 16
    if eap_type == EAP_TYPE_AKA_PRIME:
        expected = hmac.new(k_aut, bytes(zeroed), hashlib.sha256).digest()[:16]
    else:
        expected = hmac.new(k_aut, bytes(zeroed), hashlib.sha1).digest()[:16]
    return hmac.compare_digest(rx_mac, expected)


def handle_eap_aka_request(raw_eap: bytes, identity: str, auth_cb) -> tuple:
    """
    Process one EAP Request -> (response_bytes, msk_or_none).
    Handles EAP-Identity, EAP-AKA Challenge/Notification, and EAP-AKA' Challenge.
    """
    parsed = parse_eap_packet(raw_eap)
    eap_id = parsed["id"]
    etype = parsed["type"]

    if etype == EAP_TYPE_IDENTITY:
        id_b = identity.encode("utf-8")
        return struct.pack("!BBHB", EAP_RESPONSE, eap_id, 5 + len(id_b), EAP_TYPE_IDENTITY) + id_b, None

    if etype == EAP_TYPE_NOTIFICATION:
        return struct.pack("!BBHB", EAP_RESPONSE, eap_id, 5, EAP_TYPE_NOTIFICATION), None

    if etype not in (EAP_TYPE_AKA, EAP_TYPE_AKA_PRIME):
        proposed = bytes([EAP_TYPE_AKA_PRIME, EAP_TYPE_AKA])
        return struct.pack("!BBHB", EAP_RESPONSE, eap_id, 5 + len(proposed), EAP_TYPE_NAK) + proposed, None

    sub = parsed["subtype"]
    attr_map = {k: v for k, v in parsed["attrs"]}

    if sub == AKA_SUB_IDENTITY:
        id_b = identity.encode("utf-8")
        resp = build_eap_aka_packet(EAP_RESPONSE, eap_id, etype, AKA_SUB_IDENTITY, [(AT_IDENTITY, struct.pack("!H", len(id_b)) + id_b)])
        return resp, None

    if sub == AKA_SUB_NOTIFICATION:
        code_val = struct.unpack("!H", attr_map.get(AT_NOTIFICATION, b"\x00\x00"))[0]
        if code_val & 0x8000:
            return build_eap_aka_packet(EAP_RESPONSE, eap_id, etype, AKA_SUB_NOTIFICATION, []), None
        raise RuntimeError(f"EAP-AKA 服务器拒绝认证 (AT_NOTIFICATION={code_val})")

    if sub != AKA_SUB_CHALLENGE:
        return build_eap_aka_packet(EAP_RESPONSE, eap_id, etype, AKA_SUB_CLIENT_ERROR, [(AT_CLIENT_ERROR_CODE, struct.pack("!H", 0))]), None

    rand_raw = attr_map.get(AT_RAND, b"")
    autn_raw = attr_map.get(AT_AUTN, b"")
    if len(rand_raw) < 18 or len(autn_raw) < 18:
        raise ValueError("EAP-AKA Challenge missing AT_RAND or AT_AUTN")
    rand_bytes = rand_raw[2:18]
    autn_bytes = autn_raw[2:18]

    sim_res = auth_cb(rand_bytes, autn_bytes)
    if sim_res.get("status") == "sync_failure":
        auts = sim_res["auts"]
        if len(auts) != 14:
            raise ValueError("Invalid AUTS length from USIM")
        resp = build_eap_aka_packet(EAP_RESPONSE, eap_id, etype, AKA_SUB_SYNCH_FAILURE, [(AT_AUTS, auts)])
        return resp, None

    res = sim_res["res"]
    ck = sim_res["ck"]
    ik = sim_res["ik"]

    id_bytes = identity.encode("utf-8")
    if etype == EAP_TYPE_AKA_PRIME:
        kdf_vals = []
        for k, v in parsed["attrs"]:
            if k == AT_KDF:
                if len(v) < 2:
                    raise ValueError("Truncated EAP-AKA' AT_KDF attribute")
                kdf_vals.append(struct.unpack("!H", v[:2])[0])
        if kdf_vals:
            if 1 not in kdf_vals:
                raise ValueError(f"Unsupported EAP-AKA' AT_KDF values: {kdf_vals}")
            if kdf_vals[0] != 1:
                return build_eap_aka_packet(
                    EAP_RESPONSE, eap_id, etype, AKA_SUB_CHALLENGE, [(AT_KDF, struct.pack("!H", 1))]
                ), None
        if AT_KDF_INPUT in attr_map:
            kdf_in = attr_map[AT_KDF_INPUT]
            if len(kdf_in) < 2:
                raise ValueError("Truncated EAP-AKA' AT_KDF_INPUT attribute")
            net_name_len = struct.unpack("!H", kdf_in[:2])[0]
            if 2 + net_name_len > len(kdf_in):
                raise ValueError("Invalid EAP-AKA' AT_KDF_INPUT network name length")
            net_name = kdf_in[2:2 + net_name_len]
        else:
            net_name = b""
        _ckp, _ikp, _kencr, k_aut, _kre, msk, _emsk = derive_eap_aka_prime_keys(
            id_bytes, ck, ik, net_name, autn_bytes[:6]
        )
    else:
        _mk, _kencr, k_aut, msk, _emsk = derive_eap_aka_keys(id_bytes, ck, ik)

    if not verify_eap_aka_mac(parsed["raw"], etype, k_aut):
        raise ValueError("EAP-AKA Challenge AT_MAC verification failed")

    res_bits = len(res) * 8
    resp = build_eap_aka_packet(
        EAP_RESPONSE,
        eap_id,
        etype,
        AKA_SUB_CHALLENGE,
        [(AT_RES, struct.pack("!H", res_bits) + res)],
        k_aut=k_aut,
    )
    return resp, msk


# ---------------------------------------------------------------------------
# Tunnel-Mode ESP SA (RFC 4303) & Gm Transport-Mode ESP (TS 33.203)
# ---------------------------------------------------------------------------

class EspSa:
    """RFC 4303 Tunnel-mode ESP SA supporting AES-CBC + HMAC/XCBC and AES-GCM-16."""

    def __init__(self, spi: int, encr_id: int, encr_key: bytes, integ_id: int = INTEG_NONE, integ_key: bytes = b""):
        self.spi = int(spi) & 0xFFFFFFFF
        self.encr_id = int(encr_id)
        if self.encr_id not in (ENCR_AES_CBC, ENCR_AES_GCM_16):
            raise ValueError(f"Unsupported ESP encryption algorithm: {self.encr_id}")
        self.encr_key = bytes(encr_key)
        self.integ_id = int(integ_id or 0)
        if self.encr_id != ENCR_AES_GCM_16 and INTEG_TRUNC_LEN.get(self.integ_id, 0) <= 0:
            raise ValueError("Non-AEAD ESP SA requires a valid integrity algorithm")
        self.integ_key = bytes(integ_key)
        self.seq_out = 0
        self.rx_max_seq = 0
        self.rx_bitmap = 0

    def _next_seq(self) -> int:
        if self.seq_out >= 0xFFFFFFFF:
            raise OverflowError("ESP 32-bit sequence number exhausted; rekey required")
        self.seq_out += 1
        return self.seq_out

    def _check_and_update_replay(self, seq: int) -> bool:
        if seq == 0:
            return False
        if seq > self.rx_max_seq:
            diff = seq - self.rx_max_seq
            if diff >= 64:
                self.rx_bitmap = 1
            else:
                self.rx_bitmap = ((self.rx_bitmap << diff) | 1) & 0xFFFFFFFFFFFFFFFF
            self.rx_max_seq = seq
            return True
        diff = self.rx_max_seq - seq
        if diff >= 64:
            return False
        mask = 1 << diff
        if self.rx_bitmap & mask:
            return False
        self.rx_bitmap |= mask
        return True

    def encrypt(self, inner_ip_pkt: bytes, next_header: int = None) -> bytes:
        if next_header is None:
            ver = (inner_ip_pkt[0] >> 4) & 0x0F if inner_ip_pkt else 4
            next_header = 41 if ver == 6 else 4  # IP-in-IP / IPv6-in-IP

        seq = self._next_seq()
        esp_hdr = struct.pack("!II", self.spi, seq)

        if self.encr_id == ENCR_AES_GCM_16:
            key = self.encr_key[:-4]
            salt = self.encr_key[-4:]
            iv8 = os.urandom(8)
            pad_len = (4 - ((len(inner_ip_pkt) + 2) % 4)) % 4
            padding = bytes(range(1, pad_len + 1))
            plain = inner_ip_pkt + padding + bytes([pad_len, next_header])
            ct, tag = aes_gcm_encrypt(key, salt + iv8, esp_hdr, plain, tag_len=16)
            return esp_hdr + iv8 + ct + tag

        pad_len = (16 - ((len(inner_ip_pkt) + 2) % 16)) % 16
        padding = bytes(range(1, pad_len + 1))
        plain = inner_ip_pkt + padding + bytes([pad_len, next_header])
        iv16 = os.urandom(16)
        ct = aes_cbc_encrypt(self.encr_key, iv16, plain)
        body = esp_hdr + iv16 + ct
        icv = ike_integ(self.integ_id, self.integ_key, body) if self.integ_id else b""
        return body + icv

    def decrypt(self, esp_pkt: bytes) -> tuple:
        if len(esp_pkt) < 16:
            raise ValueError("Truncated ESP packet")
        spi, seq = struct.unpack("!II", esp_pkt[:8])
        if spi != self.spi:
            raise ValueError(f"ESP SPI mismatch: 0x{spi:08x} != 0x{self.spi:08x}")

        if self.encr_id == ENCR_AES_GCM_16:
            if len(esp_pkt) < 8 + 8 + 16:
                raise ValueError("Truncated GCM ESP packet")
            iv8 = esp_pkt[8:16]
            ct = esp_pkt[16:-16]
            tag = esp_pkt[-16:]
            key = self.encr_key[:-4]
            salt = self.encr_key[-4:]
            plain = aes_gcm_decrypt(key, salt + iv8, esp_pkt[:8], ct, tag)
        else:
            trunc = INTEG_TRUNC_LEN.get(self.integ_id, 0)
            if trunc <= 0:
                raise ValueError("Non-AEAD ESP packet rejected: missing integrity transform")
            if len(esp_pkt) < 8 + 16 + trunc:
                raise ValueError("Truncated CBC ESP packet")
            icv_rx = esp_pkt[-trunc:]
            icv_calc = ike_integ(self.integ_id, self.integ_key, esp_pkt[:-trunc])
            if not hmac.compare_digest(icv_rx, icv_calc):
                raise ValueError("ESP integrity check failed")
            payload_area = esp_pkt[8:-trunc]
            iv16 = payload_area[:16]
            ct = payload_area[16:]
            plain = aes_cbc_decrypt(self.encr_key, iv16, ct)

        if not self._check_and_update_replay(seq):
            raise ValueError(f"ESP replay rejected (seq={seq})")

        if len(plain) < 2:
            raise ValueError("Truncated decrypted ESP payload")
        pad_len = plain[-2]
        next_header = plain[-1]
        if pad_len + 2 > len(plain):
            raise ValueError("Invalid ESP padding length")
        inner = plain[: len(plain) - 2 - pad_len]
        return inner, next_header


def _ipv4_checksum(hdr: bytes) -> int:
    s = 0
    for i in range(0, len(hdr), 2):
        w = (hdr[i] << 8) + (hdr[i + 1] if i + 1 < len(hdr) else 0)
        s += w
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (~s) & 0xFFFF


class GmEspSa:
    """
    3GPP TS 33.203 Transport-Mode ESP wrapper applied inside the inner `vwifi0`
    path for IMS Gm signaling when the P-CSCF negotiates `Security-Server: ipsec-3gpp`.
    """

    def __init__(
        self,
        spi_c: int,
        spi_s: int,
        ck_esp: bytes,
        ik_esp: bytes,
        ealg: str = "null",
        alg: str = "hmac-sha-1-96",
        local_ip: str = "",
        pcscf_ip: str = "",
        port_c: int = 0,
        port_s: int = 0,
        local_port_c: int = 0,
        local_port_s: int = 0,
        local_spi_c: int = 0,
        local_spi_s: int = 0,
    ):
        self.spi_c = int(spi_c) & 0xFFFFFFFF
        self.spi_s = int(spi_s) & 0xFFFFFFFF
        self.local_spi_c = int(local_spi_c or 0) & 0xFFFFFFFF
        self.local_spi_s = int(local_spi_s or 0) & 0xFFFFFFFF
        self.ck_esp = bytes(ck_esp or b"")
        self.ik_esp = bytes(ik_esp or b"")
        self.ealg = str(ealg or "null").lower()
        self.alg = str(alg or "hmac-sha-1-96").lower()
        self.local_ip = str(local_ip or "")
        self.pcscf_ip = str(pcscf_ip or "")
        self.port_c = int(port_c or 0)
        self.port_s = int(port_s or 0)
        self.local_port_c = int(local_port_c or 0)
        self.local_port_s = int(local_port_s or 0)
        self.seq_out = 0
        self.seq_out_s = 0
        self.seq_out_c = 0
        self.tx_count = 0
        self.tx_c_count = 0
        self.rx_count = 0
        self.last_rx_spi = 0
        self._rx_replay = {}  # spi -> [max_seq, bitmap_64]

    def _select_outbound_sa(self, sport: int, dport: int) -> tuple:
        if self.local_port_s and sport == self.local_port_s and self.spi_c:
            return self.spi_c, True
        if self.port_c and dport == self.port_c and self.port_c != self.port_s and self.spi_c:
            return self.spi_c, True
        if self.port_s and dport == self.port_s:
            return self.spi_s, False
        if not self.port_s and not self.port_c:
            return self.spi_s, False
        return None, False

    def _matches_outbound(self, ip_pkt: bytes) -> tuple:
        if not ip_pkt:
            return False, None
        ver = (ip_pkt[0] >> 4) & 0x0F
        if ver == 4 and len(ip_pkt) >= 24:
            if (struct.unpack("!H", ip_pkt[6:8])[0] & 0x1FFF) != 0:
                return False, None
            ihl = (ip_pkt[0] & 0x0F) * 4
            proto = ip_pkt[9]
            if proto not in (6, 17) or len(ip_pkt) < ihl + 4:
                return False, None
            dst = socket.inet_ntop(socket.AF_INET, ip_pkt[16:20])
            sport, dport = struct.unpack("!HH", ip_pkt[ihl:ihl + 4])
            if self.pcscf_ip and dst != self.pcscf_ip:
                return False, None
            target_spi, is_c_dir = self._select_outbound_sa(sport, dport)
            if target_spi is None:
                return False, None
            return True, (4, ihl, proto, sport, dport, target_spi, is_c_dir)
        if ver == 6 and len(ip_pkt) >= 44:
            proto = ip_pkt[6]
            if proto not in (6, 17):
                return False, None
            dst = socket.inet_ntop(socket.AF_INET6, ip_pkt[24:40])
            sport, dport = struct.unpack("!HH", ip_pkt[40:44])
            if self.pcscf_ip and ipaddress.ip_address(dst) != ipaddress.ip_address(self.pcscf_ip):
                return False, None
            target_spi, is_c_dir = self._select_outbound_sa(sport, dport)
            if target_spi is None:
                return False, None
            return True, (6, 40, proto, sport, dport, target_spi, is_c_dir)
        return False, None

    def _compute_icv(self, data: bytes) -> bytes:
        if self.alg == "hmac-sha-1-96":
            return hmac.new(self.ik_esp[:20].ljust(20, b"\x00"), data, hashlib.sha1).digest()[:12]
        if self.alg == "hmac-md5-96":
            return hmac.new(self.ik_esp[:16].ljust(16, b"\x00"), data, hashlib.md5).digest()[:12]
        return b""

    def _check_and_update_replay(self, spi: int, seq: int) -> bool:
        if seq <= 0 or seq > 0xFFFFFFFF:
            return False
        win = self._rx_replay.get(spi)
        if win is None:
            if len(self._rx_replay) >= 8:
                oldest_spi = next(iter(self._rx_replay))
                del self._rx_replay[oldest_spi]
            self._rx_replay[spi] = [seq, 1]
            return True
        max_seq, bitmap = win
        if seq > max_seq:
            diff = seq - max_seq
            if diff >= 64:
                bitmap = 1
            else:
                bitmap = ((bitmap << diff) | 1) & 0xFFFFFFFFFFFFFFFF
            win[0] = seq
            win[1] = bitmap
            return True
        diff = max_seq - seq
        if diff >= 64:
            return False
        mask = 1 << diff
        if bitmap & mask:
            return False
        win[1] = bitmap | mask
        return True

    def wrap_ip_packet(self, ip_pkt: bytes) -> bytes:
        ok, meta = self._matches_outbound(ip_pkt)
        if not ok:
            return ip_pkt
        if self.alg not in ("hmac-sha-1-96", "hmac-md5-96"):
            raise ValueError(f"Gm ESP requires non-null integrity algorithm (got '{self.alg}')")
        ver, hdr_len, proto, _sp, _dp, target_spi, is_c_dir = meta
        if is_c_dir:
            if self.seq_out_c >= 0xFFFFFFFF:
                raise OverflowError("Gm ESP SA-c 32-bit sequence number exhausted; rekey required")
            self.seq_out_c += 1
            self.tx_c_count += 1
            seq = self.seq_out_c
        else:
            if self.seq_out_s >= 0xFFFFFFFF:
                raise OverflowError("Gm ESP SA-s 32-bit sequence number exhausted; rekey required")
            self.seq_out_s += 1
            self.seq_out = self.seq_out_s
            self.tx_count += 1
            seq = self.seq_out_s
        esp_hdr = struct.pack("!II", target_spi, seq)
        l4_payload = ip_pkt[hdr_len:]

        if "aes" in self.ealg:
            pad_len = (16 - ((len(l4_payload) + 2) % 16)) % 16
            plain = l4_payload + bytes(range(1, pad_len + 1)) + bytes([pad_len, proto])
            iv16 = os.urandom(16)
            ct = aes_cbc_encrypt(self.ck_esp[:16], iv16, plain)
            esp_body = esp_hdr + iv16 + ct
        else:
            pad_len = (4 - ((len(l4_payload) + 2) % 4)) % 4
            plain = l4_payload + bytes(range(1, pad_len + 1)) + bytes([pad_len, proto])
            esp_body = esp_hdr + plain

        esp_full = esp_body + self._compute_icv(esp_body)
        if ver == 4:
            ip_hdr = bytearray(ip_pkt[:hdr_len])
            struct.pack_into("!H", ip_hdr, 2, hdr_len + len(esp_full))
            ip_hdr[9] = 50  # ESP
            ip_hdr[10:12] = b"\x00\x00"
            struct.pack_into("!H", ip_hdr, 10, _ipv4_checksum(bytes(ip_hdr)))
            return bytes(ip_hdr) + esp_full
        ip_hdr = bytearray(ip_pkt[:40])
        struct.pack_into("!H", ip_hdr, 4, len(esp_full))
        ip_hdr[6] = 50  # ESP
        return bytes(ip_hdr) + esp_full

    def unwrap_ip_packet(self, ip_pkt: bytes) -> bytes:
        if not ip_pkt:
            return ip_pkt
        ver = (ip_pkt[0] >> 4) & 0x0F
        if ver == 4 and len(ip_pkt) >= 28:
            hdr_len = (ip_pkt[0] & 0x0F) * 4
            if ip_pkt[9] != 50:
                return ip_pkt
        elif ver == 6 and len(ip_pkt) >= 48:
            hdr_len = 40
            if ip_pkt[6] != 50:
                return ip_pkt
        else:
            return ip_pkt

        trunc = 12 if self.alg in ("hmac-sha-1-96", "hmac-md5-96") else 0
        if trunc <= 0:
            raise ValueError(f"Gm ESP refuses empty/null integrity algorithm: '{self.alg}'")
        esp = ip_pkt[hdr_len:]
        if len(esp) < 10 + trunc:
            raise ValueError("Truncated Gm ESP packet")

        spi, seq = struct.unpack("!II", esp[:8])
        if spi == 0:
            raise ValueError("Invalid Gm ESP zero SPI")
        expected_in_spis = {s for s in (self.local_spi_c, self.local_spi_s) if s}
        if expected_in_spis and spi not in expected_in_spis:
            raise ValueError(f"Unexpected Gm ESP inbound SPI 0x{spi:08x}")

        icv_rx = esp[-trunc:]
        icv_calc = self._compute_icv(esp[:-trunc])
        if not hmac.compare_digest(icv_rx, icv_calc):
            raise ValueError("Gm ESP integrity check failed")

        if not self._check_and_update_replay(spi, seq):
            raise ValueError(f"Gm ESP replay rejected (spi=0x{spi:08x}, seq={seq})")

        core = esp[:-trunc]
        if "aes" in self.ealg:
            if len(core) < 24:
                raise ValueError("Truncated Gm AES ESP")
            plain = aes_cbc_decrypt(self.ck_esp[:16], core[8:24], core[24:])
        else:
            plain = core[8:]

        if len(plain) < 2:
            raise ValueError("Truncated Gm ESP inner payload")
        pad_len = plain[-2]
        next_hdr = plain[-1]
        if pad_len + 2 > len(plain):
            raise ValueError("Invalid Gm ESP padding")
        l4_payload = plain[: len(plain) - 2 - pad_len]
        self.last_rx_spi = spi
        self.rx_count += 1

        if ver == 4:
            ip_hdr = bytearray(ip_pkt[:hdr_len])
            struct.pack_into("!H", ip_hdr, 2, hdr_len + len(l4_payload))
            ip_hdr[9] = next_hdr
            ip_hdr[10:12] = b"\x00\x00"
            struct.pack_into("!H", ip_hdr, 10, _ipv4_checksum(bytes(ip_hdr)))
            return bytes(ip_hdr) + l4_payload
        ip_hdr = bytearray(ip_pkt[:40])
        struct.pack_into("!H", ip_hdr, 4, len(l4_payload))
        ip_hdr[6] = next_hdr
        return bytes(ip_hdr) + l4_payload


# ---------------------------------------------------------------------------
# Full SWu IKEv2 / EAP-AKA Tunnel State Machine
# ---------------------------------------------------------------------------

def _pack_ts_all(family: str) -> bytes:
    ts4 = struct.pack("!BBH", 7, 0, 16) + struct.pack("!HH", 0, 65535) + b"\x00\x00\x00\x00" + b"\xff\xff\xff\xff"
    ts6 = struct.pack("!BBH", 8, 0, 40) + struct.pack("!HH", 0, 65535) + (b"\x00" * 16) + (b"\xff" * 16)
    selectors = (ts6 + ts4) if family == "ipv6" else (ts4 + ts6)
    return struct.pack("!B3x", 2) + selectors


def _pack_cp_request(apn: str = "ims", ip_family: str = "ipv4") -> bytes:
    attrs = [
        (CP_ATTR_IP4_ADDR, b""),
        (CP_ATTR_IP4_DNS, b""),
        (CP_ATTR_PCSCF_IP4, b""),
        (CP_ATTR_IP6_ADDR, b""),
        (CP_ATTR_IP6_DNS, b""),
        (CP_ATTR_PCSCF_IP6, b""),
    ]
    if ip_family == "ipv4":
        # Keep IPv6 attrs too — many ePDGs still accept dual-stack or ignore unsupported attrs
        pass
    body = bytearray(struct.pack("!B3x", CP_CFG_REQUEST))
    for atype, aval in attrs:
        body.extend(struct.pack("!HH", atype, len(aval)) + aval)
    return bytes(body)


def _parse_cp_reply(cp_body: bytes) -> dict:
    if len(cp_body) < 4:
        return {}
    out = {
        "inner_ip4": "",
        "inner_ip6": "",
        "dns4": [],
        "dns6": [],
        "pcscf4": [],
        "pcscf6": [],
        "liveness_timeout": 0,
    }
    pos = 4
    while pos + 4 <= len(cp_body):
        atype, alen = struct.unpack("!HH", cp_body[pos:pos + 4])
        atype &= 0x7FFF
        aval = cp_body[pos + 4:pos + 4 + alen]
        pos += 4 + alen
        if atype == CP_ATTR_IP4_ADDR and len(aval) == 4:
            out["inner_ip4"] = socket.inet_ntop(socket.AF_INET, aval)
        elif atype == CP_ATTR_IP4_DNS and len(aval) == 4:
            out["dns4"].append(socket.inet_ntop(socket.AF_INET, aval))
        elif atype == CP_ATTR_PCSCF_IP4 and len(aval) == 4:
            out["pcscf4"].append(socket.inet_ntop(socket.AF_INET, aval))
        elif atype == CP_ATTR_IP6_ADDR and len(aval) >= 16:
            out["inner_ip6"] = socket.inet_ntop(socket.AF_INET6, aval[:16])
        elif atype == CP_ATTR_IP6_DNS and len(aval) == 16:
            out["dns6"].append(socket.inet_ntop(socket.AF_INET6, aval))
        elif atype == CP_ATTR_PCSCF_IP6 and len(aval) == 16:
            out["pcscf6"].append(socket.inet_ntop(socket.AF_INET6, aval))
        elif atype == CP_ATTR_LIVENESS_TIMEOUT and len(aval) == 4:
            out["liveness_timeout"] = struct.unpack("!I", aval)[0]
    return out


class SwuIkeClient:
    """RFC 7296 + 3GPP TS 24.302 SWu IKEv2 client over UdpEndpointTransport."""

    def __init__(
        self,
        epdg_host: str,
        nai: str,
        apn: str = "ims",
        route_mode: str = "default",
        epdg_port: int = 500,
        force_natt: bool = True,
        ip_family: str = "ipv4",
        dh_group: int = 14,
        socks5_cfg: dict = None,
        timeout: float = 6.0,
        auth_cb=None,
        imei: str = "",
        epdg_ip_override: str = "",
    ):
        self.epdg_host = epdg_host
        self.nai = nai
        self.apn = apn or "ims"
        self.route_mode = route_mode
        self.epdg_port = int(epdg_port or 500)
        self.force_natt = bool(force_natt)
        self.ip_family = "ipv6" if str(ip_family).lower() == "ipv6" else "ipv4"
        self.dh_group = int(dh_group or 14)
        self.socks5_cfg = dict(socks5_cfg or {})
        self.timeout = float(timeout)
        self.auth_cb = auth_cb
        self.imei = str(imei or "")
        self.epdg_ip_override = str(epdg_ip_override or "").strip()

        self.transport = None
        self.epdg_ip = ""
        self.active_port = self.epdg_port
        self.natt_active = False

        self.spi_i = os.urandom(8)
        self.spi_r = b"\x00" * 8
        self.msg_id = 0
        self.sa_cfg = None
        self.keys = {}
        self.esp_in = None
        self.esp_out = None
        self.cp_info = {}
        self.frag_reassembler = IkeFragmentReassembler()

        # Initiator DPD tracking (RFC 7296 window=1)
        self.dpd_max_misses = 4
        self._pending_dpd_msg_id = None
        self._pending_dpd_pkt = None
        self._pending_dpd_ts = 0.0
        self._pending_dpd_misses = 0

        # Responder request Message ID anti-replay tracking
        self._max_peer_req_id = -1
        self._last_peer_act = ""
        self._last_peer_resp_pkt = None
        self._peer_dup_count = 0

    def _send_ike(self, pkt: bytes, port: int = None):
        p = int(port or self.active_port)
        wire = (b"\x00\x00\x00\x00" + pkt) if (p == 4500 or self.natt_active) else pkt
        self.transport.sendto(wire, (self.epdg_ip, p))

    def _recv_ike(self, expected_msg_id: int = None) -> tuple:
        deadline = time.time() + self.timeout
        while True:
            rem = max(0.2, deadline - time.time())
            self.transport.settimeout(rem)
            raw, _src = self.transport.recvfrom(8192)
            if (self.active_port == 4500 or self.natt_active) and len(raw) >= 4:
                if raw == b"\xff":
                    continue
                if raw[:4] != b"\x00\x00\x00\x00":
                    # Non-IKE (ESP) packet while waiting for IKE
                    continue
                raw = raw[4:]
            hdr = parse_ike_header(raw)
            if hdr["spi_i"] != self.spi_i:
                continue
            if expected_msg_id is not None and hdr["msg_id"] != expected_msg_id:
                continue
            return raw, hdr

    def _recv_encrypted_ike(self, expected_msg_id: int) -> tuple:
        while True:
            raw, hdr = self._recv_ike(expected_msg_id)
            if hdr["first_payload"] == PL_SKF:
                inner_fp, plain_chunk, (frag_num, total_frags) = _decrypt_ike_sk_body(
                    self.sa_cfg, self.keys["sk_er"], self.keys["sk_ar"], raw, is_skf=True
                )
                done = self.frag_reassembler.add_fragment(hdr["msg_id"], frag_num, total_frags, inner_fp, plain_chunk)
                if done is None:
                    continue
                inner_first, plain = done
                return inner_first, parse_payload_chain(inner_first, plain)
            inner_first, plain = _decrypt_ike_sk(self.sa_cfg, self.keys["sk_er"], self.keys["sk_ar"], raw)
            return inner_first, parse_payload_chain(inner_first, plain)

    def connect(self) -> dict:
        if self.epdg_ip_override:
            self.epdg_ip = self.epdg_ip_override
        else:
            ips = resolve_host_udp(self.epdg_host, family=self.ip_family, route_mode=self.route_mode if self.route_mode != "socks5" else "default", timeout=self.timeout)
            if not ips:
                raise RuntimeError(f"无法解析 ePDG 域名: {self.epdg_host}")
            self.epdg_ip = ips[0]
        self.transport = UdpEndpointTransport(
            route_mode=self.route_mode,
            family="ipv6" if ":" in self.epdg_ip else "ipv4",
            socks5_cfg=self.socks5_cfg,
            timeout=self.timeout,
        )

        # Phase 1: IKE_SA_INIT with up to 3 retries (COOKIE / INVALID_KE_PAYLOAD)
        cookie = None
        cur_dh = self.dh_group
        local_ip, local_port = self.transport.local_addr(self.epdg_ip)
        self.natt_active = (self.active_port == 4500)

        init_req_raw = b""
        init_rep_raw = b""
        init_rep = None
        dh_priv = None
        nonce_i = None

        for _attempt in range(4):
            pkt, dh_priv, nonce_i = build_ike_sa_init_packet(
                spi_i=self.spi_i,
                dh_group=cur_dh,
                src_ip=local_ip,
                src_port=local_port,
                dst_ip=self.epdg_ip,
                dst_port=self.active_port,
                cookie=cookie,
                dh_fallbacks=[14, 2, 19, 20],
                force_natt=self.force_natt,
                broaden=True,
            )
            init_req_raw = pkt
            self._send_ike(pkt, self.active_port)
            init_rep_raw, _hdr = self._recv_ike(expected_msg_id=0)
            init_rep = parse_ike_sa_init_reply(init_rep_raw)
            if init_rep["cookie"]:
                cookie = init_rep["cookie"]
                continue
            if init_rep["suggested_dh"]:
                cur_dh = init_rep["suggested_dh"]
                continue
            if init_rep["error_notify"]:
                nname = NOTIFY_NAMES.get(init_rep["error_notify"], str(init_rep["error_notify"]))
                raise RuntimeError(f"IKE_SA_INIT 被 ePDG 拒绝: {nname}")
            break

        if not init_rep or not init_rep.get("sa") or not init_rep.get("ke_data"):
            raise RuntimeError("IKE_SA_INIT 未收到完整的 SA 或 KE 响应")

        nr = init_rep.get("nonce") or b""
        if not (16 <= len(nr) <= 256):
            raise ValueError(f"Invalid responder IKE_SA_INIT nonce length: {len(nr)}")
        if init_rep.get("ke_group") != cur_dh:
            raise ValueError(f"Responder KE DH group {init_rep.get('ke_group')} != expected {cur_dh}")
        validate_selected_ike_sa(init_rep["sa"], expected_dh=cur_dh, include_gcm=True, broaden=True)

        self.spi_r = init_rep["spi_r"]
        if self.spi_r == b"\x00" * 8:
            raise ValueError("Responder returned invalid zero SPI_r")
        self.sa_cfg = init_rep["sa"]
        shared = compute_dh_shared(cur_dh, dh_priv, init_rep["ke_data"])
        skeyseed = _derive_skeyseed(self.sa_cfg["prf"], nonce_i, nr, shared)
        self.keys = _compute_ike_sk_keys(
            self.sa_cfg["prf"],
            self.sa_cfg["encr"],
            self.sa_cfg["key_bits"],
            self.sa_cfg["integ"],
            skeyseed,
            nonce_i,
            nr,
            self.spi_i,
            self.spi_r,
        )

        # Float to UDP 4500 if NAT-T detected or force_natt enabled
        if (N_NAT_DETECTION_SOURCE_IP in init_rep["notifies"]) or (N_NAT_DETECTION_DESTINATION_IP in init_rep["notifies"]) or self.force_natt:
            self.active_port = 4500
            self.natt_active = True

        # Phase 2: IKE_AUTH #1 (IDi + IDr(APN) + CP + SAi2 + TSi + TSr + INITIAL_CONTACT + EAP_ONLY)
        self.msg_id = 1
        spi_child_in = os.urandom(4)
        idi_body = struct.pack("!B3x", 3) + self.nai.encode("utf-8")      # ID_RFC822_ADDR
        idr_body = struct.pack("!B3x", 2) + self.apn.encode("utf-8")      # ID_FQDN (APN)
        auth_items = [
            (PL_IDi, idi_body),
            (PL_IDr, idr_body),
            pack_notify(N_INITIAL_CONTACT),
            pack_notify(N_EAP_ONLY_AUTHENTICATION),
            pack_notify(N_PCSCF_RESELECTION_SUPPORT),
            (PL_CP, _pack_cp_request(self.apn, self.ip_family)),
            (PL_SA, build_child_sa_payload(spi_child_in, include_gcm=True)),
            (PL_TSi, _pack_ts_all(self.ip_family)),
            (PL_TSr, _pack_ts_all(self.ip_family)),
        ]
        fp, inner_plain = pack_payload_chain(auth_items)
        hdr_p = self.spi_i + self.spi_r + struct.pack("!BBBBII", PL_SK, IKE_VERSION, EXCH_IKE_AUTH, FLAG_INITIATOR, self.msg_id, 0)
        self._send_ike(_encrypt_ike_sk(self.sa_cfg, self.keys["sk_ei"], self.keys["sk_ai"], hdr_p, fp, inner_plain))

        # EAP-AKA loop
        msk = None
        idr_rx_body = b""
        msk_auth_rx_body = b""
        resp_auth_verified = False
        child_sa_cfg = None
        cp_parsed = {}
        pending_dev_id_type = None

        def _maybe_append_dev_id(items):
            nonlocal pending_dev_id_type
            if pending_dev_id_type is not None:
                digits = re.sub(r"[^0-9]", "", self.imei or "")
                if 14 <= len(digits) <= 16:
                    items.append(pack_notify(N_DEVICE_IDENTITY, encode_device_identity_notify(digits, pending_dev_id_type)))
                pending_dev_id_type = None

        for _round in range(8):
            _inner_f, pls = self._recv_encrypted_ike(self.msg_id)
            pmap = {}
            for pt, _fl, bd in pls:
                pmap.setdefault(pt, []).append(bd)

            rx_notifies = []
            if PL_N in pmap:
                for nbd in pmap[PL_N]:
                    if len(nbd) >= 4:
                        spi_sz = nbd[1]
                        ntype = struct.unpack("!H", nbd[2:4])[0]
                        ndata = nbd[4 + spi_sz:]
                        rx_notifies.append((ntype, NOTIFY_NAMES.get(ntype, str(ntype)), ndata.hex()))
                        if ntype in FATAL_IKE_AUTH_NOTIFIES:
                            raise RuntimeError(f"IKE_AUTH 被拒绝: {NOTIFY_NAMES.get(ntype, ntype)} ({ntype})")
                        if ntype == N_DEVICE_IDENTITY:
                            pending_dev_id_type = ndata[0] if ndata else 1

            if PL_IDr in pmap:
                idr_rx_body = pmap[PL_IDr][0]
            if PL_AUTH in pmap:
                # Only treat Method 2 (Shared Key MIC) received after MSK derivation as EAP-MSK AUTH;
                # ignore Method 1/14 (RSA/ECDSA certificate signature) sent in initial ePDG reply.
                for abd in pmap[PL_AUTH]:
                    if len(abd) >= 4 and abd[0] == 2 and msk is not None:
                        msk_auth_rx_body = abd
            if PL_CP in pmap:
                cp_parsed = _parse_cp_reply(pmap[PL_CP][0])
            if PL_SA in pmap:
                child_sa_cfg = parse_sa_payload(pmap[PL_SA][0])

            if PL_EAP not in pmap:
                # Final IKE_AUTH completion
                if not msk_auth_rx_body or not child_sa_cfg:
                    raise RuntimeError(f"IKE_AUTH 未返回对端 Shared-Key AUTH 或 Child SA (payloads={sorted(pmap.keys())}, notifies={rx_notifies})")
                break

            eap_pkt = pmap[PL_EAP][0]
            ep = parse_eap_packet(eap_pkt)
            if ep["code"] == EAP_FAILURE:
                raise RuntimeError("ePDG 返回 EAP-Failure 鉴权失败")

            if ep["code"] == EAP_SUCCESS:
                if not msk:
                    raise RuntimeError("收到 EAP-Success 但未派生 MSK")
                # Verify responder Shared-Key AUTH (if already attached) & send initiator AUTH
                # Responder signed octets: RealMessage2 || Ni || PRF(SK_pr, IDr')
                if msk_auth_rx_body and idr_rx_body:
                    _verify_ike_auth(self.sa_cfg["prf"], self.keys["sk_pr"], msk, init_rep_raw, nonce_i, idr_rx_body, msk_auth_rx_body)
                    resp_auth_verified = True
                self.msg_id += 1
                init_auth = _compute_ike_auth(self.sa_cfg["prf"], self.keys["sk_pi"], msk, init_req_raw, init_rep["nonce"], idi_body)
                out_items = [(PL_AUTH, init_auth)]
                _maybe_append_dev_id(out_items)
                fp, inner_plain = pack_payload_chain(out_items)
                hdr_p = self.spi_i + self.spi_r + struct.pack("!BBBBII", PL_SK, IKE_VERSION, EXCH_IKE_AUTH, FLAG_INITIATOR, self.msg_id, 0)
                self._send_ike(_encrypt_ike_sk(self.sa_cfg, self.keys["sk_ei"], self.keys["sk_ai"], hdr_p, fp, inner_plain))
                continue

            if ep["code"] == EAP_REQUEST:
                if self.auth_cb is None:
                    raise RuntimeError("未提供 USIM AUTHENTICATE 回调")
                eap_resp, new_msk = handle_eap_aka_request(eap_pkt, self.nai, self.auth_cb)
                if new_msk:
                    msk = new_msk
                self.msg_id += 1
                out_items = [(PL_EAP, eap_resp)]
                _maybe_append_dev_id(out_items)
                fp, inner_plain = pack_payload_chain(out_items)
                hdr_p = self.spi_i + self.spi_r + struct.pack("!BBBBII", PL_SK, IKE_VERSION, EXCH_IKE_AUTH, FLAG_INITIATOR, self.msg_id, 0)
                self._send_ike(_encrypt_ike_sk(self.sa_cfg, self.keys["sk_ei"], self.keys["sk_ai"], hdr_p, fp, inner_plain))

        if not resp_auth_verified:
            if not msk or not idr_rx_body or not msk_auth_rx_body:
                raise RuntimeError("IKE_AUTH 缺少服务端 Shared-Key AUTH 或 IDr 认证载荷")
            _verify_ike_auth(self.sa_cfg["prf"], self.keys["sk_pr"], msk, init_rep_raw, nonce_i, idr_rx_body, msk_auth_rx_body)

        validate_selected_child_sa(child_sa_cfg, include_gcm=True)

        # Derive Child SA KEYMAT: KEYMAT = prf+(SK_d, Ni | Nr)
        c_encr = child_sa_cfg["encr"]
        c_kbits = child_sa_cfg["key_bits"]
        c_integ = child_sa_cfg["integ"]
        c_elen = (c_kbits // 8) + (4 if c_encr == ENCR_AES_GCM_16 else 0)
        c_ilen = 0 if c_encr == ENCR_AES_GCM_16 else INTEG_KEY_LEN.get(c_integ, 0)
        cmat = ike_prf_plus(self.sa_cfg["prf"], self.keys["sk_d"], nonce_i + init_rep["nonce"], 2 * (c_elen + c_ilen))
        p = 0
        ei_key = cmat[p:p + c_elen]; p += c_elen
        ai_key = cmat[p:p + c_ilen]; p += c_ilen
        er_key = cmat[p:p + c_elen]; p += c_elen
        ar_key = cmat[p:p + c_ilen]; p += c_ilen

        spi_in_int = struct.unpack("!I", spi_child_in)[0]
        spi_out_int = struct.unpack("!I", child_sa_cfg["spi"])[0]
        self.esp_out = EspSa(spi_out_int, c_encr, ei_key, c_integ, ai_key)
        self.esp_in = EspSa(spi_in_int, c_encr, er_key, c_integ, ar_key)
        self.cp_info = cp_parsed
        return {
            "epdg_ip": self.epdg_ip,
            "epdg_port": self.active_port,
            "spi_in": f"0x{spi_in_int:08x}",
            "spi_out": f"0x{spi_out_int:08x}",
            **cp_parsed,
        }

    def send_nat_keepalive(self):
        if self.transport and self.epdg_ip and self.natt_active:
            self.transport.sendto(b"\xff", (self.epdg_ip, self.active_port))

    def send_dpd(self):
        if not self.transport or not self.sa_cfg:
            return
        if self._pending_dpd_msg_id is not None and self._pending_dpd_pkt is not None:
            if self._pending_dpd_misses >= self.dpd_max_misses:
                raise RuntimeError("ePDG DPD 心跳超时")
            self._pending_dpd_misses += 1
            self._send_ike(self._pending_dpd_pkt)
            return
        self.msg_id += 1
        hdr_p = self.spi_i + self.spi_r + struct.pack("!BBBBII", PL_SK, IKE_VERSION, EXCH_INFORMATIONAL, FLAG_INITIATOR, self.msg_id, 0)
        pkt = _encrypt_ike_sk(self.sa_cfg, self.keys["sk_ei"], self.keys["sk_ai"], hdr_p, PL_NONE, b"")
        self._pending_dpd_msg_id = self.msg_id
        self._pending_dpd_pkt = pkt
        self._pending_dpd_ts = time.time()
        self._pending_dpd_misses = 0
        self._send_ike(pkt)

    def handle_inbound_ike(self, ike_raw: bytes) -> str:
        """Handle inbound encrypted DPD request/ACK or DELETE informational packets."""
        if not self.sa_cfg or not self.keys:
            raise ValueError("IKE SA not established")
        hdr = parse_ike_header(ike_raw)
        if hdr["spi_i"] != self.spi_i:
            raise ValueError("IKE SPI_i mismatch")
        if self.spi_r != (b"\x00" * 8) and hdr["spi_r"] != self.spi_r:
            raise ValueError("IKE SPI_r mismatch")
        if hdr["first_payload"] not in (PL_SK, PL_SKF):
            raise ValueError(f"Unencrypted inbound IKE packet rejected (first_payload={hdr['first_payload']})")

        if hdr["first_payload"] == PL_SKF:
            inner_fp, plain_chunk, (frag_num, total_frags) = _decrypt_ike_sk_body(
                self.sa_cfg, self.keys["sk_er"], self.keys["sk_ar"], ike_raw, is_skf=True
            )
            done = self.frag_reassembler.add_fragment(hdr["msg_id"], frag_num, total_frags, inner_fp, plain_chunk)
            if done is None:
                return "fragment"
            inner_f, plain = done
        else:
            inner_f, plain = _decrypt_ike_sk(self.sa_cfg, self.keys["sk_er"], self.keys["sk_ar"], ike_raw)

        if hdr["exchange"] != EXCH_INFORMATIONAL:
            return "ignored"

        pls = parse_payload_chain(inner_f, plain)
        has_delete = any(pt == PL_D for pt, _fl, _bd in pls)
        is_resp = bool(hdr["flags"] & FLAG_RESPONSE)
        msg_id = hdr["msg_id"]

        if is_resp:
            if self._pending_dpd_msg_id is not None and msg_id == self._pending_dpd_msg_id:
                self._pending_dpd_msg_id = None
                self._pending_dpd_pkt = None
                self._pending_dpd_ts = 0.0
                self._pending_dpd_misses = 0
                return "deleted" if has_delete else "dpd_ack"
            return "ignored"

        # Responder-initiated INFORMATIONAL request: enforce monotonic Message ID anti-replay
        if msg_id < self._max_peer_req_id:
            raise ValueError(f"Replayed IKE responder request msg_id={msg_id} < {self._max_peer_req_id}")
        if msg_id == self._max_peer_req_id:
            if self._last_peer_act == "deleted" or has_delete or not self._last_peer_resp_pkt:
                raise ValueError(f"Replayed IKE responder request msg_id={msg_id} rejected")
            self._peer_dup_count += 1
            if self._peer_dup_count > 3:
                raise ValueError(f"Excessive duplicate IKE request msg_id={msg_id}")
            self._send_ike(self._last_peer_resp_pkt)
            return "dpd_dup"

        self._max_peer_req_id = msg_id
        self._peer_dup_count = 0
        resp_hdr = self.spi_i + self.spi_r + struct.pack(
            "!BBBBII", PL_SK, IKE_VERSION, EXCH_INFORMATIONAL, FLAG_INITIATOR | FLAG_RESPONSE, msg_id, 0
        )
        resp_pkt = _encrypt_ike_sk(self.sa_cfg, self.keys["sk_ei"], self.keys["sk_ai"], resp_hdr, PL_NONE, b"")
        self._send_ike(resp_pkt)
        if has_delete:
            self._last_peer_act = "deleted"
            self._last_peer_resp_pkt = None
            return "deleted"
        self._last_peer_act = "dpd_req"
        self._last_peer_resp_pkt = resp_pkt
        return "dpd_req"

    def send_delete(self):
        if not self.transport or not self.sa_cfg:
            return
        try:
            self.msg_id += 1
            del_body = struct.pack("!BBH", 1, 0, 0)  # Delete IKE SA
            fp, inner_plain = pack_payload_chain([(PL_D, del_body)])
            hdr_p = self.spi_i + self.spi_r + struct.pack("!BBBBII", PL_SK, IKE_VERSION, EXCH_INFORMATIONAL, FLAG_INITIATOR, self.msg_id, 0)
            self._send_ike(_encrypt_ike_sk(self.sa_cfg, self.keys["sk_ei"], self.keys["sk_ai"], hdr_p, fp, inner_plain))
        except Exception:
            pass

    def close(self):
        if self.transport:
            self.transport.close()
            self.transport = None


def _derive_skeyseed(prf_id: int, ni: bytes, nr: bytes, shared: bytes) -> bytes:
    """RFC 7296 Section 2.14 SKEYSEED derivation (64-bit nonce truncation for AES-XCBC-PRF-128)."""
    if int(prf_id) == PRF_AES128_XCBC:
        if len(ni) < 8 or len(nr) < 8:
            raise ValueError("Nonces must be at least 8 bytes for PRF_AES128_XCBC")
        key = ni[:8] + nr[:8]
    else:
        key = ni + nr
    return ike_prf(int(prf_id), key, shared)


def _compute_ike_auth(prf_id: int, sk_p: bytes, shared_auth_key: bytes, init_msg: bytes, peer_nonce: bytes, id_body: bytes) -> bytes:
    mac_id = ike_prf(prf_id, sk_p, id_body)
    signed_octets = init_msg + peer_nonce + mac_id
    pad_key = ike_prf(prf_id, shared_auth_key, KEY_PAD_IKEV2)
    auth_val = ike_prf(prf_id, pad_key, signed_octets)
    return struct.pack("!B3x", 2) + auth_val  # Auth Method 2 = Shared Key Message Integrity Code


def _verify_ike_auth(prf_id: int, sk_p: bytes, shared_auth_key: bytes, init_msg: bytes, peer_nonce: bytes, id_body: bytes, auth_rx_body: bytes):
    if len(auth_rx_body) < 4:
        raise ValueError("Truncated responder AUTH payload")
    expected = _compute_ike_auth(prf_id, sk_p, shared_auth_key, init_msg, peer_nonce, id_body)
    if not hmac.compare_digest(expected[4:], auth_rx_body[4:]):
        raise ValueError("Responder IKE_AUTH MAC mismatch")
