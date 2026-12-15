# -*- coding: utf-8 -*-
"""Shadow/libcrypt authentication, security headers + CSP, declarative GET/POST/RPC route tables & HTTP server."""

_SESSIONS_LOADED = False
_SESSION_PERSIST_LOCK = threading.Lock()
_CRYPT_LOCK = threading.Lock()
_LIBCRYPT_HANDLE = None
_LIBCRYPT_PROBED = False


def load_sessions():
    global SESSIONS, _SESSIONS_LOADED
    with STATE_LOCK:
        _SESSIONS_LOADED = True
        if os.path.exists(SESSIONS_FILE):
            try:
                try:
                    os.chmod(SESSIONS_FILE, 0o600)
                except Exception:
                    pass
                with open(SESSIONS_FILE, "r", encoding="utf-8") as f:
                    data = json.load(f)
                    now = time.time()
                    SESSIONS = {k: v for k, v in data.items() if isinstance(v, dict) and v.get("expire", 0) > now}
            except Exception:
                SESSIONS = {}


def _ensure_sessions_loaded():
    with STATE_LOCK:
        if not _SESSIONS_LOADED and not SESSIONS and os.path.exists(SESSIONS_FILE):
            load_sessions()


def save_sessions():
    try:
        with _SESSION_PERSIST_LOCK:
            with STATE_LOCK:
                now = time.time()
                valid = {k: v for k, v in SESSIONS.items() if isinstance(v, dict) and v.get("expire", 0) > now}
                payload = json.dumps(valid)
            _atomic_write_text(SESSIONS_FILE, payload, mode=0o600)
        return True
    except Exception as e:
        print(f"[Auth] 会话落盘失败 ({type(e).__name__})")
        return False


def _read_shadow_hash(username, shadow_path="/etc/shadow"):
    """读取用户密码哈希：优先使用 spwd，Python 3.13+ 无 spwd 时回退纯 Python /etc/shadow 解析"""
    if not username or ":" in username or "\n" in username or "\r" in username:
        return None
    if spwd is not None and shadow_path == "/etc/shadow":
        try:
            return spwd.getspnam(username).sp_pwdp
        except KeyError:
            return None
        except Exception:
            pass
    if not os.path.exists(shadow_path):
        return None
    try:
        with open(shadow_path, "r", encoding="utf-8", errors="surrogateescape") as f:
            for raw_line in f:
                line = raw_line.rstrip("\r\n")
                if not line or line.startswith("#"):
                    continue
                fields = line.split(":")
                if len(fields) >= 2 and fields[0] == username:
                    return fields[1]
    except OSError:
        return None
    return None


def _get_libcrypt():
    global _LIBCRYPT_HANDLE, _LIBCRYPT_PROBED
    if _LIBCRYPT_PROBED:
        return _LIBCRYPT_HANDLE
    _LIBCRYPT_PROBED = True
    candidates = ["libcrypt.so.1", "libcrypt.so.2", "libcrypt.so"]
    found = ctypes.util.find_library("crypt")
    if found and found not in candidates:
        candidates.insert(0, found)
    for lib_name in candidates:
        try:
            lib = ctypes.CDLL(lib_name)
            fn = lib.crypt
            fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
            fn.restype = ctypes.c_char_p
            _LIBCRYPT_HANDLE = lib
            return lib
        except Exception:
            continue
    return None


def _crypt_hash_password(password, salt_or_hash):
    """计算 crypt 密码摘要：兼容 Python <=3.12 stdlib crypt 与 Python 3.13+ ctypes libcrypt.so.1"""
    if crypt is not None:
        return crypt.crypt(password, salt_or_hash)
    with _CRYPT_LOCK:
        lib = _get_libcrypt()
        if lib is None:
            return None
        pw_b = password.encode("utf-8", errors="surrogateescape")
        salt_b = salt_or_hash.encode("utf-8", errors="surrogateescape")
        if b"\x00" in pw_b or b"\x00" in salt_b:
            return None
        out_b = lib.crypt(pw_b, salt_b)
        if not out_b:
            return None
        return out_b.decode("utf-8", errors="surrogateescape")


def _is_webui_login_user_allowed(username):
    """Web 面板账号策略：默认禁止 root 及 uid<1000 系统守护账号登录，除非显式设置 U30_ALLOW_ROOT_LOGIN=1"""
    uname = str(username or "").strip()
    if not uname or not re.fullmatch(r"[a-z_][a-z0-9_-]{0,31}", uname):
        return False
    allow_root = os.environ.get("U30_ALLOW_ROOT_LOGIN", "").strip() == "1"
    if uname == "root" and not allow_root:
        return False
    if pwd is not None:
        try:
            pw_ent = pwd.getpwnam(uname)
            if pw_ent.pw_uid == 0:
                return allow_root
            if pw_ent.pw_uid < 1000:
                return False
        except KeyError:
            pass
        except Exception:
            pass
    return True


def verify_system_password(username, password, shadow_path="/etc/shadow"):
    """通过 Linux /etc/shadow 校验系统用户密码 (兼容 Python 3.13+ 且恒定时间比对)"""
    if not username or not password or any(c in password for c in ("\x00",)):
        return False
    try:
        stored_hash = _read_shadow_hash(username, shadow_path=shadow_path)
        if not stored_hash or stored_hash.startswith(("!", "*")) or len(stored_hash) < 13:
            return False
        computed = _crypt_hash_password(password, stored_hash)
        if not computed or not isinstance(computed, str):
            return False
        return hmac.compare_digest(
            computed.encode("utf-8", errors="surrogateescape"),
            stored_hash.encode("utf-8", errors="surrogateescape"),
        )
    except Exception as e:
        print(f"[Auth Error] {e}")
        return False

def update_system_password(username, new_password):
    """通过 Linux chpasswd 原生更新系统用户密码 (同步生效于 SSH / sudo 与 Web 面板)"""
    if not username or not re.fullmatch(r"[a-z_][a-z0-9_-]{0,31}", str(username)):
        return False, "无效的系统用户名"
    if not new_password or any(c in new_password for c in ("\n", "\r", "\x00")):
        return False, "新密码不能包含换行或控制字符"
    chpasswd_bin = "/usr/sbin/chpasswd"
    if not os.path.exists(chpasswd_bin):
        chpasswd_bin = "/sbin/chpasswd" if os.path.exists("/sbin/chpasswd") else "chpasswd"
    try:
        proc = subprocess.run(
            [chpasswd_bin],
            input=f"{username}:{new_password}\n",
            text=True,
            capture_output=True,
            timeout=10,
        )
        if proc.returncode != 0:
            detail = (proc.stderr or proc.stdout or "").strip()
            return False, f"系统改密执行失败: {detail or f'exit {proc.returncode}'}"
        if spwd and crypt and not verify_system_password(username, new_password):
            return False, "密码写入后校验未通过，请重试"
        return True, "密码已更新"
    except Exception as e:
        return False, f"调用 chpasswd 异常: {e}"


