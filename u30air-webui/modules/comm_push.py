# -*- coding: utf-8 -*-
"""Dual-slot SMS read/send/delete & OTP extraction, USSD/voice call, Bark/Telegram/Webhook push & background watcher."""

COMM_PUSH_CONF_FILE = "/etc/mu300/webui-comm-push.json"
COMM_PUSH_SEEN_FILE = "/etc/mu300/webui-comm-seen.json"
COMM_EVENTS_FILE = "/run/mu300/webui-comm-events.json"
COMM_EVENTS_LOCK = threading.Lock()
RING_ALERT_DEBOUNCE_SEC = 25.0
SMS_PUSH_WINDOW_PER_SLOT = 100
SMS_PUSH_SEEN_LIMIT = 400


def extract_sms_otp(text):
    """智能提取短信中的 4~8 位数字或字母数字混合验证码（兼容 Vodafone/VOXI 等引号码）"""
    store_mod = _get_vowifi_helper("vowifi.sms_store")
    if store_mod is not None:
        return store_mod.extract_otp_code(text)
    msg = str(text or "")
    if not msg:
        return ""
    kw_re = re.compile(
        r"(?:验证码|校验码|动态码|确认码|安全码|认证码|随机码|口令|verification\s*code|security\s*code|auth\s*code|passcode|otp|code|pin)",
        re.IGNORECASE,
    )
    if not kw_re.search(msg):
        return ""
    # 优先匹配紧邻关键词前后的 4~8 位验证码
    near_patterns = [
        r"(?:验证码|校验码|动态码|确认码|安全码|认证码|随机码|code|otp|pin|passcode)(?:\s*(?:is|for|为|是))?[\s:：\-]*([0-9]{4,8})(?![0-9])",
        r"(?<![0-9])([0-9]{4,8})[\s,，。.)）]*(?:为|是)?(?:您的|本次|登录|注册|动态)?(?:验证码|校验码|动态码|确认码|verification\s*code|otp)",
    ]
    for pat in near_patterns:
        m = re.search(pat, msg, re.IGNORECASE)
        if m:
            cand = m.group(1)
            if not re.fullmatch(r"202[0-9]", cand):
                return cand
    # 兜底：移除 URL、手机号与日期后再寻找独立 4~8 位数字
    cleaned = re.sub(r"https?://\S+", " ", msg)
    cleaned = re.sub(r"(?<![0-9])1[3-9][0-9]{9}(?![0-9])", " ", cleaned)
    cleaned = re.sub(r"20[2-3][0-9][-/年.][0-1]?[0-9][-/月.][0-3]?[0-9]", " ", cleaned)
    for m in re.finditer(r"(?<![0-9.])([0-9]{4,8})(?![0-9]|\.[0-9])", cleaned):
        cand = m.group(1)
        if not re.fullmatch(r"202[0-9]", cand):
            return cand
    return ""


def list_slot_sms(slot_num=None):
    s_idx = get_active_sim_slot_idx() if slot_num is None else (1 if int(slot_num) == 2 else 0)
    sms_bin = "/opt/mu300/bin/sms"
    if not os.path.exists(sms_bin):
        return {"ok": 0, "error": "sms 工具未安装", "messages": []}
    if os.path.exists("/run/mu300/sim-switching"):
        return {"ok": 0, "slot": s_idx + 1, "busy": True, "error": "正在切换 SIM 卡，短信暂不可用", "messages": []}
    at_dir = "/run/mu300-at4" if s_idx == 1 else "/run/mu300-at"
    if s_idx == 1 and not os.path.exists(at_dir + "/cmd"):
        return {"ok": 0, "slot": 2, "busy": True, "error": "SIM 2 短信通道暂未就绪", "messages": []}
    env = dict(os.environ, MU300_SIM_SLOT=str(s_idx), MU300_AT_DIR=at_dir)
    try:
        proc = subprocess.run([sms_bin, "json"], capture_output=True, text=True, timeout=25, env=env)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "读取短信失败").strip()
            return {"ok": 0, "slot": s_idx + 1, "error": err, "messages": []}
        if os.path.exists("/run/mu300/sim-switching") or (s_idx == 1 and not os.path.exists(at_dir + "/cmd")):
            return {"ok": 0, "slot": s_idx + 1, "busy": True, "error": "卡槽状态已变化，请刷新重试", "messages": []}
        parsed = json.loads(proc.stdout or "{}")
        msgs = parsed.get("messages", []) if isinstance(parsed, dict) else (parsed if isinstance(parsed, list) else [])
        if not isinstance(msgs, list):
            msgs = []
        enriched = []
        for m in msgs:
            if not isinstance(m, dict):
                continue
            item = dict(m)
            idx_val = item.get("index")
            if "id" not in item and idx_val is not None:
                # 保持旧去重指纹稳定，删除时另传完整 index 数组。
                item["id"] = idx_val[0] if isinstance(idx_val, list) and idx_val else idx_val
            item["slot"] = s_idx + 1
            item["otp_code"] = extract_sms_otp(item.get("text", ""))
            enriched.append(item)
        enriched.sort(key=lambda x: str(x.get("time", "")), reverse=True)
        return {"ok": 1, "slot": s_idx + 1, "messages": enriched}
    except Exception as e:
        return {"ok": 0, "slot": s_idx + 1, "error": str(e), "messages": []}

_SMS_SEND_LOCK = threading.Lock()
_SMS_SEND_OPS = {}


