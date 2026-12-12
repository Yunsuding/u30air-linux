#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Pure-Python Google Gemini API client for transcribing recorded VoWiFi voice calls,
extracting spoken OTP codes, and translating into a user-configured target language.
Uses only Python stdlib (urllib.request / json / base64) and passes API key strictly via header.
"""

import base64
import json
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request

from vowifi.sms_store import extract_otp_code

DEFAULT_GEMINI_MODEL = "gemini-2.5-flash"
DEFAULT_GEMINI_API_BASE = "https://generativelanguage.googleapis.com"
DEFAULT_TARGET_LANG = "简体中文"
PRESET_TARGET_LANGS = ("简体中文", "繁體中文", "English", "日本語", "한국어", "none")

_MODEL_RE = re.compile(r"^[A-Za-z0-9._-]{2,80}$")
_AI_KEY_RE = re.compile(r"AIza[0-9A-Za-z_-]{12,}")
_QUERY_KEY_RE = re.compile(r"([?&]key=)[^&\s\"']+", re.I)

_MIME_BY_EXT = {
    ".wav": "audio/wav",
    ".amr": "audio/amr",
    ".awb": "audio/amr-wb",
    ".mp3": "audio/mp3",
    ".ogg": "audio/ogg",
    ".flac": "audio/flac",
}


def normalize_api_base(url: str) -> str:
    raw = str(url or DEFAULT_GEMINI_API_BASE).strip()
    if not raw:
        return DEFAULT_GEMINI_API_BASE
    if any(ch.isspace() for ch in raw):
        raise ValueError("Gemini API 地址不能包含空白字符")
    parsed = urllib.parse.urlparse(raw)
    if parsed.scheme.lower() not in ("https", "http") or not parsed.netloc:
        raise ValueError("Gemini API 地址需为合法的 https:// 或 http:// URL")
    return raw.rstrip("/")


def normalize_model(model: str) -> str:
    raw = str(model or DEFAULT_GEMINI_MODEL).strip()
    if raw.startswith("models/"):
        raw = raw[len("models/") :]
    if not raw:
        return DEFAULT_GEMINI_MODEL
    if not _MODEL_RE.match(raw):
        raise ValueError("Gemini 模型名称格式无效（例：gemini-2.5-flash）")
    return raw


def redact_gemini_secret(text: str, api_key: str = "") -> str:
    out = str(text or "")
    if api_key:
        out = out.replace(api_key, "****")
    out = _AI_KEY_RE.sub("AIza****", out)
    out = _QUERY_KEY_RE.sub(r"\1****", out)
    return out


def build_voice_prompt(target_lang: str = DEFAULT_TARGET_LANG) -> str:
    lang = str(target_lang or DEFAULT_TARGET_LANG).strip()
    if lang.lower() in ("none", "no", "off", "不翻译", "不翻译(仅原文)"):
        trans_rule = "Do not translate; set `translation` to an empty string \"\"."
    else:
        trans_rule = f"Translate the full meaning accurately into `{lang}` and put the translation in `translation`."

    return (
        "You are analyzing an inbound phone call audio recording that may contain an automated verification code (OTP) or voice message.\n"
        "Listen carefully to the audio and return ONLY a JSON object with these exact keys:\n"
        "- `transcript`: verbatim transcription in the original spoken language.\n"
        f"- `translation`: {trans_rule}\n"
        "- `otp_code`: the extracted numeric or alphanumeric verification code digits/characters concatenated cleanly (e.g. \"849201\"), or \"\" if no code was spoken.\n"
        "- `language`: detected spoken language name or BCP-47 tag (e.g. \"English\", \"Chinese\", \"Japanese\").\n"
        "- `summary`: a concise one-line summary in the translation target language (or original language if translation is disabled).\n"
        "If digits are spoken one by one or repeated for clarity, normalize them into a single clean `otp_code` string."
    )


def parse_gemini_json_response(raw_text: str) -> dict:
    txt = str(raw_text or "").strip()
    if txt.startswith("```"):
        txt = re.sub(r"^```(?:json)?\s*", "", txt, flags=re.I)
        txt = re.sub(r"\s*```$", "", txt)
        txt = txt.strip()
    parsed = None
    try:
        obj = json.loads(txt)
        if isinstance(obj, dict):
            parsed = obj
    except ValueError:
        m = re.search(r"\{.*\}", txt, re.S)
        if m:
            try:
                obj = json.loads(m.group(0))
                if isinstance(obj, dict):
                    parsed = obj
            except ValueError:
                parsed = None

    if parsed is None:
        return {
            "transcript": txt,
            "translation": "",
            "otp_code": extract_otp_code(txt),
            "language": "",
            "summary": "",
        }

    transcript = str(parsed.get("transcript") or "").strip()
    translation = str(parsed.get("translation") or "").strip()
    otp_raw = str(parsed.get("otp_code") or "").strip()
    otp_clean = re.sub(r"[\s-]+", "", otp_raw)
    if not re.fullmatch(r"[A-Za-z0-9]{4,12}", otp_clean) or not any(c.isdigit() for c in otp_clean):
        otp_clean = extract_otp_code(f"{transcript}\n{translation}")
    return {
        "transcript": transcript,
        "translation": translation,
        "otp_code": otp_clean,
        "language": str(parsed.get("language") or "").strip()[:48],
        "summary": str(parsed.get("summary") or "").strip()[:300],
    }


def _extract_candidate_text(resp_json: dict) -> str:
    candidates = resp_json.get("candidates") if isinstance(resp_json, dict) else None
    if not isinstance(candidates, list) or not candidates:
        return ""
    content = candidates[0].get("content") if isinstance(candidates[0], dict) else None
    parts = content.get("parts") if isinstance(content, dict) else None
    if not isinstance(parts, list):
        return ""
    texts = [str(p.get("text") or "") for p in parts if isinstance(p, dict) and p.get("text")]
    return "\n".join(texts).strip()


def test_gemini_connection(
    api_key: str,
    *,
    model: str = DEFAULT_GEMINI_MODEL,
    api_base: str = DEFAULT_GEMINI_API_BASE,
    timeout: float = 15.0,
) -> dict:
    key = str(api_key or "").strip()
    if not key:
        return {"ok": 0, "error": "请先填写 Gemini API Key"}
    try:
        base = normalize_api_base(api_base)
        mdl = normalize_model(model)
    except ValueError as exc:
        return {"ok": 0, "error": str(exc)}

    url = f"{base}/v1beta/models/{urllib.parse.quote(mdl, safe='._-')}"
    req = urllib.request.Request(
        url,
        headers={
            "x-goog-api-key": key,
            "Accept": "application/json",
        },
        method="GET",
    )
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=float(timeout or 15.0)) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        latency_ms = round((time.time() - t0) * 1000.0, 1)
        data = json.loads(raw) if raw else {}
        disp = str(data.get("displayName") or mdl)
        return {
            "ok": 1,
            "model": mdl,
            "display_name": disp,
            "latency_ms": latency_ms,
            "msg": f"Gemini API 连通正常 ({disp} · {latency_ms}ms)",
        }
    except urllib.error.HTTPError as exc:
        err_body = ""
        try:
            err_body = exc.read(512).decode("utf-8", errors="replace")
        except Exception:
            pass
        detail = redact_gemini_secret(err_body or str(exc.reason), key)
        return {"ok": 0, "error": f"Gemini HTTP {exc.code}: {detail[:180]}"}
    except Exception as exc:
        return {"ok": 0, "error": redact_gemini_secret(f"Gemini 连接失败: {exc}", key)[:180]}


def transcribe_audio_with_gemini(
    audio_path: str,
    api_key: str,
    *,
    model: str = DEFAULT_GEMINI_MODEL,
    target_lang: str = DEFAULT_TARGET_LANG,
    api_base: str = DEFAULT_GEMINI_API_BASE,
    mime_type: str = "",
    timeout: float = 45.0,
) -> dict:
    key = str(api_key or "").strip()
    if not key:
        return {"ok": 0, "error": "未配置 Gemini API Key"}
    if not audio_path or not os.path.isfile(audio_path):
        return {"ok": 0, "error": "录音文件不存在或已被清理"}
    try:
        base = normalize_api_base(api_base)
        mdl = normalize_model(model)
    except ValueError as exc:
        return {"ok": 0, "error": str(exc)}

    ext = os.path.splitext(audio_path)[1].lower()
    mime = str(mime_type or _MIME_BY_EXT.get(ext, "audio/wav"))
    try:
        with open(audio_path, "rb") as f:
            audio_b64 = base64.b64encode(f.read()).decode("ascii")
    except OSError as exc:
        return {"ok": 0, "error": f"读取录音文件失败: {exc}"}

    lang = str(target_lang or DEFAULT_TARGET_LANG).strip()[:40] or DEFAULT_TARGET_LANG
    payload = {
        "contents": [
            {
                "parts": [
                    {"text": build_voice_prompt(lang)},
                    {"inline_data": {"mime_type": mime, "data": audio_b64}},
                ]
            }
        ],
        "generationConfig": {
            "temperature": 0.1,
            "responseMimeType": "application/json",
        },
    }
    url = f"{base}/v1beta/models/{urllib.parse.quote(mdl, safe='._-')}:generateContent"
    body_bytes = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body_bytes,
        headers={
            "Content-Type": "application/json",
            "x-goog-api-key": key,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=float(timeout or 45.0)) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        resp_obj = json.loads(raw) if raw else {}
        cand_txt = _extract_candidate_text(resp_obj)
        if not cand_txt:
            return {"ok": 0, "error": "Gemini 未返回有效的音频识别文本"}
        parsed = parse_gemini_json_response(cand_txt)
        if lang.lower() in ("none", "no", "off", "不翻译", "不翻译(仅原文)"):
            parsed["translation"] = ""
        return {
            "ok": 1,
            "model": mdl,
            "target_lang": lang,
            "transcript": parsed["transcript"],
            "translation": parsed["translation"],
            "otp_code": parsed["otp_code"],
            "language": parsed["language"],
            "summary": parsed["summary"],
            "error": "",
        }
    except urllib.error.HTTPError as exc:
        err_body = ""
        try:
            err_body = exc.read(512).decode("utf-8", errors="replace")
        except Exception:
            pass
        detail = redact_gemini_secret(err_body or str(exc.reason), key)
        return {"ok": 0, "error": f"Gemini HTTP {exc.code}: {detail[:200]}"}
    except Exception as exc:
        return {"ok": 0, "error": redact_gemini_secret(f"Gemini 请求失败: {exc}", key)[:200]}