MAX_LOGIN_FAILURE_IPS = 256
LOGIN_FAILURE_RECORD_TTL_SEC = 900


def _prune_and_get_login_failure(client_ip, now):
    """清理已过期锁定记录并将 LOGIN_FAILURES 字典严格限制在 256 个来源 IP 以内"""
    with STATE_LOCK:
        for ip_k, rec in list(LOGIN_FAILURES.items()):
            if not isinstance(rec, dict):
                LOGIN_FAILURES.pop(ip_k, None)
                continue
            until_ts = float(rec.get("until", 0) or 0)
            last_ts = float(rec.get("last", 0) or 0)
            if (until_ts > 0 and until_ts <= now and (last_ts == 0 or (now - last_ts) >= 60)) or (
                until_ts == 0 and last_ts > 0 and (now - last_ts) > LOGIN_FAILURE_RECORD_TTL_SEC
            ):
                LOGIN_FAILURES.pop(ip_k, None)
        return dict(LOGIN_FAILURES.get(client_ip, {"count": 0, "until": 0, "last": 0}))


def _record_login_failure(client_ip, now):
    with STATE_LOCK:
        _prune_and_get_login_failure(client_ip, now)
        cur = LOGIN_FAILURES.get(client_ip, {"count": 0, "until": 0, "last": 0})
        if cur.get("until", 0) and float(cur["until"]) <= now:
            cnt = 1
        else:
            cnt = int(cur.get("count", 0)) + 1
        LOGIN_FAILURES[client_ip] = {
            "count": cnt,
            "until": (now + 60) if cnt >= 5 else 0,
            "last": now,
        }
        while len(LOGIN_FAILURES) > MAX_LOGIN_FAILURE_IPS:
            # 优先淘汰未处于锁定态且最久未活跃的 IP，避免内存耗尽
            evict_k = min(
                LOGIN_FAILURES.keys(),
                key=lambda k: (
                    1 if float(LOGIN_FAILURES[k].get("until", 0) or 0) > now else 0,
                    float(LOGIN_FAILURES[k].get("last", 0) or 0),
                ),
            )
            if evict_k == client_ip and len(LOGIN_FAILURES) > 1:
                other_keys = [k for k in LOGIN_FAILURES.keys() if k != client_ip]
                evict_k = min(
                    other_keys,
                    key=lambda k: (
                        1 if float(LOGIN_FAILURES[k].get("until", 0) or 0) > now else 0,
                        float(LOGIN_FAILURES[k].get("last", 0) or 0),
                    ),
                )
            LOGIN_FAILURES.pop(evict_k, None)


def handle_login_request(client_ip, req_json):
    now = time.time()
    fail_rec = _prune_and_get_login_failure(client_ip, now)
    if fail_rec["until"] > now:
        wait_s = max(1, int(fail_rec["until"] - now))
        return 429, {"ok": 0, "error": f"密码错误次数过多，请等待 {wait_s} 秒后再试"}, None

    username = str(req_json.get("username", "")).strip()
    password = str(req_json.get("password", ""))
    remember = bool(req_json.get("remember", True))

    if not _is_webui_login_user_allowed(username):
        _record_login_failure(client_ip, now)
        if username == "root":
            return 403, {"ok": 0, "error": "已禁止 root 账号直接登录 Web 面板，请使用普通系统账号 (如 ubuntu)"}, None
        return 401, {"ok": 0, "error": "用户名或密码错误"}, None

    if verify_system_password(username, password):
        token = secrets.token_hex(32)
        duration = 30 * 86400 if remember else 86400
        with STATE_LOCK:
            LOGIN_FAILURES.pop(client_ip, None)
            SESSIONS[token] = {
                "user": username,
                "expire": time.time() + duration
            }
        save_sessions()
        cookie = f"u30_session={token}; Path=/; Max-Age={duration}; SameSite=Lax; HttpOnly"
        print(f"[Auth] 用户 {username} 登录成功")
        return 200, {"ok": 1, "username": username}, cookie

    _record_login_failure(client_ip, now)
    return 401, {"ok": 0, "error": "用户名或密码错误"}, None

def handle_logout_request(token):
    removed = False
    if token:
        with STATE_LOCK:
            if token in SESSIONS:
                del SESSIONS[token]
                removed = True
    cookie = "u30_session=; Path=/; Max-Age=0; SameSite=Lax; HttpOnly"
    if removed and not save_sessions():
        return {"ok": 0, "error": "当前会话已失效，但注销信息写入失败，服务重启后旧令牌可能重新生效"}, cookie
    return {"ok": 1}, cookie

