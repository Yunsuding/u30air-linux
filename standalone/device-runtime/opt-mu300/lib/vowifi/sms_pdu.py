#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
3GPP TS 24.011 (RP-DATA / RP-ACK / RP-ERROR) & TS 23.040 (SMS-DELIVER / SMS-SUBMIT)
codec with full GSM 7-bit default alphabet + extension table, UCS-2, and UDH
multipart concatenation reassembly / segmentation.
"""

from datetime import datetime, timedelta, timezone
import math
import re
import time

GSM7_BASIC = (
    "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\x1bÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?"
    "¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
)

GSM7_EXT = {
    "\f": 0x0A,
    "^": 0x14,
    "{": 0x28,
    "}": 0x29,
    "\\": 0x2F,
    "[": 0x3C,
    "~": 0x3D,
    "]": 0x3E,
    "|": 0x40,
    "€": 0x65,
}
GSM7_EXT_REV = {v: k for k, v in GSM7_EXT.items()}
GSM7_BASIC_MAP = {ch: idx for idx, ch in enumerate(GSM7_BASIC) if ch != "\x1b"}


def encode_gsm7_septets(text: str):
    """Convert text to list of 7-bit GSM septets, or None if UCS-2 is required."""
    septets = []
    for ch in text:
        if ch in GSM7_BASIC_MAP:
            septets.append(GSM7_BASIC_MAP[ch])
        elif ch in GSM7_EXT:
            septets.append(0x1B)
            septets.append(GSM7_EXT[ch])
        else:
            return None
    return septets


def pack_gsm7_septets(septets: list, fill_bits: int = 0) -> bytes:
    """Pack list of 7-bit values into octets starting with `fill_bits` padding bits."""
    bit_buf = 0
    bit_cnt = int(fill_bits)
    out = bytearray()
    for s in septets:
        bit_buf |= (s & 0x7F) << bit_cnt
        bit_cnt += 7
        while bit_cnt >= 8:
            out.append(bit_buf & 0xFF)
            bit_buf >>= 8
            bit_cnt -= 8
    if bit_cnt > 0:
        out.append(bit_buf & 0xFF)
    return bytes(out)


def unpack_gsm7_septets(data: bytes, septet_count: int, fill_bits: int = 0) -> str:
    """Unpack `septet_count` 7-bit septets from `data`, skipping `fill_bits` leading bits."""
    if septet_count <= 0:
        return ""
    total_bits = int.from_bytes(data, "little") >> int(fill_bits)
    out = []
    esc = False
    for i in range(septet_count):
        val = (total_bits >> (7 * i)) & 0x7F
        if esc:
            out.append(GSM7_EXT_REV.get(val, " "))
            esc = False
        elif val == 0x1B:
            esc = True
        else:
            out.append(GSM7_BASIC[val] if val < len(GSM7_BASIC) else " ")
    return "".join(out)


def pack_gsm7(text: str, fill_bits: int = 0) -> tuple:
    """Pack text into GSM 7-bit -> (packed_bytes, total_septet_units)."""
    septets = encode_gsm7_septets(text)
    if septets is None:
        raise ValueError("Text contains non-GSM7 characters")
    return pack_gsm7_septets(septets, fill_bits=fill_bits), len(septets)


def unpack_gsm7(data: bytes, septet_count: int, fill_bits: int = 0) -> str:
    return unpack_gsm7_septets(data, septet_count, fill_bits=fill_bits)


def _decode_semi_octet(bcd: bytes) -> str:
    digits = []
    for b in bcd:
        lo = b & 0x0F
        hi = (b >> 4) & 0x0F
        for n in (lo, hi):
            if n <= 9:
                digits.append(str(n))
            elif n == 0x0A:
                digits.append("*")
            elif n == 0x0B:
                digits.append("#")
            elif n == 0x0C:
                digits.append("a")
            elif n == 0x0D:
                digits.append("b")
            elif n == 0x0E:
                digits.append("c")
    return "".join(digits)


def _encode_semi_octet(digits: str) -> bytes:
    nibbles = []
    for ch in digits:
        if "0" <= ch <= "9":
            nibbles.append(int(ch))
        elif ch == "*":
            nibbles.append(0x0A)
        elif ch == "#":
            nibbles.append(0x0B)
    if len(nibbles) % 2 == 1:
        nibbles.append(0x0F)
    out = bytearray()
    for i in range(0, len(nibbles), 2):
        out.append((nibbles[i + 1] << 4) | nibbles[i])
    return bytes(out)


def decode_tp_address(raw: bytes, pos: int) -> tuple:
    """Decode TS 23.040 TP-OA / TP-DA starting at `pos` -> (address_str, new_pos)."""
    if pos + 2 > len(raw):
        return "", len(raw)
    digit_len = raw[pos]
    ton_npi = raw[pos + 1]
    pos += 2
    byte_len = math.ceil(digit_len / 2.0)
    addr_bytes = raw[pos:pos + byte_len]
    pos += byte_len
    ton = (ton_npi >> 4) & 0x07
    if ton == 0x05:  # Alphanumeric (GSM 7-bit)
        septets = (digit_len * 4) // 7
        return unpack_gsm7_septets(addr_bytes, septets), pos
    num = _decode_semi_octet(addr_bytes)[:digit_len]
    if ton == 0x01 and num and not num.startswith("+"):
        num = "+" + num
    return num, pos


def encode_tp_address(number: str) -> bytes:
    """Encode TS 23.040 TP-DA address."""
    s = str(number or "").strip()
    is_intl = s.startswith("+")
    digits = re.sub(r"[^0-9*#]", "", s)
    ton_npi = 0x91 if is_intl else 0x81
    return bytes([len(digits), ton_npi]) + _encode_semi_octet(digits)


def decode_rp_address(raw: bytes, pos: int) -> tuple:
    """Decode TS 24.011 RP-OA / RP-DA (length in octets) -> (addr_str, new_pos)."""
    if pos >= len(raw):
        return "", len(raw)
    oct_len = raw[pos]
    pos += 1
    if oct_len == 0:
        return "", pos
    chunk = raw[pos:pos + oct_len]
    pos += oct_len
    if not chunk:
        return "", pos
    ton_npi = chunk[0]
    num = _decode_semi_octet(chunk[1:])
    if ((ton_npi >> 4) & 0x07) == 0x01 and num and not num.startswith("+"):
        num = "+" + num
    return num, pos


def encode_rp_address(number: str) -> bytes:
    """Encode TS 24.011 RP-DA / RP-OA (octet length prefix)."""
    s = str(number or "").strip()
    if not s:
        return b"\x00"
    is_intl = s.startswith("+")
    digits = re.sub(r"[^0-9*#]", "", s)
    if not digits:
        return b"\x00"
    ton_npi = 0x91 if is_intl else 0x81
    body = bytes([ton_npi]) + _encode_semi_octet(digits)
    return bytes([len(body)]) + body


def _decode_scts(scts: bytes) -> str:
    if len(scts) != 7:
        return ""
    vals = []
    for b in scts[:6]:
        vals.append(((b & 0x0F) * 10) + ((b >> 4) & 0x0F))
    yr, mo, dy, hr, mn, sc = vals
    tz_b = scts[6]
    lo = tz_b & 0x0F
    hi = (tz_b >> 4) & 0x0F
    sign = -1 if (lo & 0x08) else 1
    quarters = (lo & 0x07) * 10 + hi
    try:
        dt = datetime(
            2000 + yr,
            mo,
            dy,
            hr,
            mn,
            sc,
            tzinfo=timezone(timedelta(minutes=sign * quarters * 15)),
        )
        return dt.astimezone().strftime("%Y-%m-%d %H:%M:%S")
    except (ValueError, OverflowError):
        return f"20{yr:02d}-{mo:02d}-{dy:02d} {hr:02d}:{mn:02d}:{sc:02d}"


def _parse_udh(ud: bytes) -> tuple:
    if not ud:
        return 0, None
    udhl = ud[0]
    if 1 + udhl > len(ud):
        return 0, None
    hdr = ud[1:1 + udhl]
    pos = 0
    concat = None
    while pos + 2 <= len(hdr):
        iei = hdr[pos]
        ielen = hdr[pos + 1]
        iedata = hdr[pos + 2:pos + 2 + ielen]
        pos += 2 + ielen
        if iei == 0x00 and len(iedata) == 3:
            concat = (iedata[0], iedata[1], iedata[2])
        elif iei == 0x08 and len(iedata) == 4:
            concat = ((iedata[0] << 8) | iedata[1], iedata[2], iedata[3])
    return 1 + udhl, concat


def decode_tpdu_deliver(tpdu: bytes) -> dict:
    """Decode TS 23.040 SMS-DELIVER TPDU."""
    if len(tpdu) < 12:
        raise ValueError("Truncated SMS-DELIVER TPDU")
    fo = tpdu[0]
    udhi = bool(fo & 0x40)
    pos = 1
    sender, pos = decode_tp_address(tpdu, pos)
    if pos + 10 > len(tpdu):
        raise ValueError("Truncated SMS-DELIVER header fields")
    _pid = tpdu[pos]
    dcs = tpdu[pos + 1]
    timestamp = _decode_scts(tpdu[pos + 2:pos + 9])
    udl = tpdu[pos + 9]
    ud = tpdu[pos + 10:]

    udh_len = 0
    concat = None
    if udhi and ud:
        udh_len, concat = _parse_udh(ud)

    alphabet = (dcs >> 2) & 0x03
    if (dcs & 0xF0) == 0xF0:
        alphabet = 1 if (dcs & 0x04) else 0

    if alphabet == 2:  # UCS-2 (UTF-16BE)
        payload = ud[udh_len:udl] if udl <= len(ud) else ud[udh_len:]
        text = payload.decode("utf-16-be", errors="replace")
    elif alphabet == 1:  # 8-bit data
        payload = ud[udh_len:udl] if udl <= len(ud) else ud[udh_len:]
        text = payload.decode("utf-8", errors="replace")
    else:  # GSM 7-bit
        if udh_len > 0:
            udh_septets = math.ceil((udh_len * 8) / 7.0)
            fill_bits = (7 - ((udh_len * 8) % 7)) % 7
            rem_septets = max(0, udl - udh_septets)
            text = unpack_gsm7_septets(ud[udh_len:], rem_septets, fill_bits=fill_bits)
        else:
            text = unpack_gsm7_septets(ud, udl, fill_bits=0)

    return {
        "sender": sender,
        "timestamp": timestamp,
        "dcs": dcs,
        "text": text,
        "concat": concat,
    }


def decode_rp_data(raw: bytes) -> dict:
    """Decode TS 24.011 RP-DATA (Network -> MS, MTI=0x01 or MS -> Network MTI=0x00)."""
    if len(raw) < 5:
        raise ValueError("Truncated RP-DATA")
    mti = raw[0] & 0x07
    rp_mr = raw[1]
    pos = 2
    rp_oa, pos = decode_rp_address(raw, pos)
    rp_da, pos = decode_rp_address(raw, pos)
    if pos >= len(raw):
        raise ValueError("Missing RP-User-Data in RP-DATA")
    if pos + 1 + raw[pos] == len(raw):
        # Standard 3GPP TS 24.011 LV format (safe even when tpdu_len == 0x41)
        pass
    elif raw[pos] == 0x41 and pos + 2 <= len(raw) and pos + 2 + raw[pos + 1] <= len(raw):
        # Tolerate optional IEI 0x41 TLV framing
        pos += 1
    elif raw[pos] < len(raw) - pos:
        pass
    else:
        raise ValueError("Missing RP-User-Data in RP-DATA")
    if pos >= len(raw):
        raise ValueError("Truncated RP-User-Data length")
    tpdu_len = raw[pos]
    pos += 1
    tpdu = raw[pos:pos + tpdu_len]
    if len(tpdu) < tpdu_len:
        raise ValueError("Truncated TPDU inside RP-DATA")
    if not tpdu:
        raise ValueError("Empty TPDU inside RP-DATA")

    tp_mti = tpdu[0] & 0x03
    types = ("deliver", "submit_report", "status_report", "reserved") if mti == 1 else (
        "deliver_report", "submit", "command", "reserved"
    )
    tpdu_type = types[tp_mti]
    return {
        "mti": mti,
        "rp_mr": rp_mr,
        "rp_oa": rp_oa,
        "rp_da": rp_da,
        "tpdu_type": tpdu_type,
        **(decode_tpdu_deliver(tpdu) if tpdu_type == "deliver" else {}),
    }


def build_rp_ack(rp_mr: int) -> bytes:
    """Build TS 24.011 RP-ACK (MS -> Network, MTI = 0x02)."""
    return bytes([0x02, int(rp_mr) & 0xFF])


def build_rp_error(rp_mr: int, cause: int = 41) -> bytes:
    """Build TS 24.011 RP-ERROR (MS -> Network, MTI = 0x04)."""
    return bytes([0x04, int(rp_mr) & 0xFF, 0x01, int(cause) & 0x7F])


def decode_rp_status(raw: bytes) -> dict:
    """Parse TS 24.011 Network -> MS RP-ACK (0x03) or RP-ERROR (0x05)."""
    if len(raw) < 2:
        raise ValueError("Truncated RP status PDU")
    mti = raw[0] & 0x07
    rp_mr = raw[1]
    if mti == 0x03:
        return {"ok": True, "type": "RP-ACK", "rp_mr": rp_mr, "cause": 0}
    if mti == 0x05:
        cause = 0
        if len(raw) >= 4:
            cause = raw[3] & 0x7F
        return {"ok": False, "type": "RP-ERROR", "rp_mr": rp_mr, "cause": cause}
    return {"ok": False, "type": f"RP-MTI-{mti}", "rp_mr": rp_mr, "cause": -1}


def encode_rp_data_submit(rp_mr: int, smsc: str, destination: str, text: str, tp_mr: int = 0) -> list:
    """
    Encode outbound text into one or more TS 24.011 RP-DATA (MS -> Network, MTI=0x00)
    containing TS 23.040 SMS-SUBMIT TPDUs. Returns list of `(rp_mr_i, bytes)`.
    """
    msg = str(text or "")
    septets = encode_gsm7_septets(msg)
    da_bytes = encode_tp_address(destination)
    rp_da = encode_rp_address(smsc)

    chunks = []
    if septets is not None:
        if len(septets) <= 160:
            ud = pack_gsm7_septets(septets, fill_bits=0)
            chunks.append((0x11, 0x00, len(septets), ud, None))
        else:
            # Split at 153-septet boundary without splitting ESC (0x1B) pairs
            parts = []
            i = 0
            while i < len(septets):
                end = min(len(septets), i + 153)
                if end < len(septets) and septets[end - 1] == 0x1B:
                    end -= 1
                parts.append(septets[i:end])
                i = end
            ref = (int(tp_mr) ^ 0x5A) & 0xFF
            total = len(parts)
            for idx, part in enumerate(parts, 1):
                udh = bytes([0x05, 0x00, 0x03, ref, total, idx])
                udh_septets = 7  # ceil(6*8/7) = 7 septets, fill_bits = (7 - 48%7)%7 = 1
                packed = pack_gsm7_septets(part, fill_bits=1)
                ud = udh + packed
                chunks.append((0x51, 0x00, udh_septets + len(part), ud, (ref, total, idx)))
    else:
        raw_u16 = msg.encode("utf-16-be")
        if len(raw_u16) <= 140:
            chunks.append((0x11, 0x08, len(raw_u16), raw_u16, None))
        else:
            # 134 bytes max (67 UTF-16 code units) per part, avoiding surrogate pair split
            parts = []
            pos = 0
            while pos < len(raw_u16):
                end = min(len(raw_u16), pos + 134)
                if end < len(raw_u16) and end - pos >= 2:
                    last_unit = int.from_bytes(raw_u16[end - 2:end], "big")
                    if 0xD800 <= last_unit <= 0xDBFF:
                        end -= 2
                parts.append(raw_u16[pos:end])
                pos = end
            ref = (int(tp_mr) ^ 0xA5) & 0xFF
            total = len(parts)
            for idx, part in enumerate(parts, 1):
                udh = bytes([0x05, 0x00, 0x03, ref, total, idx])
                ud = udh + part
                chunks.append((0x51, 0x08, len(ud), ud, (ref, total, idx)))

    out = []
    for idx, (fo, dcs, udl, ud, _concat) in enumerate(chunks):
        cur_rp_mr = (int(rp_mr) + idx) & 0xFF
        cur_tp_mr = (int(tp_mr) + idx) & 0xFF
        # FO + TP-MR + TP-DA + TP-PID(0) + TP-DCS + TP-VP(0xA7=1 day) + TP-UDL + TP-UD
        tpdu = bytes([fo, cur_tp_mr]) + da_bytes + bytes([0x00, dcs, 0xA7, udl]) + ud
        # TS 24.011 §7.3.1.2：RP-DATA 的必选 RP-User-Data 是 LV，不带 IEI。
        rp_data = bytes([0x00, cur_rp_mr, 0x00]) + rp_da + bytes([len(tpdu)]) + tpdu
        out.append((cur_rp_mr, rp_data))
    return out


class MultipartSmsBuffer:
    """Reassemble TS 23.040 concatenated SMS parts by (sender, ref) with TTL expiration."""

    def __init__(self, ttl_sec: float = 60.0):
        self.ttl_sec = float(ttl_sec)
        self._store = {}

    def push(self, msg: dict):
        concat = msg.get("concat")
        if not concat:
            return msg
        ref, total, seq = concat
        if total <= 1 or seq < 1 or seq > total:
            return msg
        key = (str(msg.get("sender") or ""), int(ref), int(total))
        entry = self._store.setdefault(key, {"ts": time.time(), "parts": {}, "meta": msg})
        entry["parts"][seq] = msg.get("text", "")
        entry["ts"] = time.time()
        if len(entry["parts"]) >= total:
            full_text = "".join(entry["parts"].get(i, "") for i in range(1, total + 1))
            base = dict(entry["meta"])
            base["text"] = full_text
            base["multipart_total"] = total
            del self._store[key]
            return base
        return None

    def flush_expired(self, now: float = None) -> list:
        ts_now = float(time.time() if now is None else now)
        expired = []
        for key in list(self._store.keys()):
            entry = self._store[key]
            if ts_now - entry["ts"] >= self.ttl_sec:
                total = key[2]
                full_text = "".join(entry["parts"].get(i, "[缺失分片]") for i in range(1, total + 1))
                base = dict(entry["meta"])
                base["text"] = full_text
                base["multipart_incomplete"] = True
                expired.append(base)
                del self._store[key]
        return expired