def _send_sms_once(req, slot):
    # 不缓存号码和正文；相同编号的重试只查询原结果。
    op = str(req.get("operation_id") or "")
    payload = {"slot": slot, "number": req.get("number"), "text": req.get("text")}
    if not op:
        if req.get("query_only"):
            return {"ok": 0, "error": "缺少短信操作编号"}
        return run_mu300_api("sms.send", payload)
    if not re.fullmatch(r"[\w-]{8,80}", op):
        return {"ok": 0, "error": "无效的短信操作编号"}
    fp = hashlib.sha256(json.dumps([req.get("slot"), payload["number"], payload["text"]]).encode()).hexdigest()
    now = time.monotonic()
    with _SMS_SEND_LOCK:
        for key, entry in list(_SMS_SEND_OPS.items()):
            if entry["expires"] < now:
                del _SMS_SEND_OPS[key]
        old = _SMS_SEND_OPS.get(op)
        if old:
            if old["fp"] != fp:
                return {"ok": 0, "error": "短信操作编号与内容不匹配"}
            return old["result"]
        if req.get("query_only"):
            return {"ok": 0, "pending": True, "error": "原操作记录已失效，请核对收件方后再发起新短信"}
        if len(_SMS_SEND_OPS) >= 256:
            return {"ok": 0, "error": "发送操作过多，请稍后重试"}
        entry = {"fp": fp, "expires": now + 600, "result": {"ok": 0, "pending": True, "error": "短信发送结果待确认"}}
        _SMS_SEND_OPS[op] = entry
    try:
        result = run_mu300_api("sms.send", payload)
    except Exception:
        return entry["result"]
    if not result.get("ok") and re.search(r"time.?out|timed out|no confirmation|超时", str(result), re.I):
        return entry["result"]
    with _SMS_SEND_LOCK:
        entry["result"] = result
    return result


def _delete_slot_sms(req, slot):
    raw = req.get("id")
    if raw == "all":
        result = run_mu300_api("sms.delete", {"id": "all", "slot": slot})
        if result.get("ok"):
            after = list_slot_sms(slot)
            if not after.get("ok") or after.get("busy") or after.get("messages"):
                return {"ok": 0, "error": "未确认收件箱已清空，请刷新核对"}
        return result
    indices = [str(i) for i in (raw if isinstance(raw, list) else [raw])]
    if not indices or len(indices) > 255 or any(not re.fullmatch(r"[0-9]{1,6}", i) for i in indices):
        return {"ok": 0, "error": "无效的短信分片编号"}
    indices = list(dict.fromkeys(indices))

    def parts(item):
        val = item.get("index", item.get("id"))
        return {str(i) for i in (val if isinstance(val, list) else [val])}

    before = list_slot_sms(slot)
    if not before.get("ok") or before.get("busy") or not any(parts(m) == set(indices) for m in before["messages"]):
        return {"ok": 0, "error": "短信列表已变化或卡槽不可用，请刷新核对"}
    results = []
    for i in indices:
        r = run_mu300_api("sms.delete", {"id": i, "slot": slot})
        results.append({"id": i, "ok": int(bool(r.get("ok"))), "error": r.get("error", "")})
    after = list_slot_sms(slot)
    if not after.get("ok") or after.get("busy"):
        return {"ok": 0, "parts": results, "error": "删除结果待确认，请刷新短信列表"}
    remaining = set().union(*(parts(m) for m in after["messages"]))
    for item in results:
        if item["id"] in remaining:
            item.update(ok=0, error="分片仍存在")
    count = sum(item["ok"] for item in results)
    return {"ok": int(count == len(indices)), "parts": results,
            "error": "" if count == len(indices) else f"仅确认删除 {count}/{len(indices)} 个分片，请刷新核对"}


def load_comm_push_conf():
    default_cfg = {
        "enabled": False,
        "bark_url": "",
        "tg_bot_token": "",
        "tg_chat_id": "",
        "tg_api_base": "",
        "tg_bot_enabled": False,
        "webhook_url": "",
        "webhook_secret": "",
        "pushplus_token": "",
        "smtp_host": "",
        "smtp_port": 465,
        "smtp_user": "",
        "smtp_pass": "",
        "smtp_from": "",
        "smtp_to": "",
        "smtp_tls": "ssl",
        "keyword_blocklist": "",
        "push_sms": True,
        "push_calls": True,
        "auto_hangup_calls": False,
    }
    cfg = _load_json_dict(COMM_PUSH_CONF_FILE, default_cfg)
    for k, v in default_cfg.items():
        cfg.setdefault(k, v)
    return cfg

def _normalize_tg_api_base(raw):
    s = str(raw or "").strip().rstrip("/")
    if not s:
        return "", None
    if not s.startswith(("http://", "https://")) or re.search(r"\s", s) or len(s) > 200:
        return None, "Telegram API 反代地址需以 http:// 或 https:// 开头且不含空格"
    return s, None


def _mask_token_str(val):
    s = str(val or "").strip()
    if not s:
        return ""
    if len(s) > 12:
        return f"{s[:6]}••••{s[-4:]}"
    return "••••"

def get_comm_push_public_view():
    cfg = load_comm_push_conf()
    events = _load_json_dict(COMM_EVENTS_FILE, {"items": []}).get("items", [])
    def _mask_secret_url(u):
        s = str(u or "").strip()
        if not s:
            return ""
        try:
            p = urllib.parse.urlsplit(s)
            path_s = p.path or ""
            if len(path_s) > 10:
                path_s = path_s[:6] + "••••" + path_s[-4:]
            return f"{p.scheme}://{p.netloc}{path_s}"
        except Exception:
            return s[:12] + "••••"

    tok = str(cfg.get("tg_bot_token") or "").strip()
    pp_tok = str(cfg.get("pushplus_token") or "").strip()
    q_obj = _get_push_retry_queue()
    return {
        "ok": 1,
        "config": {
            "enabled": bool(cfg.get("enabled")),
            "bark_configured": bool(cfg.get("bark_url")),
            "bark_preview": _mask_secret_url(cfg.get("bark_url")),
            "tg_configured": bool(tok and cfg.get("tg_chat_id")),
            "tg_token_set": bool(tok),
            "tg_token_preview": _mask_token_str(tok),
            "tg_chat_id": str(cfg.get("tg_chat_id") or ""),
            "tg_api_base": str(cfg.get("tg_api_base") or ""),
            "tg_bot_enabled": bool(cfg.get("tg_bot_enabled", False)),
            "webhook_configured": bool(cfg.get("webhook_url")),
            "webhook_preview": _mask_secret_url(cfg.get("webhook_url")),
            "webhook_secret_set": bool(cfg.get("webhook_secret")),
            "pushplus_configured": bool(pp_tok),
            "pushplus_preview": _mask_token_str(pp_tok),
            "smtp_configured": bool(cfg.get("smtp_host") and cfg.get("smtp_to")),
            "smtp_host": str(cfg.get("smtp_host") or ""),
            "smtp_port": int(cfg.get("smtp_port") or 465),
            "smtp_user": str(cfg.get("smtp_user") or ""),
            "smtp_pass_set": bool(cfg.get("smtp_pass")),
            "smtp_from": str(cfg.get("smtp_from") or ""),
            "smtp_to": str(cfg.get("smtp_to") or ""),
            "smtp_tls": str(cfg.get("smtp_tls") or "ssl"),
            "keyword_blocklist": str(cfg.get("keyword_blocklist") or ""),
            "push_sms": bool(cfg.get("push_sms", True)),
            "push_calls": bool(cfg.get("push_calls", True)),
            "auto_hangup_calls": bool(cfg.get("auto_hangup_calls", False)),
        },
        "retry_queue": q_obj.stats() if q_obj else {"pending": 0, "max_items": 40, "last_error": ""},
        "watcher": dict(_COMM_METRICS),
        "tg_bot": _get_tg_bot_worker_state(),
        "events": events[:20] if isinstance(events, list) else [],
    }

