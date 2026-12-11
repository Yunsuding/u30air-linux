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
        on_gm_ipsec=None,
        on_log=None,
        imei: str = "",
        local_port_s: int = 0,
        smsc_psi: str = "",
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
        self.on_gm_ipsec = on_gm_ipsec
        self.on_log = on_log

        self.is_v6 = ":" in self.local_ip
        self.local_port = 5062
        self.sock = None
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
        self.rp_mr = 1
        self.tp_mr = 1

        self._lock = threading.Lock()
        self._stop_evt = threading.Event()
        self._rx_thread = None
        self._pending_txn = {}   # (branch, cseq_num) -> {"event": Event, "resp": None}
        self._pending_rp = {}    # rp_mr -> {"event": Event, "res": None}
        self._multipart = MultipartSmsBuffer(ttl_sec=60.0)
        self._sec_verify_hdr = ""
        self._sec_client_hdr = ""

    def _log(self, msg: str):
        if self.on_log:
            self.on_log(msg)

    def _host_uri_part(self) -> str:
        return f"[{self.local_ip}]" if self.is_v6 else self.local_ip

    def _pcscf_host_part(self) -> str:
        return f"[{self.pcscf_ip}]" if ":" in self.pcscf_ip else self.pcscf_ip

    def _contact_uri(self) -> str:
        user = self.impi.split("@", 1)[0] if "@" in self.impi else self.impi
        return f"<sip:{user}@{self._host_uri_part()}:{self.local_port};transport={self.transport}>"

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

    def _send_raw(self, raw: bytes):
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
            ("Allow", "INVITE, ACK, BYE, CANCEL, OPTIONS, MESSAGE, NOTIFY, UPDATE"),
        ]
        all_hdrs = base_hdrs + list(headers) + [("Content-Length", str(len(body)))]
        head = f"{method} {ruri} SIP/2.0\r\n" + "\r\n".join(f"{k}: {v}" for k, v in all_hdrs) + "\r\n\r\n"
        return (br, cseq_n), head.encode("utf-8") + body

    def _build_response(self, req: dict, code: int, reason: str, extra_hdrs: list = None, body: bytes = b"") -> bytes:
        hdrs = []
        for v in (req["headers"].get("via") or []):
            hdrs.append(("Via", v))
        for k in ("from", "to", "call-id", "cseq"):
            val = _first_hdr(req, k)
            if val:
                if k == "to" and "tag=" not in val.lower():
                    val += f";tag={secrets.token_hex(5)}"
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
                    resp = self._pending_txn[key]["resp"]
                    if resp and 100 <= resp["status_code"] < 200:
                        evt.clear()
                        continue
                    return resp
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

    def _build_register_base_headers(self, exp_val: int) -> tuple:
        ruri = f"sip:{self.ims_domain}"
        contact = self._contact_uri()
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
        ruri, base_hdrs, initial_hdrs = self._build_register_base_headers(exp_val)

        resp = self._send_and_wait("REGISTER", ruri, initial_hdrs, timeout=8.0, call_id=self.call_id_reg)
        if resp["status_code"] == 200:
            self._apply_reg_ok(resp, exp_val)
            return {"ok": True, "msisdn": self.msisdn, "expires": self.expires}

        if resp["status_code"] not in (401, 407):
            raise RuntimeError(f"IMS REGISTER 失败: {resp['status_code']} {resp['reason']}")

        for _sync_try in range(2):
            www = _first_hdr(resp, "www-authenticate") or _first_hdr(resp, "proxy-authenticate")
            chal = parse_auth_challenge(www)
            if not chal["rand"] or not chal["autn"]:
                raise RuntimeError("IMS 401 质询缺少有效的 AKA RAND/AUTN")

            sec_srv_hdrs = [h.strip() for h in (resp["headers"].get("security-server") or []) if h.strip()]
            sec_srv = parse_security_server(sec_srv_hdrs)
            self._log(
                f"收到 IMS {resp['status_code']} 质询 (alg={chal['algorithm']}, "
                f"sec_srv={sec_srv.get('alg')}/{sec_srv.get('ealg')}:port-s={sec_srv.get('port_s')}, "
                f"spi-s={sec_srv.get('spi_s')}, offers={len(sec_srv_hdrs)})"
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

            hdrs2 = list(base_hdrs) + [("Authorization", "Digest " + ", ".join(auth_parts))]
            if self._sec_verify_hdr:
                hdrs2.append(("Security-Verify", self._sec_verify_hdr))
            resp2 = self._send_and_wait("REGISTER", ruri, hdrs2, timeout=8.0, call_id=self.call_id_reg)
            if resp2["status_code"] == 200:
                self._apply_reg_ok(resp2, exp_val)
                return {"ok": True, "msisdn": self.msisdn, "expires": self.expires}
            resp = resp2

        raise RuntimeError(f"IMS REGISTER 鉴权失败: {resp['status_code']} {resp['reason']}")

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
        self._log(f"IMS SIP 注册成功 (Expires={self.expires}s{', 号码=' + self.msisdn if self.msisdn else ''})")

    def _subscribe_reg(self):
        ruri = self.impu
        hdrs = [
            ("From", f"<{self.impu}>;tag={secrets.token_hex(5)}"),
            ("To", f"<{self.impu}>"),
            ("Event", "reg"),
            ("Expires", str(self.reg_expires)),
            ("Accept", "application/reginfo+xml"),
            ("Contact", self._contact_uri()),
        ]
        for sr in self.service_route:
            hdrs.append(("Route", sr))
        self._send_and_wait("SUBSCRIBE", ruri, hdrs, timeout=6.0)

    def maybe_reregister(self):
        if not self.registered:
            return
        if time.time() - self.last_reg_ts >= max(30.0, self.expires * 0.75):
            self.register()

    def send_sms(self, destination: str, text: str, smsc: str = "", timeout: float = 20.0) -> dict:
        if not self.registered:
            raise RuntimeError("IMS 尚未注册就绪，无法发送短信")
        sc_addr = str(smsc or self.smsc or "").strip()
        with self._lock:
            mr = self.rp_mr
            tmr = self.tp_mr
            parts = encode_rp_data_submit(mr, sc_addr, destination, text, tp_mr=tmr)
            self.rp_mr = (mr + len(parts)) & 0xFF or 1
            self.tp_mr = (tmr + len(parts)) & 0xFF

        if not str(smsc or "").strip() and self.smsc_psi.lower().startswith(("sip:", "sips:", "tel:")):
            ruri = self.smsc_psi
        else:
            ruri = f"sip:{sc_addr or 'smsc'}@{self.ims_domain};user=phone" if sc_addr else f"sip:{self.ims_domain}"
        from_uri = f"sip:{self.msisdn}@{self.ims_domain}" if self.msisdn else self.impu

        for cur_rp_mr, rp_bytes in parts:
            evt = threading.Event()
            self._pending_rp[cur_rp_mr] = {"event": evt, "res": None}
            try:
                hdrs = [
                    ("From", f"<{from_uri}>;tag={secrets.token_hex(5)}"),
                    ("To", f"<{ruri}>"),
                    ("Content-Type", "application/vnd.3gpp.sms"),
                    ("Request-Disposition", "no-fork"),
                ]
                for sr in self.service_route:
                    hdrs.append(("Route", sr))
                if self._sec_verify_hdr:
                    hdrs.append(("Security-Verify", self._sec_verify_hdr))
                resp = self._send_and_wait("MESSAGE", ruri, hdrs, body=rp_bytes, timeout=min(10.0, timeout))
                if resp["status_code"] not in (200, 202):
                    raise RuntimeError(f"IMS MESSAGE 被拒收: {resp['status_code']} {resp['reason']}")
                # Wait for network RP-ACK / RP-ERROR MESSAGE if 202 Accepted was returned
                if resp["status_code"] == 202:
                    if evt.wait(max(2.0, timeout - 2.0)):
                        rp_st = self._pending_rp[cur_rp_mr]["res"]
                        if rp_st and not rp_st.get("ok"):
                            raise RuntimeError(f"短信发送被运营商网关拒绝 (RP-ERROR cause={rp_st.get('cause')})")
            finally:
                self._pending_rp.pop(cur_rp_mr, None)
        return {"ok": True, "parts": len(parts)}

    def deregister(self):
        if not self.registered or not self.sock:
            return
        try:
            self.register(expires=0)
        except Exception:
            pass
        self.registered = False

    def close(self):
        self._stop_evt.set()
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        if self._rx_thread and self._rx_thread.is_alive():
            self._rx_thread.join(timeout=1.5)

    def _rx_loop(self):
        while not self._stop_evt.is_set():
            sock = self.sock
            if sock is None or self._reconnecting:
                if self._reconnecting:
                    time.sleep(0.03)
                    continue
                break
            try:
                if self.transport == "tcp":
                    chunk = sock.recv(8192)
                    if not chunk:
                        if self._reconnecting or sock is not self.sock:
                            continue
                        break
                    self.tcp_buf.extend(chunk)
                    while self.tcp_buf:
                        sep_idx = self.tcp_buf.find(b"\r\n\r\n")
                        if sep_idx < 0:
                            break
                        head = bytes(self.tcp_buf[:sep_idx]).decode("utf-8", errors="ignore")
                        m_cl = re.search(r"(?im)^(?:Content-Length|l)\s*:\s*(\d+)", head)
                        clen = int(m_cl.group(1)) if m_cl else 0
                        total_msg = sep_idx + 4 + clen
                        if len(self.tcp_buf) < total_msg:
                            break
                        pkt = bytes(self.tcp_buf[:total_msg])
                        del self.tcp_buf[:total_msg]
                        self._handle_packet(pkt)
                else:
                    pkt, _addr = sock.recvfrom(8192)
                    if pkt:
                        self._handle_packet(pkt)
            except socket.timeout:
                for exp_msg in self._multipart.flush_expired():
                    if self.on_sms:
                        self.on_sms(exp_msg)
                continue
            except OSError:
                if self._reconnecting or sock is not self.sock:
                    continue
                break
            except Exception as exc:
                self._log(f"IMS SIP 收包解析异常: {exc}")

    def _handle_packet(self, raw: bytes):
        msg = parse_sip_message(raw)
        if msg["is_response"]:
            via = _first_hdr(msg, "via")
            m_br = re.search(r"branch=([^;\s]+)", via, re.I)
            cseq_h = _first_hdr(msg, "cseq")
            m_cs = re.match(r"(\d+)\s+", cseq_h)
            if m_br and m_cs:
                key = (m_br.group(1), int(m_cs.group(1)))
                slot = self._pending_txn.get(key)
                if slot:
                    slot["resp"] = msg
                    slot["event"].set()
            return

        method = msg["method"]
        if method == "MESSAGE":
            self._handle_inbound_message(msg)
        elif method == "INVITE":
            self._handle_inbound_invite(msg)
        elif method in ("OPTIONS", "NOTIFY"):
            self._send_raw(self._build_response(msg, 200, "OK"))
        elif method in ("BYE", "CANCEL"):
            self._send_raw(self._build_response(msg, 200, "OK"))
        else:
            self._send_raw(self._build_response(msg, 200, "OK"))

    def _handle_inbound_message(self, req: dict):
        ctype = _first_hdr(req, "content-type").lower()
        body = req["body"]
        if "vnd.3gpp.sms" in ctype and body:
            mti = body[0] & 0x07
            if mti in (0x03, 0x05):
                # Network RP-ACK / RP-ERROR for our outbound SMS
                self._send_raw(self._build_response(req, 200, "OK"))
                st = decode_rp_status(body)
                pending = self._pending_rp.get(st["rp_mr"])
                if pending:
                    pending["res"] = st
                    pending["event"].set()
                return

            try:
                decoded = decode_rp_data(body)
                self._send_raw(self._build_response(req, 202, "Accepted"))
                # Send RP-ACK back over SIP MESSAGE
                ack_pdu = build_rp_ack(decoded["rp_mr"])
                from_uri = f"sip:{self.msisdn}@{self.ims_domain}" if self.msisdn else self.impu
                ruri = _first_hdr(req, "from")
                m_uri = re.search(r"<([^>]+)>", ruri)
                target_uri = m_uri.group(1) if m_uri else f"sip:{self.ims_domain}"
                ack_hdrs = [
                    ("From", f"<{from_uri}>;tag={secrets.token_hex(5)}"),
                    ("To", f"<{target_uri}>"),
                    ("Content-Type", "application/vnd.3gpp.sms"),
                ]
                for sr in self.service_route:
                    ack_hdrs.append(("Route", sr))
                _, ack_pkt = self._build_request("MESSAGE", target_uri, ack_hdrs, body=ack_pdu, call_id=_first_hdr(req, "call-id"))
                self._send_raw(ack_pkt)

                assembled = self._multipart.push(decoded)
                if assembled and self.on_sms:
                    self.on_sms(assembled)
            except Exception as exc:
                self._log(f"解析入站 3GPP SMS 失败: {exc}")
                self._send_raw(self._build_response(req, 400, "Bad Request"))
                if len(body) >= 2:
                    try:
                        err_pdu = build_rp_error(body[1])
                        _ = err_pdu
                    except Exception:
                        pass
            return

        # Plain-text SIP MESSAGE fallback
        self._send_raw(self._build_response(req, 200, "OK"))
        txt = body.decode("utf-8", errors="replace").strip()
        if txt and self.on_sms:
            frm = _first_hdr(req, "from")
            m_s = re.search(r"sips?:([^@>;]+)", frm, re.I)
            self.on_sms({
                "sender": m_s.group(1) if m_s else frm,
                "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
                "text": txt,
            })

    def _handle_inbound_invite(self, req: dict):
        frm = _first_hdr(req, "from")
        m_num = re.search(r"(?:tel:|sips?:)(\+?[0-9A-Za-z._-]+)", frm, re.I)
        caller = m_num.group(1) if m_num else (frm or "未知来电")
        code = self.reject_code if self.reject_calls else 486
        reason_map = {486: "Busy Here", 603: "Decline", 480: "Temporarily Unavailable"}
        self._send_raw(self._build_response(req, code, reason_map.get(code, "Busy Here")))
        if self.on_call:
            self.on_call({
                "caller": caller,
                "time": time.strftime("%Y-%m-%d %H:%M:%S"),
                "code": code,
            })
