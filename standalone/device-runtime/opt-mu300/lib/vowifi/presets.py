#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Carrier presets and 3GPP TS 23.003 FQDN derivation helpers for VoWiFi.
Defaults to Vodafone NL (20404, +31).
"""

import re

DEFAULT_PRESET = "vodafone_nl"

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


def _copy_preset(item):
    copy = dict(item)
    copy["dh_fallbacks"] = list(item.get("dh_fallbacks") or [14])
    if item.get("alt_mncs"):
        copy["alt_mncs"] = list(item["alt_mncs"])
    return copy


def list_presets():
    """Return ordered list of carrier preset dicts (copies)."""
    out = []
    for key in PRESET_ORDER:
        item = CARRIER_PRESETS.get(key)
        if item:
            out.append(_copy_preset(item))
    return out


def get_preset(preset_id):
    """Return a copy of the requested preset dict, falling back to DEFAULT_PRESET."""
    key = str(preset_id or DEFAULT_PRESET).strip().lower()
    item = CARRIER_PRESETS.get(key) or CARRIER_PRESETS[DEFAULT_PRESET]
    return _copy_preset(item)


def match_preset_by_plmn(mcc, mnc):
    """Match a known carrier preset from MCC + MNC (returns preset dict or None)."""
    mcc_s = re.sub(r"[^0-9]", "", str(mcc or ""))
    mnc_s = re.sub(r"[^0-9]", "", str(mnc or ""))
    if len(mcc_s) != 3 or not mnc_s:
        return None
    cand_mncs = {mnc_s, mnc_s.zfill(2), mnc_s.zfill(3)}
    for key in PRESET_ORDER:
        p = CARRIER_PRESETS[key]
        if p["mcc"] != mcc_s:
            continue
        p_mncs = [p["mnc"]] + list(p.get("alt_mncs") or [])
        if any(pm in cand_mncs or pm.zfill(2) in cand_mncs or pm.zfill(3) in cand_mncs for pm in p_mncs if pm):
            return _copy_preset(p)
    return None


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
