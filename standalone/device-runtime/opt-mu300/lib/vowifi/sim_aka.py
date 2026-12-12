#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Short-lived USIM / ISIM APDU reader & AKA challenge responder over U30 Air's
secondary AT FIFO broker (`/run/mu300-at4` for SIM 2, `/run/mu300-at` for SIM 1).
Never holds `/run/mu300/euicc.lock` or `$AT_DIR/lock` across idle periods.
"""

import importlib.machinery
import importlib.util
import json
import os
import re
import time

from .presets import derive_3gpp_fqdns, match_preset_by_plmn

try:
    import fcntl
except ImportError:
    fcntl = None

USIM_AID_PREFIX = "A0000000871002"
ISIM_AID_PREFIX = "A0000000871004"

_EUICC_MOD = None


def _get_euicc_module():
    global _EUICC_MOD
    if _EUICC_MOD is not None:
        return _EUICC_MOD
    here = os.path.dirname(os.path.abspath(__file__))
    cands = [
        os.environ.get("MU300_EUICC_BIN", ""),
        "/opt/mu300/bin/mu300-euicc",
        os.path.abspath(os.path.join(here, "..", "..", "bin", "mu300-euicc")),
    ]
    for p in cands:
        rp = os.path.abspath(p) if p else ""
        if rp and os.path.isfile(rp):
            loader = importlib.machinery.SourceFileLoader("mu300_euicc_vowifi_bridge", rp)
            spec = importlib.util.spec_from_loader("mu300_euicc_vowifi_bridge", loader)
            mod = importlib.util.module_from_spec(spec)
            loader.exec_module(mod)
            _EUICC_MOD = mod
            return mod
    return None


def mask_imsi(imsi: str) -> str:
    s = re.sub(r"[^0-9]", "", str(imsi or ""))
    if len(s) >= 10:
        return f"{s[:5]}••••••{s[-4:]}"
    return s


def mask_iccid(iccid: str) -> str:
    s = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()
    if len(s) >= 12:
        return f"{s[:6]}••••••{s[-4:]}"
    return s


def format_cla_for_channel(channel: int, base_cla: int = 0x00) -> int:
    """Encode ISO 7816-4 logical channel number (0..19) into CLA byte."""
    ch = int(channel)
    if ch < 0 or ch > 19:
        raise ValueError(f"Invalid logical channel: {channel}")
    if ch <= 3:
        return (base_cla & 0xFC) | ch
    return 0x40 | (base_cla & 0x10) | ((ch - 4) & 0x0F)


def decode_iccid_bcd(hex_str: str) -> str:
    """Decode EF_ICCID raw bytes (swapped nibbles) into ICCID string."""
    s = re.sub(r"[^0-9A-Fa-f]", "", str(hex_str or "")).upper()
    out = []
    for i in range(0, len(s) - 1, 2):
        lo = s[i + 1]
        hi = s[i]
        if lo != "F":
            out.append(lo)
        if hi != "F":
            out.append(hi)
    return "".join(out)


def decode_imsi_bcd(raw_bytes: bytes) -> str:
    """Decode 3GPP TS 31.102 EF_IMSI (6F07) bytes into decimal IMSI string."""
    if not raw_bytes or len(raw_bytes) < 2:
        return ""
    length = raw_bytes[0]
    if length < 1 or 1 + length > len(raw_bytes):
        body = raw_bytes[1:]
    else:
        body = raw_bytes[1:1 + length]
    if not body:
        return ""
    digits = []
    first_hi = (body[0] >> 4) & 0x0F
    if first_hi <= 9:
        digits.append(str(first_hi))
    for b in body[1:]:
        lo = b & 0x0F
        hi = (b >> 4) & 0x0F
        if lo <= 9:
            digits.append(str(lo))
        if hi <= 9:
            digits.append(str(hi))
    return "".join(digits)


def decode_mnc_len_from_ad(raw_bytes: bytes) -> int:
    """Decode MNC length (2 or 3) from 3GPP TS 31.102 EF_AD (6FAD) byte 4."""
    if raw_bytes and len(raw_bytes) >= 4:
        val = raw_bytes[3] & 0x0F
        if val in (2, 3):
            return val
    return 2


def decode_ber_tlv_80(raw_bytes: bytes) -> str:
    """Extract UTF-8/ASCII value from ISIM BER-TLV tag 0x80 (EF_IMPI/DOMAIN/IMPU)."""
    if not raw_bytes:
        return ""
    idx = 0
    while idx < len(raw_bytes):
        tag = raw_bytes[idx]
        if tag in (0xFF, 0x00):
            idx += 1
            continue
        if idx + 1 >= len(raw_bytes):
            break
        ln = raw_bytes[idx + 1]
        off = 2
        if ln == 0x81 and idx + 2 < len(raw_bytes):
            ln = raw_bytes[idx + 2]
            off = 3
        val = raw_bytes[idx + off:idx + off + ln]
        if tag == 0x80:
            return val.decode("utf-8", errors="ignore").strip("\x00 \r\n\xff")
        idx += off + ln
    return ""


def decode_ef_psismsc(raw_bytes) -> str:
    """
    Decode DF_TELECOM/EF_PSISMSC (6FE5) record 1 SIP URI TLV (tag 0x80 + 0xFF padding)
    per 3GPP TS 31.103 / TS 31.102. Returns "" on malformed or non-ASCII records.
    """
    if not raw_bytes:
        return ""
    raw = bytes.fromhex(re.sub(r"\s+", "", raw_bytes)) if isinstance(raw_bytes, str) else bytes(raw_bytes)
    if len(raw) < 2 or raw[0] != 0x80:
        return ""
    ln_byte = raw[1]
    pos = 2
    if ln_byte < 0x80:
        ln = ln_byte
    elif ln_byte == 0x81:
        if len(raw) < 3:
            return ""
        ln = raw[2]
        pos = 3
    elif ln_byte == 0x82:
        if len(raw) < 4:
            return ""
        ln = (raw[2] << 8) | raw[3]
        pos = 4
    else:
        return ""
    if ln <= 0 or pos + ln > len(raw):
        return ""
    val = raw[pos:pos + ln]
    if any(b != 0xFF for b in raw[pos + ln:]):
        return ""
    if any(b < 0x21 or b > 0x7E for b in val):
        return ""
    return val.decode("ascii")


def _decode_bcd_number(ton_npi: int, bcd_bytes: bytes) -> str:
    digits = []
    for b in bcd_bytes:
        lo = b & 0x0F
        hi = (b >> 4) & 0x0F
        for n in (lo, hi):
            if n <= 9:
                digits.append(str(n))
            elif n == 0x0A:
                digits.append("*")
            elif n == 0x0B:
                digits.append("#")
            elif n == 0x0F:
                break
    num = "".join(digits)
    if (ton_npi & 0x70) == 0x10 and num and not num.startswith("+"):
        return "+" + num
    return num


def decode_ef_smsp(raw_bytes: bytes) -> str:
    """
    Extract TS-Service Centre Address from 3GPP TS 31.102 EF_SMSP (6F42).
    Last 28 bytes hold Alpha-ID (N-28), ParamIndicators (1), TP-DA (12),
    TP-SCA (12), TP-PID (1), TP-DCS (1), TP-VP (1).
    """
    if not raw_bytes or len(raw_bytes) < 28:
        return ""
    tail = raw_bytes[-28:]
    param_ind = tail[0]
    # Bit 1 (value 0x02) == 0 means TS-Service-Centre-Address is present
    if (param_ind & 0x02) != 0:
        return ""
    sca_block = tail[13:25]
    addr_len = sca_block[0]
    if addr_len == 0xFF or addr_len < 2 or addr_len > 11:
        return ""
    ton_npi = sca_block[1]
    return _decode_bcd_number(ton_npi, sca_block[2:1 + addr_len])


def decode_ef_spn(raw_bytes: bytes) -> str:
    """Extract Service Provider Name from 3GPP TS 31.102 EF_SPN (6F46)."""
    if not raw_bytes or len(raw_bytes) < 2:
        return ""
    body = bytes(b for b in raw_bytes[1:17] if b != 0xFF)
    if not body:
        return ""
    try:
        if body[0] == 0x80:
            return body[1:].decode("utf-16-be", errors="ignore").strip("\x00 ").strip()
        return body.decode("utf-8", errors="ignore").strip("\x00 ").strip()
    except Exception:
        return body.decode("latin1", errors="ignore").strip("\x00 ").strip()


def decode_ef_gid1(raw_bytes: bytes) -> str:
    """Extract stripped uppercase hex GID1 from 3GPP TS 31.102 EF_GID1 (6F3E)."""
    if not raw_bytes:
        return ""
    end = len(raw_bytes)
    while end > 0 and raw_bytes[end - 1] == 0xFF:
        end -= 1
    return raw_bytes[:end].hex().upper()


def decode_ef_dir_aids(records) -> dict:
    """Parse EF_DIR (2F00) records and return {'usim': aid, 'isim': aid, 'aids': [...]}."""
    aids = []
    usim_aid = ""
    isim_aid = ""
    for rec in records or ():
        b = bytes.fromhex(rec) if isinstance(rec, str) else bytes(rec)
        # Application template 0x61 -> AID tag 0x4F
        i = 0
        while i < len(b):
            if b[i] in (0xFF, 0x00):
                i += 1
                continue
            if i + 1 >= len(b):
                break
            t = b[i]
            ln = b[i + 1]
            if t == 0x61:
                inner = b[i + 2:i + 2 + ln]
                j = 0
                while j + 1 < len(inner):
                    it = inner[j]
                    iln = inner[j + 1]
                    ival = inner[j + 2:j + 2 + iln]
                    if it == 0x4F and ival:
                        aid_hex = ival.hex().upper()
                        if aid_hex not in aids:
                            aids.append(aid_hex)
                        if aid_hex.startswith(USIM_AID_PREFIX) and not usim_aid:
                            usim_aid = aid_hex
                        elif aid_hex.startswith(ISIM_AID_PREFIX) and not isim_aid:
                            isim_aid = aid_hex
                    j += 2 + iln
                i += 2 + ln
            else:
                i += 2 + ln
    return {"usim": usim_aid, "isim": isim_aid, "aids": aids}


def is_blank_seed_identity(iccid: str = "", imsi: str = "") -> bool:
    """Detect blank eUICC seed / placeholder ICCID or IMSI."""
    ic = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or ""))
    im = re.sub(r"[^0-9]", "", str(imsi or ""))
    if not ic and not im:
        return True
    if ic and (ic == "89111111111111111111" or (len(ic) >= 16 and len(set(ic[2:])) == 1)):
        return True
    if im and len(im) >= 10 and len(set(im)) == 1:
        return True
    if im in ("001010123456063", "001010000000001"):
        return True
    return False


def parse_usim_auth_response(raw_bytes: bytes) -> dict:
    """
    Parse 3GPP TS 31.102 Section 7.1.2.1 USIM AUTHENTICATE response:
    - 0xDB <len(RES)> <RES> <len(CK)> <CK> <len(IK)> <IK> [<len(Kc)> <Kc>]
    - 0xDC <len(AUTS)> <AUTS> (synchronisation failure)
    """
    if not raw_bytes:
        raise ValueError("Empty USIM AUTHENTICATE response")
    tag = raw_bytes[0]
    pos = 1
    if tag == 0xDB:
        def _take():
            nonlocal pos
            if pos >= len(raw_bytes):
                raise ValueError("Truncated USIM 0xDB response")
            ln = raw_bytes[pos]
            pos += 1
            val = raw_bytes[pos:pos + ln]
            if len(val) != ln:
                raise ValueError("Truncated TLV field in USIM 0xDB response")
            pos += ln
            return val

        res = _take()
        ck = _take()
        ik = _take()
        kc = b""
        if pos < len(raw_bytes):
            kc = _take()
        return {"status": "ok", "res": res, "ck": ck, "ik": ik, "kc": kc}

    if tag == 0xDC:
        if pos >= len(raw_bytes):
            raise ValueError("Truncated USIM 0xDC response")
        ln = raw_bytes[pos]
        auts = raw_bytes[pos + 1:pos + 1 + ln]
        if len(auts) != ln:
            raise ValueError("Truncated AUTS in USIM 0xDC response")
        return {"status": "sync_failure", "auts": auts}

    raise ValueError(f"Unexpected USIM AUTHENTICATE tag: 0x{tag:02x}")


def _is_euicc_download_active() -> bool:
    state_path = os.environ.get("MU300_EUICC_DOWNLOAD_STATE", "/run/mu300/euicc-download.json")
    if not state_path or not os.path.exists(state_path):
        return False
    try:
        with open(state_path, "r", encoding="utf-8", errors="ignore") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return False
        return bool(data.get("running")) or str(data.get("status") or "").lower() in ("running", "downloading")
    except Exception:
        return False


class _ShortSimSession:
    """Acquire euicc.lock + AT FIFO lock briefly for SIM APDU commands, then release."""

    def __init__(self, slot=2, wait_sec=25, fail_fast_msg: str = ""):
        self.slot = 2 if int(slot) == 2 else 1
        self.wait_sec = float(wait_sec)
        self.fail_fast_msg = str(fail_fast_msg or "")
        self.mod = _get_euicc_module()
        if self.mod is None:
            raise RuntimeError("mu300-euicc AT 桥接组件未安装")
        self.bridge = self.mod.Mu300AtFifoBridge(slot=self.slot)
        self.lock_fp = None

    def __enter__(self):
        lock_path = getattr(self.mod, "EUICC_LOCK_FILE", "/run/mu300/euicc.lock")
        lock_dir = os.path.dirname(os.path.abspath(lock_path))
        if lock_dir:
            os.makedirs(lock_dir, exist_ok=True)
        self.lock_fp = open(lock_path, "a+", encoding="utf-8")
        deadline = time.time() + max(0.0, self.wait_sec)
        locked = False
        while True:
            try:
                if fcntl:
                    fcntl.flock(self.lock_fp.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = True
                break
            except BlockingIOError:
                if _is_euicc_download_active() or time.time() >= deadline:
                    break
                time.sleep(0.05)
        if not locked:
            self.lock_fp.close()
            self.lock_fp = None
            if _is_euicc_download_active():
                raise RuntimeError("eSIM 正在下载写卡中 (euicc.lock 已占用)，请等待写卡完成后重试")
            raise RuntimeError(self.fail_fast_msg or "eSIM / SIM 通道正忙，请稍后重试")

        try:
            self.bridge.acquire_at_lock(wait_sec=max(1, min(20, int(round(self.wait_sec)) or 1)))
            self.bridge.ensure_sim_powered()
            return self.bridge
        except Exception:
            self.bridge.close_all()
            if self.lock_fp:
                try:
                    if fcntl:
                        fcntl.flock(self.lock_fp.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
                self.lock_fp.close()
                self.lock_fp = None
            raise

    def __exit__(self, exc_type, exc, tb):
        try:
            self.bridge.close_all()
        finally:
            if self.lock_fp:
                try:
                    if fcntl:
                        fcntl.flock(self.lock_fp.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
                try:
                    self.lock_fp.close()
                except OSError:
                    pass
                self.lock_fp = None


def _tx_apdu_sw(bridge, ch: int, cla_base: int, ins: int, p1: int, p2: int, data: bytes = b"", le: int = None):
    cla = format_cla_for_channel(ch, cla_base)
    if data:
        cmd = bytes([cla, ins, p1, p2, len(data)]) + data
        if le is not None:
            cmd += bytes([le])
    elif le is not None:
        cmd = bytes([cla, ins, p1, p2, le])
    else:
        cmd = bytes([cla, ins, p1, p2])

    resp_hex = bridge.transmit_apdu(ch, cmd.hex().upper())
    if len(resp_hex) < 4:
        return b"", 0x6F00
    raw = bytes.fromhex(resp_hex)
    body, sw1, sw2 = raw[:-2], raw[-2], raw[-1]

    if sw1 == 0x6C and le is not None:
        return _tx_apdu_sw(bridge, ch, cla_base, ins, p1, p2, data=data, le=sw2)

    if sw1 == 0x61:
        get_resp = bytes([format_cla_for_channel(ch, 0x00), 0xC0, 0x00, 0x00, sw2])
        resp2_hex = bridge.transmit_apdu(ch, get_resp.hex().upper())
        if len(resp2_hex) >= 4:
            raw2 = bytes.fromhex(resp2_hex)
            body = body + raw2[:-2]
            sw1, sw2 = raw2[-2], raw2[-1]

    return body, (sw1 << 8) | sw2


def _select_and_read_binary(bridge, ch: int, fid_hex: str) -> bytes:
    fid = bytes.fromhex(fid_hex)
    _, sw = _tx_apdu_sw(bridge, ch, 0x00, 0xA4, 0x00, 0x04, data=fid, le=0x00)
    if sw not in (0x9000,) and (sw & 0xFF00) != 0x6100:
        # Try P2=0x0C (no FCP returned)
        _, sw = _tx_apdu_sw(bridge, ch, 0x00, 0xA4, 0x00, 0x0C, data=fid)
    if sw != 0x9000:
        return b""
    data, sw_r = _tx_apdu_sw(bridge, ch, 0x00, 0xB0, 0x00, 0x00, le=0x00)
    if sw_r == 0x9000:
        return data
    return b""


def _select_and_read_record(bridge, ch: int, fid_hex: str, rec_no: int = 1) -> bytes:
    fid = bytes.fromhex(fid_hex)
    _, sw = _tx_apdu_sw(bridge, ch, 0x00, 0xA4, 0x00, 0x04, data=fid, le=0x00)
    if sw != 0x9000:
        _, sw = _tx_apdu_sw(bridge, ch, 0x00, 0xA4, 0x00, 0x0C, data=fid)
    if sw != 0x9000:
        return b""
    data, sw_r = _tx_apdu_sw(bridge, ch, 0x00, 0xB2, rec_no, 0x04, le=0x00)
    return data if sw_r == 0x9000 else b""


def sanitize_sim_profile(prof: dict) -> dict:
    """Return HTTP-safe copy of read_sim_ims_profile() without full IMSI/ICCID."""
    out = {}
    for k, v in (prof or {}).items():
        if k == "_internal" or k in ("imsi", "iccid"):
            continue
        out[k] = v
    return out


def read_sim_ims_profile(slot: int = 2, preset_hint: str = "vodafone_nl") -> dict:
    """
    Read USIM + optional ISIM identifiers on the specified slot via short-lived
    AT channel session. Never touches SIM 1 data path.
    """
    s_num = 2 if int(slot) == 2 else 1
    mod = _get_euicc_module()
    active_slot = mod.get_active_sim_slot_num() if mod else 1
    out = {
        "ok": 1,
        "slot": s_num,
        "active_data_slot": active_slot,
        "active_slot_conflict": (active_slot == s_num),
        "sim_present": False,
        "blank_seed": False,
        "ready_for_vowifi": False,
        "iccid_masked": "",
        "imsi_masked": "",
        "mcc": "",
        "mnc": "",
        "mnc_len": 2,
        "usim_aid": "",
        "isim_aid": "",
        "epdg_fqdn": "",
        "ims_domain": "",
        "nai": "",
        "impi": "",
        "impu": "",
        "smsc": "",
        "smsc_psi": "",
        "matched_preset": "",
        "reason": "",
        "_internal": {"iccid": "", "imsi": "", "imei": ""},
    }

    try:
        with _ShortSimSession(slot=s_num, wait_sec=20) as bridge:
            out["sim_present"] = True
            # Read ICCID via AT+CRSM (12258 = 0x2FE2) or fallback AT+CCID
            iccid = ""
            crsm_iccid = bridge.send_at("AT+CRSM=176,12258,0,0,10", timeout_sec=5)
            m_crsm = re.search(r'\+CRSM:\s*\d+\s*,\s*\d+\s*,\s*"?([0-9A-Fa-f]+)"?', crsm_iccid or "")
            if m_crsm:
                iccid = decode_iccid_bcd(m_crsm.group(1))
            if not iccid:
                ccid_out = bridge.send_at("AT+CCID", timeout_sec=4)
                m_ccid = re.search(r"([0-9]{18,22})", ccid_out or "")
                if m_ccid:
                    iccid = m_ccid.group(1)

            # Read EF_DIR records to discover USIM & ISIM AIDs
            dir_records = []
            for rec in range(1, 5):
                r_out = bridge.send_at(f"AT+CRSM=178,12032,{rec},4,64", timeout_sec=4)
                m_rec = re.search(r'\+CRSM:\s*144\s*,\s*0\s*,\s*"?([0-9A-Fa-f]+)"?', r_out or "")
                if not m_rec:
                    break
                dir_records.append(m_rec.group(1))
            aids = decode_ef_dir_aids(dir_records)
            usim_aid = aids.get("usim") or USIM_AID_PREFIX
            isim_aid = aids.get("isim") or ""

            # Open USIM logical channel to read EF_IMSI (6F07), EF_AD (6FAD), EF_SMSP (6F42)
            imsi = ""
            mnc_len = 2
            smsc = ""
            spn = ""
            gid1 = ""
            ch = bridge.open_logic_channel(usim_aid)
            if ch > 0:
                try:
                    out["usim_aid"] = usim_aid
                    imsi_raw = _select_and_read_binary(bridge, ch, "6F07")
                    imsi = decode_imsi_bcd(imsi_raw)
                    ad_raw = _select_and_read_binary(bridge, ch, "6FAD")
                    mnc_len = decode_mnc_len_from_ad(ad_raw)
                    spn = ""
                    gid1 = ""
                    try:
                        spn = decode_ef_spn(_select_and_read_binary(bridge, ch, "6F46"))
                    except Exception:
                        pass
                    try:
                        gid1 = decode_ef_gid1(_select_and_read_binary(bridge, ch, "6F3E"))
                    except Exception:
                        pass
                    smsp_raw = _select_and_read_record(bridge, ch, "6F42", 1)
                    smsc = decode_ef_smsp(smsp_raw)
                finally:
                    bridge.close_logic_channel(ch)

            # Fallback EF_IMSI via basic CIMI if logical channel failed on active slot
            if not imsi and s_num == active_slot:
                cimi_out = bridge.send_at("AT+CIMI", timeout_sec=4)
                m_im = re.search(r"(?<![0-9])([0-9]{14,15})(?![0-9])", cimi_out or "")
                if m_im:
                    imsi = m_im.group(1)

            # Optionally read ISIM EF_IMPI (6F02), EF_DOMAIN (6F03), EF_IMPU (6F04)
            impi = ""
            isim_domain = ""
            impu = ""
            if isim_aid:
                ch_i = bridge.open_logic_channel(isim_aid)
                if ch_i > 0:
                    try:
                        out["isim_aid"] = isim_aid
                        impi = decode_ber_tlv_80(_select_and_read_binary(bridge, ch_i, "6F02"))
                        isim_domain = decode_ber_tlv_80(_select_and_read_binary(bridge, ch_i, "6F03"))
                        impu = decode_ber_tlv_80(_select_and_read_record(bridge, ch_i, "6F04", 1))
                    finally:
                        bridge.close_logic_channel(ch_i)

            out["_internal"]["iccid"] = iccid
            out["_internal"]["imsi"] = imsi
            try:
                cgsn_out = bridge.send_at("AT+CGSN", timeout_sec=3)
                m_imei = re.search(r"(?<![0-9])([0-9]{14,16})(?![0-9])", cgsn_out or "")
                if m_imei:
                    out["_internal"]["imei"] = m_imei.group(1)
            except Exception:
                pass
            try:
                psi_out = bridge.send_at('AT+CRSM=178,28645,1,4,0,,"3F007F10"', timeout_sec=4)
                m_psi = re.search(r'\+CRSM:\s*144\s*,\s*0\s*,\s*"?([0-9A-Fa-f]+)"?', psi_out or "")
                if m_psi:
                    out["smsc_psi"] = decode_ef_psismsc(m_psi.group(1))
            except Exception:
                pass
            out["iccid_masked"] = mask_iccid(iccid)
            out["imsi_masked"] = mask_imsi(imsi)
            out["smsc"] = smsc
            out["spn"] = spn
            out["gid1"] = gid1

            if is_blank_seed_identity(iccid, imsi):
                out["blank_seed"] = True
                out["ready_for_vowifi"] = False
                out["reason"] = "SIM 2 当前为空白 eUICC 种子卡（尚未写入或启用运营商 eSIM），请先在「eSIM 写卡与仓库」下载并启用运营商号码。"
                return out

            derived = derive_3gpp_fqdns(imsi, mnc_len=mnc_len)
            out["mcc"] = derived["mcc"]
            out["mnc"] = derived["mnc"]
            out["mnc_len"] = derived["mnc_len"]
            out["epdg_fqdn"] = derived["epdg_fqdn"]
            out["ims_domain"] = isim_domain or derived["ims_domain"]
            out["nai"] = derived["nai"]
            out["impi"] = impi or (f"{imsi}@{out['ims_domain']}" if imsi and out["ims_domain"] else "")
            out["impu"] = impu or (f"sip:{imsi}@{out['ims_domain']}" if imsi and out["ims_domain"] else "")

            matched = match_preset_by_plmn(
                out["mcc"],
                out["mnc"],
                spn=spn,
                iccid=iccid,
                gid1=gid1,
            )
            out["matched_preset"] = matched["id"] if matched else ""

            if not out["usim_aid"] or not imsi:
                out["ready_for_vowifi"] = False
                out["reason"] = "未能读取到有效 USIM AID 或 IMSI，请确认卡内已启用可用号码。"
            elif out["active_slot_conflict"]:
                out["ready_for_vowifi"] = False
                out["reason"] = f"SIM {s_num} 当前正作为主数据上网卡，VoWiFi 需在另一张卡提供流量托底时启用。"
            else:
                out["ready_for_vowifi"] = True
                out["reason"] = f"已就绪：{out['mcc']}-{out['mnc']} USIM{' + ISIM' if isim_aid else ''}，可发起 VoWiFi 鉴权。"
            return out
    except Exception as exc:
        out["ok"] = 0
        out["ready_for_vowifi"] = False
        out["reason"] = str(exc)
        return out


def usim_authenticate(
    slot: int,
    rand_bytes: bytes,
    autn_bytes: bytes,
    aid: str = "",
    expected_iccid: str = "",
    lock_wait_sec: float = 1.5,
) -> dict:
    """
    Execute 3GPP TS 31.102 USIM AUTHENTICATE (3G/IMS AKA context, INS=0x88, P2=0x81)
    on the target slot over a short-lived logical channel session.
    Optionally verifies ICCID has not changed prior to firing AKA challenge.
    Fails fast when `euicc.lock` is held by an active eSIM download/operation.
    """
    if len(rand_bytes) != 16 or len(autn_bytes) != 16:
        raise ValueError("RAND and AUTN must each be 16 bytes")
    s_num = 2 if int(slot) == 2 else 1
    apdu_data = bytes([16]) + rand_bytes + bytes([16]) + autn_bytes
    exp_iccid = re.sub(r"[^0-9A-Fa-f]", "", str(expected_iccid or "")).upper()

    with _ShortSimSession(
        slot=s_num,
        wait_sec=lock_wait_sec,
        fail_fast_msg="eSIM / SIM 通道正忙 (euicc.lock 被占用)，已快速中止本次 AKA 鉴权",
    ) as bridge:
        if exp_iccid:
            crsm_chk = bridge.send_at("AT+CRSM=176,12258,0,0,10", timeout_sec=4)
            m_chk = re.search(r'\+CRSM:\s*144\s*,\s*0\s*,\s*"?([0-9A-Fa-f]+)"?', crsm_chk or "")
            if m_chk:
                cur_iccid = decode_iccid_bcd(m_chk.group(1)).upper()
                if cur_iccid and cur_iccid != exp_iccid:
                    raise RuntimeError("检测到 SIM ICCID 已变更，已中止本次 AKA 鉴权以防串号")
        target_aid = re.sub(r"[^0-9A-Fa-f]", "", str(aid or "")).upper()
        if not target_aid:
            dir_records = []
            for rec in range(1, 5):
                r_out = bridge.send_at(f"AT+CRSM=178,12032,{rec},4,64", timeout_sec=4)
                m_rec = re.search(r'\+CRSM:\s*144\s*,\s*0\s*,\s*"?([0-9A-Fa-f]+)"?', r_out or "")
                if not m_rec:
                    break
                dir_records.append(m_rec.group(1))
            target_aid = decode_ef_dir_aids(dir_records).get("usim") or USIM_AID_PREFIX

        ch = bridge.open_logic_channel(target_aid)
        if ch <= 0:
            raise RuntimeError(f"无法打开 SIM {s_num} USIM 逻辑通道 ({target_aid})")
        try:
            body, sw = _tx_apdu_sw(bridge, ch, 0x00, 0x88, 0x00, 0x81, data=apdu_data, le=0x00)
            if sw != 0x9000:
                raise RuntimeError(f"USIM AUTHENTICATE 失败 (SW=0x{sw:04X})")
            return parse_usim_auth_response(body)
        finally:
            bridge.close_logic_channel(ch)