def save_comm_push_conf(req_data):
    cfg = load_comm_push_conf()
    for bool_k in ("enabled", "push_sms", "push_calls", "auto_hangup_calls", "tg_bot_enabled"):
        if bool_k in req_data:
            cfg[bool_k] = bool(req_data[bool_k])
    if "bark_url" in req_data:
        v = str(req_data["bark_url"] or "").strip()
        if v == "" or v.startswith(("http://", "https://")):
            cfg["bark_url"] = v
        else:
            return {"ok": 0, "error": "Bark 地址需以 http:// 或 https:// 开头（例如 https://api.day.app/您的Key）"}
    if "tg_bot_token" in req_data:
        v = str(req_data["tg_bot_token"] or "").strip()
        if "••••" not in v:
            cfg["tg_bot_token"] = v
    if "tg_chat_id" in req_data:
        cfg["tg_chat_id"] = str(req_data["tg_chat_id"] or "").strip()[:192]
    if "tg_api_base" in req_data:
        tg_base_v, tg_base_err = _normalize_tg_api_base(req_data["tg_api_base"])
        if tg_base_err:
            return {"ok": 0, "error": tg_base_err}
        cfg["tg_api_base"] = tg_base_v
    if "webhook_url" in req_data:
        v = str(req_data["webhook_url"] or "").strip()
        if v == "" or v.startswith(("http://", "https://")):
            cfg["webhook_url"] = v
        else:
            return {"ok": 0, "error": "Webhook 地址需以 http:// 或 https:// 开头"}
    if "webhook_secret" in req_data:
        v = str(req_data["webhook_secret"] or "").strip()
        if "••••" not in v:
            cfg["webhook_secret"] = v[:128]
    if "pushplus_token" in req_data:
        v = str(req_data["pushplus_token"] or "").strip()
        if "••••" not in v:
            cfg["pushplus_token"] = v[:128]
    if "smtp_host" in req_data:
        cfg["smtp_host"] = str(req_data["smtp_host"] or "").strip()[:128]
    if "smtp_port" in req_data:
        try:
            sp = int(req_data["smtp_port"] or 465)
            if not (1 <= sp <= 65535):
                return {"ok": 0, "error": "SMTP 端口必须在 1~65535 之间"}
            cfg["smtp_port"] = sp
        except (TypeError, ValueError):
            return {"ok": 0, "error": "SMTP 端口格式无效"}
    if "smtp_tls" in req_data:
        tls_v = str(req_data["smtp_tls"] or "ssl").strip().lower()
        if tls_v not in ("ssl", "starttls", "none"):
            return {"ok": 0, "error": "SMTP 加密方式仅支持 ssl / starttls / none"}
        cfg["smtp_tls"] = tls_v
    for sk, max_l in (("smtp_user", 128), ("smtp_from", 128), ("smtp_to", 256), ("keyword_blocklist", 1024)):
        if sk in req_data:
            cfg[sk] = str(req_data[sk] or "").strip()[:max_l]
    if "smtp_pass" in req_data:
        v = str(req_data["smtp_pass"] or "")
        if "••••" not in v:
            cfg["smtp_pass"] = v[:128]

    if req_data.get("clear_bark"):
        cfg["bark_url"] = ""
    if req_data.get("clear_tg"):
        cfg["tg_bot_token"] = ""
        cfg["tg_chat_id"] = ""
        cfg["tg_api_base"] = ""
        cfg["tg_bot_enabled"] = False
    if req_data.get("clear_webhook"):
        cfg["webhook_url"] = ""
        cfg["webhook_secret"] = ""
    if req_data.get("clear_pushplus"):
        cfg["pushplus_token"] = ""
    if req_data.get("clear_smtp"):
        cfg["smtp_host"] = ""
        cfg["smtp_user"] = ""
        cfg["smtp_pass"] = ""
        cfg["smtp_from"] = ""
        cfg["smtp_to"] = ""
    _atomic_write_text(COMM_PUSH_CONF_FILE, json.dumps(cfg, ensure_ascii=False, indent=2), mode=0o600)
    _sync_tg_bot_worker()
    res = get_comm_push_public_view()
    res["msg"] = "通知推送与来电规则已保存"
    return res

def record_comm_event(kind, title, detail, ok=True):
    with COMM_EVENTS_LOCK:
        ev_dir = os.path.dirname(COMM_EVENTS_FILE)
        if ev_dir:
            os.makedirs(ev_dir, exist_ok=True)
        cur = _load_json_dict(COMM_EVENTS_FILE, {"items": []})
        items = cur.get("items") if isinstance(cur.get("items"), list) else []
        items.insert(0, {
            "time": time.strftime("%Y-%m-%d %H:%M:%S"),
            "kind": kind,
            "title": str(title)[:80],
            "detail": str(detail)[:160],
            "ok": bool(ok),
        })
        cur["items"] = items[:30]
        _atomic_write_text(COMM_EVENTS_FILE, json.dumps(cur, ensure_ascii=False), mode=0o600)

