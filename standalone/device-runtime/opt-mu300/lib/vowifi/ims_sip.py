#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Minimal 3GPP TS 24.229 IMS SIP client over `vwifi0` for VoWiFi SMS-over-IP
and incoming call rejection notifications.
Supports:
- REGISTER with Digest AKAv1-MD5 (RFC 3310) & AKAv2-MD5 (RFC 4169) + AUTS sync retry
- Optional TS 33.203 Security-Client / Security-Verify (`ipsec-3gpp`) callback
- Periodic re-REGISTER & optional SUBSCRIBE (Event: reg)
- Inbound MESSAGE (`application/vnd.3gpp.sms` / `text/plain`) -> 202 Accepted + RP-ACK
- Outbound MESSAGE (`send_sms`) with RP-ACK / RP-ERROR future tracking
- Inbound INVITE -> 486/603/480 busy rejection + callback
"""

import base64
import hashlib
import hmac
import os
import re
import secrets
import selectors
import socket
import threading
import time

from .sms_pdu import (
    MultipartSmsBuffer,
    build_rp_ack,
    build_rp_error,
    decode_rp_data,
    decode_rp_status,
    encode_rp_data_submit,
)
from .voice_media import (
    VOICEMAIL_DIR,
    RtpCallRecorder,
    build_sdp_answer,
    parse_sdp_audio,
    select_audio_codec,
)

SO_BINDTODEVICE = 25


def parse_sip_message(raw: bytes) -> dict:
    """Parse raw SIP request or response packet into dict."""
    if isinstance(raw, (bytes, bytearray)):
        sep = b"\r\n\r\n"
        idx = raw.find(sep)
        if idx < 0:
            sep = b"\n\n"
            idx = raw.find(sep)
        if idx < 0:
            hdr_raw = raw.decode("utf-8", errors="replace")
            body = b""
        else:
            hdr_raw = raw[:idx].decode("utf-8", errors="replace")
            body = bytes(raw[idx + len(sep):])
    else:
        parts = str(raw).split("\r\n\r\n", 1)
        hdr_raw = parts[0]
        body = (parts[1].encode("utf-8") if len(parts) > 1 else b"")

    lines = [ln.rstrip("\r") for ln in hdr_raw.split("\n") if ln.strip()]
    if not lines:
        raise ValueError("Empty SIP message")

    start_line = lines[0]
    headers = {}
    headers_list = []
    for ln in lines[1:]:
        if ":" not in ln:
            continue
        k, v = ln.split(":", 1)
        kl = k.strip().lower()
        val = v.strip()
        headers.setdefault(kl, []).append(val)
        headers_list.append((k.strip(), val))

    # Normalize compact SIP header names (RFC 3261 Section 7.3.3)
    compact_map = {
        "i": "call-id",
        "m": "contact",
        "e": "content-encoding",
        "l": "content-length",
        "c": "content-type",
        "f": "from",
        "s": "subject",
        "k": "supported",
        "t": "to",
        "v": "via",
        "o": "event",
    }
    for short, full in compact_map.items():
        if short in headers and full not in headers:
            headers[full] = headers[short]

    is_response = start_line.startswith("SIP/2.0 ")
    status_code = 0
    reason = ""
    method = ""
    request_uri = ""
    if is_response:
        p = start_line.split(" ", 2)
        status_code = int(p[1]) if len(p) > 1 and p[1].isdigit() else 0
        reason = p[2] if len(p) > 2 else ""
    else:
        p = start_line.split(" ", 2)
        method = p[0].upper()
        request_uri = p[1] if len(p) > 1 else ""

    return {
        "is_response": is_response,
        "start_line": start_line,
        "status_code": status_code,
        "reason": reason,
        "method": method,
        "request_uri": request_uri,
        "headers": headers,
        "headers_list": headers_list,
        "body": body,
    }


def _first_hdr(msg: dict, name: str, default: str = "") -> str:
    vals = (msg.get("headers") or {}).get(name.lower()) or []
    return vals[0] if vals else default


def _extract_sip_uri(header_val: str) -> str:
    s = str(header_val or "").strip()
    m_uri = re.search(r"<([^>]+)>", s)
    if m_uri:
        return m_uri.group(1).strip()
    m_bare = re.search(r"((?:sips?:|tel:)[^\s;>,]+)", s, re.I)
    return m_bare.group(1).strip() if m_bare else ""


def _drain_tcp_sip_frames(buf: bytearray) -> list:
    frames = []
    while buf:
        # Strip RFC 5626 CRLF keepalive pings ahead of the next SIP frame
        lead = 0
        n = len(buf)
        while lead < n and buf[lead] in (10, 13):
            lead += 1
        if lead:
            del buf[:lead]
        if not buf:
            break
        idx_crlf = buf.find(b"\r\n\r\n")
        idx_lf = buf.find(b"\n\n")
        if idx_crlf >= 0 and (idx_lf < 0 or idx_crlf <= idx_lf):
            sep_idx, sep_len = idx_crlf, 4
        elif idx_lf >= 0:
            sep_idx, sep_len = idx_lf, 2
        else:
            break
        head = bytes(buf[:sep_idx]).decode("utf-8", errors="ignore")
        m_cl = re.search(r"(?im)^(?:Content-Length|l)\s*:\s*(\d+)", head)
        clen = int(m_cl.group(1)) if m_cl else 0
        total_msg = sep_idx + sep_len + clen
        if len(buf) < total_msg:
            break
        pkt = bytes(buf[:total_msg])
        del buf[:total_msg]
        frames.append(pkt)
    return frames


def parse_auth_challenge(header_val: str) -> dict:
    """
    Parse Digest WWW-Authenticate / Proxy-Authenticate challenge header.
    Extracts nonce, realm, algorithm, qop, opaque, and 32-byte RAND||AUTN.
    """
    s = str(header_val or "").strip()
    if s.lower().startswith("digest "):
        s = s[7:].strip()
    params = {}
    for m in re.finditer(r'([A-Za-z0-9_-]+)\s*=\s*(?:"([^"]*)"|([^,\s]+))', s):
        k = m.group(1).lower()
        v = m.group(2) if m.group(2) is not None else m.group(3)
        params[k] = v
    nonce_b64 = params.get("nonce", "")
    rand_bytes = b""
    autn_bytes = b""
    if nonce_b64:
        try:
            padded = nonce_b64 + "=" * ((4 - len(nonce_b64) % 4) % 4)
            decoded = base64.b64decode(padded)
            if len(decoded) >= 32:
                rand_bytes = decoded[:16]
                autn_bytes = decoded[16:32]
        except Exception:
            pass
    return {
        "realm": params.get("realm", ""),
        "nonce": nonce_b64,
        "algorithm": params.get("algorithm", "AKAv1-MD5"),
        "qop": params.get("qop", "auth"),
        "opaque": params.get("opaque", ""),
        "rand": rand_bytes,
        "autn": autn_bytes,
    }


def compute_digest_aka_response(
    algorithm: str,
    username: str,
    realm: str,
    nonce: str,
    method: str,
    uri: str,
    res: bytes,
    ck: bytes,
    ik: bytes,
    qop: str = "auth",
    nc: str = "00000001",
    cnonce: str = None,
) -> dict:
    """
    Compute RFC 2617 / RFC 3310 (AKAv1-MD5) or RFC 4169 (AKAv2-MD5) Digest response.
    For AKAv2-MD5, password = Base64(HMAC-SHA-256(RES || IK || CK, "http-digest-akav2-password")).
    """
    alg_low = str(algorithm or "AKAv1-MD5").lower()
    if "akav2" in alg_low:
        key = res + ik + ck
        mac = hmac.new(key, b"http-digest-akav2-password", hashlib.sha256).digest()
        secret = base64.b64encode(mac)
    else:
        secret = res

    ha1_raw = username.encode("utf-8") + b":" + realm.encode("utf-8") + b":" + secret
    ha1 = hashlib.md5(ha1_raw).hexdigest()
    ha2 = hashlib.md5(f"{method}:{uri}".encode("utf-8")).hexdigest()

    qop_clean = ""
    for candidate in str(qop or "").split(","):
        if candidate.strip().lower() == "auth":
            qop_clean = "auth"
            break

    if qop_clean:
        if not cnonce:
            cnonce = secrets.token_hex(8)
        resp_digest = hashlib.md5(f"{ha1}:{nonce}:{nc}:{cnonce}:{qop_clean}:{ha2}".encode("utf-8")).hexdigest()
    else:
        cnonce = ""
        resp_digest = hashlib.md5(f"{ha1}:{nonce}:{ha2}".encode("utf-8")).hexdigest()

    return {
        "username": username,
        "realm": realm,
        "nonce": nonce,
        "uri": uri,
        "algorithm": algorithm,
        "qop": qop_clean,
        "nc": nc,
        "cnonce": cnonce,
        "response": resp_digest,
    }


def parse_security_server(headers: list) -> dict:
    """Parse TS 33.203 Security-Server header for `ipsec-3gpp` parameters."""
    best = {}
    for val in headers or ():
        for part in str(val).split(","):
            seg = part.strip()
            if not seg.lower().startswith("ipsec-3gpp"):
                continue
            params = {}
            for m in re.finditer(r'([A-Za-z0-9_-]+)\s*=\s*([^\s;]+)', seg):
                params[m.group(1).lower()] = m.group(2).strip('"')
            q = float(params.get("q", "0") or 0)
            if not best or q > best.get("q", -1):
                best = {
                    "raw": seg,
                    "q": q,
                    "alg": params.get("alg", "hmac-sha-1-96"),
                    "ealg": params.get("ealg", "null"),
                    "spi_c": int(params.get("spi-c", "0") or 0),
                    "spi_s": int(params.get("spi-s", "0") or 0),
                    "port_c": int(params.get("port-c", "0") or 0),
                    "port_s": int(params.get("port-s", "0") or 0),
                    "prot": params.get("prot", "esp"),
                    "mod": params.get("mod", "trans"),
                }
    return best


def extract_associated_msisdn(p_associated_headers: list) -> str:
    """Extract tel:/sip:+<digits> MSISDN from P-Associated-URI headers."""
    for val in p_associated_headers or ():
        m_tel = re.search(r"tel:(\+?[0-9]{5,20})", str(val), re.I)
        if m_tel:
            return m_tel.group(1)
        m_sip = re.search(r"sips?:(\+?[0-9]{5,20})@", str(val), re.I)
        if m_sip:
            return m_sip.group(1)
    return ""


class ImsSipClient:
    """Threaded 3GPP IMS SIP client running over isolated `vwifi0` interface."""

    def __init__(
        self,
        local_ip: str,
        pcscf_ip: str,
        pcscf_port: int = 5060,
        ifname: str = "vwifi0",
        ims_domain: str = "",
        impi: str = "",
        impu: str = "",
        smsc: str = "",
        transport: str = "udp",
        ipsec_3gpp_mode: str = "auto",
        reg_expires: int = 3600,
        subscribe_reg: bool = True,
        reject_calls: bool = True,
        reject_code: int = 486,
        auth_cb=None,
        on_sms=None,
        on_call=None,
        call_policy_cb=None,
        on_voice_recorded=None,
        on_gm_ipsec=None,
        on_log=None,
        imei: str = "",
        local_port_s: int = 0,
        smsc_psi: str = "",
        on_voice_active=None,
    ):
        self.local_ip = str(local_ip)
        self.pcscf_ip = str(pcscf_ip)
        self.pcscf_port = int(pcscf_port or 5060)
        self.ifname = str(ifname or "vwifi0")
        self.ims_domain = str(ims_domain)
        self.impi = str(impi)
        self.impu = str(impu)
        self.smsc = str(smsc or "")
        self.smsc_psi = str(smsc_psi or "").strip()
        self.imei = str(imei or "")
        self.local_port_s = int(local_port_s or 0)
        self.transport = "tcp" if str(transport).lower() == "tcp" else "udp"
        self.ipsec_3gpp_mode = str(ipsec_3gpp_mode or "auto").lower()
        self.reg_expires = int(reg_expires or 3600)
        self.subscribe_reg = bool(subscribe_reg)
        self.reject_calls = bool(reject_calls)
        self.reject_code = int(reject_code or 486)
        self.auth_cb = auth_cb
        self.on_sms = on_sms
        self.on_call = on_call
        self.call_policy_cb = call_policy_cb
        self.on_voice_recorded = on_voice_recorded
        self.on_voice_active = on_voice_active
        self._invite_responses = {}
        self.on_gm_ipsec = on_gm_ipsec
        self.on_log = on_log

        self.is_v6 = ":" in self.local_ip
        self.local_port = 5062
        self.sock = None
        self.srv_sock = None
        self.srv_udp_sock = None
        self._peer_conns = {}
        self._reconnecting = False
        self.tcp_buf = bytearray()
        self.registered = False
        self.msisdn = ""
        self.expires = self.reg_expires
        self.last_reg_ts = 0.0
        self.service_route = []
        self.p_associated = []
        self.call_id_reg = f"{secrets.token_hex(8)}@{self.local_ip}"
        self.from_tag = secrets.token_hex(6)
        self.cseq = 1
        # 引用号从随机值起步：长短信拼接编号由 TP-MR 派生，每次重新注册都从 1 开始的话，
        # 短时间内发给同一号码的两条长短信可能复用同一拼接编号，接收端会把分段拼错或当作重复丢弃。
        self.rp_mr = secrets.randbelow(255) + 1  # 1..255，0 保留
        self.tp_mr = secrets.randbelow(256)

        self._lock = threading.Lock()
        self._stop_evt = threading.Event()
        self._rx_thread = None
        self._pending_txn = {}   # (branch, cseq_num) -> {"event": Event, "resp": None}
        self._pending_rp = {}    # rp_mr -> None（已预留）或 {"event": Event, "res": None}
        self._rp_retired = {}    # 未收到回执的引用号 -> 可重新分配的单调时间
        self._multipart = MultipartSmsBuffer(ttl_sec=60.0)
        self._sec_verify_hdr = ""
        self._sec_client_hdr = ""
        self.local_spi_c = 0
        self.local_spi_s = 0
        self._active_calls = {}
        self._rseq = 1

    def _log(self, msg: str):
        if self.on_log:
            self.on_log(msg)

    def _host_uri_part(self) -> str:
        return f"[{self.local_ip}]" if self.is_v6 else self.local_ip

    def _pcscf_host_part(self) -> str:
        return f"[{self.pcscf_ip}]" if ":" in self.pcscf_ip else self.pcscf_ip

    def _contact_uri(self, use_server_port: bool = False) -> str:
        user = self.impi.split("@", 1)[0] if "@" in self.impi else self.impi
        port = self.local_port_s if (use_server_port and self.local_port_s) else self.local_port
        return f"<sip:{user}@{self._host_uri_part()}:{port};transport={self.transport}>"

    def _open_socket(self, preferred_port: int = 0):
        af = socket.AF_INET6 if self.is_v6 else socket.AF_INET
        stype = socket.SOCK_STREAM if self.transport == "tcp" else socket.SOCK_DGRAM
        s = socket.socket(af, stype)
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        except OSError:
            pass
        if hasattr(socket, "SO_REUSEPORT"):
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            except OSError:
                pass
        if os.name != "nt" and self.ifname:
            try:
                s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, self.ifname.encode("ascii") + b"\x00")
            except OSError:
                pass
        if preferred_port:
            try:
                s.bind((self.local_ip, int(preferred_port)))
            except OSError:
                self._log(f"警告: 无法复用 port-c={preferred_port}，回退至临时端口")
                s.bind((self.local_ip, 0))
        else:
            s.bind((self.local_ip, 0))
        self.local_port = s.getsockname()[1]
        s.settimeout(1.0)
        if self.transport == "tcp":
            if hasattr(socket, "TCP_MAXSEG"):
                try:
                    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG, 1140)
                except OSError:
                    pass
            s.settimeout(8.0)
            s.connect((self.pcscf_ip, self.pcscf_port))
            s.settimeout(1.0)
        self.sock = s

    def _apply_common_sockopts(self, s):
        for opt in (socket.SO_REUSEADDR, getattr(socket, "SO_REUSEPORT", None)):
            if opt is not None:
                try:
                    s.setsockopt(socket.SOL_SOCKET, opt, 1)
                except OSError:
                    pass
        if os.name != "nt" and self.ifname:
            try:
                s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, self.ifname.encode("ascii") + b"\x00")
            except OSError:
                pass

    def _open_server_socket(self):
        for attr in ("srv_sock", "srv_udp_sock"):
            old = getattr(self, attr, None)
            if old:
                try:
                    old.close()
                except OSError:
                    pass
                setattr(self, attr, None)

        af = socket.AF_INET6 if self.is_v6 else socket.AF_INET
        stype = socket.SOCK_STREAM if self.transport == "tcp" else socket.SOCK_DGRAM
        s = socket.socket(af, stype)
        self._apply_common_sockopts(s)
        cand_port = self.local_port_s or ((self.local_port + 1) if self.local_port < 65535 else 0)
        try:
            s.bind((self.local_ip, cand_port))
        except OSError:
            s.bind((self.local_ip, 0))
        if self.transport == "tcp":
            if hasattr(socket, "TCP_MAXSEG"):
                try:
                    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG, 1140)
                except OSError:
                    pass
            s.listen(8)
        s.setblocking(False)
        self.srv_sock = s
        self.local_port_s = s.getsockname()[1]

        if self.transport == "tcp":
            su = socket.socket(af, socket.SOCK_DGRAM)
            try:
                self._apply_common_sockopts(su)
                su.bind((self.local_ip, self.local_port_s))
                su.setblocking(False)
                self.srv_udp_sock = su
            except OSError:
                try:
                    su.close()
                except OSError:
                    pass
                self.srv_udp_sock = None

        self._log(
            f"已开启 IMS 受保护监听端口 port-s={self.local_port_s} "
            f"({self.transport.upper()}{'+UDP兜底' if self.srv_udp_sock else ''}, port-c={self.local_port})"
        )

    def _send_raw(self, raw: bytes):
        if self.sock is None and self.transport == "tcp" and not self._stop_evt.is_set():
            self._reconnect_tcp_if_needed()
        with self._lock:
            if not self.sock:
                raise RuntimeError("IMS SIP socket is closed")
            if self.transport == "tcp":
                self.sock.sendall(raw)
            else:
                self.sock.sendto(raw, (self.pcscf_ip, self.pcscf_port))

    def _build_request(self, method: str, ruri: str, headers: list, body: bytes = b"", branch: str = None, call_id: str = None) -> tuple:
        br = branch or f"z9hG4bK{secrets.token_hex(8)}"
        cid = call_id or f"{secrets.token_hex(8)}@{self.local_ip}"
        with self._lock:
            cseq_n = self.cseq
            self.cseq += 1
        proto = "TCP" if self.transport == "tcp" else "UDP"
        base_hdrs = [
            ("Via", f"SIP/2.0/{proto} {self._host_uri_part()}:{self.local_port};branch={br};rport"),
            ("Max-Forwards", "70"),
            ("Call-ID", cid),
            ("CSeq", f"{cseq_n} {method}"),
            ("User-Agent", "IM-client/OMA1.0 U30Air-VoWiFi/1.0"),
            ("Allow", "INVITE, ACK, BYE, CANCEL, OPTIONS, MESSAGE, NOTIFY, UPDATE, PRACK"),
        ]
        all_hdrs = base_hdrs + list(headers) + [("Content-Length", str(len(body)))]
        head = f"{method} {ruri} SIP/2.0\r\n" + "\r\n".join(f"{k}: {v}" for k, v in all_hdrs) + "\r\n\r\n"
        return (br, cseq_n), head.encode("utf-8") + body

    def _build_response(self, req: dict, code: int, reason: str, extra_hdrs: list = None, body: bytes = b"", to_tag: str = "") -> bytes:
        hdrs = []
        for v in (req["headers"].get("via") or []):
            hdrs.append(("Via", v))
        for k in ("from", "to", "call-id", "cseq"):
            val = _first_hdr(req, k)
            if val:
                if k == "to" and "tag=" not in val.lower():
                    val += f";tag={to_tag or secrets.token_hex(5)}"
                hdrs.append((k.title(), val))
        if extra_hdrs:
            hdrs.extend(extra_hdrs)
        hdrs.append(("Content-Length", str(len(body))))
        head = f"SIP/2.0 {code} {reason}\r\n" + "\r\n".join(f"{k}: {v}" for k, v in hdrs) + "\r\n\r\n"
        return head.encode("utf-8") + body

    def _send_and_wait(self, method: str, ruri: str, headers: list, body: bytes = b"", timeout: float = 10.0, call_id: str = None) -> dict:
        key, pkt = self._build_request(method, ruri, headers, body=body, call_id=call_id)
        evt = threading.Event()
        self._pending_txn[key] = {"event": evt, "resp": None}
        try:
            self._send_raw(pkt)
            last_tx = time.time()
            deadline = last_tx + timeout
            while time.time() < deadline:
                if evt.wait(0.25):
                    return self._pending_txn[key]["resp"]
                now = time.time()
                if self.transport == "udp" and not self._stop_evt.is_set() and (now - last_tx) >= 2.0:
                    self._send_raw(pkt)
                    last_tx = now
            raise TimeoutError(f"SIP {method} 请求超时 ({timeout:.1f}s)")
        finally:
            self._pending_txn.pop(key, None)

    def start_and_register(self) -> dict:
        if self.sock is None:
            self._open_socket()
            self._open_server_socket()
            self._stop_evt.clear()
            self._rx_thread = threading.Thread(target=self._rx_loop, name="vowifi-sip-rx", daemon=True)
            self._rx_thread.start()

        res = self.register()
        if self.subscribe_reg:
            try:
                self._subscribe_reg()
            except Exception as exc:
                self._log(f"SUBSCRIBE(reg) 可选订阅未完成: {exc}")
        return res

    def _format_sip_instance(self) -> str:
        digits = re.sub(r"[^0-9]", "", self.imei or "")
        if 14 <= len(digits) <= 15:
            return f"<urn:gsma:imei:{digits[:8]}-{digits[8:14]}-0>"
        return ""

    def _reconnect_tcp_if_needed(self):
        if self.transport != "tcp":
            return
        keep_port = self.local_port
        self._reconnecting = True
        try:
            with self._lock:
                old_sock = self.sock
                self.sock = None
                self.tcp_buf.clear()
                if old_sock:
                    try:
                        old_sock.close()
                    except OSError:
                        pass
                self._open_socket(preferred_port=keep_port)
        finally:
            self._reconnecting = False

    def _build_register_base_headers(self, exp_val: int, use_server_port: bool = False) -> tuple:
        ruri = f"sip:{self.ims_domain}"
        contact = self._contact_uri(use_server_port=use_server_port)
        cparams = ';+g.3gpp.smsip;+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel";+g.3gpp.accesstype="wlan1"'
        inst = self._format_sip_instance()
        if inst:
            cparams += f';+sip.instance="{inst}"'
        base_hdrs = [
            ("From", f"<{self.impu}>;tag={self.from_tag}"),
            ("To", f"<{self.impu}>"),
            ("Contact", f"{contact}{cparams};expires={exp_val}"),
            ("Expires", str(exp_val)),
            ("P-Access-Network-Info", "IEEE-802.11"),
            ("Supported", "path, gruu, sec-agree"),
            ("Require", "sec-agree"),
            ("Proxy-Require", "sec-agree"),
        ]
        if self.ipsec_3gpp_mode != "off":
            spi_c = int.from_bytes(os.urandom(4), "big") | 0x01000000
            spi_s = int.from_bytes(os.urandom(4), "big") | 0x02000000
            self.local_spi_c = spi_c
            self.local_spi_s = spi_s
            port_c = self.local_port
            port_s = self.local_port_s or (self.local_port + 1)
            self._sec_client_hdr = (
                f"ipsec-3gpp;alg=hmac-sha-1-96;ealg=aes-cbc;"
                f"spi-c={spi_c};spi-s={spi_s};port-c={port_c};port-s={port_s};prot=esp;mod=trans, "
                f"ipsec-3gpp;alg=hmac-sha-1-96;ealg=null;"
                f"spi-c={spi_c};spi-s={spi_s};port-c={port_c};port-s={port_s};prot=esp;mod=trans"
            )
            base_hdrs.append(("Security-Client", self._sec_client_hdr))
        empty_auth = (
            f'Digest username="{self.impi}", realm="{self.ims_domain}", '
            f'nonce="", uri="{ruri}", response="", algorithm=AKAv1-MD5'
        )
        initial_hdrs = list(base_hdrs) + [("Authorization", empty_auth)]
        return ruri, base_hdrs, initial_hdrs

    def register(self, expires: int = None) -> dict:
        exp_val = self.reg_expires if expires is None else int(expires)
        ruri, base_hdrs, initial_hdrs = self._build_register_base_headers(
            exp_val,
            use_server_port=bool(self._sec_verify_hdr and self.local_port_s),
        )

        resp = self._send_and_wait("REGISTER", ruri, initial_hdrs, timeout=8.0, call_id=self.call_id_reg)
        if resp["status_code"] == 200:
            self._apply_reg_ok(resp, exp_val)
            return {"ok": True, "msisdn": self.msisdn, "expires": self.expires}

        if resp["status_code"] not in (401, 407):
            raise RuntimeError(f"IMS REGISTER 失败: {resp['status_code']}")

        for _sync_try in range(2):
            www = _first_hdr(resp, "www-authenticate") or _first_hdr(resp, "proxy-authenticate")
            chal = parse_auth_challenge(www)
            if not chal["rand"] or not chal["autn"]:
                raise RuntimeError("IMS 401 质询缺少有效的 AKA RAND/AUTN")

            sec_srv_hdrs = [h.strip() for h in (resp["headers"].get("security-server") or []) if h.strip()]
            sec_srv = parse_security_server(sec_srv_hdrs)
            self._log(
                f"收到 IMS {resp['status_code']} 质询 (alg={chal['algorithm']}, "
                f"sec_srv={sec_srv.get('alg')}/{sec_srv.get('ealg')}:port-c={sec_srv.get('port_c')}/port-s={sec_srv.get('port_s')}, "
                f"spi-c={sec_srv.get('spi_c')}, spi-s={sec_srv.get('spi_s')}, ue-port={self.local_port}/{self.local_port_s}, offers={len(sec_srv_hdrs)})"
                if sec_srv else f"收到 IMS {resp['status_code']} 质询 (alg={chal['algorithm']}, sec_srv=none)"
            )
            if self.ipsec_3gpp_mode == "on" and not sec_srv:
                raise RuntimeError("IMS 服务器未返回 ipsec-3gpp Security-Server")

            sim_auth = self.auth_cb(chal["rand"], chal["autn"])
            if sim_auth.get("status") == "sync_failure":
                auts_b64 = base64.b64encode(sim_auth["auts"]).decode("ascii")
                auth_hdr = (
                    f'Digest username="{self.impi}", realm="{chal["realm"]}", '
                    f'nonce="{chal["nonce"]}", uri="{ruri}", algorithm={chal["algorithm"]}, '
                    f'response="", auts="{auts_b64}"'
                )
                hdrs2 = list(base_hdrs) + [("Authorization", auth_hdr)]
                resp = self._send_and_wait("REGISTER", ruri, hdrs2, timeout=8.0, call_id=self.call_id_reg)
                continue

            if sec_srv and self.on_gm_ipsec and self.ipsec_3gpp_mode != "off":
                self.on_gm_ipsec({
                    **sec_srv,
                    "ck": sim_auth["ck"],
                    "ik": sim_auth["ik"],
                    "local_ip": self.local_ip,
                    "pcscf_ip": self.pcscf_ip,
                    "local_port_c": self.local_port,
                    "local_port_s": self.local_port_s,
                    "local_spi_c": self.local_spi_c,
                    "local_spi_s": self.local_spi_s,
                })
                self._sec_verify_hdr = ", ".join(sec_srv_hdrs) if sec_srv_hdrs else sec_srv["raw"]
                srv_port_s = int(sec_srv.get("port_s") or 0)
                if srv_port_s > 0 and srv_port_s != self.pcscf_port:
                    self.pcscf_port = srv_port_s
                    self._reconnect_tcp_if_needed()

            dig = compute_digest_aka_response(
                algorithm=chal["algorithm"],
                username=self.impi,
                realm=chal["realm"] or self.ims_domain,
                nonce=chal["nonce"],
                method="REGISTER",
                uri=ruri,
                res=sim_auth["res"],
                ck=sim_auth["ck"],
                ik=sim_auth["ik"],
                qop=chal["qop"],
            )
            auth_parts = [
                f'username="{dig["username"]}"',
                f'realm="{dig["realm"]}"',
                f'nonce="{dig["nonce"]}"',
                f'uri="{dig["uri"]}"',
                f'algorithm={dig["algorithm"]}',
                f'response="{dig["response"]}"',
            ]
            if dig["qop"]:
                auth_parts.extend([f'qop={dig["qop"]}', f'nc={dig["nc"]}', f'cnonce="{dig["cnonce"]}"'])
            if chal["opaque"]:
                auth_parts.append(f'opaque="{chal["opaque"]}"')

            hdrs2 = []
            use_srv_contact = bool(self._sec_verify_hdr and self.local_port_s)
            srv_contact_uri = self._contact_uri(use_server_port=use_srv_contact)
            for k, v in base_hdrs:
                if k == "Contact" and use_srv_contact:
                    v = re.sub(r"^<[^>]+>", srv_contact_uri, v, count=1)
                hdrs2.append((k, v))
            hdrs2.append(("Authorization", "Digest " + ", ".join(auth_parts)))
            if self._sec_verify_hdr:
                hdrs2.append(("Security-Verify", self._sec_verify_hdr))
            resp2 = self._send_and_wait("REGISTER", ruri, hdrs2, timeout=8.0, call_id=self.call_id_reg)
            if resp2["status_code"] == 200:
                self._apply_reg_ok(resp2, exp_val)
                return {"ok": True, "msisdn": self.msisdn, "expires": self.expires}
            resp = resp2

        raise RuntimeError(f"IMS REGISTER 鉴权失败: {resp['status_code']}")

    def _apply_reg_ok(self, resp: dict, default_exp: int):
        self.registered = True
        self.last_reg_ts = time.time()
        self.p_associated = resp["headers"].get("p-associated-uri") or self.p_associated
        self.service_route = resp["headers"].get("service-route") or self.service_route
        msisdn = extract_associated_msisdn(self.p_associated)
        if msisdn:
            self.msisdn = msisdn
        exp_hdr = _first_hdr(resp, "expires")
        if exp_hdr.isdigit():
            self.expires = max(60, int(exp_hdr))
        else:
            m_exp = re.search(r"expires=(\d+)", _first_hdr(resp, "contact"), re.I)
            self.expires = max(60, int(m_exp.group(1))) if m_exp else default_exp
        self._log(f"IMS SIP 注册成功 (Expires={self.expires}s)")

    def _subscribe_reg(self):
        ruri = self.impu
        hdrs = [
            ("From", f"<{self.impu}>;tag={secrets.token_hex(5)}"),
            ("To", f"<{self.impu}>"),
            ("Event", "reg"),
            ("Expires", str(self.reg_expires)),
            ("Accept", "application/reginfo+xml"),
            ("Contact", self._contact_uri(use_server_port=bool(self._sec_verify_hdr and self.local_port_s))),
            ("P-Access-Network-Info", "IEEE-802.11"),
        ]
        for sr in self.service_route:
            hdrs.append(("Route", sr))
        if self._sec_verify_hdr:
            hdrs.append(("Security-Verify", self._sec_verify_hdr))
        self._send_and_wait("SUBSCRIBE", ruri, hdrs, timeout=6.0)

    def maybe_reregister(self):
        if not self.registered:
            return
        if time.time() - self.last_reg_ts >= max(30.0, self.expires * 0.75):
            self.register()

    def _reserve_sms_parts(self, sc_addr, destination, text):
        """一次预留全部分段，避免并发发送互相覆盖或引用号不足时只提交半条。"""
        with self._lock:
            encoded = encode_rp_data_submit(self.rp_mr, sc_addr, destination, text, tp_mr=self.tp_mr)
            now = time.monotonic()
            self._rp_retired = {ref: until for ref, until in self._rp_retired.items() if until > now}
            parts = []
            for offset in range(255):
                ref = (self.rp_mr - 1 + offset) % 255 + 1
                if ref in self._pending_rp or ref in self._rp_retired:
                    continue
                # 编码器按 8 位连续递增，仅替换 RP-DATA 的第二字节，保留 TP-MR 和拼接头。
                _, body = encoded[len(parts)]
                parts.append((ref, body[:1] + bytes([ref]) + body[2:]))
                if len(parts) == len(encoded):
                    break
            else:
                raise RuntimeError("短信引用号不足，请稍后重试")
            self._pending_rp.update(dict.fromkeys(ref for ref, _ in parts))
            self.rp_mr = ref % 255 + 1
            self.tp_mr = (self.tp_mr + len(parts)) & 0xFF
            return parts

    def send_sms(self, destination: str, text: str, smsc: str = "", timeout: float = 20.0) -> dict:
        if not self.registered:
            raise RuntimeError("IMS 尚未注册就绪，无法发送短信")
        sc_addr = str(smsc or self.smsc or "").strip()

        if not str(smsc or "").strip() and self.smsc_psi.lower().startswith(("sip:", "sips:", "tel:")):
            ruri = self.smsc_psi
        else:
            ruri = f"sip:{sc_addr or 'smsc'}@{self.ims_domain};user=phone" if sc_addr else f"sip:{self.ims_domain}"
        from_uri = f"sip:{self.msisdn}@{self.ims_domain}" if self.msisdn else self.impu

        # 所有分段共用一个截止时间；先逐段提交，允许 RP 回执提前或乱序到达。
        evt = threading.Event()
        pending = {}
        parts = self._reserve_sms_parts(sc_addr, destination, text)
        try:
            deadline = time.monotonic() + timeout
            for cur_rp_mr, rp_bytes in parts:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError("SIP MESSAGE 请求超时")
                with self._lock:
                    pending[cur_rp_mr] = self._pending_rp[cur_rp_mr] = {"event": evt, "res": None}
                hdrs = [
                    ("From", f"<{from_uri}>;tag={secrets.token_hex(5)}"),
                    ("To", f"<{ruri}>"),
                    ("Content-Type", "application/vnd.3gpp.sms"),
                    ("P-Access-Network-Info", "IEEE-802.11"),
                    ("Request-Disposition", "no-fork"),
                ]
                for sr in self.service_route:
                    hdrs.append(("Route", sr))
                if self._sec_verify_hdr:
                    hdrs.append(("Security-Verify", self._sec_verify_hdr))
                resp = self._send_and_wait("MESSAGE", ruri, hdrs, body=rp_bytes, timeout=min(10.0, remaining))
                if resp["status_code"] not in (200, 202):
                    raise RuntimeError(f"IMS MESSAGE 被拒收: {resp['status_code']}")

                while True:
                    evt.clear()
                    receipts = [slot["res"] for slot in pending.values()]
                    for st in receipts:
                        if st and not st.get("ok"):
                            raise RuntimeError(f"短信发送被运营商网关拒绝 (RP-ERROR cause={st.get('cause')})")
                    if len(pending) < len(parts):
                        break
                    if all(st and st.get("ok") for st in receipts):
                        return {"ok": True, "parts": len(parts), "delivery_status": "ack"}
                    if not evt.wait(max(0.0, deadline - time.monotonic())):
                        return {"ok": True, "parts": len(parts), "delivery_status": "accepted"}
        finally:
            with self._lock:
                until = time.monotonic() + 60.0
                for ref, _ in parts:
                    slot = self._pending_rp.pop(ref)
                    if slot and slot["res"] is None:
                        self._rp_retired[ref] = until

    def deregister(self):
        if not self.registered or not self.sock:
            return
        try:
            self.register(expires=0)
        except Exception:
            pass
        self.registered = False

    def _close_peer_conn(self, conn):
        self._peer_conns.pop(conn, None)
        if conn:
            try:
                conn.close()
            except OSError:
                pass

    def _make_peer_reply(self, conn, lock):
        def _reply(data: bytes):
            with lock:
                try:
                    conn.settimeout(3.0)
                    conn.sendall(data)
                except OSError as exc:
                    self._log(f"向入站 SIP TCP 连接发送响应失败: {exc}")
                    self._close_peer_conn(conn)
                    raise
                finally:
                    if conn in self._peer_conns:
                        try:
                            conn.setblocking(False)
                        except OSError:
                            pass
        return _reply

    def close(self):
        self._stop_evt.set()
        with self._lock:
            for call_st in self._active_calls.values():
                if isinstance(call_st, dict):
                    if "end_reason" in call_st and not call_st["end_reason"]:
                        call_st["end_reason"] = "shutdown"
                    if call_st.get("stop_evt"):
                        call_st["stop_evt"].set()
            for attr in ("sock", "srv_sock", "srv_udp_sock"):
                s = getattr(self, attr, None)
                if s:
                    try:
                        s.close()
                    except OSError:
                        pass
                    setattr(self, attr, None)
            for conn in list(self._peer_conns.keys()):
                self._close_peer_conn(conn)
        if self._rx_thread and self._rx_thread.is_alive():
            self._rx_thread.join(timeout=1.5)

    def _rx_loop(self):
        last_flush = time.time()
        while not self._stop_evt.is_set():
            if self._reconnecting:
                time.sleep(0.03)
                continue

            with selectors.DefaultSelector() as sel:
                sock_main = self.sock
                srv_sock = self.srv_sock
                srv_udp = self.srv_udp_sock
                registered = 0
                for role, s in (
                    [("main", sock_main), ("srv", srv_sock), ("srv_udp", srv_udp)]
                    + [("peer", c) for c in list(self._peer_conns.keys())]
                ):
                    if s is None:
                        continue
                    try:
                        if s.fileno() >= 0:
                            sel.register(s, selectors.EVENT_READ, data=(role, s))
                            registered += 1
                    except (OSError, ValueError):
                        pass

                if registered == 0:
                    if self._reconnecting:
                        time.sleep(0.03)
                        continue
                    break

                try:
                    events = sel.select(timeout=0.5)
                except (OSError, ValueError):
                    continue

            for key, _ in events:
                role, s = key.data
                try:
                    if role == "main":
                        if self.transport == "tcp":
                            chunk = s.recv(8192)
                            if not chunk:
                                if not self._reconnecting and s is self.sock:
                                    self._log("主出站 IMS SIP TCP 连接已由对端关闭（保留 port-s 监听并按需重连）")
                                    with self._lock:
                                        if s is self.sock:
                                            try:
                                                self.sock.close()
                                            except OSError:
                                                pass
                                            self.sock = None
                                            self.tcp_buf.clear()
                                continue
                            self.tcp_buf.extend(chunk)
                            for pkt in _drain_tcp_sip_frames(self.tcp_buf):
                                self._handle_packet(pkt)
                        else:
                            pkt, _addr = s.recvfrom(8192)
                            if pkt:
                                self._handle_packet(pkt)
                    elif role == "srv":
                        if self.transport == "tcp":
                            conn, addr = s.accept()
                            if os.name != "nt" and self.ifname:
                                try:
                                    conn.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, self.ifname.encode("ascii") + b"\x00")
                                except OSError:
                                    pass
                            if hasattr(socket, "TCP_MAXSEG"):
                                try:
                                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG, 1140)
                                except OSError:
                                    pass
                            conn.setblocking(False)
                            while len(self._peer_conns) >= 16:
                                oldest = next(iter(self._peer_conns))
                                self._close_peer_conn(oldest)
                            self._peer_conns[conn] = {"buf": bytearray(), "addr": addr, "lock": threading.Lock()}
                            self._log(f"已接受 P-CSCF 入站 SIP TCP 连接 {addr[0]}:{addr[1]} -> port-s={self.local_port_s}")
                        else:
                            pkt, addr = s.recvfrom(8192)
                            if pkt:
                                self._handle_packet(pkt, reply_fn=lambda d, sock_ref=s, a=addr: sock_ref.sendto(d, a))
                    elif role == "srv_udp":
                        pkt, addr = s.recvfrom(8192)
                        if pkt:
                            self._handle_packet(pkt, reply_fn=lambda d, sock_ref=s, a=addr: sock_ref.sendto(d, a))
                    elif role == "peer":
                        entry = self._peer_conns.get(s)
                        if not entry:
                            continue
                        chunk = s.recv(8192)
                        if not chunk:
                            self._close_peer_conn(s)
                            continue
                        entry["buf"].extend(chunk)
                        reply_fn = self._make_peer_reply(s, entry["lock"])
                        for pkt in _drain_tcp_sip_frames(entry["buf"]):
                            self._handle_packet(pkt, reply_fn=reply_fn)
                except BlockingIOError:
                    continue
                except OSError:
                    if role == "peer":
                        self._close_peer_conn(s)
                    elif role == "main" and not self._reconnecting and s is self.sock:
                        with self._lock:
                            if s is self.sock:
                                try:
                                    self.sock.close()
                                except OSError:
                                    pass
                                self.sock = None
                                self.tcp_buf.clear()
                except Exception as exc:
                    self._log(f"IMS SIP 收包解析异常 ({role}): {type(exc).__name__}")

            now = time.time()
            if now - last_flush >= 1.0:
                last_flush = now
                for exp_msg in self._multipart.flush_expired():
                    if self.on_sms:
                        self.on_sms(exp_msg)

    def _handle_packet(self, raw: bytes, reply_fn=None):
        msg = parse_sip_message(raw)
        if msg["is_response"]:
            via = _first_hdr(msg, "via")
            m_br = re.search(r"branch=([^;\s]+)", via, re.I)
            cseq_h = _first_hdr(msg, "cseq")
            m_cs = re.match(r"(\d+)\s+", cseq_h)
            if m_br and m_cs:
                key = (m_br.group(1), int(m_cs.group(1)))
                slot = self._pending_txn.get(key)
                # 只交付最终响应，避免等待方清除 1xx 信号时丢失紧随其后的唤醒。
                if slot and msg["status_code"] >= 200:
                    slot["resp"] = msg
                    slot["event"].set()
            return

        method = msg["method"]
        ctype_log = _first_hdr(msg, "content-type") or "-"
        extra_log = ""
        if method == "NOTIFY":
            extra_log = f", event={_first_hdr(msg, 'event') or '-'}, state={_first_hdr(msg, 'subscription-state') or '-'}"
        if method != "MESSAGE":
            self._log(
                f"收到入站 SIP {method} (via={'peer' if reply_fn else 'main'}, "
                f"ctype={ctype_log}, body={len(msg['body'])}B{extra_log})"
            )
        send_reply = reply_fn or self._send_raw
        if method == "MESSAGE":
            self._handle_inbound_message(msg, reply_fn=send_reply)
        elif method == "INVITE":
            self._handle_inbound_invite(msg, reply_fn=send_reply)
        elif method == "PRACK":
            cid = _first_hdr(msg, "call-id")
            with self._lock:
                call_st = self._active_calls.get(cid)
            to_tag = call_st.get("to_tag", "") if call_st else ""
            send_reply(self._build_response(msg, 200, "OK", to_tag=to_tag))
            if call_st and call_st.get("prack_evt"):
                call_st["prack_evt"].set()
        elif method == "ACK":
            cid = _first_hdr(msg, "call-id")
            with self._lock:
                call_st = self._active_calls.get(cid)
            if call_st and call_st.get("ack_evt"):
                call_st["ack_evt"].set()
        elif method in ("BYE", "CANCEL"):
            cid = _first_hdr(msg, "call-id")
            with self._lock:
                call_st = self._active_calls.get(cid)
            to_tag = call_st.get("to_tag", "") if call_st else ""
            send_reply(self._build_response(msg, 200, "OK", to_tag=to_tag))
            if call_st:
                if method == "BYE":
                    call_st["end_reason"] = "remote_bye"
                    if call_st.get("stop_evt"):
                        call_st["stop_evt"].set()
                elif method == "CANCEL" and not call_st.get("answered"):
                    call_st["end_reason"] = "remote_cancel"
                    if call_st.get("stop_evt"):
                        call_st["stop_evt"].set()
        elif method in ("OPTIONS", "NOTIFY"):
            send_reply(self._build_response(msg, 200, "OK"))
        else:
            send_reply(self._build_response(msg, 200, "OK"))

    def _handle_inbound_message(self, req: dict, reply_fn=None):
        send_reply = reply_fn or self._send_raw
        ctype = _first_hdr(req, "content-type").lower()
        body = req["body"]
        if "vnd.3gpp.sms" in ctype and body:
            mti = body[0] & 0x07
            if mti in (0x03, 0x05):
                # Network RP-ACK / RP-ERROR for our outbound SMS
                send_reply(self._build_response(req, 200, "OK"))
                st = decode_rp_status(body)
                ref = st["rp_mr"]
                with self._lock:
                    pending = self._pending_rp.get(ref)
                    # 同一引用号收到冲突回执时保留 RP-ERROR。
                    if pending and (pending["res"] is None or not st["ok"]):
                        pending["res"] = st
                        pending["event"].set()
                    late = ref in self._rp_retired
                if late:
                    self._log(f"已忽略迟到的短信回执 (RP-MR={ref})")
                return

            try:
                decoded = decode_rp_data(body)
                send_reply(self._build_response(req, 202, "Accepted"))
            except Exception as exc:
                self._log(f"解析入站 3GPP SMS 失败: {type(exc).__name__} (len={len(body)})")
                send_reply(self._build_response(req, 400, "Bad Request"))
                if len(body) >= 2:
                    try:
                        _ = build_rp_error(body[1])
                    except Exception:
                        pass
                return

            if decoded["tpdu_type"] == "deliver":
                assembled = self._multipart.push(decoded)
                if assembled and self.on_sms:
                    self.on_sms(assembled)
            else:
                self._log(f"收到非投递短信 TPDU ({decoded['tpdu_type']})，仅回 RP-ACK")

            # Send RP-ACK back over UE-initiated SIP MESSAGE without blocking on_sms storage
            try:
                ack_pdu = build_rp_ack(decoded["rp_mr"])
                from_uri = f"sip:{self.msisdn}@{self.ims_domain}" if self.msisdn else self.impu
                target_uri = (
                    _extract_sip_uri(_first_hdr(req, "p-asserted-identity"))
                    or _extract_sip_uri(_first_hdr(req, "contact"))
                    or _extract_sip_uri(_first_hdr(req, "from"))
                    or f"sip:{self.ims_domain}"
                )
                ack_hdrs = [
                    ("From", f"<{from_uri}>;tag={secrets.token_hex(5)}"),
                    ("To", f"<{target_uri}>"),
                    ("Content-Type", "application/vnd.3gpp.sms"),
                    ("P-Access-Network-Info", "IEEE-802.11"),
                    ("Request-Disposition", "no-fork"),
                ]
                for sr in self.service_route:
                    ack_hdrs.append(("Route", sr))
                if self._sec_verify_hdr:
                    ack_hdrs.append(("Security-Verify", self._sec_verify_hdr))
                _, ack_pkt = self._build_request("MESSAGE", target_uri, ack_hdrs, body=ack_pdu, call_id=_first_hdr(req, "call-id"))
                self._send_raw(ack_pkt)
            except Exception as ack_exc:
                self._log(f"发送入站短信 RP-ACK 失败: {type(ack_exc).__name__}")
            return

        # Plain-text SIP MESSAGE fallback
        send_reply(self._build_response(req, 200, "OK"))
        txt = body.decode("utf-8", errors="replace").strip()
        if txt and self.on_sms:
            frm = _first_hdr(req, "from")
            m_s = re.search(r"sips?:([^@>;]+)", frm, re.I)
            self.on_sms({
                "sender": m_s.group(1) if m_s else frm,
                "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
                "text": txt,
            })

    def _send_bye_for_call(self, inv_req: dict, to_tag: str):
        try:
            ruri = (
                _extract_sip_uri(_first_hdr(inv_req, "contact"))
                or _extract_sip_uri(_first_hdr(inv_req, "from"))
                or f"sip:{self.ims_domain}"
            )
            inv_to = _first_hdr(inv_req, "to")
            if inv_to and "tag=" not in inv_to.lower():
                inv_to = f"{inv_to};tag={to_tag}"
            inv_from = _first_hdr(inv_req, "from")
            cid = _first_hdr(inv_req, "call-id")
            hdrs = [
                ("From", inv_to or f"<{self.impu}>;tag={to_tag}"),
                ("To", inv_from or f"<{ruri}>"),
            ]
            rec_routes = list((inv_req.get("headers") or {}).get("record-route") or ())
            for rr in reversed(rec_routes):
                hdrs.append(("Route", rr))
            if not rec_routes:
                for sr in self.service_route:
                    hdrs.append(("Route", sr))
            if self._sec_verify_hdr:
                hdrs.append(("Security-Verify", self._sec_verify_hdr))
            _key, pkt = self._build_request("BYE", ruri, hdrs, call_id=cid)
            self._send_raw(pkt)
        except Exception as exc:
            self._log(f"发送VoWiFi挂断 BYE 异常: {type(exc).__name__}")

    def _run_inbound_voice_call(
        self,
        req: dict,
        send_reply,
        offer: dict,
        chosen: dict,
        tel_pt,
        decision: dict,
        caller: str,
        call_id: str,
        to_tag: str,
        call_st: dict,
    ):
        recorder = None
        answered = False
        try:
            use_srv = bool(self._sec_verify_hdr and self.local_port_s)
            contact_uri = self._contact_uri(use_server_port=use_srv)
            rr_hdrs = [("Record-Route", rr) for rr in ((req.get("headers") or {}).get("record-route") or ())]

            send_reply(self._build_response(req, 100, "Trying"))

            recorder = RtpCallRecorder(self.local_ip, ifname=self.ifname)
            sdp_ans = build_sdp_answer(self.local_ip, recorder.local_port, chosen, tel_event_pt=tel_pt)

            req_hdr = ",".join((req.get("headers") or {}).get("require") or ()).lower()
            need_100rel = "100rel" in req_hdr
            ring_hdrs = [("Contact", contact_uri)] + rr_hdrs
            if need_100rel:
                with self._lock:
                    rseq = self._rseq
                    self._rseq += 1
                ring_hdrs.extend([("Require", "100rel"), ("RSeq", str(rseq))])
            send_reply(self._build_response(req, 180, "Ringing", extra_hdrs=ring_hdrs, to_tag=to_tag))

            if need_100rel:
                deadline = time.time() + 3.0
                while time.time() < deadline and not call_st["stop_evt"].is_set():
                    if call_st["prack_evt"].wait(0.1):
                        break
            else:
                call_st["stop_evt"].wait(0.25)

            if call_st["stop_evt"].is_set() or self._stop_evt.is_set():
                send_reply(self._build_response(req, 487, "Request Terminated", to_tag=to_tag))
                if self.on_call:
                    self.on_call({
                        "caller": caller,
                        "time": time.strftime("%Y-%m-%d %H:%M:%S"),
                        "code": 487,
                        "sdp_codecs": offer.get("summary") or "",
                        "reason": call_st.get("end_reason") or "remote_cancel",
                    })
                return

            max_dur = float(decision.get("max_duration") or 35.0)
            silence_s = float(decision.get("silence_hangup") or 0.0)
            auto_dtmf = str(decision.get("auto_dtmf") or "")
            auto_dtmf_delay = float(decision.get("auto_dtmf_delay") or 3.0)
            voicemail_dir = str(decision.get("voicemail_dir") or VOICEMAIL_DIR)

            def _on_auto_stop(why: str):
                if not call_st["end_reason"]:
                    call_st["end_reason"] = why
                call_st["stop_evt"].set()

            remote_ip = offer.get("remote_ip") or self.pcscf_ip
            remote_port = int(offer.get("remote_port") or 0)
            recorder.start(
                remote_ip,
                remote_port,
                chosen,
                tel_event_pt=tel_pt,
                max_duration=max_dur,
                silence_hangup=silence_s,
                auto_dtmf=auto_dtmf,
                auto_dtmf_delay=auto_dtmf_delay,
                on_auto_stop=_on_auto_stop,
            )

            if call_st["stop_evt"].is_set() or self._stop_evt.is_set():
                send_reply(self._build_response(req, 487, "Request Terminated", to_tag=to_tag))
                return
            ok_hdrs = [
                ("Contact", contact_uri),
                ("Allow", "INVITE, ACK, BYE, CANCEL, OPTIONS, MESSAGE, NOTIFY, UPDATE, PRACK"),
                ("Content-Type", "application/sdp"),
            ] + rr_hdrs
            ok_pkt = self._build_response(req, 200, "OK", extra_hdrs=ok_hdrs, body=sdp_ans, to_tag=to_tag)
            send_reply(ok_pkt)
            call_st["answered"] = True
            answered = True
            if self.on_voice_active:
                self.on_voice_active(call_id, True)
            # Retransmit 200 OK briefly if peer hasn't ACKed yet (important over UDP)
            for delay in (0.5, 1.0):
                if call_st["ack_evt"].wait(delay) or call_st["stop_evt"].is_set():
                    break
                try:
                    send_reply(ok_pkt)
                except Exception:
                    break

            call_st["stop_evt"].wait(max_dur + 2.0)
            if call_st["end_reason"] not in ("remote_bye", "remote_cancel"):
                self._send_bye_for_call(req, to_tag)

            rec_res = recorder.stop_and_save(prefix=f"vm-{int(time.time() * 1000)}", voicemail_dir=voicemail_dir)
            if self.on_voice_recorded:
                self.on_voice_recorded({
                    "caller": caller,
                    "call_id": call_id,
                    "time": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "end_reason": call_st["end_reason"] or "completed",
                    "sdp_codecs": offer.get("summary") or "",
                    "srtp_detected": bool(offer.get("srtp_detected")),
                    **rec_res,
                })
        except Exception as exc:
            self._log(f"处理 VoWiFi 语音来电异常: {type(exc).__name__}: {exc}")
            if not answered:
                try:
                    send_reply(self._build_response(req, 500, "Server Internal Error", to_tag=to_tag))
                except Exception:
                    pass
        finally:
            try:
                if recorder:
                    recorder.close()
            finally:
                with self._lock:
                    self._active_calls.pop(call_id, None)
                if answered and self.on_voice_active:
                    self.on_voice_active(call_id, False)

    def _handle_inbound_invite(self, req: dict, reply_fn=None):
        reply = reply_fn or self._send_raw
        call_id = _first_hdr(req, "call-id") or f"call-{secrets.token_hex(6)}"
        tx = (call_id, _first_hdr(req, "cseq"), _first_hdr(req, "via"))
        now = time.monotonic()
        with self._lock:
            self._invite_responses = {k: v for k, v in self._invite_responses.items()
                                      if v[0] > now or k[0] in self._active_calls}
            cached = self._invite_responses.get(tx)
            if not cached:
                if len(self._invite_responses) >= 128:
                    self._invite_responses.pop(next(iter(self._invite_responses)))
                self._invite_responses[tx] = (now + 90, None)
        if cached:
            reply(cached[1] or self._build_response(req, 100, "Trying"))
            return

        def send_reply(packet):
            with self._lock:
                self._invite_responses[tx] = (time.monotonic() + 90, packet)
            reply(packet)

        pai = _first_hdr(req, "p-asserted-identity")
        frm = _first_hdr(req, "from")
        m_num = re.search(r"(?:tel:|sips?:)(\+?[0-9A-Za-z._-]+)", pai or frm, re.I)
        if not m_num and pai:
            m_num = re.search(r"(?:tel:|sips?:)(\+?[0-9A-Za-z._-]+)", frm, re.I)
        caller = m_num.group(1) if m_num else (frm or "未知来电")

        offer = parse_sdp_audio(req.get("body") or b"")
        chosen, tel_pt = select_audio_codec(offer)
        sdp_summary = offer.get("summary") or "none"
        self._log(f"收到入站语音 INVITE (codecs={sdp_summary}, srtp={'yes' if offer.get('srtp_detected') else 'no'})")

        decision = {"action": "reject", "reject_code": self.reject_code if self.reject_calls else 486}
        if self.call_policy_cb:
            try:
                pol = self.call_policy_cb({
                    "caller": caller,
                    "call_id": call_id,
                    "codecs": offer.get("codecs") or [],
                    "sdp_summary": sdp_summary,
                    "srtp_detected": bool(offer.get("srtp_detected")),
                    "remote_port": int(offer.get("remote_port") or 0),
                })
                if isinstance(pol, dict):
                    decision = pol
            except Exception as exc:
                self._log(f"来电策略判定异常: {type(exc).__name__}")

        if decision.get("action") != "answer":
            code = int(decision.get("reject_code") or self.reject_code or 486)
            reason_map = {486: "Busy Here", 603: "Decline", 480: "Temporarily Unavailable"}
            send_reply(self._build_response(req, code, reason_map.get(code, "Busy Here")))
            if self.on_call:
                self.on_call({
                    "caller": caller,
                    "time": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "code": code,
                    "sdp_codecs": sdp_summary,
                    "reason": str(decision.get("reason") or "rejected"),
                })
            return

        # 录音器仅处理 RTP/AVP，不能把只支持 SRTP 的呼叫降级为明文应答。
        if (not offer.get("media_supported") or chosen is None
                or not 0 < int(offer.get("remote_port") or 0) <= 65535):
            code = 488
            send_reply(self._build_response(req, code, "Not Acceptable Here"))
            if self.on_call:
                self.on_call({
                    "caller": caller,
                    "time": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "code": code,
                    "sdp_codecs": sdp_summary,
                    "reason": "unsupported_sdp",
                })
            return

        to_tag = secrets.token_hex(5)
        call_st = {
            "to_tag": to_tag,
            "answered": False,
            "end_reason": "",
            "stop_evt": threading.Event(),
            "ack_evt": threading.Event(),
            "prack_evt": threading.Event(),
        }
        with self._lock:
            busy = call_id in self._active_calls or len(self._active_calls) >= 2
            if not busy:
                self._active_calls[call_id] = call_st
        if busy:
            send_reply(self._build_response(req, 486, "Busy Here"))
            return
        try:
            threading.Thread(
                target=self._run_inbound_voice_call,
                args=(req, send_reply, offer, chosen, tel_pt, decision, caller, call_id, to_tag, call_st),
                name="vowifi-voice-call",
                daemon=True,
            ).start()
        except Exception:
            with self._lock:
                self._active_calls.pop(call_id, None)
            send_reply(self._build_response(req, 500, "Server Internal Error", to_tag=to_tag))
