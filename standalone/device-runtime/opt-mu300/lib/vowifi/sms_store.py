#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Unified VoWiFi & cellular message store, alphanumeric/numeric OTP extraction,
per-card thread grouping, offline HTML/JSON/CSV archive export, and SIM
keep-alive countdown/alert tracking. Pure Python stdlib, zero apt deps.
"""

import contextlib
import csv
from datetime import date, datetime, timedelta
import html
import hashlib
import io
import json
import os
import re
import tempfile
import threading
import time

try:
    import fcntl
except ImportError:
    fcntl = None

DEFAULT_MESSAGES_FILE = os.environ.get("MU300_VOWIFI_MESSAGES", "/etc/mu300/vowifi-messages.json")
DEFAULT_KEEPALIVE_FILE = os.environ.get("MU300_SIM_KEEPALIVE", "/etc/mu300/sim-keepalive.json")
MAX_MESSAGES = 500
KEEPALIVE_ALERT_THRESHOLDS = (15, 7, 3)

_OTP_GATE_RE = re.compile(
    r"验证码|动态码|校验码|one[\s-]*time|passcode|verification|confirm|code|otp|pin",
    re.I,
)
_QUOTED_OTP_RE = re.compile(r"['\"“‘`]([A-Za-z0-9]{4,8})['\"”’`]")
_LABELED_OTP_RE = re.compile(
    r"(?:otp|passcode|verification\s+code|code|pin|验证码|动态码|校验码)"
    r"(?:\s+(?:is|for\b[^:：]{0,20}\bis))?\s*[:：为]?\s*['\"“‘`]?([A-Za-z0-9]{4,8})\b",
    re.I,
)
_DIGITS_OTP_RE = re.compile(r"(?<![0-9])([0-9]{4,8})(?![0-9])")


_STORE_THREAD_LOCKS = {}
_STORE_LOCKS_GUARD = threading.Lock()


@contextlib.contextmanager
def _store_file_lock(path: str):
    abs_path = os.path.abspath(path)
    with _STORE_LOCKS_GUARD:
        tlock = _STORE_THREAD_LOCKS.setdefault(abs_path, threading.RLock())
    with tlock:
        if fcntl is None:
            yield
            return
        parent = os.path.dirname(abs_path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        lock_path = f"{abs_path}.lock"
        fp = open(lock_path, "a+", encoding="utf-8")
        try:
            try:
                os.chmod(lock_path, 0o600)
            except OSError:
                pass
            fcntl.flock(fp.fileno(), fcntl.LOCK_EX)
            try:
                yield
            finally:
                try:
                    fcntl.flock(fp.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
        finally:
            fp.close()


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


def _load_json(path: str, default=None):
    if default is None:
        default = {}
    if path and os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                data = json.load(f)
            if isinstance(data, type(default)):
                return data
        except Exception:
            pass
    return dict(default) if isinstance(default, dict) else list(default)


def _norm_iccid(iccid: str) -> str:
    return re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()


def mask_iccid(iccid: str) -> str:
    s = _norm_iccid(iccid)
    if len(s) >= 12:
        return f"{s[:6]}••••••{s[-4:]}"
    return str(iccid or "").strip()


def extract_otp_code(text: str) -> str:
    """Extract numeric or alphanumeric OTP (e.g. '3B1AH' or '849201') when context indicates verification."""
    s = str(text or "")
    if not _OTP_GATE_RE.search(s):
        return ""
    for m in _QUOTED_OTP_RE.finditer(s):
        tok = m.group(1)
        if any(ch.isdigit() for ch in tok):
            return tok
    for m in _LABELED_OTP_RE.finditer(s):
        tok = m.group(1)
        if any(ch.isdigit() for ch in tok):
            return tok
    m_dig = _DIGITS_OTP_RE.search(s)
    return m_dig.group(1) if m_dig else ""


def _resolve_card_label(slot: int, iccid_masked: str, iccid_suffix: str, explicit_label: str, card_labels: dict) -> str:
    if explicit_label:
        return explicit_label
    if isinstance(card_labels, dict):
        for k in (iccid_masked, iccid_suffix, f"slot:{slot}"):
            if k and card_labels.get(k):
                return str(card_labels[k]).strip()
    return f"SIM {slot}"


def normalize_message_record(rec: dict, default_channel: str = "vowifi", card_labels: dict = None) -> dict:
    r = dict(rec or {})
    ch = str(r.get("channel") or default_channel or "vowifi").strip().lower()
    if ch not in ("vowifi", "cellular"):
        ch = default_channel if default_channel in ("vowifi", "cellular") else "vowifi"
    default_slot = 2 if ch == "vowifi" else 1
    try:
        slot = 2 if int(r.get("slot") or default_slot) == 2 else 1
    except (TypeError, ValueError):
        slot = default_slot
    direction = str(r.get("direction") or "inbound").strip().lower()
    if direction not in ("inbound", "outbound"):
        direction = "inbound"
    kind = str(r.get("kind") or "sms").strip().lower()
    if kind not in ("sms", "call"):
        kind = "sms"

    raw_iccid = str(r.get("iccid") or "").strip()
    iccid_masked = str(r.get("iccid_masked") or "").strip() or (mask_iccid(raw_iccid) if raw_iccid else "")
    suffix_src = _norm_iccid(raw_iccid or iccid_masked)
    iccid_suffix = str(r.get("iccid_suffix") or (suffix_src[-4:] if len(suffix_src) >= 4 else suffix_src))
    card_label = _resolve_card_label(slot, iccid_masked, iccid_suffix, str(r.get("card_label") or "").strip(), card_labels)

    peer = str(r.get("peer") or r.get("sender") or r.get("number") or "未知号码").strip() or "未知号码"
    text = str(r.get("text") or "")
    otp = str(r.get("otp_code") or "").strip()
    if not otp and kind == "sms":
        otp = extract_otp_code(text)

    status = str(r.get("delivery_status") or "").strip().lower()
    if not status:
        status = "delivered" if direction == "inbound" else ""

    out = {
        "id": str(r.get("id") or f"{ch}-{slot}-{hash((peer, text, r.get('time', ''))) & 0xFFFFFFFF:08x}"),
        "direction": direction,
        "kind": kind,
        "slot": slot,
        "iccid_masked": iccid_masked,
        "iccid_suffix": iccid_suffix,
        "card_label": card_label,
        "channel": ch,
        "peer": peer,
        "text": text,
        "otp_code": otp,
        "time": str(r.get("time") or ""),
        "unread": bool(r.get("unread", False)),
        "delivery_status": status,
        "error": str(r.get("error") or ""),
    }
    if kind == "sms" and direction == "outbound" and ch == "vowifi":
        if status == "failed" and re.search(r"timed? ?out|超时|SIP.*\b(?:408|504)\b", out["error"], re.I):
            out["delivery_status"] = "unknown"
        parts, delivered = r.get("parts"), r.get("delivered_parts", 0)
        if type(parts) is int and type(delivered) is int and 0 < parts <= 255 and 0 <= delivered <= parts:
            out.update(parts=parts, delivered_parts=delivered, delivery_confirmed=(
                status == "ack" and r.get("delivery_confirmed") is True and delivered == parts))
    if kind == "call" or any(k in r for k in ("audio_id", "transcript", "translation", "voice_status", "sdp_codecs")):
        out["audio_id"] = str(r.get("audio_id") or "")
        try:
            out["duration_sec"] = round(float(r.get("duration_sec") or 0.0), 2)
        except (TypeError, ValueError):
            out["duration_sec"] = 0.0
        out["codec"] = str(r.get("codec") or "")
        out["transcript"] = str(r.get("transcript") or "")
        out["translation"] = str(r.get("translation") or "")
        out["target_lang"] = str(r.get("target_lang") or "")
        out["voice_status"] = str(r.get("voice_status") or "")
        out["sdp_codecs"] = str(r.get("sdp_codecs") or "")
        out["end_reason"] = str(r.get("end_reason") or "")
    return out


def _message_store(path, *, writing=False):
    try:
        with open(path, "r", encoding="utf-8") as f:
            original = json.load(f)
    except FileNotFoundError:
        return {"version": 1, "items": []}
    data = {"items": original} if isinstance(original, list) else original
    if (not isinstance(data, dict) or not isinstance(data.get("items"), list)
            or any(not isinstance(item, dict) for item in data["items"])
            or data.get("version", 1) != 1):
        raise ValueError("消息历史格式无法识别，已停止写入")
    if writing and "version" not in data:
        backup = str(path) + ".pre-v1"
        if not os.path.exists(backup):
            _atomic_write_json(backup, original, mode=0o600)
        data["version"] = 1
    return data


def load_messages(path: str = None, limit: int = MAX_MESSAGES) -> list:
    data = _message_store(path or DEFAULT_MESSAGES_FILE)
    return data["items"][: max(1, int(limit or MAX_MESSAGES))]


def append_message(record: dict, path: str = None, max_items: int = MAX_MESSAGES):
    target = path or DEFAULT_MESSAGES_FILE
    with _store_file_lock(target):
        data = _message_store(target, writing=True)
        data["items"].insert(0, dict(record or {}))
        del data["items"][max(1, int(max_items or MAX_MESSAGES)):]
        _atomic_write_json(target, data, mode=0o600)


def update_message(msg_id: str, patch: dict, path: str = None):
    """Update an existing message record by id under file lock; returns updated dict or None."""
    target_id = str(msg_id or "").strip()
    if not target_id or not isinstance(patch, dict):
        return None
    target = path or DEFAULT_MESSAGES_FILE
    with _store_file_lock(target):
        data = _message_store(target, writing=True)
        items = data["items"]
        updated = None
        new_items = []
        for raw in items:
            if not isinstance(raw, dict):
                continue
            item = dict(raw)
            if str(item.get("id") or "") == target_id:
                item.update(patch)
                updated = dict(item)
            new_items.append(item)
        if updated is not None:
            data["items"] = new_items
            _atomic_write_json(target, data, mode=0o600)
        return updated


def clear_messages(path: str = None, delete_audio=False, voicemail_dir=None):
    target = path or DEFAULT_MESSAGES_FILE
    with _store_file_lock(target):
        data = _message_store(target, writing=True)
        ids = {str(item.get("audio_id") or "") for item in data["items"]} - {""}
        if delete_audio:
            from .voice_media import resolve_recording_path, VOICEMAIL_DIR
            for audio_id in ids:
                audio_path, _ = resolve_recording_path(audio_id, voicemail_dir=voicemail_dir or VOICEMAIL_DIR)
                if audio_path:
                    try:
                        os.unlink(audio_path)
                    except FileNotFoundError:
                        pass
        data["items"] = []
        _atomic_write_json(target, data, mode=0o600)


def mark_messages_read(path: str = None, peer: str = "", iccid_masked: str = "", ids=None, mark_all: bool = False) -> int:
    target = path or DEFAULT_MESSAGES_FILE
    with _store_file_lock(target):
        data = _message_store(target, writing=True)
        items = data["items"]
        if not items:
            return 0
        id_set = set(str(x) for x in ids) if isinstance(ids, (list, tuple, set)) and ids else None
        peer_norm = str(peer or "").strip().lower()
        iccid_norm = str(iccid_masked or "").strip()
        changed = 0
        new_items = []
        for raw in items:
            if not isinstance(raw, dict):
                continue
            item = dict(raw)
            if item.get("unread"):
                hit = False
                if mark_all:
                    hit = True
                elif id_set is not None and str(item.get("id") or "") in id_set:
                    hit = True
                elif peer_norm:
                    p_cur = str(item.get("peer") or item.get("sender") or "").strip().lower()
                    c_cur = str(item.get("iccid_masked") or "").strip()
                    if p_cur == peer_norm and (not iccid_norm or not c_cur or c_cur == iccid_norm):
                        hit = True
                if hit:
                    item["unread"] = False
                    changed += 1
            new_items.append(item)
        if changed:
            data["items"] = new_items
            _atomic_write_json(target, data, mode=0o600)
        return changed


def merge_and_group_threads(
    vowifi_msgs: list,
    cellular_msgs: list = None,
    card_labels: dict = None,
    channel: str = "all",
    card: str = "",
    query: str = "",
    kind: str = "all",
) -> dict:
    all_norm = []
    for m in vowifi_msgs or ():
        if isinstance(m, dict):
            all_norm.append(normalize_message_record(m, default_channel="vowifi", card_labels=card_labels))
    for m in cellular_msgs or ():
        if isinstance(m, dict):
            all_norm.append(normalize_message_record(m, default_channel="cellular", card_labels=card_labels))

    card_buckets = {}
    total_unread = 0
    for it in all_norm:
        if it["unread"]:
            total_unread += 1
        ckey = it["iccid_masked"] or f"SIM {it['slot']}"
        cb = card_buckets.get(ckey)
        if not cb:
            cb = {
                "key": ckey,
                "label": it["card_label"],
                "iccid_masked": it["iccid_masked"],
                "slot": it["slot"],
                "count": 0,
                "unread": 0,
            }
            card_buckets[ckey] = cb
        cb["count"] += 1
        if it["unread"]:
            cb["unread"] += 1

    ch_filter = str(channel or "all").strip().lower()
    kind_filter = str(kind or "all").strip().lower()
    card_filter = str(card or "").strip()
    q_filter = str(query or "").strip().lower()

    filtered = []
    for it in all_norm:
        if ch_filter in ("vowifi", "cellular") and it["channel"] != ch_filter:
            continue
        if kind_filter in ("sms", "call") and it["kind"] != kind_filter:
            continue
        if card_filter:
            c_match = (
                card_filter == it["iccid_masked"]
                or (it["iccid_suffix"] and card_filter == it["iccid_suffix"])
                or card_filter == f"SIM {it['slot']}"
            )
            if not c_match:
                continue
        if q_filter:
            hay = " ".join((it["peer"], it["text"], it["otp_code"], it["card_label"])).lower()
            if q_filter not in hay:
                continue
        filtered.append(it)

    filtered.sort(key=lambda x: (str(x.get("time") or ""), str(x.get("id") or "")), reverse=True)

    grouped = {}
    for it in filtered:
        ckey = it["iccid_masked"] or f"SIM {it['slot']}"
        pkey = it["peer"].strip().lower()
        tkey = (ckey, pkey)
        th = grouped.get(tkey)
        if not th:
            th = {
                "thread_id": f"{ckey}::{it['peer']}",
                "peer": it["peer"],
                "slot": it["slot"],
                "iccid_masked": it["iccid_masked"],
                "card_label": it["card_label"],
                "channels": set(),
                "unread_count": 0,
                "total_count": 0,
                "last_time": it["time"],
                "last_text": it["text"],
                "last_otp": it["otp_code"],
                "last_direction": it["direction"],
                "last_kind": it["kind"],
                "messages": [],
            }
            grouped[tkey] = th
        th["channels"].add(it["channel"])
        th["total_count"] += 1
        if it["unread"]:
            th["unread_count"] += 1
        th["messages"].append(it)

    threads = []
    for th in grouped.values():
        th["channels"] = sorted(th["channels"])
        th["messages"].sort(key=lambda x: (str(x.get("time") or ""), str(x.get("id") or "")))
        latest = th["messages"][-1]
        th["last_time"] = latest["time"]
        th["last_text"] = latest["text"]
        th["last_otp"] = latest["otp_code"]
        th["last_direction"] = latest["direction"]
        th["last_kind"] = latest["kind"]
        threads.append(th)

    threads.sort(key=lambda x: str(x.get("last_time") or ""), reverse=True)
    cards = sorted(card_buckets.values(), key=lambda x: (x["slot"], x["label"]))
    return {
        "ok": 1,
        "total_unread": total_unread,
        "count": len(filtered),
        "thread_count": len(threads),
        "cards": cards,
        "threads": threads,
        "items": filtered,
    }


def _csv_safe_cell(val) -> str:
    s = str(val if val is not None else "")
    if s and s[0] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + s
    return s


def export_messages_payload(items: list, fmt: str = "html", title: str = "U30Air SMS Archive") -> dict:
    fmt_clean = str(fmt or "html").strip().lower()
    if fmt_clean not in ("html", "json", "csv"):
        raise ValueError(f"不支持的导出格式: {fmt_clean}")
    rows = [normalize_message_record(x) if isinstance(x, dict) else {} for x in (items or ())]
    stamp = time.strftime("%Y%m%d-%H%M%S")

    if fmt_clean == "json":
        content = json.dumps(
            {"exported_at": time.strftime("%Y-%m-%d %H:%M:%S"), "count": len(rows), "items": rows},
            ensure_ascii=False,
            indent=2,
        )
        mime = "application/json; charset=utf-8"
    elif fmt_clean == "csv":
        buf = io.StringIO()
        buf.write("\ufeff")
        writer = csv.writer(buf)
        cols = ("time", "channel", "slot", "card_label", "iccid_masked", "direction", "kind", "peer", "otp_code", "delivery_status", "text")
        writer.writerow(cols)
        for r in rows:
            writer.writerow([_csv_safe_cell(r.get(c, "")) for c in cols])
        content = buf.getvalue()
        mime = "text/csv; charset=utf-8"
    else:
        esc_title = html.escape(str(title or "U30Air SMS Archive"), quote=True)
        cards_html = []
        for r in rows:
            d_lbl = "呼入/来电" if r.get("kind") == "call" else ("发出" if r.get("direction") == "outbound" else "收到")
            otp_b = f"<span class='otp'>OTP: {html.escape(r['otp_code'], quote=True)}</span>" if r.get("otp_code") else ""
            extra_parts = []
            if r.get("translation"):
                t_lbl = r.get("target_lang") or "译文"
                extra_parts.append(f"[{t_lbl}] {r['translation']}")
            if r.get("transcript"):
                extra_parts.append(f"[原文] {r['transcript']}")
            body_txt = r.get("text", "")
            if extra_parts:
                body_txt = (body_txt + "\n" if body_txt else "") + "\n".join(extra_parts)
            cards_html.append(
                "<div class='msg'>"
                f"<div class='meta'><span class='badge'>{html.escape(d_lbl, quote=True)}</span>"
                f"<span class='peer'>{html.escape(r.get('peer', ''), quote=True)}</span>"
                f"<span class='card'>{html.escape(r.get('card_label', ''), quote=True)} · {html.escape(r.get('channel', ''), quote=True)}</span>"
                f"{otp_b}"
                f"<span class='time'>{html.escape(r.get('time', ''), quote=True)}</span></div>"
                f"<div class='body'>{html.escape(body_txt, quote=True)}</div>"
                "</div>"
            )
        body_inner = "".join(cards_html) or "<p class='empty'>暂无消息记录</p>"
        content = (
            "<!DOCTYPE html><html lang='zh-CN'><head><meta charset='utf-8'>"
            f"<title>{esc_title}</title>"
            "<style>body{background:#090d16;color:#e2e8f0;font-family:system-ui,-apple-system,sans-serif;max-width:880px;margin:24px auto;padding:0 16px}"
            "h1{font-size:18px;color:#38bdf8;margin-bottom:4px}.sub{color:#94a3b8;font-size:12px;margin-bottom:18px}"
            ".msg{background:#111827;border:1px solid #1e293b;border-radius:12px;padding:12px 14px;margin-bottom:10px}"
            ".meta{display:flex;flex-wrap:wrap;gap:8px;align-items:center;font-size:12px;margin-bottom:6px}"
            ".badge{background:#0284c7;color:#fff;padding:1px 7px;border-radius:999px;font-weight:600}"
            ".peer{font-weight:700;color:#fff;font-family:monospace}.card{color:#94a3b8}"
            ".otp{background:#065f46;color:#a7f3d0;padding:1px 7px;border-radius:6px;font-family:monospace}"
            ".time{margin-left:auto;color:#64748b;font-family:monospace}.body{white-space:pre-wrap;line-height:1.55;font-size:13px}"
            ".empty{color:#64748b;text-align:center;padding:32px}</style></head><body>"
            f"<h1>{esc_title}</h1>"
            f"<div class='sub'>导出时间: {html.escape(time.strftime('%Y-%m-%d %H:%M:%S'))} · 共 {len(rows)} 条记录</div>"
            f"{body_inner}</body></html>"
        )
        mime = "text/html; charset=utf-8"

    return {
        "ok": 1,
        "format": fmt_clean,
        "filename": f"u30air-sms-{stamp}.{fmt_clean}",
        "mime": mime,
        "content": content,
        "count": len(rows),
    }


def _find_keepalive_key(cards: dict, identifier: str) -> str:
    raw = str(identifier or "").strip()
    if not raw or not isinstance(cards, dict):
        return ""
    norm = _norm_iccid(raw)
    if norm and norm in cards:
        return norm
    if raw in cards:
        return raw
    for k in cards:
        if mask_iccid(k) == raw or k == raw:
            return k
    if len(norm) == 4:
        hits = [k for k in cards if _norm_iccid(k).endswith(norm)]
        if len(hits) == 1:
            return hits[0]
    return ""


def _parse_ymd(val: str, fallback: date) -> date:
    s = str(val or "").strip()
    if s:
        try:
            return datetime.strptime(s[:10], "%Y-%m-%d").date()
        except ValueError:
            pass
    return fallback


def set_keepalive(
    identifier: str,
    label: str = "",
    cycle_days: int = 180,
    last_activity: str = "",
    note: str = "",
    enabled: bool = True,
    path: str = None,
) -> dict:
    ident_raw = str(identifier or "").strip()
    if not ident_raw:
        raise ValueError("缺少卡片 ICCID 或标识")
    target = path or DEFAULT_KEEPALIVE_FILE
    with _store_file_lock(target):
        data = _load_json(target, {"cards": {}})
        cards = dict(data.get("cards") or {})

        existing_key = _find_keepalive_key(cards, ident_raw)
        store_key = existing_key or (_norm_iccid(ident_raw) if len(_norm_iccid(ident_raw)) >= 12 else ident_raw)
        prev = dict(cards.get(store_key) or {})

        days = max(7, min(730, int(cycle_days or prev.get("cycle_days") or 180)))
        today = date.today()
        act_date = _parse_ymd(last_activity or prev.get("last_activity") or "", today).strftime("%Y-%m-%d")

        reset_alerts = (act_date != prev.get("last_activity")) or (days != int(prev.get("cycle_days") or 0))
        cards[store_key] = {
            "label": str(label or prev.get("label") or mask_iccid(store_key) or store_key).strip()[:48],
            "cycle_days": days,
            "last_activity": act_date,
            "note": str(note if note != "" else prev.get("note", "")).strip()[:160],
            "enabled": bool(enabled),
            "notified_thresholds": [] if reset_alerts else list(prev.get("notified_thresholds") or []),
            "updated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        }
        _atomic_write_json(target, {"cards": cards}, mode=0o600)
        return cards[store_key]


def touch_keepalive(identifier: str, activity_date: str = "", note: str = "", path: str = None) -> bool:
    ident_raw = str(identifier or "").strip()
    if not ident_raw:
        return False
    target = path or DEFAULT_KEEPALIVE_FILE
    with _store_file_lock(target):
        data = _load_json(target, {"cards": {}})
        cards = dict(data.get("cards") or {})
        key = _find_keepalive_key(cards, ident_raw)
        if not key:
            return False
        cur = dict(cards[key] or {})
        today = date.today()
        act_date = _parse_ymd(activity_date, today).strftime("%Y-%m-%d")
        cur["last_activity"] = act_date
        cur["notified_thresholds"] = []
        if note:
            cur["note"] = str(note).strip()[:160]
        cur["updated_at"] = time.strftime("%Y-%m-%d %H:%M:%S")
        cards[key] = cur
        _atomic_write_json(target, {"cards": cards}, mode=0o600)
        return True


def delete_keepalive(identifier: str, path: str = None) -> bool:
    target = path or DEFAULT_KEEPALIVE_FILE
    with _store_file_lock(target):
        data = _load_json(target, {"cards": {}})
        cards = dict(data.get("cards") or {})
        key = _find_keepalive_key(cards, identifier)
        if not key:
            return False
        del cards[key]
        _atomic_write_json(target, {"cards": cards}, mode=0o600)
        return True


def list_keepalive(path: str = None, now_ts: float = None) -> list:
    target = path or DEFAULT_KEEPALIVE_FILE
    data = _load_json(target, {"cards": {}})
    cards = data.get("cards") if isinstance(data, dict) else {}
    if not isinstance(cards, dict):
        return []
    today = datetime.fromtimestamp(now_ts).date() if now_ts is not None else date.today()
    out = []
    for raw_k, rec in cards.items():
        if not isinstance(rec, dict):
            continue
        days = max(7, min(730, int(rec.get("cycle_days") or 180)))
        act_d = _parse_ymd(rec.get("last_activity") or "", today)
        due_d = act_d + timedelta(days=days)
        days_left = (due_d - today).days
        enabled = bool(rec.get("enabled", True))
        if not enabled:
            status = "disabled"
        elif days_left <= 0:
            status = "overdue"
        elif days_left <= 3:
            status = "urgent"
        elif days_left <= 15:
            status = "soon"
        else:
            status = "ok"
        norm_k = _norm_iccid(raw_k)
        masked = mask_iccid(raw_k)
        out.append({
            "key": masked,
            "iccid_masked": masked,
            "iccid_suffix": norm_k[-4:] if len(norm_k) >= 4 else "",
            "label": str(rec.get("label") or masked),
            "cycle_days": days,
            "last_activity": act_d.strftime("%Y-%m-%d"),
            "due_date": due_d.strftime("%Y-%m-%d"),
            "days_left": days_left,
            "status": status,
            "enabled": enabled,
            "note": str(rec.get("note") or ""),
        })
    out.sort(key=lambda x: (not x["enabled"], x["days_left"]))
    return out


def _keepalive_id(key, due, threshold):
    return hashlib.sha256(f"{key}:{due}:{threshold}".encode()).hexdigest()[:24]


def ack_keepalive_alert(alert, path=None, *, check_only=False):
    """仅确认仍属同一张卡、同一周期的通知，忽略已续期或删除的号码。"""
    target = path or DEFAULT_KEEPALIVE_FILE
    tag = str(alert.get("threshold") or "")
    with _store_file_lock(target):
        data = _load_json(target, {"cards": {}})
        for key, rec in data.get("cards", {}).items():
            if not rec.get("enabled", True):
                continue
            days = max(7, min(730, int(rec.get("cycle_days") or 180)))
            due = _parse_ymd(rec.get("last_activity") or "", date.today()) + timedelta(days=days)
            if _keepalive_id(key, due, tag) != alert.get("alert_id"):
                continue
            left = (due - date.today()).days
            if left != alert.get("days_left"):
                return False
            seen = list(rec.get("notified_thresholds") or [])
            if not check_only and tag not in seen:
                rec["notified_thresholds"] = (seen + [tag])[-12:]
                _atomic_write_json(target, data, mode=0o600)
            return True
    return False


def collect_due_keepalive_alerts(path: str = None, thresholds=KEEPALIVE_ALERT_THRESHOLDS, now_ts: float = None, mark=True) -> list:
    target = path or DEFAULT_KEEPALIVE_FILE
    with _store_file_lock(target):
        data = _load_json(target, {"cards": {}})
        cards = dict(data.get("cards") or {}) if isinstance(data, dict) else {}
        if not cards:
            return []
        today = datetime.fromtimestamp(now_ts).date() if now_ts is not None else date.today()
        today_s = today.strftime("%Y-%m-%d")
        sorted_ths = sorted(int(t) for t in (thresholds or KEEPALIVE_ALERT_THRESHOLDS))
        max_th = sorted_ths[-1] if sorted_ths else 15
        alerts = []
        dirty = False

        for raw_k, rec in cards.items():
            if not isinstance(rec, dict) or not rec.get("enabled", True):
                continue
            days = max(7, min(730, int(rec.get("cycle_days") or 180)))
            act_d = _parse_ymd(rec.get("last_activity") or "", today)
            due_d = act_d + timedelta(days=days)
            days_left = (due_d - today).days
            if days_left > max_th:
                continue
            if days_left <= 0:
                tag = f"overdue-{today_s}"
            else:
                hit_th = next((t for t in sorted_ths if days_left <= t), max_th)
                tag = str(hit_th)
            seen_tags = list(rec.get("notified_thresholds") or [])
            if tag in seen_tags:
                continue
            if mark:
                seen_tags.append(tag)
                rec["notified_thresholds"] = seen_tags[-12:]
                dirty = True

            masked = mask_iccid(raw_k)
            label = str(rec.get("label") or masked)
            due_s = due_d.strftime("%Y-%m-%d")
            if days_left <= 0:
                title = f"[保号已到期] {label}"
                body = f"卡片 {label} ({masked}) 保号周期 ({days} 天) 已于 {due_s} 到期，建议立即发一条短信或完成一次流量/拨号活跃。"
            else:
                title = f"[保号临期提醒] {label} 剩余 {days_left} 天"
                body = f"卡片 {label} ({masked}) 将于 {due_s} 到期（剩余 {days_left} 天），建议近期通过 VoWiFi 发送保号短信或打卡活跃。"
            alerts.append({
                "threshold": tag,
                "alert_id": _keepalive_id(raw_k, due_d, tag),
                "iccid_masked": masked,
                "label": label,
                "days_left": days_left,
                "due_date": due_s,
                "title": title,
                "body": body,
            })

        if dirty:
            _atomic_write_json(target, {"cards": cards}, mode=0o600)
        return alerts