def _post_bytes_url(url, raw_bytes, headers=None, timeout=8):
    hdrs = {"Content-Type": "application/json; charset=utf-8", "User-Agent": "U30Air-WebUI/1.0"}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=raw_bytes, headers=hdrs, method="POST")
    ctx = ssl.create_default_context()
    with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
        return resp.status, resp.read(4096).decode("utf-8", errors="ignore")

def _post_json_url(url, payload, headers=None, timeout=8):
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    return _post_bytes_url(url, data, headers=headers, timeout=timeout)

def test_telegram_bot_conn(req_data=None):
    """验证 Telegram Bot Token 连通性（调用 getMe，绝不回显或泄漏明文 Token）"""
    data = req_data if isinstance(req_data, dict) else {}
    cfg = load_comm_push_conf()
    tok_in = str(data.get("tg_bot_token") or "").strip()
    if tok_in and "••••" not in tok_in:
        tok = tok_in
    else:
        tok = str(cfg.get("tg_bot_token") or "").strip()
    if not tok:
        return {"ok": 0, "error": "请先输入或保存 Telegram Bot Token"}

    if "tg_api_base" in data:
        api_base, err = _normalize_tg_api_base(data.get("tg_api_base"))
        if err:
            return {"ok": 0, "error": err}
    else:
        api_base, _ = _normalize_tg_api_base(cfg.get("tg_api_base"))
    base = api_base or "https://api.telegram.org"

    try:
        code, raw_body = _post_json_url(f"{base}/bot{tok}/getMe", {}, timeout=8)
        parsed = json.loads(raw_body or "{}")
        if not (200 <= code < 300) or not parsed.get("ok") or not isinstance(parsed.get("result"), dict):
            desc = str(parsed.get("description") or f"HTTP {code}").replace(tok, "<TOKEN>")
            return {"ok": 0, "error": f"Telegram Bot 返回异常: {desc[:100]}"}
        info = parsed["result"]
        uname = str(info.get("username") or "").strip()
        first_name = str(info.get("first_name") or "").strip()
        msg = f"Bot 连通正常: @{uname} ({first_name})" if uname else f"Bot 连通正常: {first_name or 'OK'}"
        return {
            "ok": 1,
            "bot_id": info.get("id"),
            "bot_username": uname,
            "bot_name": first_name,
            "api_base": base,
            "msg": msg,
        }
    except Exception as exc:
        err_s = str(exc).replace(tok, "<TOKEN>") if tok else str(exc)
        return {"ok": 0, "error": f"Telegram Bot 连接失败: {err_s[:100]}"}


_COMM_METRICS = {"last_round_ms": 0, "last_dispatch_ms": 0, "timeouts": 0}
_PUSH_RETRY_LOCK = threading.Lock()


def _push_allowed(cfg, category, meta):
    flag = {"sms": "push_sms", "call": "push_calls"}.get(category)
    if not cfg.get("enabled") or (flag and not cfg.get(flag, True)):
        return False
    if flag and (meta or {}).get("source") == "vowifi":
        mod = _get_vowifi_module()
        return bool(mod and mod.load_config().get(flag, True))
    return True


