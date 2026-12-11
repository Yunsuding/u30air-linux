#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Optional lightweight Telegram Bot command handler (getUpdates long polling).
Zero threads and zero network I/O when `tg_bot_enabled` is False.
Strictly restricts control to allowlisted `tg_chat_id` chats and enforces
2-step inline-keyboard confirmation for outbound SMS and eSIM profile switching.
"""

import json
import re
import secrets
import ssl
import threading
import time
import urllib.request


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

        self._lock = threading.Lock()
        self._stop_evt = threading.Event()
        self._thread = None
        self._pending = {}  # tok -> {"kind": str, "expires_at": float, ...}
        self._offset = 0
        self._last_poll_at = ""
        self._last_error = ""
        self._handled_count = 0

    @staticmethod
    def _allowed_chats(cfg: dict) -> set:
        raw = str((cfg or {}).get("tg_chat_id") or "")
        return {x.strip() for x in re.split(r"[\s,]+", raw) if x.strip()}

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
            alive = bool(self._thread and self._thread.is_alive())
            if want and not alive:
                self._stop_evt.clear()
                self._thread = threading.Thread(target=self._poll_loop, name="u30air-tg-bot", daemon=True)
                self._thread.start()
            elif not want and alive:
                self._stop_evt.set()

    def stop(self):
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
            chat_id = str(((msg.get("chat") or {}).get("id")) or ((cq.get("from") or {}).get("id")) or "")
            if not chat_id or chat_id not in allowed:
                return []
            cq_id = str(cq.get("id") or "")
            cdata = str(cq.get("data") or "")
            if cq_id:
                actions.append(("answerCallbackQuery", {"callback_query_id": cq_id}))
            actions.extend(self._handle_callback(chat_id, cdata, ts))
        elif "message" in update and isinstance(update["message"], dict):
            msg = update["message"]
            chat_id = str(((msg.get("chat") or {}).get("id")) or "")
            if not chat_id or chat_id not in allowed:
                return []
            text = str(msg.get("text") or "").strip()
            if text:
                actions.extend(self._handle_command(chat_id, text, ts))

        if actions:
            self._handled_count += 1
        if dispatch and token and actions:
            api_base = self._resolve_api_base(cfg)
            for meth, payload in actions:
                try:
                    self._api_call(token, meth, payload, timeout=12.0, api_base=api_base)
                except Exception as exc:
                    err_s = str(exc).replace(token, "<TOKEN>") if token else str(exc)
                    self._last_error = f"{meth}: {err_s[:100]}"
        return actions

    def _handle_command(self, chat_id: str, text: str, now: float) -> list:
        parts = text.split(None, 2)
        cmd = parts[0].split("@", 1)[0].lower()

        if cmd in ("/start", "/help"):
            help_txt = (
                "🤖 U30 Air 控制台 Bot 指令：\n"
                "/status — 查看 VoWiFi 注册与双卡状态\n"
                "/sms [数量] — 查看最近融合短信（默认 5 条）\n"
                "/send <号码> <内容> — 发送 VoWiFi 短信（需二次确认）\n"
                "/vowifi (或 /wfc) [status|on|off|restart] — 查看或启停 VoWiFi\n"
                "/esim — 查看卡 2 eSIM 列表并切号（需二次确认）\n"
                "/keepalive — 查看各卡保号到期倒计时"
            )
            return [("sendMessage", {"chat_id": chat_id, "text": help_txt})]

        if cmd == "/status":
            st_wrap = self.get_status_cb() or {}
            st = st_wrap.get("status") if isinstance(st_wrap.get("status"), dict) else st_wrap
            msg = (
                f"📶 VoWiFi: {st.get('state_label') or st.get('state') or 'unknown'}\n"
                f"运营商: {st.get('carrier') or '--'}\n"
                f"号码: {st.get('msisdn') or '--'}\n"
                f"路由: {st.get('route_mode') or '--'}\n"
                f"ePDG: {st.get('epdg_ip') or '--'}:{st.get('epdg_port') or '--'}\n"
                f"P-CSCF: {st.get('pcscf_ip') or '--'}\n"
                f"内网: {st.get('inner_ip4') or st.get('inner_ip6') or '--'}"
            )
            return [("sendMessage", {"chat_id": chat_id, "text": msg})]

        if cmd == "/sms":
            try:
                cnt = max(1, min(15, int(parts[1]))) if len(parts) > 1 else 5
            except ValueError:
                cnt = 5
            res = self.list_sms_cb(cnt) or {}
            items = (res.get("items") or res.get("messages") or [])[:cnt]
            if not items:
                return [("sendMessage", {"chat_id": chat_id, "text": "暂无短信或来电记录。"})]
            lines = [f"📬 最近 {len(items)} 条消息："]
            for it in items:
                otp_s = f" [OTP: {it['otp_code']}]" if it.get("otp_code") else ""
                lines.append(
                    f"• {it.get('time', '')} [{it.get('card_label') or 'SIM'} · {it.get('channel', 'vowifi')}] "
                    f"{it.get('peer', '')}{otp_s}\n  {str(it.get('text') or '')[:180]}"
                )
            return [("sendMessage", {"chat_id": chat_id, "text": "\n".join(lines)})]

        if cmd == "/send":
            if len(parts) < 3:
                return [("sendMessage", {"chat_id": chat_id, "text": "用法: /send +447xxxxxxxxx 短信内容"})]
            to_num = parts[1].strip()
            msg_body = parts[2].strip()
            if not re.fullmatch(r"\+?[0-9]{3,20}", to_num):
                return [("sendMessage", {"chat_id": chat_id, "text": "收件号码格式不合法（例：+447xxxxxxxxx）"})]
            if not (1 <= len(msg_body) <= 600):
                return [("sendMessage", {"chat_id": chat_id, "text": "短信长度需在 1~600 字之间"})]
            tok = self._register_pending({"kind": "send_sms", "to": to_num, "text": msg_body}, now=now)
            return [(
                "sendMessage",
                {
                    "chat_id": chat_id,
                    "text": f"确认通过 VoWiFi 发送短信？\n收件人: {to_num}\n内容: {msg_body}",
                    "reply_markup": {
                        "inline_keyboard": [[
                            {"text": "✅ 确认发送", "callback_data": f"cb:ok:{tok}"},
                            {"text": "❌ 取消", "callback_data": f"cb:no:{tok}"},
                        ]]
                    },
                },
            )]

        if cmd in ("/vowifi", "/wfc"):
            sub = parts[1].lower() if len(parts) > 1 else "status"
            act_map = {"on": "start", "start": "start", "off": "stop", "stop": "stop", "restart": "restart", "status": "status"}
            act = act_map.get(sub)
            if not act:
                return [("sendMessage", {"chat_id": chat_id, "text": "用法: /vowifi [status|on|off|restart]"})]
            res = self.control_vowifi_cb(act) or {}
            if res.get("ok"):
                st = res.get("status") if isinstance(res.get("status"), dict) else res
                txt = res.get("msg") or f"状态: {st.get('state_label') or st.get('state') or 'ok'}"
            else:
                txt = f"操作失败: {res.get('error') or '未知错误'}"
            return [("sendMessage", {"chat_id": chat_id, "text": txt})]

        if cmd == "/esim":
            ov = self.list_esim_cb() or {}
            profiles = ov.get("profiles") or []
            if not profiles:
                err = ov.get("error") or "卡 2 未检测到已写入的 eSIM 配置"
                return [("sendMessage", {"chat_id": chat_id, "text": err})]
            lines = ["💳 SIM 2 eSIM 号码列表："]
            kb = []
            for p in profiles[:10]:
                title = p.get("nickname") or p.get("provider") or p.get("profile_name") or p.get("iccid_masked") or "eSIM"
                flag = "🟢" if p.get("enabled") else "⚪"
                lines.append(f"{flag} {title} ({p.get('iccid_masked', '')})")
                if not p.get("enabled") and p.get("iccid"):
                    tok = self._register_pending({
                        "kind": "esim_pick",
                        "iccid": p.get("iccid", ""),
                        "isdp_aid": p.get("isdp_aid", ""),
                        "title": title,
                        "iccid_masked": p.get("iccid_masked", ""),
                    }, now=now)
                    kb.append([{"text": f"切换启用 {title}", "callback_data": f"cb:esim:{tok}"}])
            payload = {"chat_id": chat_id, "text": "\n".join(lines)}
            if kb:
                payload["reply_markup"] = {"inline_keyboard": kb}
            return [("sendMessage", payload)]

        if cmd == "/keepalive":
            items = self.list_keepalive_cb() or []
            if not items:
                return [("sendMessage", {"chat_id": chat_id, "text": "暂未配置任何卡片保号周期提醒。"})]
            lines = ["📅 保号倒计时："]
            for it in items:
                icon = "🔴" if it["days_left"] <= 3 else ("🟡" if it["days_left"] <= 15 else "🟢")
                lines.append(f"{icon} {it['label']} · 剩余 {it['days_left']} 天 (到期 {it['due_date']})")
            return [("sendMessage", {"chat_id": chat_id, "text": "\n".join(lines)})]

        return [("sendMessage", {"chat_id": chat_id, "text": "未知指令，发送 /help 查看可用命令。"})]

    def _handle_callback(self, chat_id: str, cdata: str, now: float) -> list:
        if cdata.startswith("cb:esim:"):
            tok = cdata[8:]
            item = self._pending.get(tok)
            if not item or item.get("kind") != "esim_pick" or now > float(item.get("expires_at") or 0):
                self._pending.pop(tok, None)
                return [("sendMessage", {"chat_id": chat_id, "text": "该切号选择已过期，请重新发送 /esim。"})]
            self._pending.pop(tok, None)
            tok2 = self._register_pending({
                "kind": "esim_enable",
                "iccid": item["iccid"],
                "isdp_aid": item.get("isdp_aid", ""),
                "title": item["title"],
                "iccid_masked": item.get("iccid_masked", ""),
            }, now=now)
            return [(
                "sendMessage",
                {
                    "chat_id": chat_id,
                    "text": f"确认将卡 2 切换启用为 {item['title']} ({item.get('iccid_masked', '')})？",
                    "reply_markup": {
                        "inline_keyboard": [[
                            {"text": "✅ 确认切号", "callback_data": f"cb:ok:{tok2}"},
                            {"text": "❌ 取消", "callback_data": f"cb:no:{tok2}"},
                        ]]
                    },
                },
            )]

        if cdata.startswith("cb:no:"):
            tok = cdata[6:]
            self._pending.pop(tok, None)
            return [("sendMessage", {"chat_id": chat_id, "text": "已取消该操作。"})]

        if cdata.startswith("cb:ok:"):
            tok = cdata[6:]
            item = self._pending.pop(tok, None)
            if not item or now > float(item.get("expires_at") or 0):
                return [("sendMessage", {"chat_id": chat_id, "text": "确认已过期或已处理，请重新发起指令。"})]
            kind = item.get("kind")
            if kind == "send_sms":
                res = self.send_sms_cb(item["to"], item["text"]) or {}
                txt = res.get("msg") if res.get("ok") else f"发送失败: {res.get('error') or '未知错误'}"
                return [("sendMessage", {"chat_id": chat_id, "text": txt})]
            if kind == "esim_enable":
                res = self.enable_esim_cb(item["iccid"], item.get("isdp_aid", "")) or {}
                txt = res.get("msg") if res.get("ok") else f"切号失败: {res.get('error') or '未知错误'}"
                return [("sendMessage", {"chat_id": chat_id, "text": txt})]

        return []

    def _poll_loop(self):
        while not self._stop_evt.is_set():
            cfg = self.get_config_cb() or {}
            if not self._should_run(cfg):
                break
            token = str(cfg.get("tg_bot_token") or "").strip()
            api_base = self._resolve_api_base(cfg)
            try:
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
                    uid = int(upd.get("update_id") or 0)
                    if uid >= self._offset:
                        self._offset = uid + 1
                    self.handle_update(upd, cfg=cfg, dispatch=True)
            except Exception as exc:
                err_s = str(exc).replace(token, "<TOKEN>") if token else str(exc)
                self._last_error = err_s[:120]
                if self._stop_evt.wait(5.0):
                    break
