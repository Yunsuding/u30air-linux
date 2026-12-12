#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Optional lightweight Telegram Bot command handler (getUpdates long polling)
and Telegram HTML notification formatter.
Zero threads and zero network I/O when `tg_bot_enabled` is False.
Strictly restricts control to allowlisted `tg_chat_id` chats and enforces
2-step inline-keyboard confirmation for outbound SMS and eSIM profile switching.
"""

import hashlib
import html
import json
import os
import re
import secrets
import ssl
import tempfile
import threading
import time
import urllib.request

_TG_MAX_LEN = 3900
DEFAULT_OFFSET_FILE = os.environ.get("MU300_TG_OFFSET_FILE", "/run/mu300-vowifi/tg-offset.json")
_SENSITIVE_GROUP_CMDS = ("/send", "/esim", "/wfc", "/vowifi")

BOT_COMMANDS = [
    {"command": "status", "description": "查看 VoWiFi 注册与双卡状态"},
    {"command": "sms", "description": "查看最近融合短信（默认 5 条）"},
    {"command": "send", "description": "发送 VoWiFi 短信（二次确认）"},
    {"command": "wfc", "description": "查看或启停 VoWiFi 隧道"},
    {"command": "esim", "description": "查看卡 2 eSIM 列表并切号"},
    {"command": "keepalive", "description": "查看各卡保号到期倒计时"},
    {"command": "help", "description": "显示指令帮助"},
]

_KNOWN_PUSH_LABELS = (
    "发件人",
    "来电号码",
    "接收卡",
    "接收号码",
    "通道",
    "处理状态",
    "状态",
    "时间",
    "测试时间",
    "当前主用卡槽",
    "运营商",
    "到期日",
    "剩余",
)
_KNOWN_ICON_PREFIXES = ("📩", "🔑", "📞", "📅", "🧪", "📊", "🔔", "📬", "✅", "⚠️", "❌")
_ICCID_LOOKALIKE_RE = re.compile(r"(?:[0-9]{4,}[•*]+[0-9A-Za-z]{2,}|89[0-9]{14,20})")
_PHONE_LOOKALIKE_RE = re.compile(r"\+?[0-9]{3,20}")


def _h(val) -> str:
    return html.escape(str(val if val is not None else ""), quote=False)


def _atomic_write_json(path: str, obj, mode: int = 0o600):
    abs_path = os.path.abspath(path)
    parent = os.path.dirname(abs_path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(abs_path)}.", suffix=".tmp", dir=parent or None)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            json.dump(obj, f, ensure_ascii=False, indent=2)
            f.write("\n")
            f.flush()
        try:
            os.chmod(tmp, mode)
        except OSError:
            pass
        os.replace(tmp, abs_path)
    except Exception:
        try:
            if os.path.exists(tmp):
                os.unlink(tmp)
        except OSError:
            pass
        raise


def _strip_html(val) -> str:
    txt = str(val or "")
    txt = re.sub(r"</blockquote\s*>", "\n", txt, flags=re.I)
    txt = re.sub(r"<br\s*/?>", "\n", txt, flags=re.I)
    txt = re.sub(r"<[^>]+>", "", txt)
    txt = html.unescape(txt)
    txt = re.sub(r"\n{3,}", "\n\n", txt)
    return txt.strip()


def _clean_body(val, max_len: int = 280) -> str:
    raw = str(val or "").replace("\r\n", "\n").replace("\r", "\n")
    lines = [ln.rstrip() for ln in raw.split("\n")]
    cleaned = re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()
    if max_len > 1 and len(cleaned) > max_len:
        return cleaned[: max_len - 1].rstrip() + "…"
    return cleaned


def _short_time(val) -> str:
    s = str(val or "").strip()
    m = re.match(r"^(\d{4})-(\d{2}-\d{2})[ T](\d{2}:\d{2})(?::\d{2})?", s)
    if m:
        return f"{m.group(2)} {m.group(3)}"
    return s


def _fmt_channel(val) -> str:
    raw = str(val or "").strip()
    low = raw.lower()
    if low == "vowifi" or not raw:
        return "VoWiFi"
    if low == "cellular":
        return "蜂窝"
    return _h(raw)


def _fmt_peer(val) -> str:
    s = str(val or "").strip()
    if s and _PHONE_LOOKALIKE_RE.fullmatch(s):
        return f"<code>{_h(s)}</code>"
    return f"<b>{_h(s or '未知')}</b>"


def _iccid_tail(iccid_masked: str = "", iccid: str = "") -> str:
    raw = str(iccid or iccid_masked or "").strip()
    alnum = re.sub(r"[^0-9A-Za-z]", "", raw)
    if len(alnum) >= 4:
        return f"…{alnum[-4:]}"
    return raw or "--"


def _card_display(label: str = "", phone: str = "", fallback: str = "SIM") -> str:
    lbl = str(label or "").strip()
    ph = str(phone or "").strip()
    if lbl and ph:
        return lbl if ph in lbl else f"{lbl} ({ph})"
    return ph or lbl or fallback


def _fmt_meta_value(key: str, val: str) -> str:
    s = str(val or "").strip()
    if not s:
        return "--"
    if key == "通道":
        return _fmt_channel(s)
    if _PHONE_LOOKALIKE_RE.fullmatch(s):
        return f"<code>{_h(s)}</code>"
    if key in ("发件人", "来电号码", "接收卡", "接收号码"):
        # Wrap inline phone numbers / masked ICCIDs cleanly inside <code>
        out = []
        pos = 0
        pat = re.compile(r"(\+[0-9]{4,18}|[0-9]{4,}[•*]+[0-9A-Za-z]{2,}|\b[0-9]{5,18}\b)")
        for m in pat.finditer(s):
            if m.start() > pos:
                out.append(_h(s[pos:m.start()]))
            out.append(f"<code>{_h(m.group(1))}</code>")
            pos = m.end()
        if pos < len(s):
            out.append(_h(s[pos:]))
        return "".join(out)
    return _h(s)


def _msg_payload(chat_id: str, text: str, reply_markup: dict = None, message_id=None) -> tuple:
    payload = {
        "chat_id": chat_id,
        "text": text,
        "parse_mode": "HTML",
        "disable_web_page_preview": True,
    }
    if reply_markup:
        payload["reply_markup"] = reply_markup
    if message_id:
        payload["message_id"] = int(message_id)
        return ("editMessageText", payload)
    return ("sendMessage", payload)


def format_push_message_html(title: str, body: str, category: str = "sms", otp_code: str = "", meta: dict = None) -> str:
    """Format an outbound notification alert as a clean Telegram HTML card (<= 3900 chars)."""
    cat = str(category or "sms").strip().lower()
    otp = str(otp_code or "").strip()
    title_s = str(title or "U30 Air 通知").strip()
    meta = meta if isinstance(meta, dict) else {}

    cat_icon = {
        "sms": "🔑" if otp else "📩",
        "call": "📞",
        "keepalive": "📅",
        "test": "🧪",
        "quota": "📊",
    }.get(cat, "🔔")
    if title_s.startswith(_KNOWN_ICON_PREFIXES):
        header = f"<b>{_h(title_s)}</b>"
    else:
        header = f"<b>{cat_icon} {_h(title_s)}</b>"

    lines_in = str(body or "").replace("\r\n", "\n").replace("\r", "\n").split("\n")
    meta_rows = []
    body_lines = []
    in_body = False
    has_card_row = False

    for idx, raw_ln in enumerate(lines_in):
        stripped = raw_ln.strip()
        if in_body:
            body_lines.append(raw_ln)
            continue
        if not stripped:
            continue
        cand = re.sub(r"^(?:[•·\-]\s*)+", "", stripped)
        if re.match(r"^内容\s*[:：]\s*", cand):
            rest = re.sub(r"^内容\s*[:：]\s*", "", cand)
            if rest:
                body_lines.append(rest)
            body_lines.extend(lines_in[idx + 1 :])
            in_body = True
            break

        matched_key = None
        matched_val = ""
        m = re.match(r"^([^:：\n]{1,16})\s*[:：]\s*(.+)$", cand)
        if m:
            k_cand = m.group(1).strip()
            if k_cand in _KNOWN_PUSH_LABELS:
                matched_key = k_cand
                matched_val = m.group(2).strip()
        if matched_key:
            if matched_key in ("接收卡", "接收号码"):
                has_card_row = True
            meta_rows.append((matched_key, matched_val))
        else:
            body_lines.extend(lines_in[idx:])
            in_body = True
            break

    # Inject receiver card label + real phone number when caller did not already include one
    card_label = str(meta.get("card_label") or "").strip()
    card_phone = str(meta.get("card_phone") or "").strip()
    if not has_card_row and (card_label or card_phone):
        parts = []
        if card_label and card_label != card_phone:
            parts.append(_h(card_label))
        if card_phone:
            parts.append(f"<code>{_h(card_phone)}</code>")
        meta_rows.insert(0, ("__RAW__接收卡", " ".join(parts)))

    blocks = [header]
    if otp:
        blocks.append(f"🔑 验证码：<code>{_h(otp)}</code>")

    meta_lines = []
    for k, v in meta_rows:
        if k.startswith("__RAW__"):
            lbl = k[7:]
            meta_lines.append(f"• {_h(lbl)}：{v}")
        else:
            meta_lines.append(f"• {_h(k)}：{_fmt_meta_value(k, v)}")
    if meta_lines:
        blocks.append("\n".join(meta_lines))

    prefix = "\n\n".join(blocks)
    raw_body = "\n".join(body_lines)
    if raw_body.strip():
        budget = max(80, _TG_MAX_LEN - len(prefix) - 32)
        cleaned_body = _clean_body(raw_body, max_len=budget)
        if cleaned_body:
            msg = f"{prefix}\n\n<blockquote>{_h(cleaned_body)}</blockquote>"
            if len(msg) <= _TG_MAX_LEN:
                return msg
            # Shrink body further if HTML entity escaping pushed length over _TG_MAX_LEN
            shrink = max(40, budget - (len(msg) - _TG_MAX_LEN) - 8)
            cleaned_body = _clean_body(raw_body, max_len=shrink)
            return f"{prefix}\n\n<blockquote>{_h(cleaned_body)}</blockquote>"[:_TG_MAX_LEN]
    return prefix[:_TG_MAX_LEN]


class TelegramBotWorker:
    """Lazy-started Telegram Bot worker wired via WebUI callbacks."""

    def __init__(
        self,
        get_config_cb,
        get_status_cb,
        list_sms_cb,
        send_sms_cb,
        control_vowifi_cb,
        list_esim_cb,
        enable_esim_cb,
        list_keepalive_cb,
        api_call_cb=None,
        confirm_ttl: float = 120.0,
        poll_timeout: int = 25,
        offset_file: str = None,
    ):
        self.get_config_cb = get_config_cb
        self.get_status_cb = get_status_cb
        self.list_sms_cb = list_sms_cb
        self.send_sms_cb = send_sms_cb
        self.control_vowifi_cb = control_vowifi_cb
        self.list_esim_cb = list_esim_cb
        self.enable_esim_cb = enable_esim_cb
        self.list_keepalive_cb = list_keepalive_cb
        self.api_call_cb = api_call_cb
        self.confirm_ttl = float(confirm_ttl or 120.0)
        self.poll_timeout = max(5, int(poll_timeout or 25))
        self.offset_file = DEFAULT_OFFSET_FILE if offset_file is None else str(offset_file)

        self._lock = threading.Lock()
        self._stop_evt = threading.Event()
        self._thread = None
        self._pending = {}  # tok -> {"kind": str, "expires_at": float, ...}
        self._offset = 0
        self._offset_token_fp = ""
        self._activation_fp = ""
        self._activation_time = 0
        self._offset_initialized = False
        self._wanted = False
        self._started_ts = time.time()
        self._last_poll_at = ""
        self._last_error = ""
        self._handled_count = 0
        self._commands_synced_token = ""

    @staticmethod
    def _allowed_chats(cfg: dict) -> set:
        raw = str((cfg or {}).get("tg_chat_id") or "")
        return {x.strip() for x in re.split(r"[\s,]+", raw) if x.strip()}

    @staticmethod
    def _allowed_users(cfg: dict) -> set:
        raw = (cfg or {}).get("allowed_user_ids")
        if raw in (None, ""):
            raw = (cfg or {}).get("tg_allowed_user_ids")
        if isinstance(raw, (list, tuple, set)):
            return {str(x).strip() for x in raw if str(x or "").strip()}
        return {x.strip() for x in re.split(r"[\s,]+", str(raw or "")) if x.strip()}

    @staticmethod
    def _is_group_chat(chat_obj: dict, chat_id: str) -> bool:
        ctype = str((chat_obj or {}).get("type") or "").strip().lower()
        if ctype:
            return ctype != "private"
        return str(chat_id or "").strip().startswith("-")

    def _is_sender_authorized(self, cfg: dict, chat_obj: dict, chat_id: str, sender_id: str, is_sensitive: bool) -> bool:
        allowed_users = self._allowed_users(cfg)
        if allowed_users:
            return bool(sender_id and sender_id in allowed_users)
        if self._is_group_chat(chat_obj, chat_id):
            allow_group = bool((cfg or {}).get("allow_group_commands") or (cfg or {}).get("tg_allow_group_commands"))
            if not allow_group and is_sensitive:
                return False
        return True

    @staticmethod
    def _token_fingerprint(token: str) -> str:
        return hashlib.sha256(str(token or "").encode("utf-8")).hexdigest()[:12]

    def _resolve_offset_path(self, cfg: dict = None) -> str:
        override = str((cfg or {}).get("tg_offset_file") or "").strip()
        return override if override else self.offset_file

    def _load_saved_offset(self, token: str = "", cfg: dict = None):
        path = self._resolve_offset_path(cfg)
        if not path or not os.path.exists(path):
            return None
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                data = json.load(f)
            if not isinstance(data, dict) or "offset" not in data:
                return None
            saved_fp = str(data.get("token_fp") or "")
            if token and saved_fp != self._token_fingerprint(token):
                value = (data.get("offsets") or {}).get(self._token_fingerprint(token))
                return max(0, int(value)) if value is not None else None
            val = int(data.get("offset") or 0)
            return val if val >= 0 else None
        except Exception:
            return None

    def _save_offset(self, offset: int, token: str = "", cfg: dict = None):
        path = self._resolve_offset_path(cfg)
        if not path:
            return
        try:
            offsets = {}
            try:
                with open(path, "r", encoding="utf-8") as f:
                    old = json.load(f)
                offsets = dict(old.get("offsets") or {})
                if old.get("token_fp"):
                    offsets[old["token_fp"]] = int(old.get("offset") or 0)
            except (OSError, ValueError, TypeError, AttributeError):
                pass
            fp = self._token_fingerprint(token)
            offsets.pop(fp, None)
            offsets[fp] = int(offset)
            _atomic_write_json(
                path,
                {
                    "offsets": dict(list(offsets.items())[-16:]),
                    "offset": int(offset),
                    "token_fp": self._token_fingerprint(token) if token else "",
                    "updated_at": int(time.time()),
                },
                mode=0o600,
            )
        except OSError:
            pass

    def _init_offset_if_needed(self, token: str, api_base: str, cfg: dict = None):
        fp = self._token_fingerprint(token)
        if self._offset_initialized and self._offset_token_fp == fp:
            return
        hot_switch = bool(self._offset_token_fp and fp != self._offset_token_fp)
        if fp != self._offset_token_fp:
            self._offset = 0
            self._offset_initialized = False
            self._offset_token_fp = fp
            self._pending.clear()
        saved = self._load_saved_offset(token, cfg)
        if saved is not None:
            self._offset = saved
            self._offset_initialized = True
            return
        if hot_switch:
            # 换机器人时长轮询可能仍在旧连接上，不得丢弃切换后已排队的新消息。
            self._offset_initialized = True
            return
        # Cold start without saved offset: drain tail via offset=-1 so stale queued commands aren't replayed
        res = self._api_call(
            token,
            "getUpdates",
            {"offset": -1, "timeout": 0, "allowed_updates": ["message", "callback_query"]},
            timeout=10.0,
            api_base=api_base,
        )
        for upd in (res.get("result") or []):
            uid = int(upd.get("update_id") or 0)
            if uid >= self._offset:
                self._offset = uid + 1
        self._save_offset(self._offset, token, cfg)
        self._offset_initialized = True

    def _should_run(self, cfg: dict) -> bool:
        return bool(
            cfg
            and cfg.get("tg_bot_enabled")
            and str(cfg.get("tg_bot_token") or "").strip()
            and self._allowed_chats(cfg)
        )

    def sync_state(self):
        cfg = self.get_config_cb() or {}
        want = self._should_run(cfg)
        with self._lock:
            self._wanted = want
            fp = self._token_fingerprint(str(cfg.get("tg_bot_token") or "").strip())
            if fp != self._activation_fp:
                self._activation_time = int(time.time()) if self._activation_fp else 0
                self._activation_fp = fp
            if not want:
                self._stop_evt.set()
            elif not self._thread or not self._thread.is_alive():
                self._start_locked()

    def _start_locked(self):
        self._stop_evt.clear()
        self._started_ts = time.time()
        self._offset_initialized = False
        self._thread = threading.Thread(target=self._run, name="u30air-tg-bot", daemon=True)
        self._thread.start()

    def _run(self):
        try:
            self._poll_loop()
        finally:
            with self._lock:
                self._thread = None
                if self._wanted and self._should_run(self.get_config_cb() or {}):
                    self._start_locked()

    def stop(self):
        with self._lock:
            self._wanted = False
            self._stop_evt.set()
            thr = self._thread
        if thr and thr.is_alive() and thr is not threading.current_thread():
            thr.join(timeout=2.0)

    def get_state(self) -> dict:
        cfg = self.get_config_cb() or {}
        running = bool(self._thread and self._thread.is_alive() and not self._stop_evt.is_set())
        return {
            "enabled": bool(cfg.get("tg_bot_enabled", False)),
            "configured": self._should_run(cfg),
            "running": running,
            "last_poll_at": self._last_poll_at,
            "last_error": self._last_error,
            "handled_count": self._handled_count,
        }

    @staticmethod
    def _resolve_api_base(cfg_or_base) -> str:
        raw = cfg_or_base.get("tg_api_base") if isinstance(cfg_or_base, dict) else cfg_or_base
        s = str(raw or "").strip().rstrip("/")
        if s and s.startswith(("http://", "https://")) and not re.search(r"\s", s):
            return s
        return "https://api.telegram.org"

    def _api_call(self, token: str, method: str, payload: dict, timeout: float = 35.0, api_base: str = "") -> dict:
        if self.api_call_cb is not None:
            return self.api_call_cb(token, method, payload)
        base = self._resolve_api_base(api_base)
        url = f"{base}/bot{token}/{method}"
        data = json.dumps(payload or {}, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=data,
            headers={"Content-Type": "application/json; charset=utf-8", "User-Agent": "U30Air-WebUI/1.0"},
            method="POST",
        )
        ctx = ssl.create_default_context()
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            raw = resp.read(65536).decode("utf-8", errors="ignore")
        parsed = json.loads(raw or "{}")
        if not parsed.get("ok"):
            raise RuntimeError(str(parsed.get("description") or f"Telegram {method} failed"))
        return parsed

    def _prune_pending(self, now: float = None):
        ts = float(time.time() if now is None else now)
        stale = [k for k, v in self._pending.items() if ts > float(v.get("expires_at") or 0)]
        for k in stale:
            del self._pending[k]

    def _register_pending(self, payload: dict, now: float = None) -> str:
        ts = float(time.time() if now is None else now)
        self._prune_pending(ts)
        tok = secrets.token_hex(6)
        item = dict(payload)
        item["expires_at"] = ts + self.confirm_ttl
        self._pending[tok] = item
        return tok

    @staticmethod
    def _quick_nav_kb() -> dict:
        return {
            "inline_keyboard": [
                [
                    {"text": "📶 状态", "callback_data": "cb:cmd:status"},
                    {"text": "📬 短信", "callback_data": "cb:cmd:sms:5"},
                ],
                [
                    {"text": "💳 eSIM", "callback_data": "cb:cmd:esim"},
                    {"text": "📅 保号", "callback_data": "cb:cmd:keepalive"},
                ],
            ]
        }

    def _render_help(self) -> tuple:
        txt = (
            "<b>🤖 U30 Air 控制台 Bot</b>\n\n"
            "• <code>/status</code> — 查看 VoWiFi 注册与双卡状态\n"
            "• <code>/sms [数量]</code> — 查看最近融合短信（默认 5 条）\n"
            "• <code>/send &lt;号码&gt; &lt;内容&gt;</code> — 发送 VoWiFi 短信（需二次确认）\n"
            "• <code>/wfc [status|on|off|restart]</code> — 查看或启停 VoWiFi（同 <code>/vowifi</code>）\n"
            "• <code>/esim</code> — 查看卡 2 eSIM 列表并切号（需二次确认）\n"
            "• <code>/keepalive</code> — 查看各卡保号到期倒计时"
        )
        return (txt, self._quick_nav_kb())

    def _render_status(self) -> tuple:
        st_wrap = self.get_status_cb() or {}
        st = st_wrap.get("status") if isinstance(st_wrap.get("status"), dict) else st_wrap
        state_val = str(st.get("state") or "").strip().lower()
        icon = "🟢" if state_val == "registered" else ("⚪" if state_val in ("", "stopped", "idle") else "🟡")
        label = st.get("state_label") or st.get("state") or "unknown"
        epdg_ip = str(st.get("epdg_ip") or "").strip()
        epdg_port = st.get("epdg_port")
        epdg_str = f"{epdg_ip}:{epdg_port}" if (epdg_ip and epdg_port) else (epdg_ip or "--")
        msisdn_s = str(st.get("msisdn") or "").strip()
        pcscf_s = str(st.get("pcscf_ip") or "").strip()
        inner_s = str(st.get("inner_ip4") or st.get("inner_ip6") or "").strip()
        txt = (
            f"<b>{icon} VoWiFi · {_h(label)}</b>\n\n"
            f"• 运营商：{_h(st.get('carrier') or '--')}\n"
            f"• 本机号码：<code>{_h(msisdn_s or '--')}</code>\n"
            f"• 路由模式：{_h(st.get('route_mode') or '--')}\n"
            f"• ePDG：<code>{_h(epdg_str)}</code>\n"
            f"• P-CSCF：<code>{_h(pcscf_s or '--')}</code>\n"
            f"• 隧道内网：<code>{_h(inner_s or '--')}</code>"
        )
        kb = {
            "inline_keyboard": [
                [
                    {"text": "🔄 刷新", "callback_data": "cb:cmd:status"},
                    {"text": "📬 短信", "callback_data": "cb:cmd:sms:5"},
                ],
                [
                    {"text": "💳 eSIM", "callback_data": "cb:cmd:esim"},
                    {"text": "📅 保号", "callback_data": "cb:cmd:keepalive"},
                ],
            ]
        }
        return (txt, kb)

    def _render_sms(self, cnt: int = 5) -> tuple:
        cnt = max(1, min(15, int(cnt or 5)))
        res = self.list_sms_cb(cnt) or {}
        items = (res.get("items") or res.get("messages") or [])[:cnt]
        kb = {
            "inline_keyboard": [
                [
                    {"text": (f"· {n} ·" if n == cnt else f"{n} 条"), "callback_data": f"cb:cmd:sms:{n}"}
                    for n in (3, 5, 10)
                ] + [{"text": "🔄 刷新", "callback_data": f"cb:cmd:sms:{cnt}"}],
                [
                    {"text": "📶 状态", "callback_data": "cb:cmd:status"},
                    {"text": "💳 eSIM", "callback_data": "cb:cmd:esim"},
                ],
            ]
        }
        if not items:
            return ("<b>📬 最近短信</b>\n\n暂无短信或来电记录。", kb)

        header = f"<b>📬 最近 {len(items)} 条消息</b>"
        blocks = []
        cur_len = len(header)
        for idx, it in enumerate(items, 1):
            kind = str(it.get("kind") or "sms").lower()
            direction = str(it.get("direction") or "inbound").lower()
            otp = str(it.get("otp_code") or "").strip()
            unread = bool(it.get("unread"))
            if kind == "call":
                icon = "📞"
            elif direction == "outbound":
                icon = "📤"
            elif otp:
                icon = "🔑"
            else:
                icon = "📩"

            badge_s = ""
            if otp:
                badge_s = f"  <code>{_h(otp)}</code>"
            elif kind == "call":
                badge_s = "  <i>拒接</i>"
            elif direction == "outbound":
                badge_s = "  <i>发出</i>"
            unread_s = " · 🆕" if unread else ""

            card_disp = _card_display(it.get("card_label") or "", it.get("card_phone") or "", fallback="SIM")
            ch_disp = _fmt_channel(it.get("channel") or "vowifi")
            tm_disp = _short_time(it.get("time") or "")
            sub_line = f"<i>{_h(card_disp)} · {ch_disp} · {_h(tm_disp)}</i>"

            body_clean = _clean_body(it.get("text") or "", max_len=280)
            entry_lines = [
                f"<b>{idx}.</b> {icon} {_fmt_peer(it.get('peer') or '')}{badge_s}{unread_s}",
                sub_line,
            ]
            if body_clean:
                entry_lines.append(f"<blockquote>{_h(body_clean)}</blockquote>")
            entry_txt = "\n".join(entry_lines)

            add_len = 2 + len(entry_txt)
            if idx > 1 and cur_len + add_len > 3750:
                omitted = len(items) - idx + 1
                blocks.append(f"<i>… 其余 {omitted} 条已省略，可缩小条数或在 WebUI 查看</i>")
                break
            blocks.append(entry_txt)
            cur_len += add_len

        return (header + "\n\n" + "\n\n".join(blocks), kb)

    def _render_esim(self, now: float, chat_id: str = "", sender_id: str = "") -> tuple:
        ov = self.list_esim_cb() or {}
        profiles = ov.get("profiles") or []
        if not profiles:
            err = str(ov.get("error") or "卡 2 未检测到已写入的 eSIM 配置")
            return (f"<b>💳 SIM 2 eSIM</b>\n\n{_h(err)}", self._quick_nav_kb())

        lines = ["<b>💳 SIM 2 eSIM 号码列表</b>"]
        kb = []
        for p in profiles[:10]:
            title = str(p.get("nickname") or p.get("provider") or p.get("profile_name") or p.get("iccid_masked") or "eSIM")
            flag = "🟢" if p.get("enabled") else "⚪"
            phone = str(p.get("phone") or "").strip()
            tail = _iccid_tail(p.get("iccid_masked", ""), p.get("iccid", ""))
            if phone:
                sub = f"📞 <code>{_h(phone)}</code> · <i>ICCID {_h(tail)}</i>"
            else:
                sub = f"<i>未获取号码 · ICCID </i><code>{_h(tail)}</code>"
            lines.append(f"{flag} <b>{_h(title)}</b>\n    {sub}")
            if not p.get("enabled") and p.get("iccid"):
                tok = self._register_pending({
                    "kind": "esim_pick",
                    "iccid": p.get("iccid", ""),
                    "isdp_aid": p.get("isdp_aid", ""),
                    "title": title,
                    "phone": phone,
                    "iccid_masked": p.get("iccid_masked", ""),
                    "chat_id": chat_id,
                    "requester_id": sender_id,
                }, now=now)
                btn_lbl = f"切换启用 {title}" + (f" ({phone})" if phone else "")
                kb.append([{"text": btn_lbl[:64], "callback_data": f"cb:esim:{tok}"}])

        # Append refresh/status AFTER profile switch buttons so [0][0] stays the first switchable eSIM
        kb.append([
            {"text": "🔄 刷新", "callback_data": "cb:cmd:esim"},
            {"text": "📶 状态", "callback_data": "cb:cmd:status"},
        ])
        return ("\n\n".join(lines), {"inline_keyboard": kb})

    def _render_keepalive(self) -> tuple:
        items = self.list_keepalive_cb() or []
        kb = {
            "inline_keyboard": [[
                {"text": "🔄 刷新", "callback_data": "cb:cmd:keepalive"},
                {"text": "💳 eSIM", "callback_data": "cb:cmd:esim"},
            ]]
        }
        if not items:
            return ("<b>📅 保号倒计时</b>\n\n暂未配置任何卡片保号周期提醒。", kb)

        lines = ["<b>📅 保号倒计时</b>"]
        for it in items:
            days_left = int(it.get("days_left") or 0)
            icon = "🔴" if days_left <= 3 else ("🟡" if days_left <= 15 else "🟢")
            lbl = str(it.get("label") or it.get("iccid_masked") or "SIM")
            phone = str(it.get("phone") or "").strip()
            ph_s = f" <code>{_h(phone)}</code>" if phone else ""
            rem_s = f"已逾期 <b>{abs(days_left)}</b> 天" if days_left <= 0 else f"剩余 <b>{days_left}</b> 天"
            due_s = _h(it.get("due_date") or "--")
            lines.append(f"{icon} <b>{_h(lbl)}</b>{ph_s}\n    {rem_s} · 到期 <code>{due_s}</code>")
        return ("\n\n".join(lines), kb)

    def handle_update(self, update: dict, cfg: dict = None, now: float = None, dispatch: bool = True) -> list:
        if not isinstance(update, dict):
            return []
        cfg = cfg if cfg is not None else (self.get_config_cb() or {})
        allowed = self._allowed_chats(cfg)
        token = str(cfg.get("tg_bot_token") or "").strip()
        ts = float(time.time() if now is None else now)
        self._prune_pending(ts)
        actions = []

        if "callback_query" in update and isinstance(update["callback_query"], dict):
            cq = update["callback_query"]
            msg = cq.get("message") or {}
            chat_obj = msg.get("chat") if isinstance(msg.get("chat"), dict) else {}
            chat_id = str(chat_obj.get("id") or ((cq.get("from") or {}).get("id")) or "")
            if not chat_id or chat_id not in allowed:
                return []
            sender_id = str(((cq.get("from") or {}).get("id")) or "").strip()
            if not self._is_sender_authorized(cfg, chat_obj, chat_id, sender_id, is_sensitive=True):
                return []
            cq_id = str(cq.get("id") or "")
            cdata = str(cq.get("data") or "")
            message_id = msg.get("message_id")
            cb_actions = self._handle_callback(chat_id, cdata, ts, message_id=message_id, sender_id=sender_id)
            if not cb_actions and cdata.startswith(("cb:esim:", "cb:ok:", "cb:no:")):
                return []
            if cq_id:
                actions.append(("answerCallbackQuery", {"callback_query_id": cq_id}))
            actions.extend(cb_actions)
        elif "message" in update and isinstance(update["message"], dict):
            msg = update["message"]
            chat_obj = msg.get("chat") if isinstance(msg.get("chat"), dict) else {}
            chat_id = str(chat_obj.get("id") or "")
            if not chat_id or chat_id not in allowed:
                return []
            text = str(msg.get("text") or "").strip()
            if text:
                cmd_head = text.split(None, 1)[0].split("@", 1)[0].lower()
                sender_id = str(((msg.get("from") or {}).get("id")) or "").strip()
                is_sens = cmd_head in _SENSITIVE_GROUP_CMDS
                if not self._is_sender_authorized(cfg, chat_obj, chat_id, sender_id, is_sensitive=is_sens):
                    return []
                actions.extend(self._handle_command(chat_id, text, ts, sender_id=sender_id))

        if actions:
            self._handled_count += 1
        if dispatch and token and actions:
            api_base = self._resolve_api_base(cfg)
            for meth, payload in actions:
                try:
                    self._api_call(token, meth, payload, timeout=12.0, api_base=api_base)
                except Exception as exc:
                    err_low = str(exc).lower()
                    if meth == "editMessageText" and "message is not modified" in err_low:
                        continue
                    if (
                        meth in ("sendMessage", "editMessageText")
                        and isinstance(payload, dict)
                        and payload.get("parse_mode") == "HTML"
                        and "parse entities" in err_low
                    ):
                        fallback = dict(payload)
                        fallback.pop("parse_mode", None)
                        fallback["text"] = _strip_html(fallback.get("text", ""))
                        try:
                            self._api_call(token, meth, fallback, timeout=12.0, api_base=api_base)
                            continue
                        except Exception as exc2:
                            exc = exc2
                    err_s = str(exc).replace(token, "<TOKEN>") if token else str(exc)
                    self._last_error = f"{meth}: {err_s[:100]}"
        return actions

    def _handle_command(self, chat_id: str, text: str, now: float, sender_id: str = "") -> list:
        parts = text.split(None, 2)
        cmd = parts[0].split("@", 1)[0].lower()

        if cmd in ("/start", "/help"):
            txt, kb = self._render_help()
            return [_msg_payload(chat_id, txt, kb)]

        if cmd == "/status":
            txt, kb = self._render_status()
            return [_msg_payload(chat_id, txt, kb)]

        if cmd == "/sms":
            try:
                cnt = max(1, min(15, int(parts[1]))) if len(parts) > 1 else 5
            except ValueError:
                cnt = 5
            txt, kb = self._render_sms(cnt)
            return [_msg_payload(chat_id, txt, kb)]

        if cmd == "/send":
            if len(parts) < 3:
                return [_msg_payload(chat_id, "用法：<code>/send +447xxxxxxxxx 短信内容</code>")]
            to_num = parts[1].strip()
            msg_body = parts[2].strip()
            if not re.fullmatch(r"\+?[0-9]{3,20}", to_num):
                return [_msg_payload(chat_id, "⚠️ 收件号码格式不合法（例：<code>+447xxxxxxxxx</code>）")]
            if not (1 <= len(msg_body) <= 600):
                return [_msg_payload(chat_id, "⚠️ 短信长度需在 1~600 字之间")]
            tok = self._register_pending(
                {"kind": "send_sms", "to": to_num, "text": msg_body, "chat_id": chat_id, "requester_id": sender_id},
                now=now,
            )
            confirm_txt = (
                f"<b>📤 确认通过 VoWiFi 发送短信？</b>\n\n"
                f"• 收件人：<code>{_h(to_num)}</code>\n\n"
                f"<blockquote>{_h(_clean_body(msg_body, max_len=600))}</blockquote>"
            )
            kb = {
                "inline_keyboard": [[
                    {"text": "✅ 确认发送", "callback_data": f"cb:ok:{tok}"},
                    {"text": "❌ 取消", "callback_data": f"cb:no:{tok}"},
                ]]
            }
            return [_msg_payload(chat_id, confirm_txt, kb)]

        if cmd in ("/vowifi", "/wfc"):
            sub = parts[1].lower() if len(parts) > 1 else "status"
            act_map = {"on": "start", "start": "start", "off": "stop", "stop": "stop", "restart": "restart", "status": "status"}
            act = act_map.get(sub)
            if not act:
                return [_msg_payload(chat_id, "用法：<code>/wfc [status|on|off|restart]</code>")]
            res = self.control_vowifi_cb(act) or {}
            if res.get("ok"):
                st = res.get("status") if isinstance(res.get("status"), dict) else res
                body_txt = res.get("msg") or f"状态: {st.get('state_label') or st.get('state') or 'ok'}"
                txt = f"<b>📶 VoWiFi 控制</b>\n\n{_h(body_txt)}"
            else:
                txt = f"<b>❌ VoWiFi 操作失败</b>\n\n{_h(res.get('error') or '未知错误')}"
            return [_msg_payload(chat_id, txt, self._quick_nav_kb())]

        if cmd == "/esim":
            txt, kb = self._render_esim(now, chat_id=chat_id, sender_id=sender_id)
            return [_msg_payload(chat_id, txt, kb)]

        if cmd == "/keepalive":
            txt, kb = self._render_keepalive()
            return [_msg_payload(chat_id, txt, kb)]

        return [_msg_payload(chat_id, "未知指令，发送 <code>/help</code> 查看可用命令。")]

    @staticmethod
    def _pending_owner_matches(item: dict, chat_id: str, sender_id: str) -> bool:
        if item.get("chat_id") and str(item["chat_id"]) != str(chat_id):
            return False
        req_id = str(item.get("requester_id") or "")
        if req_id and sender_id and req_id != str(sender_id):
            return False
        return True

    def _handle_callback(self, chat_id: str, cdata: str, now: float, message_id=None, sender_id: str = "") -> list:
        if cdata == "cb:cmd:status":
            txt, kb = self._render_status()
            return [_msg_payload(chat_id, txt, kb, message_id=message_id)]
        if cdata == "cb:cmd:esim":
            txt, kb = self._render_esim(now, chat_id=chat_id, sender_id=sender_id)
            return [_msg_payload(chat_id, txt, kb, message_id=message_id)]
        if cdata == "cb:cmd:keepalive":
            txt, kb = self._render_keepalive()
            return [_msg_payload(chat_id, txt, kb, message_id=message_id)]
        if cdata == "cb:cmd:help":
            txt, kb = self._render_help()
            return [_msg_payload(chat_id, txt, kb, message_id=message_id)]
        if cdata.startswith("cb:cmd:sms"):
            parts = cdata.split(":")
            try:
                cnt = max(1, min(15, int(parts[3]))) if len(parts) >= 4 else 5
            except ValueError:
                cnt = 5
            txt, kb = self._render_sms(cnt)
            return [_msg_payload(chat_id, txt, kb, message_id=message_id)]

        if cdata.startswith("cb:esim:"):
            tok = cdata[8:]
            item = self._pending.get(tok)
            if not item or item.get("kind") != "esim_pick" or now > float(item.get("expires_at") or 0):
                self._pending.pop(tok, None)
                return [_msg_payload(chat_id, "⚠️ 该切号选择已过期，请重新发送 <code>/esim</code>。", message_id=message_id)]
            if not self._pending_owner_matches(item, chat_id, sender_id):
                return []
            self._pending.pop(tok, None)
            phone = str(item.get("phone") or "").strip()
            tail = _iccid_tail(item.get("iccid_masked", ""), item.get("iccid", ""))
            tok2 = self._register_pending({
                "kind": "esim_enable",
                "iccid": item["iccid"],
                "isdp_aid": item.get("isdp_aid", ""),
                "title": item["title"],
                "phone": phone,
                "iccid_masked": item.get("iccid_masked", ""),
                "chat_id": chat_id,
                "requester_id": sender_id or item.get("requester_id", ""),
            }, now=now)
            lines = [
                f"<b>💳 确认切换 SIM 2 eSIM？</b>",
                f"• 目标卡：<b>{_h(item['title'])}</b>",
            ]
            if phone:
                lines.append(f"• 号码：<code>{_h(phone)}</code>")
            lines.append(f"• ICCID：<code>{_h(tail)}</code>")
            kb = {
                "inline_keyboard": [[
                    {"text": "✅ 确认切号", "callback_data": f"cb:ok:{tok2}"},
                    {"text": "❌ 取消", "callback_data": f"cb:no:{tok2}"},
                ]]
            }
            return [_msg_payload(chat_id, "\n".join(lines), kb, message_id=message_id)]

        if cdata.startswith("cb:no:"):
            tok = cdata[6:]
            existing = self._pending.get(tok)
            if existing and not self._pending_owner_matches(existing, chat_id, sender_id):
                return []
            self._pending.pop(tok, None)
            return [_msg_payload(chat_id, "已取消该操作。", self._quick_nav_kb(), message_id=message_id)]

        if cdata.startswith("cb:ok:"):
            tok = cdata[6:]
            existing = self._pending.get(tok)
            if existing and not self._pending_owner_matches(existing, chat_id, sender_id):
                return []
            item = self._pending.pop(tok, None)
            if not item or now > float(item.get("expires_at") or 0):
                return [_msg_payload(chat_id, "⚠️ 确认已过期或已处理，请重新发起指令。", self._quick_nav_kb(), message_id=message_id)]
            kind = item.get("kind")
            if kind == "send_sms":
                res = self.send_sms_cb(item["to"], item["text"]) or {}
                if res.get("ok"):
                    txt = (
                        f"<b>✅ 短信已发送</b>\n\n"
                        f"• 收件人：<code>{_h(item['to'])}</code>\n"
                        f"• 结果：{_h(res.get('msg') or '已提交')}"
                    )
                else:
                    txt = f"<b>❌ 发送失败</b>\n\n{_h(res.get('error') or '未知错误')}"
                return [_msg_payload(chat_id, txt, self._quick_nav_kb(), message_id=message_id)]
            if kind == "esim_enable":
                res = self.enable_esim_cb(item["iccid"], item.get("isdp_aid", "")) or {}
                if res.get("ok"):
                    phone = str(item.get("phone") or "").strip()
                    ph_line = f"\n• 号码：<code>{_h(phone)}</code>" if phone else ""
                    txt = (
                        f"<b>✅ 已切换 eSIM</b>\n\n"
                        f"• 当前卡：<b>{_h(item.get('title') or 'eSIM')}</b>{ph_line}\n"
                        f"• 状态：{_h(res.get('msg') or '已启用')}"
                    )
                else:
                    txt = f"<b>❌ 切号失败</b>\n\n{_h(res.get('error') or '未知错误')}"
                return [_msg_payload(chat_id, txt, self._quick_nav_kb(), message_id=message_id)]

        return []

    def _poll_loop(self):
        while not self._stop_evt.is_set():
            cfg = self.get_config_cb() or {}
            if not self._should_run(cfg):
                break
            token = str(cfg.get("tg_bot_token") or "").strip()
            api_base = self._resolve_api_base(cfg)
            if token and self._commands_synced_token != token:
                try:
                    self._api_call(token, "setMyCommands", {"commands": BOT_COMMANDS}, timeout=10.0, api_base=api_base)
                except Exception:
                    pass
                self._commands_synced_token = token
            try:
                self._init_offset_if_needed(token, api_base, cfg)
                if self._stop_evt.is_set():
                    break
                res = self._api_call(
                    token,
                    "getUpdates",
                    {"offset": self._offset, "timeout": self.poll_timeout, "allowed_updates": ["message", "callback_query"]},
                    timeout=float(self.poll_timeout + 10),
                    api_base=api_base,
                )
                self._last_poll_at = time.strftime("%Y-%m-%d %H:%M:%S")
                self._last_error = ""
                for upd in (res.get("result") or []):
                    latest = self.get_config_cb() or {}
                    if (self._stop_evt.is_set() or not self._should_run(latest)
                            or str(latest.get("tg_bot_token") or "").strip() != token):
                        break
                    uid = int(upd.get("update_id") or 0)
                    if uid < self._offset:
                        continue
                    self._offset = uid + 1
                    self._save_offset(self._offset, token, cfg)
                    if self._activation_time:
                        message = upd.get("message") or (upd.get("callback_query") or {}).get("message") or {}
                        if int(message.get("date") or 0) < self._activation_time:
                            continue
                    self.handle_update(upd, cfg=latest, dispatch=True)
            except Exception as exc:
                err_s = str(exc).replace(token, "<TOKEN>") if token else str(exc)
                self._last_error = err_s[:120]
                if self._stop_evt.wait(5.0):
                    break