def dispatch_comm_push(title, body, category="sms", otp_code="", meta=None, force=False, _from_retry=False, only_channel=None, _target="", _background=False):
    """按接收目标投递，失败时仅为该目标创建重试项。"""
    started = time.monotonic()
    cfg = load_comm_push_conf()
    if not force and not _push_allowed(cfg, category, meta):
        return {"ok": 0, "skipped": True, "error": "总开关或该类通知未启用"}

    ch_aliases = {"tg": "telegram", "mail": "email", "smtp": "email", "wh": "webhook"}
    raw_ch = str(only_channel or "").strip().lower()
    target_ch = None if raw_ch in ("", "all") else ch_aliases.get(raw_ch, raw_ch)

    extra_mod = _get_vowifi_helper("vowifi.push_extra")
    if not force and extra_mod:
        hit_kw = extra_mod.is_blocked_by_keywords(title, body, cfg.get("keyword_blocklist", ""))
        if hit_kw:
            record_comm_event(category, f"[已过滤] {title}", f"命中屏蔽词: {hit_kw}", ok=True)
            return {"ok": 0, "skipped": True, "blocked_keyword": hit_kw}

    retry_q = _get_push_retry_queue()
    if not force and not _from_retry and retry_q:
        fp = retry_q.make_fingerprint(category, title, body)
        if retry_q.is_duplicate(fp):
            return {"ok": 0, "skipped": True, "dedup": True}
        if _background:
            retry_q.enqueue(category, title, body, otp_code=otp_code, meta=meta, immediate=True)
            return {"ok": 1, "queued": True}

    results = []
    targets = []

    def target_id(name, *parts):
        return hashlib.sha256(json.dumps([name, *parts]).encode()).hexdigest()[:24]

    def selected(key):
        return not _target or _target == key

    def record(name, key, ok, detail):
        targets.append({"channel": name.lower(), "target": key, "ok": bool(ok), "detail": detail})
        if not ok and re.search(r"time.?out|timed out|超时", detail, re.I):
            _COMM_METRICS["timeouts"] += 1

    bark_url = str(cfg.get("bark_url") or "").strip().rstrip("/")
    bark_id = target_id("bark", bark_url)
    if target_ch in (None, "bark") and bark_url and selected(bark_id):
        try:
            # 兼容 https://api.day.app/<device_key> 与直接传入 /push 端点
            p = urllib.parse.urlsplit(bark_url)
            segs = [x for x in (p.path or "").split("/") if x]
            if segs and segs[-1] == "push":
                target_u = bark_url
                b_payload = {"title": title, "body": body, "group": "U30Air"}
            elif segs:
                dev_key = segs[-1]
                base_path = "/" + "/".join(segs[:-1]) if len(segs) > 1 else ""
                target_u = f"{p.scheme}://{p.netloc}{base_path}/push"
                b_payload = {"device_key": dev_key, "title": title, "body": body, "group": "U30Air"}
            else:
                target_u = bark_url + "/push"
                b_payload = {"title": title, "body": body, "group": "U30Air"}
            if otp_code:
                b_payload["copy"] = otp_code
                b_payload["autoCopy"] = "1"
            code, _ = _post_json_url(target_u, b_payload, timeout=8)
            results.append(("Bark", 200 <= code < 300, f"HTTP {code}"))
        except Exception as e:
            results.append(("Bark", False, str(e).replace(bark_url, "<Bark>")[:80]))
        record("Bark", bark_id, *results[-1][1:])

    tg_tok = str(cfg.get("tg_bot_token") or "").strip()
    tg_chat = str(cfg.get("tg_chat_id") or "").strip()
    if target_ch in (None, "telegram") and tg_tok and tg_chat:
        chats = []
        for raw_cid in re.split(r"[\s,]+", tg_chat):
            cid = raw_cid.strip()
            if cid and cid not in chats:
                chats.append(cid)
            if len(chats) >= 5:
                break
        if chats:
            tg_base = _normalize_tg_api_base(cfg.get("tg_api_base"))[0] or "https://api.telegram.org"
            tg_u = f"{tg_base}/bot{tg_tok}/sendMessage"
            plain_text = f"📡 {title}\n\n{body}" + (f"\n\n🔑 验证码: {otp_code}" if otp_code else "")
            bot_mod = _get_vowifi_helper("vowifi.tg_bot")
            use_html = bool(bot_mod and hasattr(bot_mod, "format_push_message_html"))
            tg_text = bot_mod.format_push_message_html(title, body, category=category, otp_code=otp_code, meta=meta) if use_html else plain_text
            group = []
            for cid in chats:
                tg_id = target_id("telegram", tg_base, tg_tok, cid)
                if not selected(tg_id):
                    continue
                payload = {"chat_id": cid, "text": tg_text}
                if use_html:
                    payload.update(parse_mode="HTML", disable_web_page_preview=True)
                try:
                    try:
                        code, _ = _post_json_url(tg_u, payload, timeout=8)
                    except Exception as exc:
                        if not use_html or ("400" not in str(exc) and "parse entities" not in str(exc).lower()):
                            raise
                        code, _ = _post_json_url(tg_u, {"chat_id": cid, "text": plain_text}, timeout=8)
                    ok, detail = 200 <= code < 300, f"HTTP {code}"
                except Exception as exc:
                    ok, detail = False, str(exc).replace(tg_tok, "<TOKEN>")[:80]
                group.append(ok)
                record("Telegram", tg_id, ok, detail)
            if group:
                results.append(("Telegram", all(group), f"{sum(group)}/{len(group)} 会话成功"))

    pp_tok = str(cfg.get("pushplus_token") or "").strip()
    pp_id = target_id("pushplus", pp_tok)
    if target_ch in (None, "pushplus") and pp_tok and extra_mod and selected(pp_id):
        ok_pp, det_pp = extra_mod.send_pushplus(pp_tok, title, body, otp_code=otp_code, timeout=8.0)
        results.append(("PushPlus", ok_pp, det_pp))
        record("PushPlus", pp_id, ok_pp, det_pp)

    if target_ch in (None, "email") and cfg.get("smtp_host") and cfg.get("smtp_to") and extra_mod:
        group = []
        for recipient in dict.fromkeys(re.split(r"[,;\s]+", str(cfg["smtp_to"]).strip())):
            mail_id = target_id("email", cfg["smtp_host"], recipient)
            if not recipient or not selected(mail_id):
                continue
            ok, detail = extra_mod.send_smtp_email(dict(cfg, smtp_to=recipient), title, body, otp_code=otp_code, timeout=10.0)
            record("Email", mail_id, ok, detail)
            group.append(ok)
        if group:
            results.append(("Email", all(group), f"{sum(group)}/{len(group)} 收件人成功"))

    wh_url = str(cfg.get("webhook_url") or "").strip()
    wh_id = target_id("webhook", wh_url)
    if target_ch in (None, "webhook") and wh_url and selected(wh_id):
        try:
            wh_payload = {
                "event": category,
                "title": title,
                "body": body,
                "otp_code": otp_code,
                "meta": meta or {},
                "timestamp": int(time.time()),
            }
            raw_bytes = json.dumps(wh_payload, ensure_ascii=False).encode("utf-8")
            wh_hdrs = {}
            sec = str(cfg.get("webhook_secret") or "").strip()
            if sec:
                wh_hdrs["X-Webhook-Secret"] = sec
                if extra_mod:
                    wh_hdrs["X-Webhook-Signature-256"] = extra_mod.sign_webhook_hmac(sec, raw_bytes)
            code, _ = _post_bytes_url(wh_url, raw_bytes, headers=wh_hdrs, timeout=8)
            results.append(("Webhook", 200 <= code < 300, f"HTTP {code}"))
        except Exception as e:
            results.append(("Webhook", False, str(e).replace(wh_url, "<Webhook>")[:80]))
        record("Webhook", wh_id, *results[-1][1:])

    if not results:
        if target_ch:
            return {"ok": 0, "error": f"尚未配置 {target_ch} 推送通道，请先填写并保存"}
        return {"ok": 0, "error": "尚未配置任何推送通道（Bark / Telegram / PushPlus / Email / Webhook）"}

    all_ok = all(t["ok"] for t in targets)
    any_ok = any(t["ok"] for t in targets)
    summary = "；".join(f"{name}: {'成功' if ok_f else ('失败 ' + det)}" for name, ok_f, det in results)
    record_comm_event(category, title, summary, ok=all_ok)
    if not force and retry_q and (not _from_retry or not _target):
        for target in targets:
            if not target["ok"]:
                retry_q.enqueue(category, title, body, otp_code=otp_code, meta=meta or {},
                                error=target["detail"], target=target["target"], channel=target["channel"])
    if any_ok and category == "keepalive" and meta:
        store = _get_vowifi_helper("vowifi.sms_store")
        if store:
            store.ack_keepalive_alert(meta)
    _COMM_METRICS["last_dispatch_ms"] = int((time.monotonic() - started) * 1000)
    return {"ok": int(all_ok), "partial": any_ok and not all_ok, "summary": summary, "targets": targets,
            "channels": [{"name": n, "ok": o, "detail": d} for n, o, d in results]}


