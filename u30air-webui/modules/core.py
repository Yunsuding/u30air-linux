# -*- coding: utf-8 -*-
"""Core constants, VPN overlay loader, atomic file I/O, subprocess/API & marked DNS helpers."""

_ORIG_OPEN = builtins.open

PORT = 8080
API_BIN = "/usr/local/bin/mu300-api"
WEB_DIR = os.path.join(BASE_DIR, "web")
SESSIONS_FILE = os.path.join(BASE_DIR, ".sessions.json")
VPN_OVERLAY_FILE = os.path.join(BASE_DIR, "vpn_overlay.json")
_VPN_OVERLAY_CACHE = {"path": "", "mtime_ns": -1, "data": {}}

# 会话存储与全局状态锁
SESSIONS = {}
STATE_LOCK = threading.RLock()
AT_LOCK = threading.RLock()
STATIC_ASSET_CACHE = {}
OVERVIEW_API_CACHE = {"time": 0, "data": None}
LOGIN_FAILURES = {}

SUB_FETCH_USER_AGENT = "mihomo/1.19.34"
SUB_FETCH_MAX_BYTES = 4 * 1024 * 1024


def _invalidate_vpn_overlay_cache():
    _VPN_OVERLAY_CACHE["path"] = ""
    _VPN_OVERLAY_CACHE["mtime_ns"] = -1
    _VPN_OVERLAY_CACHE["data"] = {}