def handle_password_change_request(client_ip, current_token, username, req_json):
    now = time.time()
    fail_rec = _prune_and_get_login_failure(client_ip, now)
    if fail_rec["until"] > now:
        wait_s = max(1, int(fail_rec["until"] - now))
        return 429, {"ok": 0, "error": f"密码错误次数过多，请等待 {wait_s} 秒后再试"}, None

    if not username or not re.fullmatch(r"[a-z_][a-z0-9_-]{0,31}", str(username)):
        return 400, {"ok": 0, "error": "当前登录账号无效"}, None

    old_password = str(req_json.get("old_password", ""))
    new_password = str(req_json.get("new_password", ""))
    confirm_password = str(req_json.get("confirm_password", new_password))

    if not old_password:
        return 400, {"ok": 0, "error": "请输入当前密码"}, None
    if len(new_password) < 6:
        return 400, {"ok": 0, "error": "新密码长度至少需要 6 位"}, None
    if len(new_password) > 128:
        return 400, {"ok": 0, "error": "新密码长度不能超过 128 位"}, None
    if any(c in new_password for c in ("\n", "\r", "\x00")):
        return 400, {"ok": 0, "error": "新密码不能包含换行或控制字符"}, None
    if new_password != confirm_password:
        return 400, {"ok": 0, "error": "两次输入的新密码不一致"}, None
    if new_password == old_password:
        return 400, {"ok": 0, "error": "新密码不能与当前密码相同"}, None

    if not verify_system_password(username, old_password):
        _record_login_failure(client_ip, now)
        return 403, {"ok": 0, "error": "当前密码不正确"}, None

    ok, msg = update_system_password(username, new_password)
    if not ok:
        return 500, {"ok": 0, "error": msg}, None

    new_token = secrets.token_hex(32)
    revoked_others = 0
    duration = 30 * 86400
    with STATE_LOCK:
        LOGIN_FAILURES.pop(client_ip, None)
        cur_sess = SESSIONS.get(current_token) if current_token else None
        if cur_sess:
            rem = int(cur_sess.get("expire", now + 86400) - now)
            duration = max(86400, min(30 * 86400, rem))
        stale_tokens = [k for k, v in SESSIONS.items() if v.get("user") == username]
        for k in stale_tokens:
            if k != current_token:
                revoked_others += 1
            SESSIONS.pop(k, None)
        SESSIONS[new_token] = {
            "user": username,
            "expire": time.time() + duration
        }
    save_sessions()
    cookie = f"u30_session={new_token}; Path=/; Max-Age={duration}; SameSite=Lax; HttpOnly"
    print(f"[Auth] 用户 {username} 已修改系统与面板密码 (吊销其他会话 {revoked_others} 个)")
    return 200, {
        "ok": 1,
        "username": username,
        "revoked_sessions": revoked_others,
        "msg": f"系统与面板密码已同步更新（已清理其他登录会话 {revoked_others} 个）"
    }, cookie

MAX_HTTP_WORKER_THREADS = 32
_TAILSCALE_CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
_LOCAL_IFACE_IPS_CACHE = {"time": 0.0, "ips": set()}


def _get_local_interface_ips():
    now = time.time()
    if (now - _LOCAL_IFACE_IPS_CACHE["time"]) < 15.0 and _LOCAL_IFACE_IPS_CACHE["ips"]:
        return _LOCAL_IFACE_IPS_CACHE["ips"]
    ips = {"127.0.0.1", "::1", "192.168.78.1"}
    try:
        _, gw_ip = get_lan_subnet()
        if gw_ip:
            ips.add(gw_ip)
    except Exception:
        pass
    if sys.platform.startswith("linux"):
        try:
            proc = subprocess.run(["ip", "-o", "addr", "show"], capture_output=True, text=True, timeout=1.2)
            if proc.returncode == 0:
                for m in re.finditer(r"\binet6?\s+([^\s/]+)", proc.stdout):
                    ips.add(m.group(1).split("%", 1)[0].lower())
        except Exception:
            pass
    _LOCAL_IFACE_IPS_CACHE["time"] = now
    _LOCAL_IFACE_IPS_CACHE["ips"] = ips
    return ips


def _parse_host_port_header(raw_host):
    """解析 Host 或 URL netloc 为 (normalized_host, port_or_None)，非法格式返回 (None, None)"""
    s = str(raw_host or "").strip()
    if not s or any(ch in s for ch in ("/", "\\", "@", " ", "\t", "\r", "\n")):
        return None, None
    if s.startswith("["):
        m = re.fullmatch(r"\[([^\]]+)\](?::(\d{1,5}))?", s)
        if not m:
            return None, None
        h_raw, p_raw = m.group(1), m.group(2)
        h_clean = h_raw.split("%", 1)[0]
        try:
            ip6 = ipaddress.IPv6Address(h_clean)
        except ValueError:
            return None, None
        port = int(p_raw) if p_raw is not None else None
        if port is not None and not (1 <= port <= 65535):
            return None, None
        return ip6.compressed.lower(), port
    if ":" in s:
        h_part, p_part = s.rsplit(":", 1)
        if ":" in h_part or not p_part.isdigit():
            return None, None
        port = int(p_part)
        if not (1 <= port <= 65535):
            return None, None
    else:
        h_part, port = s, None
    h_norm = h_part.lower().rstrip(".")
    if not h_norm:
        return None, None
    return h_norm, port


def _is_allowed_host(host_hdr):
    """防止 DNS Rebinding 攻击：仅允许 localhost、回环/内网/Tailscale CGNAT/链路本地/IPv6 字面量或本机网卡 IP"""
    h_norm, _port = _parse_host_port_header(host_hdr)
    if not h_norm:
        return False
    if h_norm == "localhost":
        return True
    extra_allowed = os.environ.get("U30_ALLOWED_HOSTS", "").strip()
    if extra_allowed:
        allowed_set = {x.strip().lower().rstrip(".") for x in extra_allowed.split(",") if x.strip()}
        if h_norm in allowed_set:
            return True
    if ":" in h_norm:
        try:
            ipaddress.IPv6Address(h_norm)
            return True
        except ValueError:
            return False
    try:
        ip4 = ipaddress.IPv4Address(h_norm)
    except ValueError:
        # 拒绝任意外部域名
        return False
    if ip4.is_loopback or ip4.is_private or ip4.is_link_local or (ip4 in _TAILSCALE_CGNAT_NET):
        return True
    return str(ip4) in _get_local_interface_ips()


def _check_post_csrf_headers(headers):
    """校验 POST 请求的 Origin / Referer 是否与当前 Host 同源（无 Origin 且无 Referer 的本地 CLI 请求保持放行）"""
    if headers is None:
        return True
    host_hdr = headers.get("Host", "")
    req_host, req_port = _parse_host_port_header(host_hdr)
    if not req_host:
        return False

    origin_hdr = headers.get("Origin")
    if origin_hdr is not None:
        origin_s = origin_hdr.strip()
        if not origin_s or origin_s.lower() == "null":
            return False
        parsed = urllib.parse.urlsplit(origin_s)
        if parsed.scheme.lower() not in ("http", "https") or not parsed.netloc:
            return False
        o_host, o_port = _parse_host_port_header(parsed.netloc)
        if not o_host:
            return False
        def_port = 443 if parsed.scheme.lower() == "https" else 80
        return (o_host == req_host) and ((o_port or def_port) == (req_port or def_port))

    referer_hdr = headers.get("Referer")
    if referer_hdr is not None:
        ref_s = referer_hdr.strip()
        if not ref_s:
            return False
        parsed = urllib.parse.urlsplit(ref_s)
        if parsed.scheme.lower() not in ("http", "https") or not parsed.netloc:
            return False
        r_host, r_port = _parse_host_port_header(parsed.netloc)
        if not r_host:
            return False
        def_port = 443 if parsed.scheme.lower() == "https" else 80
        return (r_host == req_host) and ((r_port or def_port) == (req_port or def_port))

    return True