def get_call_status(slot_num=None):
    idx = get_active_sim_slot_idx() if slot_num is None else (1 if int(slot_num) == 2 else 0)
    ok_at, out = _slot_at(idx, "AT+CLCC", timeout=4)
    state_map = {"0": "通话中", "1": "保持中", "2": "拨号呼叫中", "3": "对方振铃中", "4": "来电振铃中", "5": "等待接听"}
    calls = []
    if not ok_at or "OK" not in out.splitlines():
        return {"ok": 0, "slot": idx + 1, "error": "当前通话状态未知，请稍后刷新", "calls": []}
    for line in out.splitlines():
        if not line.strip().startswith("+CLCC:"):
            continue
        m = re.match(r'\+CLCC:\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*"([^"]*)")?', line.strip())
        if not m:
            return {"ok": 0, "slot": idx + 1, "error": "通话状态无法解析，请再次确认", "calls": []}
        calls.append({
            "id": int(m.group(1)),
            "direction": "incoming" if m.group(2) == "1" else "outgoing",
            "state_code": int(m.group(3)),
            "state_text": state_map.get(m.group(3), "未知"),
            "mode": "voice" if m.group(4) == "0" else "other",
            "number": m.group(6) or "未知号码",
        })
    events = [
        e for e in (_load_json_dict(COMM_EVENTS_FILE, {"items": []}).get("items") or [])
        if isinstance(e, dict) and e.get("kind") in ("call", "dial")
    ]
    return {"ok": 1, "slot": idx + 1, "calls": calls, "recent_calls": events[:10]}

def dial_voice_call(number, slot_num=None):
    num = re.sub(r"[\s\-()]", "", str(number or ""))
    if not re.fullmatch(r"\+?[0-9*#]{2,24}", num):
        return {"ok": 0, "error": "号码格式无效（仅允许数字、+、*、#，长度 2~24 位）"}
    idx = get_active_sim_slot_idx() if slot_num is None else (1 if int(slot_num) == 2 else 0)
    _slot_at(idx, "AT+CLIP=1", timeout=3)
    ok_at, out = _slot_at(idx, f"ATD{num};", timeout=8)
    if not ok_at or ("ERROR" in out and "OK" not in out):
        return {"ok": 0, "error": out.splitlines()[-1] if out else "拨号指令未获响应"}
    record_comm_event("dial", f"SIM {idx + 1} 外呼保号", f"已拨打 {num}", ok=True)
    return {"ok": 1, "slot": idx + 1, "number": num, "msg": f"已通过 SIM {idx + 1} 发起信令语音呼叫: {num}"}

def send_call_dtmf(digits, slot_num=None):
    d_str = str(digits or "").strip().upper()
    if not re.fullmatch(r"[0-9A-D*#]{1,8}", d_str):
        return {"ok": 0, "error": "DTMF 按键仅支持 0-9、A-D、*、#"}
    idx = get_active_sim_slot_idx() if slot_num is None else (1 if int(slot_num) == 2 else 0)
    for ch in d_str:
        ok_at, out = _slot_at(idx, f'AT+VTS="{ch}"', timeout=4)
        if not ok_at:
            return {"ok": 0, "error": out or "发送 DTMF 失败"}
    return {"ok": 1, "digits": d_str}

def hangup_voice_call(slot_num=None):
    idx = get_active_sim_slot_idx() if slot_num is None else (1 if int(slot_num) == 2 else 0)
    for command in ("AT+CHUP", "ATH"):
        ok_at, out = _slot_at(idx, command, timeout=5)
        if ok_at and any(s.strip() in ("OK", "NO CARRIER") for s in out.splitlines()):
            status = get_call_status(idx + 1)
            if status.get("ok") and not status.get("calls"):
                return {"ok": 1, "msg": "已挂断当前通话"}
            break
    return {"ok": 0, "error": "未确认通话已结束，请立即刷新状态并检查是否需要再次挂断"}

def handle_sim_comm_api(method, req_data):
    """统一路由 Phase 1 新增的 SIM 双卡、蜂窝健康、短信 OTP 推送与语音信令 API"""
    req_data = req_data if isinstance(req_data, dict) else {}

    if method == "sim.overview":
        return get_sim_overview(refresh_active=bool(req_data.get("refresh")))
    if method == "sim.probe_slot":
        return probe_sim_slot(
            req_data.get("slot", 2),
            power_sim=bool(req_data.get("power_sim", True)),
            check_euicc=bool(req_data.get("check_euicc", True)),
        )
    if method == "sim.enable_live":
        ok_p, msg_p = ensure_dual_sim_brokers_ready(save_hot=True)
        return {"ok": 1 if ok_p else 0, "msg": "双卡在线热切守护已就绪" if ok_p else msg_p, "overview": get_sim_overview()}
    if method == "sim.switch":
        return start_live_sim_switch(
            req_data.get("slot", 1),
            wan_wait=req_data.get("wan_wait", 45),
            make_default=bool(req_data.get("make_default", False)),
            reason="manual",
        )
    if method == "sim.switch_status":
        return get_sim_switch_status()
    if method == "sim.flash_switch":
        return start_flash_switch(
            target_slot=req_data.get("slot", 2),
            duration_sec=req_data.get("duration_sec", 120),
            return_on_sms=bool(req_data.get("return_on_sms", True)),
            radio_only=bool(req_data.get("radio_only", True)),
        )
    if method == "sim.flash_cancel":
        FLASH_CANCEL_EVENT.set()
        return {"ok": 1, "msg": "已发送提前切回指令，正在恢复主流量卡..."}
    if method == "sim.card_save":
        return save_sim_card_profile(req_data)
    if method == "sim.set":
        return run_mu300_api("sim.select", req_data)

    if method == "cellular.health":
        return get_cellular_health()
    if method == "cellular.redial":
        return fast_cellular_redial()

    if method in ("sms.list", "sms.send", "sms.delete", "ussd.send", "ussd.cancel"):
        raw = req_data.get("slot")
        if raw is not None and str(raw) not in ("1", "2"):
            return {"ok": 0, "error": "无效的 SIM 卡槽"}
        slot = get_active_sim_slot_idx() + 1 if raw is None else int(raw)
        if method == "sms.send" and req_data.get("query_only"):
            return _send_sms_once(req_data, slot)
        if os.path.exists("/run/mu300/sim-switching") or (slot == 2 and not os.path.exists("/run/mu300-at4/cmd")):
            return {"ok": 0, "busy": True, "slot": slot, "error": f"SIM {slot} 通道暂未就绪"}
        if method == "sms.list":
            return list_slot_sms(slot)
        if method == "sms.send":
            return _send_sms_once(req_data, slot)
        if method == "sms.delete":
            result = _delete_slot_sms(req_data, slot)
            _CELLULAR_SMS_CACHE["time"] = 0.0
            return result
        return run_mu300_api(method, dict(req_data, slot=slot))
    if method in ("comm.push_get", "sms.push_get"):
        return get_comm_push_public_view()
    if method in ("comm.push_set", "sms.push_set"):
        return save_comm_push_conf(req_data)
    if method in ("comm.push_test", "sms.push_test"):
        return dispatch_comm_push(
            "U30 Air 通信中心推送测试",
            f"测试时间: {time.strftime('%Y-%m-%d %H:%M:%S')}\n当前主用卡槽: SIM {get_active_sim_slot_idx() + 1}",
            category="test",
            otp_code="864209",
            force=True,
            only_channel=req_data.get("channel"),
        )
    if method in ("comm.tg_test", "sms.tg_test"):
        return test_telegram_bot_conn(req_data)
    if method in ("comm.push_retry_now", "sms.push_retry_now"):
        attempted = _drain_push_retry_queue(force_all=True)
        res = get_comm_push_public_view()
        res["attempted"] = attempted
        res["msg"] = f"已触发重发 {attempted} 条待重试通知" if attempted else "当前重试队列为空"
        return res

    if method == "call.status":
        return get_call_status(req_data.get("slot"))
    if method == "call.dial":
        return dial_voice_call(req_data.get("number", ""), req_data.get("slot"))
    if method == "call.dtmf":
        return send_call_dtmf(req_data.get("digits", ""), req_data.get("slot"))
    if method == "call.hangup":
        return hangup_voice_call(req_data.get("slot"))

    return None


