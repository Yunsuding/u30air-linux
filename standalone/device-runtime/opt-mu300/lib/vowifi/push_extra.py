#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Additional notification channels (PushPlus, SMTP email), keyword filtering,
HMAC-SHA256 webhook signing, and persistent deduplicated exponential-backoff
retry queue. Pure Python stdlib, zero apt deps.
"""

from email.message import EmailMessage
import hashlib
import hmac
import json
import os
import re
import smtplib
import ssl
import threading
import time
import urllib.request

DEFAULT_RETRY_FILE = os.environ.get("MU300_PUSH_RETRY", "/run/mu300/comm-push-retry.json")
BACKOFF_STEPS = (30, 120, 300, 900)
MAX_QUEUE = 40
DEDUP_WINDOW_SEC = 90.0


def _atomic_write_json(path: str, obj, mode: int = 0o600):
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
        f.write("\n")
    try:
        os.chmod(tmp, mode)
    except OSError:
        pass
    os.replace(tmp, path)


def parse_keyword_blocklist(raw) -> list:
    if isinstance(raw, (list, tuple)):
        parts = [str(x or "").strip() for x in raw]
    else:
        parts = [x.strip() for x in re.split(r"[\r\n,，]+", str(raw or ""))]
    seen = []
    for p in parts:
        if p and p.lower() not in {x.lower() for x in seen}:
            seen.append(p)
        if len(seen) >= 64:
            break
    return seen


def is_blocked_by_keywords(title: str, body: str, raw_blocklist) -> str:
    kws = parse_keyword_blocklist(raw_blocklist)
    if not kws:
        return ""
    hay = f"{title or ''}\n{body or ''}".lower()
    for kw in kws:
        if kw.lower() in hay:
            return kw
    return ""


def sign_webhook_hmac(secret: str, raw_body: bytes) -> str:
    digest = hmac.new(str(secret or "").encode("utf-8"), bytes(raw_body or b""), hashlib.sha256).hexdigest()
    return f"sha256={digest}"


def send_pushplus(token: str, title: str, body: str, otp_code: str = "", timeout: float = 8.0) -> tuple:
    tok = str(token or "").strip()
    if not tok:
        return False, "未配置 PushPlus Token"
    content = str(body or "")
    if otp_code:
        content = f"验证码: {otp_code}\n\n{content}"
    payload = json.dumps({
        "token": tok,
        "title": str(title or "U30Air 通知")[:100],
        "content": content,
        "template": "txt",
    }, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(
        "https://www.pushplus.plus/send",
        data=payload,
        headers={"Content-Type": "application/json; charset=utf-8", "User-Agent": "U30Air-WebUI/1.0"},
        method="POST",
    )
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=float(timeout or 8.0), context=ctx) as resp:
            status = getattr(resp, "status", 200)
            raw = resp.read(2048).decode("utf-8", errors="ignore")
        if not (200 <= status < 300):
            return False, f"HTTP {status}"
        try:
            parsed = json.loads(raw or "{}")
            if isinstance(parsed, dict) and parsed.get("code") not in (None, 200):
                return False, str(parsed.get("msg") or f"code={parsed.get('code')}")[:80]
        except Exception:
            pass
        return True, f"HTTP {status}"
    except Exception as exc:
        return False, str(exc)[:80]


def send_smtp_email(smtp_cfg: dict, title: str, body: str, otp_code: str = "", timeout: float = 10.0) -> tuple:
    cfg = dict(smtp_cfg or {})
    host = str(cfg.get("smtp_host") or "").strip()
    to_raw = str(cfg.get("smtp_to") or "").strip()
    if not host or not to_raw:
        return False, "缺少 SMTP 服务器或收件邮箱"
    port = int(cfg.get("smtp_port") or 465)
    user = str(cfg.get("smtp_user") or "").strip()
    password = str(cfg.get("smtp_pass") or "")
    sender = str(cfg.get("smtp_from") or user or "u30air@localhost").strip()
    recips = [x.strip() for x in re.split(r"[,;\s]+", to_raw) if x.strip()]
    if not recips:
        return False, "收件邮箱格式无效"

    tls_mode = str(cfg.get("smtp_tls") or ("ssl" if port == 465 else "starttls")).strip().lower()
    if tls_mode not in ("ssl", "starttls", "none"):
        tls_mode = "ssl" if port == 465 else "starttls"

    msg = EmailMessage()
    msg["Subject"] = str(title or "U30Air 通知").replace("\r", " ").replace("\n", " ")[:180]
    msg["From"] = sender
    msg["To"] = ", ".join(recips)
    text = f"验证码: {otp_code}\n\n{body or ''}" if otp_code else str(body or "")
    msg.set_content(text, charset="utf-8")

    tout = float(timeout or 10.0)
    try:
        ctx = ssl.create_default_context()
        if tls_mode == "ssl":
            with smtplib.SMTP_SSL(host, port, timeout=tout, context=ctx) as cli:
                if user and password:
                    cli.login(user, password)
                cli.send_message(msg, from_addr=sender, to_addrs=recips)
        else:
            with smtplib.SMTP(host, port, timeout=tout) as cli:
                cli.ehlo()
                if tls_mode == "starttls":
                    cli.starttls(context=ctx)
                    cli.ehlo()
                if user and password:
                    cli.login(user, password)
                cli.send_message(msg, from_addr=sender, to_addrs=recips)
        return True, f"已发送 ({len(recips)} 收件人)"
    except Exception as exc:
        return False, str(exc)[:80]


class PushReliabilityQueue:
    """Thread-safe deduplicated retry queue with exponential backoff."""

    def __init__(
        self,
        path: str = None,
        max_items: int = MAX_QUEUE,
        backoff_steps=BACKOFF_STEPS,
        dedup_window: float = DEDUP_WINDOW_SEC,
    ):
        self.path = path or DEFAULT_RETRY_FILE
        self.max_items = max(1, int(max_items or MAX_QUEUE))
        self.backoff_steps = tuple(int(x) for x in (backoff_steps or BACKOFF_STEPS))
        self.dedup_window = float(dedup_window if dedup_window is not None else DEDUP_WINDOW_SEC)
        self._lock = threading.Lock()
        self._last_error = ""

    def _load(self) -> dict:
        if self.path and os.path.exists(self.path):
            try:
                with open(self.path, "r", encoding="utf-8", errors="ignore") as f:
                    data = json.load(f)
                if isinstance(data, dict):
                    items = data.get("items") if isinstance(data.get("items"), list) else []
                    seen = data.get("seen") if isinstance(data.get("seen"), dict) else {}
                    return {"items": items, "seen": seen, "last_error": str(data.get("last_error") or "")}
            except Exception:
                pass
        return {"items": [], "seen": {}, "last_error": ""}

    def _save(self, state: dict):
        _atomic_write_json(self.path, state, mode=0o600)

    @staticmethod
    def make_fingerprint(category: str, title: str, body: str) -> str:
        raw = f"{category}\x00{title}\x00{body}".encode("utf-8", errors="ignore")
        return hashlib.sha256(raw).hexdigest()[:24]

    def is_duplicate(self, fingerprint: str, now: float = None, record: bool = True) -> bool:
        ts = float(time.time() if now is None else now)
        fp = str(fingerprint or "")
        if not fp or self.dedup_window <= 0:
            return False
        with self._lock:
            state = self._load()
            seen = {k: float(v) for k, v in state["seen"].items() if ts - float(v) < self.dedup_window}
            is_dup = fp in seen
            if not is_dup and record:
                seen[fp] = ts
            state["seen"] = seen
            self._save(state)
            return is_dup

    def enqueue(self, category: str, title: str, body: str, otp_code: str = "", meta: dict = None, error: str = "", now: float = None) -> str:
        ts = float(time.time() if now is None else now)
        with self._lock:
            state = self._load()
            item_id = f"rq-{int(ts * 1000)}-{len(state['items'])}"
            entry = {
                "id": item_id,
                "category": str(category or "sms"),
                "title": str(title or ""),
                "body": str(body or ""),
                "otp_code": str(otp_code or ""),
                "meta": dict(meta or {}),
                "attempts": 0,
                "next_try": ts + self.backoff_steps[0],
                "last_error": str(error or "")[:120],
                "created_at": ts,
            }
            items = list(state["items"])
            items.append(entry)
            if len(items) > self.max_items:
                items = items[-self.max_items :]
            state["items"] = items
            if error:
                state["last_error"] = str(error)[:120]
                self._last_error = state["last_error"]
            self._save(state)
            return item_id

    def due_items(self, now: float = None, include_future: bool = False) -> list:
        ts = float(time.time() if now is None else now)
        with self._lock:
            state = self._load()
            if include_future:
                return [dict(it) for it in state["items"] if isinstance(it, dict)]
            return [dict(it) for it in state["items"] if isinstance(it, dict) and float(it.get("next_try") or 0) <= ts]

    def mark_result(self, item_id: str, ok: bool, error: str = "", now: float = None):
        ts = float(time.time() if now is None else now)
        with self._lock:
            state = self._load()
            new_items = []
            for it in state["items"]:
                if not isinstance(it, dict) or it.get("id") != item_id:
                    new_items.append(it)
                    continue
                if ok:
                    continue
                attempts = int(it.get("attempts") or 0) + 1
                if attempts >= len(self.backoff_steps):
                    continue
                it_new = dict(it)
                it_new["attempts"] = attempts
                it_new["next_try"] = ts + self.backoff_steps[attempts]
                it_new["last_error"] = str(error or "")[:120]
                new_items.append(it_new)
            state["items"] = new_items
            if not ok and error:
                state["last_error"] = str(error)[:120]
                self._last_error = state["last_error"]
            elif ok and not new_items:
                state["last_error"] = ""
                self._last_error = ""
            self._save(state)

    def stats(self) -> dict:
        with self._lock:
            state = self._load()
            items = state["items"]
            last_err = state.get("last_error") or (items[-1].get("last_error") if items else self._last_error)
            return {
                "pending": len(items),
                "max_items": self.max_items,
                "last_error": str(last_err or ""),
            }