class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._worker_sem = threading.BoundedSemaphore(MAX_HTTP_WORKER_THREADS)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._worker_sem.release()

    def process_request(self, request, client_address):
        if not self._worker_sem.acquire(timeout=10.0):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._worker_sem.release()
            raise

MAX_POST_BODY_BYTES = 2 * 1024 * 1024


CSP_POLICY = (
    "default-src 'self'; "
    "script-src 'self'; "
    "style-src 'self' 'unsafe-inline'; "
    "img-src 'self' data: blob:; "
    "media-src 'self'; "
    "connect-src 'self'; "
    "font-src 'self' data:; "
    "object-src 'none'; "
    "base-uri 'self'; "
    "form-action 'self'; "
    "frame-ancestors 'none'"
)
_WEB_MODULE_JS_RE = re.compile(r"/modules/[a-z0-9_]+\.js")
_WEB_PANEL_HTML_RE = re.compile(r"/panels/[a-z0-9_]+\.html")
VOWIFI_VOICEMAIL_DIR = os.environ.get("MU300_VOWIFI_VOICEMAIL_DIR", "/run/mu300/voicemail")
_SAFE_RECORDING_ID_RE = re.compile(r"^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb)$")
_RECORDING_MIME_TYPES = {
    ".wav": "audio/wav",
    ".amr": "audio/amr",
    ".awb": "audio/amr-wb",
}


def _build_lan_policies_payload():
    subnet_prefix, gw_ip = get_lan_subnet()
    pols = load_client_policies()
    return {
        "ok": 1,
        "policies": pols,
        "ui_meta": pols.get("ui_meta") or get_vpn_ui_meta(),
        "clients": get_connected_stations(force=False),
        "lan_subnet": subnet_prefix,
        "gateway": gw_ip,
    }


# -------------------------------------------------------------------------
# Declarative GET Route Handlers: (handler_self) -> None
# -------------------------------------------------------------------------
def _get_ping(h):
    h.send_json({"ok": 1, "service": "u30air-webui", "status": "online"})


def _get_auth_status(h):
    auth_ok, username = h.is_authenticated()
    h.send_json({"ok": 1, "authenticated": auth_ok, "username": username})


def _get_cockpit_status(h):
    proc = subprocess.run(["systemctl", "is-active", "cockpit.socket"], capture_output=True, text=True, timeout=5)
    h.send_json({"ok": 1, "running": proc.stdout.strip() == "active"})


def _get_bluetooth_status(h):
    h.send_json(get_bluetooth_status())


def _get_logs_status(h):
    h.send_json(get_storage_and_logs_status())


def _get_backup_download(h):
    res = run_mu300_api("backup.export")
    bfile = res.get("file", "") if isinstance(res, dict) else ""
    bname = res.get("name", "u30air-backup.tar.gz") if isinstance(res, dict) else "u30air-backup.tar.gz"
    if isinstance(bname, str) and bname.startswith("mu300-"):
        bname = "u30air-" + bname[len("mu300-"):]
    if bfile and os.path.exists(bfile):
        try:
            fsize = os.path.getsize(bfile)
            h.send_response(200)
            h._send_security_headers()
            h.send_header("Content-Type", "application/gzip")
            h.send_header("Content-Disposition", f'attachment; filename="{bname}"')
            h.send_header("Content-Length", str(fsize))
            h.end_headers()
            if getattr(h, "command", "GET") != "HEAD":
                with open(bfile, "rb") as f:
                    while True:
                        chunk = f.read(65536)
                        if not chunk:
                            break
                        h.wfile.write(chunk)
        finally:
            try:
                real_bf = os.path.normcase(os.path.realpath(bfile)).replace("\\", "/")
                real_tmp = os.path.normcase(os.path.realpath(tempfile.gettempdir())).replace("\\", "/").rstrip("/") + "/"
                if real_bf.startswith("/tmp/") or real_bf.startswith(real_tmp):
                    os.unlink(bfile)
            except OSError:
                pass
        return
    h.send_json({"ok": 0, "error": "backup_failed"}, code=500)


def _get_realtime_net(h):
    h.send_json(get_realtime_traffic())


def _get_overview(h):
    h.send_json(get_overview_data())


def _get_cellular_ip(h):
    h.send_json({"ok": 1, "data": get_cellular_ip_info()})


def _get_cellular_qos(h):
    h.send_json({"ok": 1, "data": get_cellular_qos()})


def _get_battery(h):
    h.send_json({"ok": 1, "data": get_battery_info()})


def _get_wifi_clients(h):
    force_refresh = ("force=1" in h.path) or ("force=true" in h.path)
    clients = get_connected_stations(force=force_refresh)
    bl = load_blocklist()
    subnet_prefix, gw_ip = get_lan_subnet()
    pols = load_client_policies()
    h.send_json({
        "ok": 1,
        "clients": clients,
        "blocklist": bl,
        "count": len(clients),
        "policies": pols,
        "ui_meta": pols.get("ui_meta") or get_vpn_ui_meta(),
        "lan_subnet": subnet_prefix,
        "gateway": gw_ip,
    })


def _get_lan_policies(h):
    h.send_json(_build_lan_policies_payload())


def _get_vpn_exit_ip(h):
    h.send_json(probe_dual_exit_ips())


