#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Pure-Python VoWiFi RTP voice media negotiation, G.711/AMR decoding,
RFC 4733 DTMF generation, silence detection, and RAM-backed voicemail storage.
Zero external apt/pip dependencies (stdlib only).
"""

import math
import os
import re
import shutil
import socket
import struct
import subprocess
import threading
import time
import wave

VOICEMAIL_DIR = os.environ.get("MU300_VOWIFI_VOICEMAIL_DIR", "/run/mu300/voicemail")
VOICEMAIL_MAX_FILES = 10
VOICEMAIL_MAX_TOTAL_BYTES = 8 * 1024 * 1024
SAFE_RECORDING_ID_RE = re.compile(r"^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb)$")
SO_BINDTODEVICE = getattr(socket, "SO_BINDTODEVICE", 25)

MIME_BY_EXT = {
    ".wav": "audio/wav",
    ".amr": "audio/amr",
    ".awb": "audio/amr-wb",
}

# ITU-T G.711 lookup tables -> 16-bit signed linear PCM (little-endian)
def _build_ulaw_table() -> tuple:
    tbl = []
    for u in range(256):
        uv = (~u) & 0xFF
        sign = uv & 0x80
        exponent = (uv >> 4) & 0x07
        mantissa = uv & 0x0F
        mag = (((mantissa << 3) + 0x84) << exponent) - 0x84
        sample = -mag if sign else mag
        if sample > 32767:
            sample = 32767
        elif sample < -32768:
            sample = -32768
        tbl.append(sample)
    return tuple(tbl)


def _build_alaw_table() -> tuple:
    tbl = []
    for a in range(256):
        av = a ^ 0x55
        sign = av & 0x80
        av &= 0x7F
        exponent = av >> 4
        mantissa = av & 0x0F
        if exponent == 0:
            mag = (mantissa << 4) + 8
        else:
            mag = ((mantissa << 4) + 0x108) << (exponent - 1)
        sample = mag if sign else -mag
        if sample > 32767:
            sample = 32767
        elif sample < -32768:
            sample = -32768
        tbl.append(sample)
    return tuple(tbl)


_ULAW_TABLE = _build_ulaw_table()
_ALAW_TABLE = _build_alaw_table()
_ULAW_BYTES = tuple(struct.pack("<h", v) for v in _ULAW_TABLE)
_ALAW_BYTES = tuple(struct.pack("<h", v) for v in _ALAW_TABLE)

# RFC 4867 speech frame bit counts by FT (Mode)
_AMR_NB_BITS = {0: 95, 1: 103, 2: 118, 3: 134, 4: 148, 5: 159, 6: 204, 7: 244, 8: 39, 15: 0}
_AMR_WB_BITS = {0: 132, 1: 177, 2: 253, 3: 285, 4: 317, 5: 365, 6: 397, 7: 461, 8: 477, 9: 40, 15: 0}

_DTMF_CODES = {
    "0": 0, "1": 1, "2": 2, "3": 3, "4": 4,
    "5": 5, "6": 6, "7": 7, "8": 8, "9": 9,
    "*": 10, "#": 11, "A": 12, "B": 13, "C": 14, "D": 15,
}


def decode_pcmu(payload: bytes) -> bytes:
    """Decode ITU-T G.711 mu-law payload into signed 16-bit LE PCM."""
    return b"".join(_ULAW_BYTES[b] for b in payload)


def decode_pcma(payload: bytes) -> bytes:
    """Decode ITU-T G.711 A-law payload into signed 16-bit LE PCM."""
    return b"".join(_ALAW_BYTES[b] for b in payload)


def pcm_rms(pcm_s16le: bytes) -> float:
    """Compute RMS amplitude for 16-bit signed LE PCM."""
    n = len(pcm_s16le) // 2
    if n <= 0:
        return 0.0
    samples = struct.unpack(f"<{n}h", pcm_s16le[: n * 2])
    total_sq = sum(s * s for s in samples)
    return math.sqrt(total_sq / n)


def _read_bits_msb(data: bytes, bit_pos: int, count: int) -> tuple:
    val = 0
    total_bits = len(data) * 8
    if bit_pos + count > total_bits:
        raise ValueError("Truncated bit stream")
    for _ in range(count):
        byte_idx = bit_pos >> 3
        bit_off = 7 - (bit_pos & 7)
        val = (val << 1) | ((data[byte_idx] >> bit_off) & 1)
        bit_pos += 1
    return val, bit_pos


def depacketize_amr(payload: bytes, wideband: bool = False, octet_aligned: bool = True) -> tuple:
    """
    Extract RFC 4867 AMR/AMR-WB storage frames from one RTP payload.
    Returns (frames_bytes, has_speech_bool).
    """
    if not payload or len(payload) < 2:
        return b"", False
    bit_table = _AMR_WB_BITS if wideband else _AMR_NB_BITS
    sid_ft = 9 if wideband else 8
    frames_out = bytearray()
    has_speech = False

    if octet_aligned:
        idx = 1  # byte 0 is CMR(4) + reserved(4)
        toc_list = []
        while idx < len(payload):
            toc = payload[idx]
            idx += 1
            f_bit = (toc >> 7) & 1
            ft = (toc >> 3) & 0x0F
            q = (toc >> 2) & 1
            toc_list.append((ft, q))
            if f_bit == 0:
                break
        for ft, q in toc_list:
            nbits = bit_table.get(ft)
            if nbits is None:
                break
            nbytes = (nbits + 7) // 8
            if idx + nbytes > len(payload):
                break
            chunk = payload[idx : idx + nbytes]
            idx += nbytes
            if ft == 15:
                continue
            if ft < sid_ft:
                has_speech = True
            frames_out.append(((ft & 0x0F) << 3) | ((q & 1) << 2))
            frames_out.extend(chunk)
        return bytes(frames_out), has_speech

    # Bandwidth-efficient mode
    bit_pos = 4  # skip 4-bit CMR
    toc_list = []
    try:
        while True:
            f_bit, bit_pos = _read_bits_msb(payload, bit_pos, 1)
            ft, bit_pos = _read_bits_msb(payload, bit_pos, 4)
            q, bit_pos = _read_bits_msb(payload, bit_pos, 1)
            toc_list.append((ft, q))
            if f_bit == 0:
                break
        for ft, q in toc_list:
            nbits = bit_table.get(ft)
            if nbits is None:
                break
            packed = bytearray((nbits + 7) // 8)
            for bi in range(nbits):
                b, bit_pos = _read_bits_msb(payload, bit_pos, 1)
                if b:
                    packed[bi >> 3] |= 1 << (7 - (bi & 7))
            if ft == 15:
                continue
            if ft < sid_ft:
                has_speech = True
            frames_out.append(((ft & 0x0F) << 3) | ((q & 1) << 2))
            frames_out.extend(packed)
    except ValueError:
        pass
    return bytes(frames_out), has_speech


def parse_sdp_audio(sdp_data) -> dict:
    """Parse remote SDP offer/answer for m=audio connection, ports, codecs and SRTP."""
    text = sdp_data.decode("utf-8", errors="replace") if isinstance(sdp_data, (bytes, bytearray)) else str(sdp_data or "")
    session_ip = ""
    session_ip_ver = 4
    in_audio = False
    remote_port = 0
    proto = "RTP/AVP"
    fmt_list = []
    media_ip = ""
    media_ip_ver = 4
    rtpmap = {}
    fmtp = {}
    srtp_detected = False

    def _parse_c_line(val: str):
        parts = val.strip().split()
        if len(parts) >= 3 and parts[0].upper() == "IN":
            ver = 6 if parts[1].upper() == "IP6" else 4
            addr = parts[2].split("/", 1)[0].strip()
            return ver, addr
        return None, ""

    for raw_ln in text.splitlines():
        line = raw_ln.strip()
        if not line or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k == "c":
            ver, addr = _parse_c_line(v)
            if addr:
                if in_audio:
                    media_ip = addr
                    media_ip_ver = ver
                elif not session_ip:
                    session_ip = addr
                    session_ip_ver = ver
        elif k == "m":
            parts = v.split()
            if parts and parts[0].lower() == "audio" and len(parts) >= 4:
                in_audio = True
                try:
                    remote_port = int(parts[1].split("/", 1)[0])
                except ValueError:
                    remote_port = 0
                proto = parts[2]
                if "SAVP" in proto.upper():
                    srtp_detected = True
                fmt_list = parts[3:]
            else:
                in_audio = False
        elif k == "a" and in_audio:
            low = v.lower()
            if low.startswith("crypto:"):
                srtp_detected = True
            elif low.startswith("rtpmap:"):
                m_rt = re.match(r"rtpmap:(\d+)\s+([A-Za-z0-9_.-]+)/(\d+)", v, re.I)
                if m_rt:
                    pt = int(m_rt.group(1))
                    rtpmap[pt] = (m_rt.group(2).upper(), int(m_rt.group(3)))
            elif low.startswith("fmtp:"):
                m_fm = re.match(r"fmtp:(\d+)\s+(.*)$", v, re.I)
                if m_fm:
                    fmtp[int(m_fm.group(1))] = m_fm.group(2).strip()

    static_defaults = {
        0: ("PCMU", 8000),
        8: ("PCMA", 8000),
        9: ("G722", 8000),
    }
    codecs = []
    tel_events = []
    for fmt_s in fmt_list:
        try:
            pt = int(fmt_s)
        except ValueError:
            continue
        name, clock = rtpmap.get(pt) or static_defaults.get(pt, (f"PT{pt}", 8000))
        entry = {
            "pt": pt,
            "name": name,
            "clock": clock,
            "fmtp": fmtp.get(pt, ""),
        }
        if name.upper() == "TELEPHONE-EVENT":
            tel_events.append(entry)
        else:
            codecs.append(entry)

    remote_ip = media_ip or session_ip
    ip_version = media_ip_ver if media_ip else session_ip_ver
    summary = ", ".join(f"{c['name']}/{c['clock']}(pt={c['pt']})" for c in codecs[:6]) or "none"
    return {
        "remote_ip": remote_ip,
        "ip_version": ip_version,
        "remote_port": remote_port,
        "proto": proto,
        "media_supported": proto.upper() == "RTP/AVP" and not srtp_detected,
        "srtp_detected": srtp_detected,
        "codecs": codecs,
        "tel_events": tel_events,
        "summary": summary,
    }


def select_audio_codec(offer: dict) -> tuple:
    """
    Pick best supported codec from parsed SDP offer.
    Preference: PCMU -> PCMA -> AMR -> AMR-WB (preferring octet-align=1 for AMR).
    Returns (chosen_codec_dict_or_None, tel_event_pt_or_None).
    """
    if not (offer or {}).get("media_supported", True):
        return None, None
    codecs = list((offer or {}).get("codecs") or ())
    tel_events = list((offer or {}).get("tel_events") or ())

    def _amr_score(c: dict) -> tuple:
        fm = str(c.get("fmtp") or "").lower()
        oa = 0 if "octet-align=1" in fm else 1
        return (oa, int(c.get("pt") or 999))

    chosen = None
    for target_name in ("PCMU", "PCMA", "AMR", "AMR-WB"):
        matches = [c for c in codecs if str(c.get("name") or "").upper() == target_name]
        if matches:
            if target_name in ("AMR", "AMR-WB"):
                matches.sort(key=_amr_score)
            chosen = dict(matches[0])
            break

    if chosen is None:
        return None, None

    tel_pt = None
    for te in tel_events:
        if int(te.get("clock") or 0) == int(chosen.get("clock") or 8000):
            tel_pt = int(te["pt"])
            break
    if tel_pt is None and tel_events:
        tel_pt = int(tel_events[0]["pt"])
    return chosen, tel_pt


def build_sdp_answer(local_ip: str, local_port: int, chosen: dict, tel_event_pt=None, session_id: int = None) -> bytes:
    """Build RFC 4566 SDP answer accepting chosen audio codec (+ optional telephone-event)."""
    is_v6 = ":" in str(local_ip or "")
    ip_type = "IP6" if is_v6 else "IP4"
    sid = int(session_id if session_id is not None else time.time())
    pt = int(chosen["pt"])
    name = str(chosen["name"]).upper()
    clock = int(chosen.get("clock") or (16000 if name == "AMR-WB" else 8000))
    pts = [str(pt)]
    if tel_event_pt is not None:
        pts.append(str(int(tel_event_pt)))

    lines = [
        "v=0",
        f"o=u30air {sid} {sid} IN {ip_type} {local_ip}",
        "s=U30Air-VoWiFi",
        f"c=IN {ip_type} {local_ip}",
        "t=0 0",
        f"m=audio {int(local_port)} RTP/AVP {' '.join(pts)}",
        f"a=rtpmap:{pt} {name}/{clock}",
    ]
    fmtp_val = str(chosen.get("fmtp") or "").strip()
    if name in ("AMR", "AMR-WB"):
        m_oa = re.search(r"octet-align=([01])", fmtp_val, re.I)
        oa_str = f"octet-align={m_oa.group(1)}" if m_oa else "octet-align=0"
        lines.append(f"a=fmtp:{pt} {oa_str}")
    elif fmtp_val:
        lines.append(f"a=fmtp:{pt} {fmtp_val}")
    if tel_event_pt is not None:
        lines.append(f"a=rtpmap:{int(tel_event_pt)} telephone-event/{clock}")
        lines.append(f"a=fmtp:{int(tel_event_pt)} 0-15")
    lines.extend(["a=ptime:20", "a=sendrecv"])
    return ("\r\n".join(lines) + "\r\n").encode("utf-8")


def parse_rtp_packet(data: bytes):
    """Parse minimal RFC 3550 RTP packet header & payload."""
    if not data or len(data) < 12:
        return None
    b0, b1, seq, ts, ssrc = struct.unpack("!BBHII", data[:12])
    version = (b0 >> 6) & 0x03
    if version != 2:
        return None
    padding = (b0 >> 5) & 1
    extension = (b0 >> 4) & 1
    cc = b0 & 0x0F
    off = 12 + cc * 4
    if off > len(data):
        return None
    if extension:
        if off + 4 > len(data):
            return None
        ext_len_words = struct.unpack("!HH", data[off : off + 4])[1]
        off += 4 + ext_len_words * 4
        if off > len(data):
            return None
    end = len(data)
    if padding:
        pad_len = data[-1]
        if pad_len == 0 or off + pad_len > end:
            return None
        end -= pad_len
    return {
        "pt": b1 & 0x7F,
        "marker": bool(b1 & 0x80),
        "seq": seq,
        "ts": ts,
        "ssrc": ssrc,
        "payload": data[off:end],
    }


def build_rfc4733_dtmf_packets(
    digit: str,
    pt: int,
    seq_start: int,
    ts: int,
    ssrc: int,
    duration_ticks: int = 1600,
) -> list:
    """Build RFC 4733 telephone-event packets (start + hold + 3x end-bit)."""
    code = _DTMF_CODES.get(str(digit or "").upper())
    if code is None:
        return []
    pkts = []
    seq = int(seq_start) & 0xFFFF
    # 3 active steps + 3 redundant end packets
    steps = (
        (True, False, 160),
        (False, False, 640),
        (False, False, 1280),
        (False, True, duration_ticks),
        (False, True, duration_ticks),
        (False, True, duration_ticks),
    )
    for marker, end_bit, dur in steps:
        b1 = (0x80 if marker else 0x00) | (int(pt) & 0x7F)
        hdr = struct.pack("!BBHII", 0x80, b1, seq, ts & 0xFFFFFFFF, ssrc & 0xFFFFFFFF)
        eb_vol = (0x80 if end_bit else 0x00) | 10  # volume = -10 dBm0
        evt = struct.pack("!BBH", code & 0xFF, eb_vol, dur & 0xFFFF)
        pkts.append(hdr + evt)
        seq = (seq + 1) & 0xFFFF
    return pkts


def write_wav_file(path: str, pcm_s16le: bytes, sample_rate: int = 8000) -> int:
    """Write mono 16-bit PCM WAV file and set mode 0600."""
    abs_path = os.path.abspath(path)
    parent = os.path.dirname(abs_path)
    if parent:
        os.makedirs(parent, mode=0o700, exist_ok=True)
    with wave.open(abs_path, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(int(sample_rate or 8000))
        wf.writeframes(pcm_s16le)
    try:
        os.chmod(abs_path, 0o600)
    except OSError:
        pass
    return os.path.getsize(abs_path)


def write_amr_file(path: str, frames_bytes: bytes, wideband: bool = False) -> int:
    """Write RFC 4867 .amr or .awb storage container and set mode 0600."""
    abs_path = os.path.abspath(path)
    parent = os.path.dirname(abs_path)
    if parent:
        os.makedirs(parent, mode=0o700, exist_ok=True)
    magic = b"#!AMR-WB\n" if wideband else b"#!AMR\n"
    with open(abs_path, "wb") as f:
        f.write(magic)
        f.write(frames_bytes)
    try:
        os.chmod(abs_path, 0o600)
    except OSError:
        pass
    return os.path.getsize(abs_path)


def maybe_transcode_amr_to_wav(amr_path: str, wav_path: str) -> bool:
    """Optionally transcode AMR/AMR-WB to WAV if ffmpeg or sox is installed on host."""
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        try:
            proc = subprocess.run(
                [ffmpeg, "-y", "-v", "error", "-i", amr_path, "-ac", "1", "-ar", "16000", wav_path],
                capture_output=True,
                timeout=15,
            )
            if proc.returncode == 0 and os.path.isfile(wav_path) and os.path.getsize(wav_path) > 44:
                try:
                    os.chmod(wav_path, 0o600)
                except OSError:
                    pass
                return True
        except (OSError, subprocess.TimeoutExpired):
            pass
    sox = shutil.which("sox")
    if sox:
        try:
            proc = subprocess.run(
                [sox, amr_path, "-c", "1", "-r", "16000", wav_path],
                capture_output=True,
                timeout=15,
            )
            if proc.returncode == 0 and os.path.isfile(wav_path) and os.path.getsize(wav_path) > 44:
                try:
                    os.chmod(wav_path, 0o600)
                except OSError:
                    pass
                return True
        except (OSError, subprocess.TimeoutExpired):
            pass
    return False


def ensure_voicemail_dir(voicemail_dir: str = VOICEMAIL_DIR) -> str:
    os.makedirs(voicemail_dir, mode=0o700, exist_ok=True)
    try:
        os.chmod(voicemail_dir, 0o700)
    except OSError:
        pass
    return voicemail_dir


def prune_voicemail_dir(
    voicemail_dir: str = VOICEMAIL_DIR,
    max_files: int = VOICEMAIL_MAX_FILES,
    max_bytes: int = VOICEMAIL_MAX_TOTAL_BYTES,
):
    """Evict oldest voicemail recordings in RAM once count or total bytes exceed caps."""
    if not os.path.isdir(voicemail_dir):
        return
    entries = []
    for name in os.listdir(voicemail_dir):
        if not SAFE_RECORDING_ID_RE.match(name):
            continue
        fp = os.path.join(voicemail_dir, name)
        if not os.path.isfile(fp):
            continue
        try:
            st = os.stat(fp)
            entries.append((st.st_mtime, st.st_size, fp))
        except OSError:
            continue
    # Oldest first
    entries.sort(key=lambda item: item[0])
    total_bytes = sum(item[1] for item in entries)
    while entries and (len(entries) > max_files or total_bytes > max_bytes):
        _mtime, sz, fp = entries.pop(0)
        try:
            os.unlink(fp)
            total_bytes -= sz
        except OSError:
            pass


def resolve_recording_path(audio_id: str, voicemail_dir: str = VOICEMAIL_DIR) -> tuple:
    """Validate audio_id against traversal and return (real_path_or_None, mime_type)."""
    aid = str(audio_id or "").strip()
    if not SAFE_RECORDING_ID_RE.match(aid):
        return None, ""
    base_real = os.path.realpath(voicemail_dir)
    cand = os.path.realpath(os.path.join(base_real, aid))
    if not (cand == base_real or cand.startswith(base_real + os.sep)):
        return None, ""
    if not os.path.isfile(cand):
        return None, ""
    ext = os.path.splitext(aid)[1].lower()
    return cand, MIME_BY_EXT.get(ext, "application/octet-stream")


class RtpCallRecorder:
    """Non-blocking UDP RTP recorder with silence auto-hangup and optional RFC 4733 DTMF."""

    MAX_PACKETS = 5000
    MAX_RAW_BYTES = 4 * 1024 * 1024

    def __init__(self, local_ip: str, ifname: str = ""):
        self.local_ip = str(local_ip)
        self.ifname = str(ifname or "")
        self.is_v6 = ":" in self.local_ip
        af = socket.AF_INET6 if self.is_v6 else socket.AF_INET
        sock = socket.socket(af, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        except OSError:
            pass
        if os.name != "nt" and self.ifname and self.local_ip not in ("127.0.0.1", "::1"):
            try:
                sock.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, self.ifname.encode("ascii") + b"\x00")
            except OSError:
                pass
        sock.bind((self.local_ip, 0))
        sock.settimeout(0.25)
        self.sock = sock
        self.local_port = sock.getsockname()[1]

        self._lock = threading.Lock()
        self._stop_evt = threading.Event()
        self._thread = None
        self._chosen = {}
        self._remote = None
        self._tel_pt = None
        self._packets = {}  # unwrapped_seq -> payload
        self._raw_bytes = 0
        self._base_seq = None
        self._wrap_epochs = 0
        self._last_raw_seq = None
        self._tx_seq = 100
        self._tx_ts = 1600
        self._tx_ssrc = int(time.time() * 1000) & 0xFFFFFFFF

    def _send_keepalive_rtp(self, chosen: dict):
        if not self.sock or not self._remote or not self._remote[0] or not self._remote[1]:
            return
        pt = int(chosen.get("pt") or 0) & 0x7F
        name = str(chosen.get("name") or "PCMU").upper()
        if name == "PCMU":
            silent = b"\xFF" * 160
        elif name == "PCMA":
            silent = b"\xD5" * 160
        else:
            silent = b"\x00" * 4
        for idx in range(2):
            hdr = struct.pack(
                "!BBHII",
                0x80,
                (0x80 if idx == 0 else 0x00) | pt,
                self._tx_seq & 0xFFFF,
                self._tx_ts & 0xFFFFFFFF,
                self._tx_ssrc,
            )
            try:
                self.sock.sendto(hdr + silent, self._remote)
            except OSError:
                break
            self._tx_seq = (self._tx_seq + 1) & 0xFFFF
            self._tx_ts = (self._tx_ts + 160) & 0xFFFFFFFF

    def send_dtmf(self, digits: str):
        if not self.sock or self._tel_pt is None or not self._remote:
            return
        for ch in str(digits or "").upper():
            pkts = build_rfc4733_dtmf_packets(ch, self._tel_pt, self._tx_seq, self._tx_ts, self._tx_ssrc)
            if not pkts:
                continue
            for p in pkts:
                try:
                    self.sock.sendto(p, self._remote)
                except OSError:
                    return
                time.sleep(0.02)
            self._tx_seq = (self._tx_seq + len(pkts)) & 0xFFFF
            self._tx_ts = (self._tx_ts + 1600) & 0xFFFFFFFF
            time.sleep(0.08)

    def _unwrap_seq(self, raw_seq: int) -> int:
        if self._last_raw_seq is None:
            self._last_raw_seq = raw_seq
            self._base_seq = raw_seq
            return raw_seq
        diff = raw_seq - self._last_raw_seq
        if diff < -32768:
            self._wrap_epochs += 1
        elif diff > 32768 and self._wrap_epochs > 0:
            self._wrap_epochs -= 1
        self._last_raw_seq = raw_seq
        return self._wrap_epochs * 65536 + raw_seq

    def start(
        self,
        remote_ip: str,
        remote_port: int,
        chosen: dict,
        *,
        tel_event_pt=None,
        max_duration: float = 35.0,
        silence_hangup: float = 5.0,
        auto_dtmf: str = "",
        auto_dtmf_delay: float = 3.0,
        on_auto_stop=None,
    ):
        self._chosen = dict(chosen or {})
        self._remote = (str(remote_ip), int(remote_port)) if remote_ip and remote_port else None
        self._tel_pt = tel_event_pt
        self._stop_evt.clear()
        self._send_keepalive_rtp(self._chosen)

        def _rx_worker():
            started_at = time.time()
            last_speech_at = None
            speech_pkts = 0
            dtmf_sent = False
            target_pt = int(self._chosen.get("pt") or 0)
            codec_name = str(self._chosen.get("name") or "PCMU").upper()
            fmtp_str = str(self._chosen.get("fmtp") or "").lower()
            oa = "octet-align=1" in fmtp_str
            wb = codec_name == "AMR-WB"

            while not self._stop_evt.is_set():
                now = time.time()
                elapsed = now - started_at
                if max_duration > 0 and elapsed >= max_duration:
                    if on_auto_stop:
                        on_auto_stop("max_duration")
                    break
                if (
                    auto_dtmf
                    and not dtmf_sent
                    and self._tel_pt is not None
                    and elapsed >= max(0.2, float(auto_dtmf_delay or 3.0))
                ):
                    dtmf_sent = True
                    self.send_dtmf(auto_dtmf)

                try:
                    raw, _addr = self.sock.recvfrom(4096)
                except socket.timeout:
                    if (
                        silence_hangup > 0
                        and last_speech_at is not None
                        and speech_pkts >= 20
                        and (time.time() - last_speech_at) >= silence_hangup
                    ):
                        if on_auto_stop:
                            on_auto_stop("silence")
                        break
                    continue
                except OSError:
                    break

                rtp = parse_rtp_packet(raw)
                if not rtp or rtp["pt"] != target_pt or not rtp["payload"]:
                    continue

                with self._lock:
                    if len(self._packets) >= self.MAX_PACKETS or self._raw_bytes >= self.MAX_RAW_BYTES:
                        if on_auto_stop:
                            on_auto_stop("cap_reached")
                        break
                    useq = self._unwrap_seq(rtp["seq"])
                    if useq not in self._packets:
                        self._packets[useq] = rtp["payload"]
                        self._raw_bytes += len(rtp["payload"])

                is_speech = False
                if codec_name == "PCMU":
                    is_speech = pcm_rms(decode_pcmu(rtp["payload"])) >= 320.0
                elif codec_name == "PCMA":
                    is_speech = pcm_rms(decode_pcma(rtp["payload"])) >= 320.0
                elif codec_name in ("AMR", "AMR-WB"):
                    _frames, is_speech = depacketize_amr(rtp["payload"], wideband=wb, octet_aligned=oa)

                if is_speech:
                    speech_pkts += 1
                    last_speech_at = time.time()
                elif (
                    silence_hangup > 0
                    and last_speech_at is not None
                    and speech_pkts >= 20
                    and (time.time() - last_speech_at) >= silence_hangup
                ):
                    if on_auto_stop:
                        on_auto_stop("silence")
                    break

        self._thread = threading.Thread(target=_rx_worker, name="vowifi-rtp-rec", daemon=True)
        self._thread.start()

    def stop_and_save(self, prefix: str = "vm", voicemail_dir: str = VOICEMAIL_DIR) -> dict:
        self._stop_evt.set()
        sock = self.sock
        self.sock = None
        if sock:
            try:
                sock.close()
            except OSError:
                pass
        if self._thread and self._thread.is_alive() and threading.current_thread() is not self._thread:
            self._thread.join(timeout=2.0)

        with self._lock:
            ordered = [self._packets[k] for k in sorted(self._packets)]

        codec_name = str(self._chosen.get("name") or "PCMU").upper()
        clock = int(self._chosen.get("clock") or (16000 if codec_name == "AMR-WB" else 8000))
        fmtp_str = str(self._chosen.get("fmtp") or "").lower()
        oa = "octet-align=1" in fmtp_str
        safe_prefix = re.sub(r"[^A-Za-z0-9_-]", "", str(prefix or "vm"))[:40] or "vm"

        if not ordered:
            return {
                "ok": 0,
                "audio_id": "",
                "path": "",
                "mime_type": "",
                "codec": codec_name,
                "duration_sec": 0.0,
                "rtp_packets": 0,
                "bytes_size": 0,
                "error": "未收到远端 RTP 语音包",
            }

        ensure_voicemail_dir(voicemail_dir)
        try:
            if codec_name in ("PCMU", "PCMA"):
                dec_fn = decode_pcmu if codec_name == "PCMU" else decode_pcma
                pcm = b"".join(dec_fn(p) for p in ordered)
                duration_sec = round(len(pcm) / float(2 * max(1, clock)), 2)
                audio_id = f"{safe_prefix}.wav"
                out_path = os.path.join(voicemail_dir, audio_id)
                bsize = write_wav_file(out_path, pcm, sample_rate=clock)
                mime_type = "audio/wav"
            elif codec_name in ("AMR", "AMR-WB"):
                wb = codec_name == "AMR-WB"
                frames = bytearray()
                frame_cnt = 0
                for pkt in ordered:
                    fr, _ = depacketize_amr(pkt, wideband=wb, octet_aligned=oa)
                    if fr:
                        frames.extend(fr)
                        frame_cnt += 1
                if not frames:
                    return {
                        "ok": 0,
                        "audio_id": "",
                        "path": "",
                        "mime_type": "",
                        "codec": codec_name,
                        "duration_sec": 0.0,
                        "rtp_packets": len(ordered),
                        "bytes_size": 0,
                        "error": f"{codec_name} 解包后无有效语音帧",
                    }
                duration_sec = round(frame_cnt * 0.02, 2)
                ext = ".awb" if wb else ".amr"
                raw_id = f"{safe_prefix}{ext}"
                raw_path = os.path.join(voicemail_dir, raw_id)
                bsize = write_amr_file(raw_path, bytes(frames), wideband=wb)
                audio_id = raw_id
                out_path = raw_path
                mime_type = MIME_BY_EXT[ext]
                wav_id = f"{safe_prefix}.wav"
                wav_path = os.path.join(voicemail_dir, wav_id)
                if maybe_transcode_amr_to_wav(raw_path, wav_path):
                    try:
                        os.unlink(raw_path)
                    except OSError:
                        pass
                    audio_id = wav_id
                    out_path = wav_path
                    mime_type = "audio/wav"
                    bsize = os.path.getsize(wav_path)
            else:
                return {
                    "ok": 0,
                    "audio_id": "",
                    "path": "",
                    "mime_type": "",
                    "codec": codec_name,
                    "duration_sec": 0.0,
                    "rtp_packets": len(ordered),
                    "bytes_size": 0,
                    "error": f"暂不支持解码的语音编码: {codec_name}",
                }
            prune_voicemail_dir(voicemail_dir)
            return {
                "ok": 1,
                "audio_id": audio_id,
                "path": out_path,
                "mime_type": mime_type,
                "codec": codec_name,
                "duration_sec": duration_sec,
                "rtp_packets": len(ordered),
                "bytes_size": bsize,
                "error": "",
            }
        except Exception as exc:
            return {
                "ok": 0,
                "audio_id": "",
                "path": "",
                "mime_type": "",
                "codec": codec_name,
                "duration_sec": 0.0,
                "rtp_packets": len(ordered),
                "bytes_size": 0,
                "error": f"保存录音失败: {exc}",
            }

    def close(self):
        self._stop_evt.set()
        sock = self.sock
        self.sock = None
        if sock:
            try:
                sock.close()
            except OSError:
                pass