def _seen_sms_from_list(items, max_items=SMS_PUSH_SEEN_LIMIT):
    """构建保持插入顺序的短信指纹去重表，严格保留最新 max_items 条"""
    od = collections.OrderedDict()
    for raw in (items or []):
        k = str(raw or "").strip()
        if not k:
            continue
        if k in od:
            od.move_to_end(k)
        else:
            od[k] = None
    while len(od) > max_items:
        od.popitem(last=False)
    return od


def _seen_sms_add(seen_od, sig, max_items=SMS_PUSH_SEEN_LIMIT):
    """尝试登记新短信指纹：若已存在返回 False；若为新短信则追加并裁剪至最新 max_items 条返回 True"""
    k = str(sig or "").strip()
    if not k or k in seen_od:
        return False
    seen_od[k] = None
    while len(seen_od) > max_items:
        seen_od.popitem(last=False)
    return True


def _should_emit_ring_alert(ring_cache, slot_num, disp_num, now=None, window_sec=RING_ALERT_DEBOUNCE_SEC):
    """对同一卡槽/来电号码实施 25s 振铃推送防抖，避免单次 30s 振铃重复触发 3 次通知"""
    cur_now = float(time.time() if now is None else now)
    for rk, rts in list(ring_cache.items()):
        if (cur_now - float(rts)) > max(300.0, window_sec * 4):
            ring_cache.pop(rk, None)
    key = (int(slot_num), str(disp_num or "未知来电号码"))
    last_ts = ring_cache.get(key)
    if last_ts is not None and (cur_now - last_ts) < window_sec:
        return False
    if key[1] == "未知来电号码":
        slot_any_ts = ring_cache.get((int(slot_num), "__ANY__"))
        if slot_any_ts is not None and (cur_now - slot_any_ts) < window_sec:
            return False
    ring_cache[key] = cur_now
    ring_cache[(int(slot_num), "__ANY__")] = cur_now
    return True


_DELIVERY_WORKER = None


def _schedule_push_delivery():
    """单个按需工作线程复用持久化有界队列，不延误来电、切卡和配额检查。"""
    global _DELIVERY_WORKER
    if _DELIVERY_WORKER is not None and _DELIVERY_WORKER.is_alive():
        return
    q = _get_push_retry_queue()
    if not q or not load_comm_push_conf().get("enabled") or not q.due_items():
        return
    _DELIVERY_WORKER = threading.Thread(target=_drain_push_retry_queue, name="u30air-push", daemon=True)
    _DELIVERY_WORKER.start()