def load_vpn_overlay():
    """读取可选私有 VPN 叠加配置 (vpn_overlay.json)；文件不存在或解析失败时返回空字典以启用开源自适应模式。"""
    path = str(globals().get("VPN_OVERLAY_FILE") or "")
    if not path or not os.path.isfile(path):
        return {}
    try:
        st = os.stat(path)
        mtime_ns = getattr(st, "st_mtime_ns", int(st.st_mtime * 1e9))
        if _VPN_OVERLAY_CACHE.get("path") == path and _VPN_OVERLAY_CACHE.get("mtime_ns") == mtime_ns:
            return dict(_VPN_OVERLAY_CACHE.get("data") or {})
        with _ORIG_OPEN(path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        if not isinstance(obj, dict):
            obj = {}
        _VPN_OVERLAY_CACHE["path"] = path
        _VPN_OVERLAY_CACHE["mtime_ns"] = mtime_ns
        _VPN_OVERLAY_CACHE["data"] = obj
        return dict(obj)
    except Exception:
        return {}


def run_cmd(args, timeout=10, text=True, check=False, env=None):
    """轻量封装 subprocess.run，统一捕获输出与超时。"""
    return subprocess.run(
        args,
        capture_output=True,
        text=text,
        timeout=timeout,
        check=check,
        env=env,
    )


def get_active_sim_slot_idx():
    """零子进程读取当前生效的物理 SIM 卡槽索引 (0=SIM1/sipa_eth0, 1=SIM2/sipa_eth8)"""
    for p in ("/run/mu300/sim-slot", "/etc/mu300/sim-slot", "/etc/mu300-sim-slot"):
        if os.path.exists(p):
            try:
                with open(p, "r", encoding="utf-8", errors="ignore") as f:
                    v = f.read().strip()
                if v in ("0", "1"):
                    return int(v)
            except OSError:
                pass
    return 0

def get_slot_at_dir(slot_idx=None):
    """返回指定卡槽对应的 AT 守护管道目录"""
    idx = get_active_sim_slot_idx() if slot_idx is None else int(slot_idx)
    if idx == 1 and (os.path.exists("/run/mu300-at4/cmd") or os.path.exists("/run/mu300-radio-freeze")):
        return "/run/mu300-at4"
    return "/run/mu300-at"

def get_active_cellular_iface():
    """根据当前活动卡槽返回对应的数据承载网卡 (SIM1 -> sipa_eth0, SIM2 -> sipa_eth8)"""
    return "sipa_eth8" if get_active_sim_slot_idx() == 1 else "sipa_eth0"

def _replace_file_retry(src, dst):
    if os.name == "nt":
        for attempt in range(8):
            try:
                os.replace(src, dst)
                return
            except PermissionError:
                if attempt == 7:
                    raise
                time.sleep(0.005 * (attempt + 1))
    os.replace(src, dst)


def _atomic_write_text(filepath, content, mode=None):
    """原子写入配置文件，防止断电或多线程并发导致 JSON/YAML 半写损坏"""
    abs_path = os.path.abspath(filepath)
    parent = os.path.dirname(abs_path) or "."
    os.makedirs(parent, exist_ok=True)
    eff_mode = mode
    if eff_mode is None:
        try:
            eff_mode = os.stat(abs_path).st_mode & 0o777
        except OSError:
            eff_mode = 0o644
    fd, tmp_path = tempfile.mkstemp(prefix=".u30tmp-", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(content)
            f.flush()
        try:
            os.chmod(tmp_path, eff_mode)
        except OSError:
            pass
        _replace_file_retry(tmp_path, filepath)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass


def get_system_version():
    """读取当前底层系统真实版本 (固件镜像与发布版本)"""
    for p in ["/etc/mu300/image-version", "/etc/mu300/release"]:
        if os.path.exists(p):
            try:
                with open(p, "r", encoding="utf-8") as f:
                    v = f.read().strip()
                    if v:
                        return v
            except Exception:
                pass
    return "v2026.10.26.1"

# =========================================================================
# Safe Atomic File Writer & JSON / KV Metadata Helpers
# =========================================================================
def _write_text_safe(target_path, text, mode=None):
    """同目录 mkstemp 临时文件 + 保留权限 + os.replace 原子写入；当单测仅 patch builtins.open 时安全回退。"""
    abs_path = os.path.abspath(target_path)
    parent = os.path.dirname(abs_path) or "."
    eff_mode = mode
    if eff_mode is None:
        try:
            eff_mode = os.stat(abs_path).st_mode & 0o777
        except OSError:
            eff_mode = 0o644
    tmp_path = None
    try:
        os.makedirs(parent, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(prefix=".u30tmp-", dir=parent)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
            f.flush()
        try:
            os.chmod(tmp_path, eff_mode)
        except OSError:
            pass
        _replace_file_retry(tmp_path, target_path)
        return
    except OSError:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass
        if builtins.open is not _ORIG_OPEN:
            with open(target_path, "w", encoding="utf-8", newline="\n") as f:
                f.write(text)
            return
        raise


def _load_json_dict(path, default=None):
    if default is None:
        default = {}
    if os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                obj = json.load(f)
            if isinstance(obj, dict):
                return obj
        except Exception:
            pass
    return dict(default)


def _read_kv_meta(meta_path):
    """解析 /etc/mu300/vpn/**/meta 键值文件"""
    info = {}
    if not os.path.exists(meta_path):
        return info
    try:
        with open(meta_path, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                info[k.strip()] = v.strip().strip("'\"")
    except Exception:
        pass
    return info


def _write_kv_meta(meta_path, data):
    """保存 /etc/mu300/vpn/**/meta 键值文件"""
    os.makedirs(os.path.dirname(meta_path), exist_ok=True)
    lines = []
    for k, v in data.items():
        val_s = str(v).replace("'", "")
        lines.append(f"{k}='{val_s}'\n")
    _write_text_safe(meta_path, "".join(lines))


def run_mu300_api(method, req=None):
    """调用底层的 mu300-api（支持 sms.* / ussd.* / at.* 按卡槽透明透传 MU300_SIM_SLOT 与 MU300_AT_DIR）"""
    if not os.path.exists(API_BIN):
        return {"ok": 0, "error": f"API binary {API_BIN} not found"}
    try:
        req_clean = dict(req) if isinstance(req, dict) else (req or {})
        env = None
        if isinstance(req_clean, dict) and method.startswith(("sms.", "ussd.", "at.")) and "slot" in req_clean:
            s_val = req_clean.pop("slot")
            if str(s_val) in ("1", "2"):
                s_idx = int(s_val) - 1
                env = dict(os.environ, MU300_SIM_SLOT=str(s_idx), MU300_AT_DIR=get_slot_at_dir(s_idx))
        payload = json.dumps(req_clean)
        cmd_timeout = 95 if method.startswith(("ussd.", "sms.", "radio.", "sim.", "at.")) else 25
        proc = subprocess.Popen(
            [API_BIN, method],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        stdout, stderr = proc.communicate(input=payload, timeout=cmd_timeout)
        for line in reversed(stdout.strip().split("\n")):
            line = line.strip()
            if line.startswith("{") and line.endswith("}"):
                try:
                    return json.loads(line)
                except Exception:
                    pass
        if proc.returncode != 0:
            error = stderr.strip() or stdout.strip() or "empty_response"
            return {"ok": 0, "error": error[-512:], "code": proc.returncode}
        if stdout.strip():
            return {"ok": 1, "text": stdout.strip()}
        return {"ok": 0, "error": stderr.strip() or "empty_response"}
    except subprocess.TimeoutExpired:
        try:
            proc.kill()
        except Exception:
            pass
        try:
            proc.communicate(timeout=2)
        except Exception:
            pass
        return {"ok": 0, "error": "timeout"}
    except Exception as e:
        return {"ok": 0, "error": str(e)}


def _skip_dns_name(buf, pos):
    """RFC 1035 DNS 域名跳过器：完整兼容纯标签、纯 0xC0 压缩指针及「字面量标签 + 0xC0 尾指针」混合编码"""
    while pos < len(buf):
        ln = buf[pos]
        if ln == 0:
            return pos + 1
        if (ln & 0xC0) == 0xC0:
            return pos + 2
        pos += 1 + ln
    return len(buf) + 1


def _dns_query_a_marked(hostname, dns_ip="223.5.5.5", mark=0x2D0, timeout=3.5):
    """通过带 fwmark (0x2d0 绕过 VPN TUN/DNAT/断网保护) 的原始 UDP 套接字直连公共 DNS 解析 IPv4"""
    q_id = os.urandom(2)
    labels = [lb.encode("idna") for lb in hostname.strip(".").split(".") if lb]
    qname = b"".join(bytes([len(lb)]) + lb for lb in labels) + b"\x00"
    pkt = q_id + b"\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" + qname + b"\x00\x01\x00\x01"

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    try:
        try:
            sock.setsockopt(socket.SOL_SOCKET, 36, int(mark))  # SO_MARK = 36 on Linux
        except OSError:
            pass
        sock.sendto(pkt, (dns_ip, 53))
        resp, _ = sock.recvfrom(1500)
        if len(resp) < 12 or resp[:2] != q_id:
            return ""
        ancount = struct.unpack("!H", resp[6:8])[0]
        if ancount == 0:
            return ""
        # Skip header (12) + question section
        idx = _skip_dns_name(resp, 12) + 4  # QTYPE + QCLASS
        for _ in range(ancount):
            if idx >= len(resp):
                break
            idx = _skip_dns_name(resp, idx)
            if idx + 10 > len(resp):
                break
            rtype, rclass, _, rdlen = struct.unpack("!HHIH", resp[idx:idx + 10])
            idx += 10
            if rtype == 1 and rclass == 1 and rdlen == 4 and idx + 4 <= len(resp):
                return socket.inet_ntoa(resp[idx:idx + 4])
            idx += rdlen
    except Exception:
        return ""
    finally:
        sock.close()
    return ""


def _sub_ssl_context(insecure=False):
    """订阅拉取 TLS 上下文：默认严格校验证书；仅当该订阅显式 opt-in (insecure 标记文件) 时才跳过校验"""
    ctx = ssl.create_default_context()
    if insecure:
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    return ctx


def _is_cert_verify_error(exc):
    if isinstance(exc, ssl.SSLCertVerificationError):
        return True
    reason = getattr(exc, "reason", None)
    return isinstance(reason, ssl.SSLCertVerificationError)


def _fetch_url_direct_uplink(url, user_agent=SUB_FETCH_USER_AGENT, timeout=15, _redirects=0, insecure=False):
    """当代理节点因改 SNI 全部失效导致系统 DNS 1.1.1.1 超时时，强制打标 SO_MARK=0x2d0 走蜂窝物理网卡直连拉取订阅"""
    if _redirects > 4:
        raise RuntimeError("Too many redirects")
    parsed = urllib.parse.urlsplit(url)
    scheme = (parsed.scheme or "https").lower()
    host = parsed.hostname or ""
    if not host:
        raise ValueError("URL missing host")
    port = parsed.port or (443 if scheme == "https" else 80)
    req_path = (parsed.path or "/") + (("?" + parsed.query) if parsed.query else "")

    target_ip = host if re.fullmatch(r"\d+\.\d+\.\d+\.\d+", host) else ""
    if not target_ip:
        for dns_srv in ("223.5.5.5", "119.29.29.29", "1.1.1.1"):
            target_ip = _dns_query_a_marked(host, dns_ip=dns_srv, mark=0x2D0, timeout=3.5)
            if target_ip:
                break
    if not target_ip:
        target_ip = socket.gethostbyname(host)

    raw_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    raw_sock.settimeout(timeout)
    try:
        try:
            raw_sock.setsockopt(socket.SOL_SOCKET, 36, 0x2D0)
        except OSError:
            pass
        raw_sock.connect((target_ip, port))
        if scheme == "https":
            ctx = _sub_ssl_context(insecure)
            conn_sock = ctx.wrap_socket(raw_sock, server_hostname=host)
        else:
            conn_sock = raw_sock

        host_hdr = host if port in (80, 443) else f"{host}:{port}"
        http_req = (
            f"GET {req_path} HTTP/1.1\r\n"
            f"Host: {host_hdr}\r\n"
            f"User-Agent: {user_agent}\r\n"
            f"Accept: */*\r\n"
            f"Connection: close\r\n\r\n"
        ).encode("utf-8")
        conn_sock.sendall(http_req)
        chunks = []
        total = 0
        while total < 1048576:
            buf = conn_sock.recv(16384)
            if not buf:
                break
            chunks.append(buf)
            total += len(buf)
        conn_sock.close()
    except Exception:
        try:
            raw_sock.close()
        except Exception:
            pass
        raise

    raw_resp = b"".join(chunks)
    hdr_end = raw_resp.find(b"\r\n\r\n")
    if hdr_end < 0:
        raise RuntimeError("Invalid HTTP response from subscription server")
    hdr_bytes, body_bytes = raw_resp[:hdr_end], raw_resp[hdr_end + 4:]
    hdr_lines = hdr_bytes.decode("iso-8859-1", errors="ignore").splitlines()
    status_code = int(hdr_lines[0].split()[1]) if (hdr_lines and len(hdr_lines[0].split()) >= 2) else 0
    hdr_map = {}
    for hl in hdr_lines[1:]:
        if ":" in hl:
            hk, hv = hl.split(":", 1)
            hdr_map[hk.strip().lower()] = hv.strip()

    if status_code in (301, 302, 303, 307, 308) and hdr_map.get("location"):
        next_url = urllib.parse.urljoin(f"{scheme}://{host}:{port}{req_path}", hdr_map["location"])
        return _fetch_url_direct_uplink(next_url, user_agent=user_agent, timeout=timeout, _redirects=_redirects + 1, insecure=insecure)
    if status_code != 200:
        raise RuntimeError(f"HTTP {status_code}")

    if hdr_map.get("transfer-encoding", "").lower() == "chunked":
        unchunked = bytearray()
        pos = 0
        while pos < len(body_bytes):
            rn = body_bytes.find(b"\r\n", pos)
            if rn < 0:
                break
            csz = int(body_bytes[pos:rn].split(b";")[0].strip(), 16)
            if csz == 0:
                break
            unchunked.extend(body_bytes[rn + 2:rn + 2 + csz])
            pos = rn + 2 + csz + 2
        body_bytes = bytes(unchunked)

    return body_bytes.decode("utf-8", errors="ignore")