def _get_vowifi_recording(h):
    raw_path = getattr(h, "path", "")
    query = raw_path.split("?", 1)[1] if "?" in raw_path else ""
    qs = urllib.parse.parse_qs(query, keep_blank_values=False)
    rec_id = str((qs.get("id") or [""])[0]).strip()
    if not _SAFE_RECORDING_ID_RE.fullmatch(rec_id):
        h.send_json({"ok": 0, "error": "invalid_recording_id"}, code=400)
        return
    base_dir = os.path.realpath(VOWIFI_VOICEMAIL_DIR)
    cand = os.path.realpath(os.path.join(base_dir, rec_id))
    if cand == base_dir or not cand.startswith(base_dir + os.sep):
        h.send_json({"ok": 0, "error": "invalid_recording_id"}, code=400)
        return
    if not os.path.isfile(cand):
        h.send_json({"ok": 0, "error": "recording_not_found"}, code=404)
        return
    ext = os.path.splitext(rec_id)[1].lower()
    ctype = _RECORDING_MIME_TYPES.get(ext, "application/octet-stream")
    fsize = os.path.getsize(cand)
    h.send_response(200)
    h._send_security_headers()
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Disposition", f'inline; filename="{rec_id}"')
    h.send_header("Cache-Control", "no-store")
    h.send_header("Accept-Ranges", "none")
    h.send_header("Content-Length", str(fsize))
    h.end_headers()
    if getattr(h, "command", "GET") != "HEAD":
        with open(cand, "rb") as f:
            while True:
                chunk = f.read(65536)
                if not chunk:
                    break
                h.wfile.write(chunk)


GET_ROUTES = {
    "/api/ping": (_get_ping, False),
    "/api/auth/status": (_get_auth_status, False),
    "/api/cockpit/status": (_get_cockpit_status, True),
    "/api/bluetooth/status": (_get_bluetooth_status, True),
    "/api/logs/status": (_get_logs_status, True),
    "/api/backup/download": (_get_backup_download, True),
    "/api/realtime_net": (_get_realtime_net, True),
    "/api/overview": (_get_overview, True),
    "/api/cellular/ip": (_get_cellular_ip, True),
    "/api/cellular_ip": (_get_cellular_ip, True),
    "/api/cellular_qos": (_get_cellular_qos, True),
    "/api/battery": (_get_battery, True),
    "/api/wifi/clients": (_get_wifi_clients, True),
    "/api/lan/policies": (_get_lan_policies, True),
    "/api/vpn/exit_ip": (_get_vpn_exit_ip, True),
    "/api/vowifi/recording": (_get_vowifi_recording, True),
}


# -------------------------------------------------------------------------
# Declarative RPC Table & POST Route Handlers
# -------------------------------------------------------------------------
def _rpc_vpn_sub_refresh(req_data):
    return refresh_vpn_subscription(
        req_data.get("id", "all"),
        only_if_changed=bool(req_data.get("only_if_changed", False)),
        force=bool(req_data.get("force", False)),
        source="manual",
    )


RPC_HANDLERS = {
    "vpn.nodes": lambda req: get_vpn_nodes(req.get("id", "mihomo")),
    "vpn.subs": lambda req: list_vpn_subscriptions(),
    "vpn.sub_add": lambda req: add_vpn_subscription(req),
    "vpn.sub_remove": lambda req: remove_vpn_subscription(req),
    "tailscale.status": lambda req: get_tailscale_status(),
    "vpn.node_select": lambda req: select_vpn_node(req.get("id", "mihomo"), req.get("group", ""), req.get("node", "")),
    "vpn.node_delay": lambda req: test_node_latency(req.get("id", "mihomo"), req.get("group", ""), req.get("node", "")),
    "vpn.sub_refresh": _rpc_vpn_sub_refresh,
    "vpn.refresh_sub": _rpc_vpn_sub_refresh,
    "vpn.subscription.refresh": _rpc_vpn_sub_refresh,
    "vpn.sub_auto_status": lambda req: {"ok": 1, "state": load_sub_auto_refresh_state()},
    "vpn.merge": lambda req: build_merged_vpn_config(apply_live=True),
    "vpn.group_exit_ips": lambda req: probe_vpn_group_exit_ips(),
    "vpn.exit_ip": lambda req: probe_dual_exit_ips(),
    "vpn.mihomo_check": lambda req: handle_mihomo_updater_api("vpn.mihomo_check", req),
    "vpn.mihomo_update": lambda req: handle_mihomo_updater_api("vpn.mihomo_update", req),
    "vpn.mihomo_update_status": lambda req: handle_mihomo_updater_api("vpn.mihomo_update_status", req),
    "system.drop_caches": lambda req: drop_memory_caches(),
    "lan.bind": lambda req: bind_client_policy(req),
    "lan.unbind": lambda req: unbind_client_policy(req),
    "lan.policies": lambda req: _build_lan_policies_payload(),
    "overview": lambda req: get_overview_data(req),
    "perf.get": lambda req: handle_perf_api("perf.get", req),
    "perf.set": lambda req: handle_perf_api("perf.set", req),
}


def _forward_mu300_api_call(method, req_data):
    api_req_data = dict(req_data) if isinstance(req_data, dict) else {}
    # 原生 hotspot_check 一次校验全部字段，失败时不得预写配置或降级丢弃 country。
    if method == "wifi.set" and isinstance(api_req_data.get("country"), str):
        api_req_data["country"] = api_req_data["country"].strip().upper()
    resp = run_mu300_api(method, api_req_data)

    if method == "vpn.engines" and isinstance(resp, dict) and isinstance(resp.get("engines"), list):
        enrich_vpn_engines_list(resp["engines"])
    if method == "wifi.set" and isinstance(resp, dict) and resp.get("ok"):
        trigger_nfc_wifi_sync_async()
    if method.startswith(("power.", "wifi.", "vpn.")):
        BATTERY_INFO_CACHE["time"] = 0
        OVERVIEW_API_CACHE["time"] = 0
    if method in ("data.get", "data") and isinstance(resp, dict):
        cell_ip = get_cellular_ip_info()
        resp["cellular_ip"] = cell_ip
        if not resp.get("address") and cell_ip.get("ipv4"):
            resp["address"] = cell_ip["ipv4"]
        resp["ipv4"] = cell_ip.get("ipv4", "")
        resp["public_ipv4"] = cell_ip.get("public_ipv4", "")
        resp["ipv6"] = cell_ip.get("ipv6", "")
    return resp


def _post_login(h, req_json, _user=None):
    client_ip = h.client_address[0] if getattr(h, "client_address", None) else "unknown"
    code, resp_obj, cookie = handle_login_request(client_ip, req_json)
    h.send_json(resp_obj, code=code, set_cookie=cookie)


def _post_logout(h, _req_json, _user=None):
    token = h.get_token_from_request()
    resp_obj, cookie = handle_logout_request(token)
    h.send_json(resp_obj, set_cookie=cookie)


def _post_password(h, req_json, username=None):
    client_ip = h.client_address[0] if getattr(h, "client_address", None) else "unknown"
    token = h.get_token_from_request()
    code, resp_obj, cookie = handle_password_change_request(client_ip, token, username, req_json)
    h.send_json(resp_obj, code=code, set_cookie=cookie)


