#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Carrier presets and 3GPP TS 23.003 FQDN derivation helpers for VoWiFi.
Defaults to Vodafone NL (20404, +31).
"""

import fnmatch
import json
import os
from pathlib import Path
import re

DEFAULT_PRESET = "vodafone_nl"
EXTERNAL_PROFILES_DIR = "/etc/mu300/vowifi-profiles.d"
_PRESET_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,47}$")
_ALLOWED_DH_GROUPS = {2, 5, 14, 15, 16, 19, 20, 21}
_MAX_PROFILE_FILE_BYTES = 262144

CARRIER_PRESETS = {
    "vodafone_nl": {
        "id": "vodafone_nl",
        "name": "荷兰 Vodafone NL",
        "flag": "🇳🇱",
        "mcc": "204",
        "mnc": "04",
        "mnc_len": 2,
        "epdg_host": "epdg.epc.mnc004.mcc204.pub.3gppnetwork.org",
        "ims_domain": "ims.mnc004.mcc204.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19, 20],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": (
            "免实名、支持外币卡；0月租每180天需余额变动（VoWiFi 发短信约 €0.07/条，漫游约 €0.6/条）。"
            "若国内直连 UDP 500/4500 超时，请改走支持 UDP 的欧洲节点或 SOCKS5 UDP 代理。"
        ),
    },
    "voxi_uk": {
        "id": "voxi_uk",
        "name": "英国 VOXI / Vodafone UK",
        "flag": "🇬🇧",
        "mcc": "234",
        "mnc": "15",
        "mnc_len": 2,
        "epdg_host": "epdg.epc.mnc015.mcc234.pub.3gppnetwork.org",
        "ims_domain": "ims.mnc015.mcc234.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19, 20],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "tcp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": (
            "免实名、邮件发加密 PDF 二维码（密码多为生日 DDMMYY）；激活后务必暂停月租套餐转零月租，"
            "每180天需主动付费外发/充值保号（漫游发短信约 £0.08/条，最低充 £5）。国内首激活常需配合支持 UDP 的英国节点拉起 VoWiFi。"
        ),
    },
    "clubsim_hk": {
        "id": "clubsim_hk",
        "name": "香港 ClubSim (HKT)",
        "flag": "🇭🇰",
        "mcc": "454",
        "mnc": "00",
        "mnc_len": 2,
        "epdg_host": "epdg.epc.mnc000.mcc454.pub.3gppnetwork.org",
        "ims_domain": "ims.mnc000.mcc454.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "香港 HKT / CSL 网络；需先完成实名登记。支持 VoWiFi 与内地免费漫游收短信。",
    },
    "three_hk": {
        "id": "three_hk",
        "name": "香港 3HK DIY",
        "flag": "🇭🇰",
        "mcc": "454",
        "mnc": "03",
        "mnc_len": 2,
        "epdg_host": "wlan.three.com.hk",
        "ims_domain": "ims.mnc003.mcc454.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "香港和记 3HK；需先完成实名登记与开卡激活。",
    },
    "ctexcel_uk": {
        "id": "ctexcel_uk",
        "name": "英国 CTExcel UK (EE)",
        "flag": "🇬🇧",
        "mcc": "234",
        "mnc": "30",
        "alt_mncs": ["33"],
        "mnc_len": 2,
        "epdg_host": "epdg.epc.mnc033.mcc234.pub.3gppnetwork.org",
        "ims_domain": "ims.mnc030.mcc234.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "英国 EE 底网；适合已激活且开通保号的 CTExcel UK eSIM。",
    },
    "giffgaff_uk": {
        "id": "giffgaff_uk",
        "name": "英国 giffgaff / O2 UK",
        "flag": "🇬🇧",
        "mcc": "234",
        "mnc": "10",
        "mnc_len": 2,
        "epdg_host": "epdg.epc.mnc010.mcc234.pub.3gppnetwork.org",
        "ims_domain": "ims.mnc010.mcc234.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "tcp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "英国 O2 底网（实体 Nano SIM 插入 SIM 2 或支持 VoWiFi 的 O2 系号码）。",
    },
    "ais_th": {
        "id": "ais_th",
        "name": "泰国 AIS",
        "flag": "🇹🇭",
        "mcc": "520",
        "mnc": "03",
        "mnc_len": 2,
        "epdg_host": "epdg.epc.mnc003.mcc520.pub.3gppnetwork.org",
        "ims_domain": "ims.mnc003.mcc520.3gppnetwork.org",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "泰国 AIS 网络（2025 起强制本人护照实名后方可使用漫游与 VoWiFi）。",
    },
    "auto": {
        "id": "auto",
        "name": "自动识别 (按副卡 IMSI/PLMN 推导)",
        "flag": "🧭",
        "mcc": "",
        "mnc": "",
        "mnc_len": 2,
        "epdg_host": "",
        "ims_domain": "",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19, 20],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "连接前自动读取副卡 IMSI 与 EF_AD，按 3GPP TS 23.003 规范自动生成 ePDG 与 IMS 域名。",
    },
    "custom": {
        "id": "custom",
        "name": "自定义运营商参数",
        "flag": "⚙️",
        "mcc": "",
        "mnc": "",
        "mnc_len": 2,
        "epdg_host": "",
        "ims_domain": "",
        "apn": "ims",
        "dh_group": 14,
        "dh_fallbacks": [14, 2, 19, 20],
        "epdg_port": 500,
        "force_natt": True,
        "ip_family": "ipv4",
        "ipsec_3gpp": "auto",
        "sip_transport": "udp",
        "dpd_interval": 120,
        "nat_keepalive": 25,
        "reg_expires": 3600,
        "notes": "手动指定 ePDG 网关地址、IMS 域名、DH 组与传输参数。",
    },
}

PRESET_ORDER = [
    "vodafone_nl",
    "voxi_uk",
    "clubsim_hk",
    "three_hk",
    "ctexcel_uk",
    "giffgaff_uk",
    "ais_th",
    "auto",
    "custom",
]


def _resolve_profiles_dir(profiles_dir=None) -> Path:
    raw = profiles_dir if profiles_dir is not None else (os.environ.get("MU300_VOWIFI_PROFILES_DIR") or EXTERNAL_PROFILES_DIR)
    return Path(str(raw or EXTERNAL_PROFILES_DIR))


def _normalize_str_list(val, max_items: int = 16) -> list:
    if isinstance(val, str):
        items = [x.strip() for x in re.split(r"[,;\n]+", val) if x.strip()]
    elif isinstance(val, (list, tuple)):
        items = [str(x or "").strip() for x in val if str(x or "").strip()]
    else:
        items = []
    return items[:max_items]


def _copy_preset(item):
    copy = dict(item)
    copy["dh_fallbacks"] = list(item.get("dh_fallbacks") or [14])
    for lk in ("alt_mncs", "match_spn", "match_iccid_prefix", "match_gid1"):
        if item.get(lk):
            copy[lk] = list(item[lk])
    return copy


def _normalize_external_preset(raw: dict, fallback_id: str = "", source_file: str = ""):
    if not isinstance(raw, dict):
        return None
    pid = str(raw.get("id") or fallback_id or "").strip().lower()
    if not pid or pid in ("auto", "custom") or not _PRESET_ID_RE.match(pid):
        return None

    if pid in CARRIER_PRESETS:
        base = _copy_preset(CARRIER_PRESETS[pid])
    else:
        base = _copy_preset(CARRIER_PRESETS["custom"])
        base["id"] = pid
        base["name"] = pid
        base["flag"] = "🌐"
        base["notes"] = ""

    for sk in ("name", "flag", "epdg_host", "ims_domain", "apn", "notes"):
        if sk in raw and raw[sk] is not None:
            s = str(raw[sk]).strip()
            if s or sk == "notes":
                base[sk] = s[:300]

    if "mcc" in raw and raw["mcc"] is not None:
        mcc_s = re.sub(r"[^0-9]", "", str(raw["mcc"]))[:3]
        if len(mcc_s) == 3:
            base["mcc"] = mcc_s
    if "mnc" in raw and raw["mnc"] is not None:
        mnc_s = re.sub(r"[^0-9]", "", str(raw["mnc"]))[:3]
        if mnc_s:
            base["mnc"] = mnc_s
    if "mnc_len" in raw and raw["mnc_len"] is not None:
        try:
            ml = int(raw["mnc_len"])
            if ml in (2, 3):
                base["mnc_len"] = ml
        except (TypeError, ValueError):
            pass

    if "ip_family" in raw and raw["ip_family"] in ("ipv4", "ipv6", "dual"):
        base["ip_family"] = raw["ip_family"]
    if "ipsec_3gpp" in raw and raw["ipsec_3gpp"] in ("auto", "on", "off"):
        base["ipsec_3gpp"] = raw["ipsec_3gpp"]
    if "sip_transport" in raw and raw["sip_transport"] in ("udp", "tcp"):
        base["sip_transport"] = raw["sip_transport"]
    if "force_natt" in raw:
        base["force_natt"] = bool(raw["force_natt"])

    int_bounds = {
        "epdg_port": (1, 65535),
        "dpd_interval": (15, 3600),
        "nat_keepalive": (5, 300),
        "reg_expires": (120, 86400),
        "priority": (-1000, 1000),
    }
    for ik, (lo, hi) in int_bounds.items():
        if ik in raw and raw[ik] is not None:
            try:
                iv = int(raw[ik])
                if lo <= iv <= hi:
                    base[ik] = iv
            except (TypeError, ValueError):
                pass

    if "dh_group" in raw and raw["dh_group"] is not None:
        try:
            dh = int(raw["dh_group"])
            if dh in _ALLOWED_DH_GROUPS:
                base["dh_group"] = dh
        except (TypeError, ValueError):
            pass
    if isinstance(raw.get("dh_fallbacks"), (list, tuple)):
        fb = []
        for x in raw["dh_fallbacks"]:
            try:
                iv = int(x)
                if iv in _ALLOWED_DH_GROUPS and iv not in fb:
                    fb.append(iv)
            except (TypeError, ValueError):
                pass
        if fb:
            base["dh_fallbacks"] = fb

    alt_mncs = [re.sub(r"[^0-9]", "", x)[:3] for x in _normalize_str_list(raw.get("alt_mncs"))]
    alt_mncs = [x for x in alt_mncs if x]
    if alt_mncs:
        base["alt_mncs"] = alt_mncs

    spn_raw = raw.get("match_spn") if "match_spn" in raw else raw.get("spn")
    spn_list = _normalize_str_list(spn_raw)
    if spn_list:
        base["match_spn"] = spn_list

    iccid_raw = raw.get("match_iccid_prefix") if "match_iccid_prefix" in raw else (
        raw.get("iccid_prefix") if "iccid_prefix" in raw else raw.get("iccid_prefixes")
    )
    iccid_list = [re.sub(r"[^0-9]", "", x) for x in _normalize_str_list(iccid_raw)]
    iccid_list = [x for x in iccid_list if x]
    if iccid_list:
        base["match_iccid_prefix"] = iccid_list

    gid_raw = raw.get("match_gid1") if "match_gid1" in raw else raw.get("gid1")
    gid_list = [re.sub(r"[^0-9A-Fa-f]", "", x).upper() for x in _normalize_str_list(gid_raw)]
    gid_list = [x for x in gid_list if x]
    if gid_list:
        base["match_gid1"] = gid_list

    base["external"] = True
    base["source_file"] = str(source_file or "")
    return base


def load_external_presets(profiles_dir=None) -> dict:
    """Load optional operator override JSON files from /etc/mu300/vowifi-profiles.d/*.json."""
    dpath = _resolve_profiles_dir(profiles_dir)
    if not dpath.is_dir():
        return {}
    out = {}
    try:
        entries = sorted(dpath.glob("*.json"))
    except OSError:
        return {}
    for fp in entries:
        if fp.name.startswith("."):
            continue
        try:
            if not fp.is_file() or fp.stat().st_size > _MAX_PROFILE_FILE_BYTES:
                continue
            parsed = json.loads(fp.read_text(encoding="utf-8", errors="ignore"))
        except Exception:
            continue

        if isinstance(parsed, dict) and ("profiles" in parsed or "presets" in parsed):
            rows = parsed.get("profiles") if isinstance(parsed.get("profiles"), list) else parsed.get("presets")
            rows = rows if isinstance(rows, list) else []
            fallback = ""
        elif isinstance(parsed, list):
            rows = parsed
            fallback = ""
        elif isinstance(parsed, dict):
            rows = [parsed]
            fallback = fp.stem.lower()
        else:
            continue

        for row in rows:
            norm = _normalize_external_preset(row, fallback_id=fallback, source_file=fp.name)
            if norm:
                out[norm["id"]] = norm
    return out


def _merged_presets(profiles_dir=None) -> tuple:
    merged = {k: _copy_preset(v) for k, v in CARRIER_PRESETS.items()}
    ext = load_external_presets(profiles_dir=profiles_dir)
    extra_ids = []
    for k, v in ext.items():
        merged[k] = _copy_preset(v)
        if k not in PRESET_ORDER:
            extra_ids.append(k)
    order = [k for k in PRESET_ORDER if k not in ("auto", "custom")]
    order.extend(sorted(extra_ids))
    order.extend(["auto", "custom"])
    return merged, order


def list_presets(profiles_dir=None):
    """Return ordered list of carrier preset dicts (copies), including external overrides."""
    merged, order = _merged_presets(profiles_dir=profiles_dir)
    return [_copy_preset(merged[k]) for k in order if k in merged]


def get_preset(preset_id, profiles_dir=None):
    """Return a copy of the requested preset dict, falling back to DEFAULT_PRESET."""
    merged, _ = _merged_presets(profiles_dir=profiles_dir)
    key = str(preset_id or DEFAULT_PRESET).strip().lower()
    item = merged.get(key) or merged[DEFAULT_PRESET]
    return _copy_preset(item)


def match_preset_by_plmn(mcc, mnc, spn: str = "", iccid: str = "", gid1: str = "", profiles_dir=None):
    """
    Match best carrier preset by MCC + MNC plus optional MVNO signals
    (SPN, ICCID prefix, GID1 hex prefix), merging external overrides.
    """
    mcc_s = re.sub(r"[^0-9]", "", str(mcc or ""))
    mnc_s = re.sub(r"[^0-9]", "", str(mnc or ""))
    if len(mcc_s) != 3 or not mnc_s:
        return None
    cand_mncs = {mnc_s, mnc_s.zfill(2), mnc_s.zfill(3)}
    spn_s = str(spn or "").strip()
    iccid_s = re.sub(r"[^0-9]", "", str(iccid or ""))
    gid1_s = re.sub(r"[^0-9A-Fa-f]", "", str(gid1 or "")).upper()

    merged, order = _merged_presets(profiles_dir=profiles_dir)
    best = None
    best_rank = None

    for idx, key in enumerate(order):
        if key in ("auto", "custom"):
            continue
        p = merged.get(key)
        if not p or p.get("mcc") != mcc_s:
            continue
        p_mncs = [p.get("mnc", "")] + list(p.get("alt_mncs") or [])
        if not any(pm in cand_mncs or pm.zfill(2) in cand_mncs or pm.zfill(3) in cand_mncs for pm in p_mncs if pm):
            continue

        score = 10
        iccid_pfxs = p.get("match_iccid_prefix") or []
        if iccid_pfxs:
            hits = [len(pfx) for pfx in iccid_pfxs if iccid_s and iccid_s.startswith(pfx)]
            if not hits:
                continue
            score += 40 + min(max(hits), 15)

        gid_pfxs = p.get("match_gid1") or []
        if gid_pfxs:
            hits = [len(gp) for gp in gid_pfxs if gid1_s and gid1_s.startswith(gp)]
            if not hits:
                continue
            score += 30 + min(max(hits), 10)

        spn_pats = p.get("match_spn") or []
        if spn_pats:
            if not spn_s:
                continue
            spn_low = spn_s.lower()
            matched_spn = any(
                fnmatch.fnmatchcase(spn_low, pat.lower()) if ("*" in pat or "?" in pat) else (spn_low == pat.lower())
                for pat in spn_pats
            )
            if not matched_spn:
                continue
            score += 20

        rank = (score, 1 if p.get("external") else 0, int(p.get("priority") or 0), -idx)
        if best_rank is None or rank > best_rank:
            best_rank = rank
            best = p

    return _copy_preset(best) if best else None


def derive_3gpp_fqdns(imsi_or_mcc, mnc=None, mnc_len=2):
    """
    Derive 3GPP TS 23.003 ePDG FQDN, IMS home domain, and EAP-AKA NAI
    from either (imsi, None, mnc_len) or (mcc, mnc, mnc_len).
    MNC is zero-padded to 3 digits in DNS labels per 3GPP TS 23.003.
    """
    if mnc is None:
        digits = re.sub(r"[^0-9]", "", str(imsi_or_mcc or ""))
        if len(digits) < 6:
            return {"mcc": "", "mnc": "", "mnc_len": int(mnc_len or 2), "epdg_fqdn": "", "ims_domain": "", "nai": ""}
        mlen = 3 if int(mnc_len or 2) == 3 else 2
        mcc_s = digits[:3]
        mnc_s = digits[3:3 + mlen]
        imsi_s = digits
    else:
        mcc_s = re.sub(r"[^0-9]", "", str(imsi_or_mcc or ""))[:3]
        mnc_raw = re.sub(r"[^0-9]", "", str(mnc or ""))
        mlen = 3 if (int(mnc_len or 2) == 3 or len(mnc_raw) >= 3) else 2
        mnc_s = mnc_raw.zfill(mlen)[:mlen]
        imsi_s = ""

    if len(mcc_s) != 3 or not mnc_s:
        return {"mcc": "", "mnc": "", "mnc_len": 2, "epdg_fqdn": "", "ims_domain": "", "nai": ""}

    mnc_3 = mnc_s.zfill(3)
    ims_domain = f"ims.mnc{mnc_3}.mcc{mcc_s}.3gppnetwork.org"
    epdg_fqdn = f"epdg.epc.mnc{mnc_3}.mcc{mcc_s}.pub.3gppnetwork.org"
    nai = f"0{imsi_s}@nai.epc.mnc{mnc_3}.mcc{mcc_s}.3gppnetwork.org" if imsi_s else ""
    return {
        "mcc": mcc_s,
        "mnc": mnc_s,
        "mnc_len": mlen,
        "epdg_fqdn": epdg_fqdn,
        "ims_domain": ims_domain,
        "nai": nai,
    }