def start_comm_and_quota_watcher():
    """
    极轻量后台通信与配额守护线程 (零额外常驻进程):
    1. 实时监控 URC 日志中的来电 (+CLIP / RING) 与新短信提示 (+CMTI)，按策略自动拒接来电并防抖推送通知
    2. 新短信按触发卡槽独立读取并识别 4~8 位验证码推送到 Bark / Telegram / Webhook
    3. 检查当前 SIM 独立流量上限：若配置了 over_limit_action == 'switch_sim' 且达到 100%，校验副卡在位与配额后自动热切
    """
    def _watcher_loop():
        time.sleep(8)
        urc_offsets = {}
        clip_armed_slot = None
        last_sms_poll = 0.0
        last_quota_poll = 0.0
        last_keepalive_poll = 0.0
        failover_ctx = {"auto_switched": set(), "cooldown": {}, "pending": None}
        ring_debounce_cache = {}
        _sync_tg_bot_worker()

        # 指纹容量覆盖双卡扫描窗口，并为近期移出窗口的短信保留余量。
        seen_data = _load_json_dict(COMM_PUSH_SEEN_FILE, {"sms": []})
        seen_sms = _seen_sms_from_list(seen_data.get("sms") or [])
        if not seen_sms:
            init_msgs = list_slot_sms().get("messages") or []
            for m in reversed(init_msgs[:SMS_PUSH_WINDOW_PER_SLOT]):
                _seen_sms_add(seen_sms, f"{m.get('slot', 1)}:{m.get('id')}:{m.get('time')}")
            if seen_sms:
                _atomic_write_text(COMM_PUSH_SEEN_FILE, json.dumps({"sms": list(seen_sms.keys())}), mode=0o600)

        while True:
            time.sleep(10)
            round_start = time.time()
            try:
                if os.path.exists("/run/mu300/sim-switching") or FLASH_SWITCH_STATE.get("running"):
                    continue

                slot_idx = get_active_sim_slot_idx()
                if clip_armed_slot != slot_idx:
                    ok_clip, _ = _slot_at(slot_idx, "AT+CLIP=1", timeout=3)
                    if ok_clip:
                        clip_armed_slot = slot_idx

                # 1. 零 AT 开销增量扫描双卡槽独立内存 URC 日志 (/run/mu300-at*/urc/*.log)
                cmti_slots = set()
                now_scan = time.time()
                for s_i, urc_p in ((0, "/run/mu300-at/urc/stty_nr0.log"), (1, "/run/mu300-at4/urc/stty_nr3.log")):
                    if not os.path.exists(urc_p):
                        continue
                    st_sz = os.path.getsize(urc_p)
                    prev_off = urc_offsets.get(urc_p)
                    if prev_off is None:
                        urc_offsets[urc_p] = st_sz
                        continue
                    if st_sz < prev_off:
                        prev_off = 0
                    if st_sz == prev_off:
                        continue
                    with open(urc_p, "r", encoding="utf-8", errors="ignore") as uf:
                        uf.seek(prev_off)
                        chunk = uf.read(65536)
                        urc_offsets[urc_p] = uf.tell()
                    caller_num = ""
                    ring_seen = False
                    for raw_l in chunk.splitlines():
                        l = raw_l.strip()
                        if "+CMTI:" in l:
                            cmti_slots.add(s_i + 1)
                        elif l.startswith("+CLIP:"):
                            m_cl = re.search(r'\+CLIP:\s*"([^"]*)"', l)
                            if m_cl and m_cl.group(1):
                                caller_num = m_cl.group(1)
                            ring_seen = True
                        elif l == "RING":
                            ring_seen = True
                    if ring_seen:
                        p_cfg = load_comm_push_conf()
                        disp_num = caller_num or "未知来电号码"
                        hung = False
                        if p_cfg.get("auto_hangup_calls"):
                            hung = bool(hangup_voice_call(s_i + 1).get("ok"))
                        if _should_emit_ring_alert(ring_debounce_cache, s_i + 1, disp_num, now=now_scan):
                            act_str = "已自动挂断防打扰" if hung else ("挂断未确认" if p_cfg.get("auto_hangup_calls") else "正在振铃")
                            record_comm_event("call", f"SIM {s_i + 1} 来电: {disp_num}", act_str, ok=True)
                            if p_cfg.get("enabled") and p_cfg.get("push_calls", True):
                                dispatch_comm_push(
                                    f"[SIM {s_i + 1} 来电提醒] {disp_num}",
                                    f"来电号码: {disp_num}\n处理状态: {act_str}\n时间: {time.strftime('%Y-%m-%d %H:%M:%S')}",
                                    category="call", _background=True,
                                    meta={"slot": s_i + 1, "caller": disp_num, "auto_hung_up": hung},
                                )

                # 2. 新短信轮询与 Bark / TG / Webhook 推送 (URC 命中对应卡槽立即按槽读取，平时每 35s 巡检当前活动槽)
                now = time.time()
                p_cfg = load_comm_push_conf()
                slots_to_read = sorted(cmti_slots)
                if p_cfg.get("enabled") and p_cfg.get("push_sms", True) and (now - last_sms_poll >= 35):
                    last_sms_poll = now
                    if (slot_idx + 1) not in slots_to_read:
                        slots_to_read.append(slot_idx + 1)
                elif cmti_slots and (slot_idx + 1) in cmti_slots:
                    last_sms_poll = now

                if slots_to_read:
                    dirty_seen = False
                    for target_slot in slots_to_read:
                        sms_res = list_slot_sms(target_slot)
                        msgs = sms_res.get("messages") or []
                        for m in reversed(msgs[:SMS_PUSH_WINDOW_PER_SLOT]):
                            sig = f"{target_slot}:{m.get('id')}:{m.get('time')}"
                            if not _seen_sms_add(seen_sms, sig):
                                continue
                            dirty_seen = True
                            if p_cfg.get("enabled") and p_cfg.get("push_sms", True):
                                otp = m.get("otp_code") or extract_sms_otp(m.get("text", ""))
                                sender = m.get("sender") or "未知号码"
                                title = f"[SIM {target_slot} 新短信] {('验证码 ' + otp) if otp else ('来自 ' + sender)}"
                                body = f"发件人: {sender}\n时间: {m.get('time', '')}\n内容: {m.get('text', '')}"
                                dispatch_comm_push(title, body, category="sms", otp_code=otp, _background=True, meta={"slot": target_slot, "sender": sender})
                    if dirty_seen:
                        _atomic_write_text(COMM_PUSH_SEEN_FILE, json.dumps({"sms": list(seen_sms.keys())}), mode=0o600)

                # 3. 独立流量超额自动切换备用 SIM 卡巡检 (每 60s 一次，或存在待确认切卡结果时及时对账)
                if failover_ctx.get("pending") is not None or (now - last_quota_poll >= 60):
                    if now - last_quota_poll >= 60:
                        last_quota_poll = now
                    _check_and_trigger_quota_failover(slot_idx, failover_ctx, now=now)

                # 4. 消费 Phase 3 VoWiFi 守护进程产出的短信/来电推送队列
                _drain_vowifi_push_events()

                # 5. 推送失败退避重试与 6 小时保号周期到期巡检
                if not p_cfg.get("enabled"):
                    last_keepalive_poll = 0.0
                elif now - last_keepalive_poll >= 21600:
                    last_keepalive_poll = now
                    store_mod = _get_vowifi_helper("vowifi.sms_store")
                    if store_mod:
                        for al in store_mod.collect_due_keepalive_alerts(mark=False):
                            dispatch_comm_push(al["title"], al["body"], category="keepalive", meta=al, _background=True)
                _schedule_push_delivery()
            except Exception as e:
                print(f"[CommWatcher] {e}")
            finally:
                _COMM_METRICS["last_round_ms"] = int((time.time() - round_start) * 1000)

    threading.Thread(target=_watcher_loop, daemon=True).start()