def _post_cockpit_toggle(h, _req_json, _user=None):
    subprocess.run(["systemctl", "disable", "--now", "cockpit.socket"], capture_output=True, timeout=15)
    subprocess.run(["systemctl", "stop", "cockpit.service"], capture_output=True, timeout=15)
    proc = subprocess.run(["systemctl", "is-active", "cockpit.socket"], capture_output=True, text=True, timeout=5)
    stopped = proc.stdout.strip() != "active"
    h.send_json({
        "ok": 1 if stopped else 0,
        "running": not stopped,
        "msg": "旧面板保持停用，使用当前 8080 面板" if stopped else "旧面板未能停止",
    })


def _post_bluetooth_toggle(h, req_json, _user=None):
    h.send_json(toggle_bluetooth_service(req_json.get("enable", None)))


def _post_logs_clean(h, req_json, _user=None):
    res = run_log_cleanup(target=req_json.get("target", "all"), force_truncate=True)
    res["status"] = get_storage_and_logs_status()
    h.send_json(res)


def _post_logs_policy(h, req_json, _user=None):
    pol = load_log_policy()
    if "auto_clean" in req_json:
        pol["auto_clean"] = bool(req_json["auto_clean"])
    if "max_journal_mb" in req_json:
        pol["max_journal_mb"] = max(2, min(64, int(req_json["max_journal_mb"])))
    if "retention_days" in req_json:
        pol["retention_days"] = max(1, min(30, int(req_json["retention_days"])))
    if "max_logcat_kb" in req_json:
        pol["max_logcat_kb"] = max(128, min(4096, int(req_json["max_logcat_kb"])))
    if "mihomo_log_level" in req_json and req_json["mihomo_log_level"] in ("silent", "error", "warning", "info"):
        pol["mihomo_log_level"] = req_json["mihomo_log_level"]
    try:
        if not save_log_policy(pol):
            raise OSError("未写入日志策略")
    except Exception as exc:
        h.send_json({"ok": 0, "saved": False, "error": f"日志策略保存失败：{exc}"})
        return
    try:
        journal_ok = apply_journald_policy(pol["max_journal_mb"], pol["retention_days"])
        mihomo_ok = apply_mihomo_log_level(pol["mihomo_log_level"])
        failed = [name for name, ok in (("journald", journal_ok), ("Mihomo", mihomo_ok)) if not ok]
        if failed:
            raise RuntimeError("、".join(failed))
    except Exception as exc:
        h.send_json({"ok": 0, "saved": True, "error": f"策略已保存，应用失败：{exc}，请重试"})
        return
    run_log_cleanup(target="all", force_truncate=False)
    h.send_json({"ok": 1, "msg": "日志策略已保存，Mihomo 将在下次加载配置时使用新等级", "status": get_storage_and_logs_status()})


def _post_wifi_kick(h, req_json, _user=None):
    ok, msg = kick_station(req_json.get("mac", ""))
    h.send_json({"ok": 1 if ok else 0, "msg": msg})


def _post_wifi_block(h, req_json, _user=None):
    ok, msg = block_station(req_json.get("mac", ""), req_json.get("name", ""), req_json.get("ip", ""))
    h.send_json({"ok": 1 if ok else 0, "msg": msg})


def _post_wifi_unblock(h, req_json, _user=None):
    ok, msg = unblock_station(req_json.get("mac", ""))
    h.send_json({"ok": 1 if ok else 0, "msg": msg})


def _post_lan_bind(h, req_json, _user=None):
    h.send_json(bind_client_policy(req_json))


def _post_lan_unbind(h, req_json, _user=None):
    h.send_json(unbind_client_policy(req_json))


def _post_api_call(h, req_json, _user=None):
    method = req_json.get("method")
    req_data = req_json.get("req", {})
    if not isinstance(req_data, dict):
        req_data = {}
    if not method:
        h.send_json({"ok": 0, "error": "missing_method"}, code=400)
        return

    rpc_fn = RPC_HANDLERS.get(method)
    if rpc_fn is not None:
        h.send_json(rpc_fn(req_data))
        return

    for domain_dispatcher in (
        handle_power_api if method in ("power.get", "power.set", "power.control") else None,
        handle_sim_comm_api,
        handle_euicc_api,
        handle_vowifi_api,
        handle_nfc_api,
    ):
        if domain_dispatcher is not None:
            resp = domain_dispatcher(method, req_data)
            if resp is not None:
                h.send_json(resp)
                return

    h.send_json(_forward_mu300_api_call(method, req_data))


POST_ROUTES = {
    "/api/login": (_post_login, False),
    "/api/logout": (_post_logout, False),
    "/api/auth/password": (_post_password, True),
    "/api/cockpit/toggle": (_post_cockpit_toggle, True),
    "/api/bluetooth/toggle": (_post_bluetooth_toggle, True),
    "/api/logs/clean": (_post_logs_clean, True),
    "/api/logs/policy": (_post_logs_policy, True),
    "/api/wifi/kick": (_post_wifi_kick, True),
    "/api/wifi/block": (_post_wifi_block, True),
    "/api/wifi/unblock": (_post_wifi_unblock, True),
    "/api/lan/bind": (_post_lan_bind, True),
    "/api/lan/unbind": (_post_lan_unbind, True),
    "/api/call": (_post_api_call, True),
}


class WebUIHandler(BaseHTTPRequestHandler):
    timeout = 30

    def handle_one_request(self):
        try:
            super().handle_one_request()
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def send_response(self, code, message=None):
        self._sec_hdrs_emitted = False
        super().send_response(code, message)

    def _send_security_headers(self):
        if getattr(self, "_sec_hdrs_emitted", False):
            return
        self._sec_hdrs_emitted = True
        self.send_header("Content-Security-Policy", CSP_POLICY)
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "same-origin")

    def end_headers(self):
        self._send_security_headers()
        super().end_headers()
        self._sec_hdrs_emitted = False

    def get_token_from_request(self):
        auth_hdr = self.headers.get("Authorization", "")
        if auth_hdr.startswith("Bearer "):
            return auth_hdr[7:].strip()
        cookie_hdr = self.headers.get("Cookie")
        if cookie_hdr:
            try:
                cookie = SimpleCookie()
                cookie.load(cookie_hdr)
                if "u30_session" in cookie:
                    return cookie["u30_session"].value
            except Exception:
                pass
        return None

    def is_authenticated(self):
        token = self.get_token_from_request()
        if not token:
            return False, None
        _ensure_sessions_loaded()
        expired = False
        user = None
        with STATE_LOCK:
            session = SESSIONS.get(token)
            if not session:
                return False, None
            if session.get("expire", 0) < time.time():
                del SESSIONS[token]
                expired = True
            else:
                user = session.get("user")
        if expired:
            save_sessions()
            return False, None
        return True, user

    def send_json(self, data, code=200, set_cookie=None):
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        accept_enc = self.headers.get("Accept-Encoding", "") if hasattr(self, "headers") and self.headers else ""
        use_gzip = len(body) >= 1024 and ("gzip" in accept_enc)
        if use_gzip:
            body = gzip.compress(body, compresslevel=5)
        self.send_response(code)
        self._send_security_headers()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        if use_gzip:
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Vary", "Accept-Encoding")
        self.send_header("Content-Length", str(len(body)))
        if set_cookie:
            self.send_header("Set-Cookie", set_cookie)
        self.end_headers()
        if getattr(self, "command", "GET") != "HEAD":
            self.wfile.write(body)

    def _serve_static_file(self, file_path, cache_control=None, content_type=None, min_gzip_bytes=512):
        st = os.stat(file_path)
        mtime_ns = getattr(st, "st_mtime_ns", int(st.st_mtime * 1e9))
        fsize = st.st_size
        with STATE_LOCK:
            entry = STATIC_ASSET_CACHE.get(file_path)
        if not entry or entry.get("mtime_ns") != mtime_ns or entry.get("size") != fsize:
            if file_path.endswith(".js"):
                ctype = "application/javascript"
            elif file_path.endswith(".css"):
                ctype = "text/css"
            else:
                ctype, _ = mimetypes.guess_type(file_path)
            if not ctype:
                ctype = "text/html" if file_path.endswith(".html") else "application/octet-stream"
            with open(file_path, "rb") as f:
                raw_bytes = f.read()
            etag = '"' + hashlib.sha1(raw_bytes).hexdigest()[:16] + '"'
            compressible = any(file_path.endswith(ext) for ext in (".html", ".js", ".css", ".json", ".svg", ".txt"))
            gz_bytes = gzip.compress(raw_bytes, compresslevel=6) if (compressible and len(raw_bytes) >= min_gzip_bytes) else None
            entry = {
                "mtime_ns": mtime_ns,
                "size": fsize,
                "ctype": ctype,
                "etag": etag,
                "raw": raw_bytes,
                "gzip": gz_bytes,
            }
            with STATE_LOCK:
                if len(STATIC_ASSET_CACHE) > 24:
                    STATIC_ASSET_CACHE.clear()
                STATIC_ASSET_CACHE[file_path] = entry

        inm = self.headers.get("If-None-Match", "") if hasattr(self, "headers") and self.headers else ""
        raw_req_path = getattr(self, "path", "")
        query_str = raw_req_path.split("?", 1)[1] if "?" in raw_req_path else ""
        has_ver = "v=" in query_str
        is_static_asset = file_path.endswith((".css", ".js", ".woff2", ".png", ".ico", ".svg"))
        cache_ctl = cache_control or (
            ("public, max-age=31536000, immutable" if has_ver else "public, max-age=604800")
            if is_static_asset else "no-cache"
        )
        if inm and entry["etag"] in [x.strip() for x in inm.split(",")]:
            self.send_response(304)
            self._send_security_headers()
            self.send_header("ETag", entry["etag"])
            self.send_header("Cache-Control", cache_ctl)
            self.end_headers()
            return

        accept_enc = self.headers.get("Accept-Encoding", "") if hasattr(self, "headers") and self.headers else ""
        gz_payload = entry["gzip"]
        if gz_payload is None and "gzip" in accept_enc and len(entry["raw"]) >= min_gzip_bytes and file_path.endswith(".js"):
            gz_payload = gzip.compress(entry["raw"], compresslevel=6)
        use_gzip = gz_payload is not None and ("gzip" in accept_enc)
        payload = gz_payload if use_gzip else entry["raw"]
        eff_ctype = content_type or entry["ctype"]
        if "; charset=" in eff_ctype:
            ctype_hdr = eff_ctype
        elif eff_ctype.startswith(("text/", "application/javascript", "application/json")):
            ctype_hdr = f"{eff_ctype}; charset=utf-8"
        else:
            ctype_hdr = eff_ctype
        self.send_response(200)
        self._send_security_headers()
        self.send_header("Content-Type", ctype_hdr)
        if use_gzip:
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Vary", "Accept-Encoding")
        self.send_header("ETag", entry["etag"])
        self.send_header("Cache-Control", cache_ctl)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if getattr(self, "command", "GET") != "HEAD":
            self.wfile.write(payload)

    serve_static = _serve_static_file

    def _check_request_host(self):
        host_hdr = self.headers.get("Host", "") if hasattr(self, "headers") and self.headers else ""
        if not _is_allowed_host(host_hdr):
            self.send_json({"ok": 0, "error": "forbidden_host", "detail": "非法 Host 请求头已被拒绝"}, code=403)
            return False
        return True

    def do_OPTIONS(self):
        if not self._check_request_host():
            return
        self.send_response(204)
        self._send_security_headers()
        self.send_header("Allow", "GET, POST, HEAD, OPTIONS")
        self.end_headers()

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        if not self._check_request_host():
            return
        raw_path = getattr(self, "path", "/")
        path = raw_path.split("?", 1)[0]
        query = raw_path.split("?", 1)[1] if "?" in raw_path else ""

        route = GET_ROUTES.get(path)
        if route is not None:
            handler_fn, requires_auth = route
            if requires_auth:
                auth_ok, _ = self.is_authenticated()
                if not auth_ok:
                    self.send_json({"ok": 0, "error": "unauthorized", "detail": "需要登录"}, code=401)
                    return
            handler_fn(self)
            return

        if path == "/api" or path.startswith("/api/"):
            self.send_json({"ok": 0, "error": "not_found"}, code=404)
            return

        if path == "/modules" or path.startswith("/modules/"):
            if not _WEB_MODULE_JS_RE.fullmatch(path):
                self.send_error(404, "Module not found")
                return
            mod_file = os.path.join(WEB_DIR, "modules", os.path.basename(path))
            if not os.path.isfile(mod_file):
                self.send_error(404, "Module not found")
                return
            mod_cache = "public, max-age=31536000, immutable" if "v=" in query else "public, max-age=300"
            self._serve_static_file(
                mod_file,
                cache_control=mod_cache,
                content_type="application/javascript; charset=utf-8",
                min_gzip_bytes=64,
            )
            return

        if path == "/panels" or path.startswith("/panels/"):
            if not _WEB_PANEL_HTML_RE.fullmatch(path):
                self.send_error(404, "Panel not found")
                return
            panel_file = os.path.join(WEB_DIR, "panels", os.path.basename(path))
            if not os.path.isfile(panel_file):
                self.send_error(404, "Panel not found")
                return
            panel_cache = "public, max-age=31536000, immutable" if "v=" in query else "public, max-age=300"
            self._serve_static_file(
                panel_file,
                cache_control=panel_cache,
                content_type="text/html; charset=utf-8",
                min_gzip_bytes=64,
            )
            return

        web_root = os.path.realpath(WEB_DIR)
        if path == "/favicon.ico" and not os.path.isfile(os.path.join(web_root, "favicon.ico")):
            self.send_response(204)
            self._send_security_headers()
            self.send_header("Cache-Control", "public, max-age=86400")
            self.end_headers()
            return

        if path in ("/", "/index.html"):
            file_path = os.path.join(web_root, "index.html")
        else:
            rel_path = os.path.normpath(path.lstrip("/"))
            candidate = os.path.realpath(os.path.join(web_root, rel_path))
            if candidate == web_root or not candidate.startswith(web_root + os.sep):
                self.send_error(404, "File not found")
                return
            file_path = candidate

        if not os.path.exists(file_path) or os.path.isdir(file_path):
            if path.lower().endswith((".js", ".css", ".map", ".ico", ".png", ".svg", ".woff2", ".json")):
                self.send_error(404, "File not found")
                return
            file_path = os.path.join(web_root, "index.html")

        if os.path.exists(file_path) and os.path.isfile(file_path):
            self._serve_static_file(file_path)
        else:
            self.send_error(404, "File not found")

    def _read_json_body(self):
        raw_len = self.headers.get("Content-Length", "0") or "0"
        try:
            length = int(raw_len)
        except (TypeError, ValueError):
            self.close_connection = True
            self.send_json({"ok": 0, "error": "bad_request", "detail": "Content-Length 非法"}, code=400)
            return None
        if length < 0:
            self.close_connection = True
            self.send_json({"ok": 0, "error": "bad_request", "detail": "Content-Length 非法"}, code=400)
            return None
        if length > MAX_POST_BODY_BYTES:
            self.close_connection = True
            self.send_json({"ok": 0, "error": "payload_too_large", "detail": "请求体过大"}, code=413)
            return None
        if length == 0:
            return {}
        try:
            body = self.rfile.read(length).decode("utf-8")
            req_json = json.loads(body) if body.strip() else {}
        except (UnicodeDecodeError, ValueError):
            self.send_json({"ok": 0, "error": "bad_request", "detail": "请求体不是合法的 UTF-8 JSON"}, code=400)
            return None
        if not isinstance(req_json, dict):
            self.send_json({"ok": 0, "error": "bad_request", "detail": "请求体必须是 JSON 对象"}, code=400)
            return None
        return req_json

    def do_POST(self):
        if not self._check_request_host():
            self.close_connection = True
            return
        if not _check_post_csrf_headers(self.headers):
            self.close_connection = True
            self.send_json({"ok": 0, "error": "csrf_blocked", "detail": "跨站请求已被拦截"}, code=403)
            return
        path = self.path.split("?", 1)[0]
        req_json = self._read_json_body()
        if req_json is None:
            return
        try:
            self._dispatch_post(path, req_json)
        except (BrokenPipeError, ConnectionResetError):
            raise
        except Exception as exc:
            print(f"[WebUI] POST {path} 处理异常: {type(exc).__name__}: {exc}", file=sys.stderr)
            try:
                self.send_json({"ok": 0, "error": "internal_error", "detail": f"{type(exc).__name__}: {str(exc)[:200]}"}, code=500)
            except Exception:
                self.close_connection = True

    def _dispatch_post(self, path, req_json):
        routes = globals().get("POST_ROUTES")
        if routes is not None:
            route = routes.get(path)
            if route is not None:
                handler_fn, requires_auth = route
                username = None
                if requires_auth:
                    auth_ok, username = self.is_authenticated()
                    if not auth_ok:
                        self.send_json({"ok": 0, "error": "unauthorized", "detail": "需要登录"}, code=401)
                        return
                handler_fn(self, req_json, username)
                return
            self.send_json({"ok": 0, "error": "not_found"}, code=404)
            return

        if path == "/api/cockpit/toggle":
            auth_ok, _ = self.is_authenticated()
            if not auth_ok:
                self.send_json({"ok": 0, "error": "unauthorized"}, code=401)
                return
            subprocess.run(["systemctl", "disable", "--now", "cockpit.socket"], capture_output=True, timeout=15)
            subprocess.run(["systemctl", "stop", "cockpit.service"], capture_output=True, timeout=15)
            proc = subprocess.run(["systemctl", "is-active", "cockpit.socket"], capture_output=True, text=True, timeout=5)
            stopped = proc.stdout.strip() != "active"
            self.send_json({"ok": 1 if stopped else 0, "running": not stopped})
            return
        self.send_error(404, "Unknown API")

    def log_message(self, format, *args):
        pass


def init_server_runtime():
    """仅在服务进程真正启动时初始化会话与 iptables 黑名单，避免单元测试 import server.py 产生副作用"""
    load_sessions()
    init_blocklist_iptables()


def main():
    print("[*] 启动 U30 Air 极轻量 Web 控制台服务 (带身份鉴权与日志守护)...")
    print(f"[*] 静态文件根目录: {WEB_DIR}")
    print(f"[*] 监听端口: {PORT}")
    init_server_runtime()
    _ensure_i2c_dev_ready()
    apply_perf_tuning()
    update_public_ip_async()
    start_log_guardian()
    start_comm_and_quota_watcher()
    server = ThreadedHTTPServer(("0.0.0.0", PORT), WebUIHandler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[*] 正在关闭服务...")
        server.server_close()


run_server = main
