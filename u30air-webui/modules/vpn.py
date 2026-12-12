# -*- coding: utf-8 -*-
"""Mihomo YAML parser, Unix controller, adaptive/overlay subscription merger, node selector & kernel/GeoIP updater."""

MIHOMO_SOCK_PATH = "/run/mu300-vpn/mihomo-control.sock"
MIHOMO_RUNTIME_YAML = "/run/mu300-vpn/mihomo.yaml"
MIHOMO_LOCK_PATH = "/run/mu300-vpn/panel-selection.lock"
VPN_BASE_DIR = "/etc/mu300/vpn"
VPN_CONF_PATH = "/etc/mu300/vpn.conf"
_RESERVED_VPN_SUB_IDS = {"mihomo"}  # profiles/mihomo 专用于融合配置
SUB_AUTO_REFRESH_STATE_FILE = "/etc/mu300/vpn/sub-auto-refresh.json"
SUB_AUTO_REFRESH_INTERVAL_SEC = 86400
VPN_SUB_REFRESH_LOCK = threading.Lock()
VPN_CONFIG_LOCK = threading.RLock()
_VPN_FLOCK_TLS = threading.local()
_DYN_WILDCARD_SERVER_RE = re.compile(
    r"^(\s*(?:-\s*)?(?:server|sni)\s*:\s*['\"]?)[0-9a-f]{8}-[0-9a-z]{4,10}(-[0-9a-z]{4,10}-[0-9a-z]{2,12}\.)",
    re.IGNORECASE,
)


@contextlib.contextmanager
def _vpn_config_file_lock():
    """跨线程 + 跨进程 (与 mu300-mihomo 共享 panel-selection.lock) 互斥锁，支持同线程可重入防死锁"""
    with VPN_CONFIG_LOCK:
        depth = getattr(_VPN_FLOCK_TLS, "depth", 0)
        lock_fh = None
        if depth == 0 and fcntl is not None:
            try:
                lock_dir = os.path.dirname(MIHOMO_LOCK_PATH)
                if lock_dir and os.path.isdir(lock_dir):
                    lock_fh = _ORIG_OPEN(MIHOMO_LOCK_PATH, "a", encoding="utf-8")
                    fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
            except OSError:
                if lock_fh is not None:
                    try:
                        lock_fh.close()
                    except OSError:
                        pass
                    lock_fh = None
        _VPN_FLOCK_TLS.depth = depth + 1
        try:
            yield
        finally:
            _VPN_FLOCK_TLS.depth = depth
            if lock_fh is not None:
                try:
                    fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
                try:
                    lock_fh.close()
                except OSError:
                    pass



def _yaml_quote(val):
    """将任意节点/策略组名称安全编码为合法的 YAML 1.2 双引号标量"""
    return json.dumps(str(val), ensure_ascii=False).replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")


def _yaml_unquote(raw):
    """解析 YAML 单引号/双引号/裸标量（支持 JSON 转义、单引号 '' 转义与行尾 # 注释剥离）"""
    s = str(raw or "").strip()
    if not s:
        return ""
    if s.startswith('"'):
        idx = 1
        escaped = False
        end_idx = -1
        while idx < len(s):
            ch = s[idx]
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                end_idx = idx
                break
            idx += 1
        if end_idx != -1:
            q_lit = s[:end_idx + 1]
            try:
                return str(json.loads(q_lit))
            except Exception:
                inner = q_lit[1:-1]
                return (
                    inner.replace('\\"', '"')
                    .replace("\\'", "'")
                    .replace("\\n", "\n")
                    .replace("\\r", "\r")
                    .replace("\\t", "\t")
                    .replace("\\\\", "\\")
                )
    if s.startswith("'"):
        idx = 1
        out_chars = []
        while idx < len(s):
            ch = s[idx]
            if ch == "'":
                if idx + 1 < len(s) and s[idx + 1] == "'":
                    out_chars.append("'")
                    idx += 2
                    continue
                return "".join(out_chars)
            out_chars.append(ch)
            idx += 1
        return "".join(out_chars)
    # 裸标量：剥离以空白前导的行内 # 注释
    m_comment = re.search(r"\s+#", s)
    if m_comment:
        s = s[:m_comment.start()].rstrip()
    return s


def _strip_yaml_flow_outer(text, open_ch, close_ch):
    """定位顶层 {...} 或 [...] 的主体区间（忽略尾部行内 # 注释）"""
    s = str(text or "").strip()
    if not s.startswith(open_ch):
        return None, -1, -1
    in_s = False
    in_d = False
    esc = False
    depth = 0
    for i, ch in enumerate(s):
        if in_d:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_d = False
            continue
        if in_s:
            if ch == "'":
                in_s = False
            continue
        if ch == '"':
            in_d = True
        elif ch == "'":
            in_s = True
        elif ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return s[1:i], 1, i
    return None, -1, -1


def _split_yaml_flow_items(inner):
    """按顶层逗号切分 YAML flow mapping/sequence 元素（保留每个元素在 inner 中的起止偏移）"""
    spans = []
    in_s = False
    in_d = False
    esc = False
    brace = 0
    bracket = 0
    start = 0
    i = 0
    n = len(inner)
    while i < n:
        ch = inner[i]
        if in_d:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_d = False
            i += 1
            continue
        if in_s:
            if ch == "'":
                if i + 1 < n and inner[i + 1] == "'":
                    i += 2
                    continue
                in_s = False
            i += 1
            continue
        if ch == '"':
            in_d = True
        elif ch == "'":
            in_s = True
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "," and brace == 0 and bracket == 0:
            spans.append((start, i))
            start = i + 1
        i += 1
    if start <= n:
        spans.append((start, n))
    return spans


def _find_yaml_flow_kv_colon(seg):
    """定位单个 flow 键值对顶层的键值分隔冒号"""
    in_s = False
    in_d = False
    esc = False
    brace = 0
    bracket = 0
    i = 0
    n = len(seg)
    while i < n:
        ch = seg[i]
        if in_d:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_d = False
            i += 1
            continue
        if in_s:
            if ch == "'":
                if i + 1 < n and seg[i + 1] == "'":
                    i += 2
                    continue
                in_s = False
            i += 1
            continue
        if ch == '"':
            in_d = True
        elif ch == "'":
            in_s = True
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == ":" and brace == 0 and bracket == 0:
            return i
        i += 1
    return -1


def _parse_flow_sequence(seq_text):
    inner, _, _ = _strip_yaml_flow_outer(seq_text, "[", "]")
    if inner is None:
        return []
    items = []
    for st, ed in _split_yaml_flow_items(inner):
        tok = inner[st:ed].strip()
        if tok:
            items.append(_yaml_unquote(tok))
    return items


def _parse_flow_mapping(flow_text):
    """解析单行 YAML flow-style 对象，例如 `{name: "foo: 1", type: ss, server: 1.2.3.4, port: 443}`"""
    inner, _, _ = _strip_yaml_flow_outer(flow_text, "{", "}")
    if inner is None:
        return None
    result = {}
    for st, ed in _split_yaml_flow_items(inner):
        seg = inner[st:ed]
        if not seg.strip():
            continue
        c_idx = _find_yaml_flow_kv_colon(seg)
        if c_idx < 0:
            continue
        k_str = _yaml_unquote(seg[:c_idx])
        v_raw = seg[c_idx + 1:].strip()
        if not k_str:
            continue
        if v_raw.startswith("["):
            result[k_str] = _parse_flow_sequence(v_raw)
        elif v_raw.startswith("{"):
            result[k_str] = _parse_flow_mapping(v_raw) or {}
        else:
            result[k_str] = _yaml_unquote(v_raw)
    return result


def _replace_flow_map_name(raw_line, new_name):
    """安全替换 flow-style 节点行 `- {name: ..., type: ...}` 中的 name 字段值"""
    stripped_nl = raw_line.rstrip("\r\n")
    m_lead = re.match(r"^(\s*-\s*)(\{.*\})(.*)$", stripped_nl)
    if not m_lead:
        return None
    prefix, body_plus = m_lead.group(1), stripped_nl[len(m_lead.group(1)):]
    inner, inner_st, inner_ed = _strip_yaml_flow_outer(body_plus, "{", "}")
    if inner is None:
        return None
    for st, ed in _split_yaml_flow_items(inner):
        seg = inner[st:ed]
        c_idx = _find_yaml_flow_kv_colon(seg)
        if c_idx < 0:
            continue
        if _yaml_unquote(seg[:c_idx]) == "name":
            new_seg = seg[:c_idx + 1] + " " + _yaml_quote(new_name)
            new_inner = inner[:st] + new_seg + inner[ed:]
            rebuilt = prefix + body_plus[:inner_st] + new_inner + body_plus[inner_ed:] + "\n"
            return rebuilt
    return None


def _split_mihomo_rule(rule_str):
    """按顶层逗号切分 Clash/Mihomo 规则（兼容 AND/OR/NOT 括号复合条件）"""
    parts = []
    depth = 0
    start = 0
    s = str(rule_str or "").strip()
    for i, ch in enumerate(s):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            parts.append(s[start:i].strip())
            start = i + 1
    parts.append(s[start:].strip())
    return parts


def _vpn_sub_state_path():
    if SUB_AUTO_REFRESH_STATE_FILE != "/etc/mu300/vpn/sub-auto-refresh.json":
        return SUB_AUTO_REFRESH_STATE_FILE
    return f"{VPN_BASE_DIR}/sub-auto-refresh.json"


def _normalize_subscription_yaml(content):
    """规范化上游订阅 YAML 的顶层分段缩进，保留节点内部嵌套列表(如 alpn)的相对缩进。"""
    lines = str(content or "").splitlines(keepends=False)
    top_keys = ("proxies:", "proxy-groups:", "rules:", "dns:", "tun:")
    out_lines = []
    current_top = False
    section_shift = None

    for line in lines:
        st = line.strip()
        if not st or st.startswith("#"):
            out_lines.append(line + "\n")
            continue

        if any(line.startswith(tk) for tk in top_keys):
            current_top = True
            section_shift = None
            out_lines.append(line + "\n")
            continue
        if not line.startswith(" ") and not line.startswith("\t") and ":" in line and not line.startswith("- "):
            current_top = False
            section_shift = None
            out_lines.append(line + "\n")
            continue

        if current_top:
            if section_shift is None:
                section_shift = 2 if not line.startswith((" ", "\t")) else 0
            out_lines.append((("  " * (section_shift // 2)) + line) + "\n")
        else:
            out_lines.append(line + "\n")
    return out_lines



def _subscription_content_fingerprint(yaml_text):
    """计算订阅配置的内容指纹：忽略空行/注释及通配符域名轮换的随机前缀+时间戳，仅保留实质变化。"""
    norm_lines = []
    for raw_line in str(yaml_text or "").splitlines():
        line = raw_line.rstrip()
        if not line or line.lstrip().startswith("#"):
            continue
        line = _DYN_WILDCARD_SERVER_RE.sub(r"\1<DYN>-<TS>\2", line)
        norm_lines.append(line)
    return hashlib.sha256("\n".join(norm_lines).encode("utf-8")).hexdigest()


def _rename_proxy_lines(lines, new_name):
    """更新节点 YAML 块（含 block-style 与 flow-style）中的 name 字段并以合法 YAML 双引号编码。"""
    out_lines = []
    replaced = False
    for ln in lines:
        if not replaced:
            flow_replaced = _replace_flow_map_name(ln, new_name)
            if flow_replaced is not None:
                out_lines.append(flow_replaced)
                replaced = True
                continue
            m = re.match(r"^(\s*(?:-\s*)?name\s*:\s*).*$", ln.rstrip("\r\n"))
            if m:
                out_lines.append(f"{m.group(1)}{_yaml_quote(new_name)}\n")
                replaced = True
                continue
        out_lines.append(ln)
    return out_lines


def _backup_node_sort_key(orig_name, lines):
    """备用节点排序：vless/hy2/tuic 现代 UDP 节点置顶 -> [CM] 移动优化 -> socks5:443 -> 亚太 443 -> 美国 443 -> 其余节点。"""
    joined = "".join(lines)
    m_type = re.search(r"(?m)^\s*(?:-\s*)?type:\s*['\"]?([a-zA-Z0-9_-]+)['\"]?\s*$", joined)
    ptype = m_type.group(1).lower() if m_type else ""
    is_cm = "[CM]" in orig_name
    is_socks5 = ptype == "socks5"
    is_443 = bool(re.search(r"(?m)^\s*(?:-\s*)?port:\s*['\"]?443['\"]?\s*$", joined))

    def _region_rank(nm):
        if "香港" in nm or "HK" in nm.upper():
            return 0
        if "日本" in nm or "JP" in nm.upper():
            return 1
        if "新加坡" in nm or "SG" in nm.upper():
            return 2
        if "台湾" in nm or "TW" in nm.upper():
            return 3
        if "美国" in nm or "洛杉矶" in nm or "硅谷" in nm or "西雅图" in nm or "圣何塞" in nm:
            return 4
        if "泰国" in nm:
            return 5
        return 6

    reg = _region_rank(orig_name)
    modern_rank = {"vless": 0, "hysteria2": 1, "hy2": 1, "tuic": 2}
    if ptype in modern_rank:
        tier = 0
        proto_tie = modern_rank[ptype]
    elif is_cm:
        tier = 1
        proto_tie = 0
    elif is_socks5 and is_443:
        tier = 2
        proto_tie = 0
    elif is_443 and reg <= 3:
        tier = 3
        proto_tie = 0
    elif is_443 and reg == 4:
        tier = 4
        proto_tie = 0
    else:
        tier = 5
        proto_tie = 0 if is_socks5 else 1
    return (tier, reg, proto_tie)


_VPN_PROTO_SHORT_MAP = {
    "hysteria2": "hy2",
    "hysteria": "hy",
    "shadowsocks": "ss",
    "shadowsocksr": "ssr",
    "vless": "vless",
    "vmess": "vmess",
    "tuic": "tuic",
    "trojan": "trojan",
    "socks5": "socks5",
    "http": "http",
    "wireguard": "wg",
    "anytls": "anytls",
    "direct": "direct",
    "reject": "reject",
    "rejectdrop": "reject",
    "selector": "select",
    "select": "select",
    "urltest": "urltest",
    "url-test": "urltest",
    "fallback": "fallback",
    "loadbalance": "lb",
    "load-balance": "lb",
}


def _format_vpn_protocol_meta(raw_type, live_node=None, p_info=None, live_proxies=None):
    """格式化节点底层协议及 UDP/XUDP 转发能力标签 (如 vless / xudp, hy2 / udp, tuic / udp, socks5, http)。"""
    eff_raw = raw_type
    if isinstance(live_node, dict) and live_node.get("type"):
        eff_raw = live_node.get("type")
    key = str(eff_raw or "vless").strip().lower()
    proto = _VPN_PROTO_SHORT_MAP.get(key, key)

    if isinstance(live_node, dict) and live_node:
        xudp = bool(live_node.get("xudp"))
        udp = bool(live_node.get("udp"))
        if proto in ("select", "urltest", "fallback", "lb") and not (xudp or udp) and isinstance(live_proxies, dict):
            seen = set()
            cur = live_node
            for _ in range(3):
                nxt_name = cur.get("now")
                if not nxt_name or nxt_name in seen:
                    break
                seen.add(nxt_name)
                nxt = live_proxies.get(nxt_name)
                if not isinstance(nxt, dict):
                    break
                if nxt.get("xudp") or nxt.get("udp"):
                    xudp = bool(nxt.get("xudp"))
                    udp = bool(nxt.get("udp"))
                    break
                cur = nxt
    else:
        xudp = False
        udp_str = str((p_info or {}).get("udp", "")).strip().lower()
        udp = (udp_str == "true") or (proto in ("tuic", "hy2", "hy", "wg", "direct"))

    udp_cap = "xudp" if xudp else ("udp" if udp else "")
    type_label = f"{proto} / {udp_cap}" if udp_cap else proto
    return {
        "type": proto,
        "udp": udp,
        "xudp": xudp,
        "udp_cap": udp_cap,
        "type_label": type_label,
    }


class _MihomoUnixHTTP(http.client.HTTPConnection):
    def __init__(self, sock_path=MIHOMO_SOCK_PATH, timeout=3.0):
        super().__init__("localhost", timeout=timeout)
        self.sock_path = sock_path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.sock_path)

def mihomo_controller_request(method, path, body=None, timeout=3.0):
    """通过 /run/mu300-vpn/mihomo-control.sock 与运行中的 Mihomo 通信 (处理 chunked 编码，零进程开销)"""
    if not os.path.exists(MIHOMO_SOCK_PATH):
        return None, None
    conn = _MihomoUnixHTTP(MIHOMO_SOCK_PATH, timeout=timeout)
    try:
        conn.connect()
        payload = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
        headers = {"Content-Type": "application/json"} if payload is not None else {}
        conn.request(method, path, payload, headers)
        resp = conn.getresponse()
        raw = resp.read(1048576)
        data = json.loads(raw.decode("utf-8", errors="ignore")) if raw else {}
        return resp.status, data
    except Exception:
        return None, None
    finally:
        try:
            conn.close()
        except Exception:
            pass

def _extract_mihomo_sub_data_lines(lines):
    """从已读取的 YAML 行列表中提取 proxies 节点块列表与 rules 规则列表（正确兼容 alpn 等嵌套列表）。"""
    proxy_items = []
    rules = []
    current_section = None
    curr_item = None
    item_dash_indent = None
    base_sub_indent = None

    for raw_line in lines:
        line = raw_line.rstrip("\r\n")
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue

        # 顶层键识别
        if not line.startswith(" ") and not line.startswith("\t") and not line.startswith("-"):
            if ":" in stripped:
                sec = stripped.split(":", 1)[0].strip()
                current_section = sec
                curr_item = None
                item_dash_indent = None
                base_sub_indent = None
                continue

        if current_section == "proxies":
            lead_spaces = len(line) - len(line.lstrip(" "))
            if (stripped.startswith("- ") or stripped == "-") and (item_dash_indent is None or lead_spaces <= item_dash_indent):
                if item_dash_indent is None:
                    item_dash_indent = lead_spaces
                curr_item = {"name": "", "lines": []}
                proxy_items.append(curr_item)
                base_sub_indent = None
                after_dash = stripped[2:].strip() if len(stripped) > 1 else ""
                # 统一标准化为 2 空格缩进 "  - "
                curr_item["lines"].append(("  - " + after_dash + "\n") if after_dash else "  -\n")
                if after_dash.startswith("{"):
                    flow_obj = _parse_flow_mapping(after_dash)
                    if isinstance(flow_obj, dict) and flow_obj.get("name"):
                        curr_item["name"] = str(flow_obj["name"])
                elif ":" in after_dash:
                    k_part, v_part = after_dash.split(":", 1)
                    if _yaml_unquote(k_part) == "name":
                        curr_item["name"] = _yaml_unquote(v_part)
            elif curr_item is not None:
                if not stripped.startswith("- ") and (base_sub_indent is None or lead_spaces < base_sub_indent):
                    base_sub_indent = lead_spaces
                # 保持相对缩进：直接子属性设为 4 空格，嵌套子列表(如 alpn:\n  - h3)与子映射严格缩进 >= 6 空格
                ref_indent = lead_spaces if base_sub_indent is None else base_sub_indent
                rel_indent = max(0, lead_spaces - ref_indent)
                if stripped.startswith("- ") and rel_indent == 0:
                    norm_line = "      " + stripped
                else:
                    norm_line = (" " * (4 + rel_indent)) + stripped
                curr_item["lines"].append(norm_line + "\n")
                if rel_indent == 0 and ":" in stripped and not stripped.startswith("-"):
                    k_part, v_part = stripped.split(":", 1)
                    if _yaml_unquote(k_part) == "name":
                        curr_item["name"] = _yaml_unquote(v_part)

        elif current_section == "rules":
            if stripped.startswith("- "):
                rule_str = _yaml_unquote(stripped[2:].strip())
                if rule_str:
                    rules.append(rule_str)

    return [p for p in proxy_items if p.get("name")], rules


def extract_mihomo_sub_data(yaml_path):
    """提取单个 Clash/Mihomo 订阅 YAML 中的 proxies 节点块列表与 rules 规则列表"""
    if not os.path.exists(yaml_path):
        return [], []
    try:
        with open(yaml_path, "r", encoding="utf-8", errors="ignore") as f:
            lines = f.readlines()
    except Exception:
        return [], []
    return _extract_mihomo_sub_data_lines(lines)



def get_tailscale_status():
    """检测可选组件 Tailscale 的安装状态、服务运行状态与虚拟组网 IP"""
    installed = any(os.path.exists(p) for p in ("/usr/bin/tailscale", "/usr/sbin/tailscaled", "/bin/tailscale"))
    if not installed:
        return {"ok": 1, "installed": False, "running": False, "ip": ""}
    running = False
    ip_addr = ""
    try:
        proc = subprocess.run(["systemctl", "is-active", "tailscaled.service"], capture_output=True, text=True, timeout=1.5)
        running = (proc.stdout.strip() == "active")
    except Exception:
        pass
    if running:
        try:
            proc_ip = subprocess.run(["ip", "-4", "addr", "show", "tailscale0"], capture_output=True, text=True, timeout=1.5)
            m = re.search(r"inet\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)", proc_ip.stdout)
            if m:
                ip_addr = m.group(1)
        except Exception:
            pass
    return {"ok": 1, "installed": True, "running": running, "ip": ip_addr}


def discover_vpn_sources():
    """
    自动发现所有已配置的订阅或独立 Profile 数据源。
    支持：
    1) 单订阅模式（自动保留原订阅名称或自定义策略组）
    2) 多订阅自适应融合模式（每个订阅生成独立策略组，支持按客户端 IP 分流）
    """
    subs_dir = f"{VPN_BASE_DIR}/subscriptions"
    profs_dir = f"{VPN_BASE_DIR}/profiles"
    sources = []

    if os.path.exists(subs_dir):
        try:
            sub_ids = sorted([d for d in os.listdir(subs_dir) if os.path.isdir(os.path.join(subs_dir, d))])
        except Exception:
            sub_ids = []
        for sid in sub_ids:
            s_dir = os.path.join(subs_dir, sid)
            meta = _read_kv_meta(os.path.join(s_dir, "meta"))
            url_file = os.path.join(s_dir, "url")
            url_val = ""
            if os.path.exists(url_file):
                try:
                    with open(url_file, "r", encoding="utf-8") as uf:
                        url_val = uf.read().strip()
                except Exception:
                    pass
            yaml_path = os.path.join(profs_dir, sid, "config.yaml")
            name = meta.get("NAME") or sid
            group_name = meta.get("GROUP") or name
            sources.append({
                "id": sid,
                "name": name,
                "group": group_name,
                "url": url_val,
                "interval": meta.get("INTERVAL", "24"),
                "updated": meta.get("UPDATED", ""),
                "yaml_path": yaml_path,
            })

    if not sources and os.path.exists(profs_dir):
        try:
            prof_ids = sorted([d for d in os.listdir(profs_dir) if os.path.isdir(os.path.join(profs_dir, d))])
        except Exception:
            prof_ids = []
        for pid in prof_ids:
            p_dir = os.path.join(profs_dir, pid)
            meta = _read_kv_meta(os.path.join(p_dir, "meta"))
            if pid == "mihomo" and meta.get("SOURCE") == "merged":
                continue
            yaml_path = os.path.join(p_dir, "config.yaml")
            if os.path.exists(yaml_path):
                name = meta.get("NAME") or pid
                group_name = meta.get("GROUP") or (name if pid != "mihomo" else "PROXY")
                sources.append({
                    "id": pid,
                    "name": name,
                    "group": group_name,
                    "url": "",
                    "interval": "0",
                    "updated": meta.get("UPDATED", ""),
                    "yaml_path": yaml_path,
                })
    return sources


def _get_overlay_sources_spec(ov=None):
    raw_ov = load_vpn_overlay() if ov is None else ov
    if not isinstance(raw_ov, dict) or not raw_ov.get("enabled"):
        return {}
    srcs = raw_ov.get("sources")
    return dict(srcs) if isinstance(srcs, dict) else {}


def _get_overlay_source_ids(ov=None):
    srcs = _get_overlay_sources_spec(ov)
    ids = set()
    for role in ("home", "direct", "backup"):
        item = srcs.get(role)
        if isinstance(item, dict) and item.get("id"):
            ids.add(str(item["id"]).strip())
    return ids


def _has_any_overlay_profile(ov=None):
    srcs = _get_overlay_sources_spec(ov)
    if not srcs:
        return False
    for role in ("home", "direct", "backup"):
        item = srcs.get(role)
        if isinstance(item, dict) and item.get("id"):
            sid = str(item["id"]).strip()
            if os.path.exists(f"{VPN_BASE_DIR}/profiles/{sid}/config.yaml"):
                return True
    return False


def _merged_config_needs_overlay_sync(merged_cfg_path, content=None):
    raw_ov = load_vpn_overlay()
    if not raw_ov.get("enabled"):
        return False
    srcs = _get_overlay_sources_spec(raw_ov)
    if not srcs or not os.path.exists(merged_cfg_path):
        return False
    try:
        txt = content
        if txt is None:
            with open(merged_cfg_path, "r", encoding="utf-8", errors="ignore") as f:
                txt = f.read()
        home_grp = str((srcs.get("home") or {}).get("group") or "").strip()
        direct_grp = str((srcs.get("direct") or {}).get("group") or "").strip()
        backup_cfg = srcs.get("backup") or {}
        backup_id = str(backup_cfg.get("id") or "").strip()
        backup_grp = str(backup_cfg.get("group") or "").strip()
        has_backup_sub = bool(backup_id and os.path.exists(f"{VPN_BASE_DIR}/profiles/{backup_id}/config.yaml"))
        if (home_grp and home_grp not in txt) or (direct_grp and direct_grp not in txt):
            return True
        if has_backup_sub and backup_grp and backup_grp not in txt:
            return True
    except Exception:
        return True
    return False


def _is_ipv4_port443_proxy(p_lines):
    p_text = "".join(p_lines or [])
    srv_tok = p_text.split("server:")[-1].splitlines()[0].split(",")[0].rstrip("}").strip() if "server:" in p_text else ""
    return bool(
        re.search(r"\bport:\s*['\"]?443['\"]?\b", p_text)
        and not re.search(r"\bip-version:\s*ipv6\b", p_text)
        and ":" not in _yaml_unquote(srv_tok)
    )


def _backup_vpn_files(paths):
    """只用于即将原子替换的文件。同目录硬链接保留旧 inode、权限，避免复制大文件。"""
    backups = {}
    try:
        for path in paths:
            backup = f"{path}.bak.{secrets.token_hex(6)}"
            try:
                os.link(path, backup)
            except FileNotFoundError:
                backup = None
            backups[path] = backup
    except Exception:
        _finish_vpn_files(backups)
        raise
    return backups


def _finish_vpn_files(backups, restore=False):
    """逐个恢复，某个文件失败时保留其备份，继续处理其余文件。"""
    errors = []
    for path, backup in backups.items():
        try:
            if not restore:
                if backup:
                    os.remove(backup)
            elif not backup:
                if os.path.exists(path):
                    os.remove(path)
            elif os.path.exists(path) and os.path.samefile(path, backup):
                os.remove(backup)  # 尚未替换
            else:
                os.replace(backup, path)
        except OSError as exc:
            errors.append(str(exc))
    if errors:
        if restore:
            raise RuntimeError("文件恢复失败：" + "，".join(errors))
        print("[VPN] 清理临时备份失败：" + "，".join(errors))


def _vpn_enabled():
    """只读最后一条 ENABLE 赋值，仅明确关闭时跳过控制器检查。"""
    enabled = True
    try:
        with open(VPN_CONF_PATH, encoding="utf-8") as f:
            for line in f:
                key, sep, value = line.partition("=")
                if sep and key.strip() == "ENABLE":
                    value = re.split(r"\s+#", value, maxsplit=1)[0].strip()
                    enabled = value not in ("0", "'0'", '"0"')
    except (OSError, UnicodeError):
        return True
    return enabled


def _mihomo_pids():
    """查询核心本身，pidof 退出码 1 表示没有匹配进程。"""
    try:
        proc = subprocess.run(["pidof", "mihomo"], capture_output=True, text=True, timeout=2)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"Mihomo 进程检查失败：{exc}") from exc
    pids = set((proc.stdout or "").split())
    if proc.returncode == 1 and not pids:
        return set()
    if proc.returncode or not pids or not all(pid.isdigit() for pid in pids):
        raise RuntimeError("无法确认 Mihomo 进程 PID")
    return pids


def _wait_mihomo_ready(old_pids, attempts=8, delay=0.25):
    """等待旧进程退出、新进程出现后再检查私有控制器。"""
    error = "Mihomo 控制器无响应或响应无效"
    for attempt in range(attempts):
        if attempt:
            time.sleep(delay)
        pids = _mihomo_pids()
        if not pids:
            error = "未找到 Mihomo 进程"
            continue
        if old_pids & pids:
            error = "Mihomo 重启失败，旧进程 PID 未变化"
            continue
        try:
            code, data = mihomo_controller_request("GET", "/proxies", timeout=1.0)
        except OSError as exc:
            error = f"Mihomo 控制器检查失败：{exc}"
            continue
        if code == 200 and isinstance(data, dict) and isinstance(data.get("proxies"), dict):
            return
        error = "Mihomo 控制器无响应或响应无效"
    raise RuntimeError(error)


def _restart_mihomo(profile=None, *, wait_ready=True):
    cmd = (["/opt/mu300/bin/mu300-vpn", "use", profile] if profile else
           ["systemctl", "restart", "mu300-vpn.service"])
    if wait_ready:
        old_pids = _mihomo_pids()
    try:
        restart = subprocess.run(cmd, capture_output=True, timeout=15 if profile else 25)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"服务重启失败：{exc}") from exc
    if restart.returncode:
        raise RuntimeError(f"服务重启失败（退出码 {restart.returncode}）")
    if wait_ready:
        _wait_mihomo_ready(old_pids, attempts=20, delay=1.0)


def _save_merged_mihomo_config(merged_yaml, out, name, selection, apply_live):
    merged_dir = os.path.dirname(merged_yaml)
    meta_path = os.path.join(merged_dir, "meta")
    sel_path = os.path.join(merged_dir, "panel-selection.json")
    active_file = f"{VPN_BASE_DIR}/active"
    paths = [merged_yaml, meta_path, sel_path]
    backups = {}
    stage = "persist"
    try:
        old_profile = ""
        enabled = apply_live and _vpn_enabled()
        if apply_live:
            if os.path.exists(active_file):
                with open(active_file, encoding="utf-8") as f:
                    old_profile = f.read().strip()
                if old_profile and not _valid_vpn_profile_id(old_profile):
                    raise ValueError("原活动配置标识无效")
            if old_profile != "mihomo":
                paths.append(active_file)
        backups = _backup_vpn_files(paths)
        _write_text_safe(merged_yaml, "".join(out))
        _write_text_safe(sel_path, json.dumps(selection, ensure_ascii=False, indent=2))
        _write_kv_meta(meta_path, {
            "NAME": name, "TYPE": "mihomo", "SOURCE": "merged",
            "ADDED": _read_kv_meta(meta_path).get("ADDED") or str(int(time.time())),
        })
        if apply_live:
            if old_profile != "mihomo":
                _write_text_safe(active_file, "mihomo\n")
            stage = "apply"
            # 运行 YAML 由底层补齐 TUN、DNS 和监听限制。关闭时 use 只切换活动配置。
            _restart_mihomo("mihomo", wait_ready=enabled)
    except Exception as exc:
        error = ("配置写盘失败" if stage == "persist" else "配置应用失败") + f"：{exc}"
        try:
            _finish_vpn_files(backups, restore=True)
            if stage == "apply" and enabled:
                if old_profile in ("", "mihomo") and not backups[merged_yaml]:
                    raise RuntimeError("无旧活动配置可重启")
                _restart_mihomo(old_profile or "mihomo")
                error += "，已回退到旧配置"
        except Exception as rollback_exc:
            error += f"，回退也失败：{rollback_exc}"
        return {"ok": 0, "applied": False, "stage": stage, "error": error}
    _finish_vpn_files(backups)
    result = {"ok": 1, "applied": enabled, "apply_method": "restart" if apply_live else "offline"}
    if apply_live and not enabled:
        result["msg"] = "VPN 当前已关闭，新配置已保存，开启 VPN 后生效"
    return result


def _emit_merged_mihomo_yaml(all_proxy_lines, built_groups, final_rules):
    out = []
    out.append(
        "mixed-port: 7890\n"
        "redir-port: 7892\n"
        "tproxy-port: 7893\n"
        "allow-lan: true\n"
        "bind-address: '*'\n"
        "mode: rule\n"
        "log-level: warning\n"
        "ipv6: true\n"
        "unified-delay: true\n"
        "tcp-concurrent: true\n"
        "geodata-mode: true\n"
        "geodata-loader: memconservative\n"
    )
    out.append("proxies:\n")
    out.extend(all_proxy_lines)
    out.append("proxy-groups:\n")
    for bg in built_groups:
        out.append(f"  - name: {_yaml_quote(bg['name'])}\n")
        out.append("    type: select\n")
        out.append("    proxies:\n")
        for n in bg["nodes"]:
            out.append(f"    - {_yaml_quote(n)}\n")
    out.append("rules:\n")
    for r in final_rules:
        out.append(f"  - {r}\n")
    out.append(
        "sniffer:\n"
        "  enable: true\n"
        "  parse-pure-ip: true\n"
        "  override-destination: false\n"
        "  sniff:\n"
        "    HTTP:\n"
        "      ports: [80]\n"
        "      override-destination: false\n"
        "    TLS:\n"
        "      ports: [443, 8443]\n"
        "    QUIC:\n"
        "      ports: [443, 8443]\n"
    )
    return out


def build_merged_vpn_config(apply_live=True):
    """构建 Mihomo 活动配置：有启用 Overlay 时执行三层订阅融合，无 Overlay 时执行开源多订阅自适应融合。"""
    with _vpn_config_file_lock():
        try:
            result = _build_merged_vpn_config_locked(apply_live=apply_live)
        except Exception as exc:
            result = {"ok": 0, "error": f"配置生成失败：{exc}"}
        if not result.get("ok"):
            result.setdefault("stage", "generate")
            result["applied"] = False
        return result


def _build_merged_vpn_config_locked(apply_live=True):
    merged_dir = f"{VPN_BASE_DIR}/profiles/mihomo"
    merged_yaml = os.path.join(merged_dir, "config.yaml")
    sel_path = os.path.join(merged_dir, "panel-selection.json")

    raw_ov = load_vpn_overlay()
    ov = raw_ov if raw_ov.get("enabled") else {}
    ov_srcs = _get_overlay_sources_spec(ov)

    use_overlay = False
    if ov and ov_srcs:
        if _has_any_overlay_profile(ov) or os.path.exists(merged_yaml):
            use_overlay = True
        elif not discover_vpn_sources():
            use_overlay = True

    saved_sel = {}
    if os.path.exists(sel_path):
        try:
            with open(sel_path, "r", encoding="utf-8") as sf:
                saved_sel = json.load(sf)
            if not isinstance(saved_sel, dict):
                saved_sel = {}
        except Exception:
            saved_sel = {}

    def order_group_nodes(node_list, group_name):
        res = list(node_list)
        if "DIRECT" not in res:
            res.append("DIRECT")
        sel = saved_sel.get(group_name)
        if sel and sel in res:
            res.remove(sel)
            res.insert(0, sel)
        return res

    if use_overlay:
        home_spec = dict(ov_srcs.get("home") or {})
        direct_spec = dict(ov_srcs.get("direct") or {})
        backup_spec = dict(ov_srcs.get("backup") or {})

        home_id = str(home_spec.get("id") or "sub").strip()
        direct_id = str(direct_spec.get("id") or "att").strip()
        backup_id = str(backup_spec.get("id") or "").strip()

        home_grp = str(home_spec.get("group") or home_id).strip()
        direct_grp = str(direct_spec.get("group") or direct_id).strip()
        backup_grp = str(backup_spec.get("group") or backup_id or "BACKUP").strip()

        home_yaml = f"{VPN_BASE_DIR}/profiles/{home_id}/config.yaml"
        direct_yaml = f"{VPN_BASE_DIR}/profiles/{direct_id}/config.yaml"
        backup_yaml = f"{VPN_BASE_DIR}/profiles/{backup_id}/config.yaml" if backup_id else ""

        # 仅迁移旧版独立 Profile，融合产物不能反向生成已删除的订阅。
        if (home_id and not os.path.exists(home_yaml) and os.path.exists(merged_yaml)
                and _read_kv_meta(os.path.join(merged_dir, "meta")).get("SOURCE") != "merged"):
            os.makedirs(os.path.dirname(home_yaml), exist_ok=True)
            try:
                with open(merged_yaml, "r", encoding="utf-8", errors="ignore") as src_f:
                    content = src_f.read()
                if home_grp not in content:
                    _write_text_safe(home_yaml, content)
            except Exception:
                pass

        home_proxies, home_rules = extract_mihomo_sub_data(home_yaml)
        direct_proxies, direct_rules = extract_mihomo_sub_data(direct_yaml)
        backup_proxies, _backup_rules = extract_mihomo_sub_data(backup_yaml) if backup_yaml else ([], [])

        overlay_id_set = {x for x in (home_id, direct_id, backup_id, "mihomo") if x}
        extra_sources = []
        for s in discover_vpn_sources():
            if s["id"] in overlay_id_set:
                continue
            ep, er = extract_mihomo_sub_data(s["yaml_path"])
            if ep:
                sc = dict(s)
                sc["proxies"] = ep
                sc["rules"] = er
                extra_sources.append(sc)

        if not home_proxies and not direct_proxies and not backup_proxies and not extra_sources:
            return {"ok": 0, "error": "未找到可用的订阅节点数据"}

        used_names = set()
        all_proxy_lines = []
        home_names = []
        backup_entries = []

        for p in home_proxies:
            pname = p["name"]
            used_names.add(pname)
            home_names.append(pname)
            all_proxy_lines.extend(p["lines"])

        dup_suffix = str(direct_spec.get("dup_suffix") or direct_grp).strip()
        direct_443_names = []
        direct_other_names = []
        for p in direct_proxies:
            pname = p["name"]
            if pname in used_names:
                new_name = f"{pname} ({dup_suffix})"
                p_lines = _rename_proxy_lines(p["lines"], new_name)
                pname = new_name
                all_proxy_lines.extend(p_lines)
            else:
                all_proxy_lines.extend(p["lines"])
            used_names.add(pname)
            if _is_ipv4_port443_proxy(p.get("lines", [])):
                direct_443_names.append(pname)
            else:
                direct_other_names.append(pname)

        inc_home_kws = [str(k) for k in (direct_spec.get("include_home_keywords") or []) if str(k)]
        included_from_home = [n for n in home_names if any(k in n for k in inc_home_kws)] if inc_home_kws else []
        direct_names = direct_443_names + included_from_home + direct_other_names

        b_prefix = str(backup_spec.get("prefix") or "")
        for idx, p in enumerate(backup_proxies):
            orig_name = p["name"]
            base_pname = orig_name if (not b_prefix or orig_name.startswith(b_prefix)) else f"{b_prefix}{orig_name}"
            pname = base_pname
            suffix_idx = 2
            while pname in used_names:
                pname = f"{base_pname} ({suffix_idx})"
                suffix_idx += 1
            p_lines = _rename_proxy_lines(p["lines"], pname)
            used_names.add(pname)
            all_proxy_lines.extend(p_lines)
            backup_entries.append((_backup_node_sort_key(orig_name, p_lines), idx, pname))

        backup_entries.sort(key=lambda item: (item[0], item[1]))
        backup_names = [item[2] for item in backup_entries]

        home_group_nodes = order_group_nodes(home_names, home_grp)
        direct_base = list(direct_names)
        if direct_spec.get("include_backup_group", True) and backup_names and backup_grp not in direct_base:
            direct_base.append(backup_grp)
        direct_group_nodes = order_group_nodes(direct_base, direct_grp)
        backup_group_nodes = order_group_nodes(backup_names, backup_grp) if backup_names else []

        pref_home_all = [str(k) for k in (home_spec.get("preferred_all") or []) if str(k)]
        if home_group_nodes and (home_grp not in saved_sel or saved_sel.get(home_grp) not in home_group_nodes):
            pref_home = (
                next((n for n in home_group_nodes if all(k in n for k in pref_home_all)), home_group_nodes[0])
                if pref_home_all else home_group_nodes[0]
            )
            saved_sel[home_grp] = pref_home
            home_group_nodes = order_group_nodes(home_names, home_grp)

        avoid_exact = {str(x) for x in (direct_spec.get("avoid_exact") or []) if str(x)}
        pref_chains = direct_spec.get("preferred_chains") or []
        current_direct = saved_sel.get(direct_grp)
        if direct_group_nodes and (not current_direct or current_direct in avoid_exact or current_direct not in direct_group_nodes):
            pref_direct = None
            for chain in pref_chains:
                if isinstance(chain, (list, tuple)) and chain:
                    pref_direct = next((n for n in direct_group_nodes if all(str(k) in n for k in chain)), None)
                    if pref_direct:
                        break
            if not pref_direct:
                pref_direct = direct_group_nodes[0]
            saved_sel[direct_grp] = pref_direct
            direct_group_nodes = order_group_nodes(direct_base, direct_grp)

        if backup_group_nodes:
            cur_backup = saved_sel.get(backup_grp)
            if not cur_backup or cur_backup not in backup_group_nodes:
                saved_sel[backup_grp] = backup_group_nodes[0]
                backup_group_nodes = order_group_nodes(backup_names, backup_grp)
        else:
            saved_sel.pop(backup_grp, None)

        built_groups = [
            {"name": home_grp, "nodes": home_group_nodes, "source_id": home_id, "count": len(home_names)},
            {"name": direct_grp, "nodes": direct_group_nodes, "source_id": direct_id, "count": len(direct_names)},
        ]
        if backup_group_nodes:
            built_groups.append({"name": backup_grp, "nodes": backup_group_nodes, "source_id": backup_id, "count": len(backup_names)})

        base_rules = list(home_rules) if home_rules else list(direct_rules)
        for r in direct_rules:
            if r not in base_rules:
                base_rules.append(r)

        for esrc in extra_sources:
            egrp = str(esrc.get("group") or esrc.get("name") or esrc["id"]).strip()
            if any(g["name"] == egrp for g in built_groups):
                egrp = f"{egrp}-{esrc['id']}"
            e443, eother = [], []
            for p in esrc["proxies"]:
                pname = p["name"]
                if pname in used_names:
                    new_name = f"{pname} ({egrp})"
                    p_lines = _rename_proxy_lines(p["lines"], new_name)
                    pname = new_name
                    all_proxy_lines.extend(p_lines)
                else:
                    all_proxy_lines.extend(p["lines"])
                used_names.add(pname)
                if _is_ipv4_port443_proxy(p.get("lines", [])):
                    e443.append(pname)
                else:
                    eother.append(pname)
            enodes = order_group_nodes(e443 + eother, egrp)
            if enodes and egrp not in saved_sel:
                saved_sel[egrp] = enodes[0]
            built_groups.append({"name": egrp, "nodes": enodes, "source_id": esrc["id"], "count": max(0, len(enodes) - 1)})
            for r in esrc["rules"]:
                if r not in base_rules:
                    base_rules.append(r)

        group_names = [g["name"] for g in built_groups]
        allowed_groups = [str(x).strip() for x in (ov.get("allowed_groups") or []) if str(x).strip()]
        ov_def_grp = str(ov.get("default_group") or direct_grp).strip()
        policies = load_client_policies()
        default_group = str(policies.get("default_group") or ov_def_grp).strip()
        if allowed_groups and default_group not in allowed_groups:
            default_group = ov_def_grp
        if default_group != "DIRECT" and default_group not in group_names:
            default_group = ov_def_grp if ov_def_grp in group_names else (group_names[0] if group_names else "DIRECT")

        subnet_prefix, _ = get_lan_subnet()
        direct_rule_list = [
            f"IP-CIDR,{subnet_prefix}0/24,DIRECT,no-resolve",
            "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
            "PROCESS-NAME,tailscaled,DIRECT",
            "PROCESS-NAME,tailscale,DIRECT",
            "DST-PORT,3478,DIRECT",
            "DOMAIN-SUFFIX,tailscale.com,DIRECT",
            "DOMAIN-SUFFIX,tailscale.io,DIRECT",
            "DOMAIN-SUFFIX,tailscale.net,DIRECT",
        ]
        for dom in (ov.get("extra_direct_domains") or []):
            dom_s = str(dom or "").strip()
            if dom_s:
                direct_rule_list.append(f"DOMAIN-SUFFIX,{dom_s},DIRECT")

        proxy_rule_list = [
            f"DOMAIN,checkip.amazonaws.com,{home_grp}",
            f"DOMAIN,api64.ipify.org,{home_grp}",
            f"DOMAIN,ipv4.icanhazip.com,{direct_grp}",
            f"DOMAIN,ident.me,{direct_grp}",
        ]
        if backup_names:
            proxy_rule_list.append(f"DOMAIN,v4.ident.me,{backup_grp}")
            proxy_rule_list.append(f"DOMAIN,ifconfig.me,{backup_grp}")

        reject_rule_list = []
        rewrite_target = ov_def_grp if ov_def_grp in group_names else (default_group if default_group != "DIRECT" else group_names[0])
        for r in base_rules:
            parts = _split_mihomo_rule(r)
            rtype = parts[0].upper() if parts else ""
            if rtype in ("MATCH", "RULE-SET", "SUB-RULE"):
                continue
            if len(parts) >= 3:
                act_up = parts[2].upper()
                if act_up == "DIRECT":
                    if r not in direct_rule_list:
                        direct_rule_list.append(r)
                elif act_up in ("REJECT", "REJECT-DROP"):
                    if r not in reject_rule_list:
                        reject_rule_list.append(r)
                elif act_up == "PROXY":
                    parts[2] = rewrite_target
                    rewritten = ",".join(parts)
                    if rewritten not in proxy_rule_list:
                        proxy_rule_list.append(rewritten)

        mac_live_ips = get_mac_to_live_ips()
        bound_ip_owner = {}
        for c_item in policies.get("clients", []):
            b_ip = str(c_item.get("ip", "")).strip()
            b_mac = str(c_item.get("mac", "")).lower().strip()
            if b_ip and b_mac:
                bound_ip_owner[b_ip] = b_mac

        client_pure_direct_rules = []
        client_rules_by_group = {gn: [] for gn in group_names}
        active_group_set = set(group_names)

        for c in policies.get("clients", []):
            ip = str(c.get("ip", "")).strip()
            mac = str(c.get("mac", "")).lower().strip()
            grp = str(c.get("group") or default_group).strip()
            target_ips = []
            if re.match(r"^\d+\.\d+\.\d+\.\d+$", ip) or (":" in ip and not ip.startswith("fe80:")):
                target_ips.append(ip)
            if mac and mac in mac_live_ips:
                for l_ip in mac_live_ips[mac]:
                    owner_mac = bound_ip_owner.get(l_ip)
                    if owner_mac and owner_mac != mac:
                        continue
                    if l_ip not in target_ips:
                        target_ips.append(l_ip)
            for tip in target_ips:
                cidr_suffix = "/128" if ":" in tip else "/32"
                if grp == "DIRECT":
                    rule_s = f"SRC-IP-CIDR,{tip}{cidr_suffix},DIRECT"
                    if rule_s not in client_pure_direct_rules:
                        client_pure_direct_rules.append(rule_s)
                elif grp in active_group_set:
                    rule_s = f"SRC-IP-CIDR,{tip}{cidr_suffix},{grp}"
                    if rule_s not in client_rules_by_group[grp]:
                        client_rules_by_group[grp].append(rule_s)

        final_rules = []
        final_rules.extend(client_pure_direct_rules)
        final_rules.extend(direct_rule_list)
        final_rules.extend(reject_rule_list)
        for gn in group_names:
            final_rules.extend(client_rules_by_group[gn])
        final_rules.extend(proxy_rule_list)
        final_rules.append(f"MATCH,{default_group}")

        out = _emit_merged_mihomo_yaml(all_proxy_lines, built_groups, final_rules)
        ui_prof_label = str((ov.get("ui") or {}).get("profile_label") or "").strip()
        if backup_names and ui_prof_label and not extra_sources:
            meta_name = ui_prof_label
        else:
            meta_name = f"融合分流 ({' + '.join(group_names)})"
        result = _save_merged_mihomo_config(merged_yaml, out, meta_name, saved_sel, apply_live)

        total_client_rules = len(client_pure_direct_rules) + sum(len(v) for v in client_rules_by_group.values())
        return {
            **result,
            "groups": [{"name": g["name"], "count": g["count"]} for g in built_groups],
            "default_group": default_group,
            "home_count": len(home_names),
            "direct_count": len(direct_names),
            "backup_count": len(backup_names),
            "client_rules_count": total_client_rules,
        }

    # Open-source adaptive multi-subscription merge
    sources = discover_vpn_sources()
    valid_sources = []
    for src in sources:
        proxies, rules = extract_mihomo_sub_data(src["yaml_path"])
        if proxies:
            src_copy = dict(src)
            src_copy["proxies"] = proxies
            src_copy["rules"] = rules
            valid_sources.append(src_copy)

    # 独立 Profile 已由 discover_vpn_sources 发现，不能把上一次融合结果当作输入。
    if not valid_sources:
        return {"ok": 0, "error": "未找到可用的订阅节点数据，请先在「订阅管理」中添加订阅"}

    used_names = set()
    all_proxy_lines = []
    built_groups = []
    base_rules = []

    for src in valid_sources:
        grp_name = str(src.get("group") or src.get("name") or "PROXY").strip()
        if any(g["name"] == grp_name for g in built_groups):
            grp_name = f"{grp_name}-{src['id']}"

        port443_nodes = []
        other_nodes = []
        for p in src["proxies"]:
            pname = p["name"]
            if pname in used_names:
                new_name = f"{pname} ({grp_name})"
                p_lines = _rename_proxy_lines(p["lines"], new_name)
                pname = new_name
                all_proxy_lines.extend(p_lines)
            else:
                all_proxy_lines.extend(p["lines"])
            used_names.add(pname)
            if _is_ipv4_port443_proxy(p.get("lines", [])):
                port443_nodes.append(pname)
            else:
                other_nodes.append(pname)

        ordered_nodes = order_group_nodes(port443_nodes + other_nodes, grp_name)
        if grp_name not in saved_sel and ordered_nodes:
            saved_sel[grp_name] = ordered_nodes[0]

        built_groups.append({
            "name": grp_name,
            "nodes": ordered_nodes,
            "source_id": src["id"],
            "count": max(0, len(ordered_nodes) - 1),
        })

        for r in src["rules"]:
            if r not in base_rules:
                base_rules.append(r)

    group_names = [g["name"] for g in built_groups]
    policies = load_client_policies()
    default_group = policies.get("default_group", "")
    if default_group not in group_names and default_group != "DIRECT":
        default_group = group_names[0] if group_names else "DIRECT"

    subnet_prefix, _ = get_lan_subnet()
    direct_rule_list = [
        f"IP-CIDR,{subnet_prefix}0/24,DIRECT,no-resolve",
    ]
    ts_info = get_tailscale_status()
    if ts_info.get("installed"):
        direct_rule_list.extend([
            "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
            "PROCESS-NAME,tailscaled,DIRECT",
            "PROCESS-NAME,tailscale,DIRECT",
            "DST-PORT,3478,DIRECT",
            "DOMAIN-SUFFIX,tailscale.com,DIRECT",
            "DOMAIN-SUFFIX,tailscale.io,DIRECT",
            "DOMAIN-SUFFIX,tailscale.net,DIRECT",
        ])

    proxy_rule_list = []
    if len(group_names) >= 1:
        proxy_rule_list.append(f"DOMAIN,checkip.amazonaws.com,{group_names[0]}")
        proxy_rule_list.append(f"DOMAIN,api64.ipify.org,{group_names[0]}")
    if len(group_names) >= 2:
        proxy_rule_list.append(f"DOMAIN,ipv4.icanhazip.com,{group_names[1]}")
        proxy_rule_list.append(f"DOMAIN,ident.me,{group_names[1]}")
    if len(group_names) >= 3:
        proxy_rule_list.append(f"DOMAIN,v4.ident.me,{group_names[2]}")
        proxy_rule_list.append(f"DOMAIN,ifconfig.me,{group_names[2]}")

    reject_rule_list = []
    for r in base_rules:
        parts = _split_mihomo_rule(r)
        rtype = parts[0].upper() if parts else ""
        if rtype in ("MATCH", "RULE-SET", "SUB-RULE"):
            continue
        if len(parts) >= 3:
            act_up = parts[2].upper()
            if act_up == "DIRECT":
                if r not in direct_rule_list:
                    direct_rule_list.append(r)
            elif act_up in ("REJECT", "REJECT-DROP"):
                if r not in reject_rule_list:
                    reject_rule_list.append(r)
            else:
                parts[2] = default_group if default_group != "DIRECT" else (group_names[0] if group_names else "DIRECT")
                rewritten = ",".join(parts)
                if rewritten not in proxy_rule_list:
                    proxy_rule_list.append(rewritten)

    mac_live_ips = get_mac_to_live_ips()
    bound_ip_owner = {}
    for c_item in policies.get("clients", []):
        b_ip = str(c_item.get("ip", "")).strip()
        b_mac = str(c_item.get("mac", "")).lower().strip()
        if b_ip and b_mac:
            bound_ip_owner[b_ip] = b_mac

    client_pure_direct_rules = []
    client_proxy_rules = []
    for c in policies.get("clients", []):
        ip = str(c.get("ip", "")).strip()
        mac = str(c.get("mac", "")).lower().strip()
        grp = str(c.get("group", default_group)).strip()
        if grp not in group_names and grp != "DIRECT":
            grp = default_group
        target_ips = []
        if re.match(r"^\d+\.\d+\.\d+\.\d+$", ip) or (":" in ip and not ip.startswith("fe80:")):
            target_ips.append(ip)
        if mac and mac in mac_live_ips:
            for l_ip in mac_live_ips[mac]:
                owner_mac = bound_ip_owner.get(l_ip)
                if owner_mac and owner_mac != mac:
                    continue
                if l_ip not in target_ips:
                    target_ips.append(l_ip)
        for tip in target_ips:
            cidr_suffix = "/128" if ":" in tip else "/32"
            rule_s = f"SRC-IP-CIDR,{tip}{cidr_suffix},{grp}"
            if grp == "DIRECT":
                if rule_s not in client_pure_direct_rules:
                    client_pure_direct_rules.append(rule_s)
            else:
                if rule_s not in client_proxy_rules:
                    client_proxy_rules.append(rule_s)

    final_rules = []
    final_rules.extend(client_pure_direct_rules)
    final_rules.extend(direct_rule_list)
    final_rules.extend(reject_rule_list)
    final_rules.extend(client_proxy_rules)
    final_rules.extend(proxy_rule_list)
    final_rules.append(f"MATCH,{default_group}")

    out = _emit_merged_mihomo_yaml(all_proxy_lines, built_groups, final_rules)
    profile_title = " + ".join(group_names) if len(group_names) > 1 else (group_names[0] if group_names else "Mihomo")
    meta_name = f"自适应分流 ({profile_title})" if len(group_names) > 1 else profile_title
    result = _save_merged_mihomo_config(merged_yaml, out, meta_name, saved_sel, apply_live)

    return {
        **result,
        "groups": [{"name": g["name"], "count": g["count"]} for g in built_groups],
        "default_group": default_group,
        "client_rules_count": len(client_pure_direct_rules) + len(client_proxy_rules),
    }


def parse_mihomo_proxies_and_groups(yaml_path):
    if not os.path.exists(yaml_path):
        return [], [], {}
    try:
        with open(yaml_path, 'r', encoding='utf-8', errors='ignore') as f:
            lines = f.readlines()
    except Exception:
        return [], [], {}

    proxies = []
    proxy_groups = []
    current_section = None
    curr_proxy = None
    curr_group = None
    item_dash_indent = None
    base_sub_indent = None

    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith('#'):
            continue
        
        if not line.startswith(' ') and not line.startswith('\t') and stripped.endswith(':'):
            sec = stripped[:-1].strip()
            if sec in ('proxies', 'proxy-groups', 'rules', 'dns', 'tun', 'sniffer'):
                current_section = sec
                curr_proxy = None
                curr_group = None
                item_dash_indent = None
                base_sub_indent = None
                continue

        if current_section == 'proxies':
            lead_spaces = len(line) - len(line.lstrip(' '))
            if (stripped.startswith('- ') or stripped == '-') and (item_dash_indent is None or lead_spaces <= item_dash_indent):
                if item_dash_indent is None:
                    item_dash_indent = lead_spaces
                base_sub_indent = None
                curr_proxy = {}
                proxies.append(curr_proxy)
                item_content = stripped[2:].strip() if len(stripped) > 1 else ''
                if item_content.startswith('{'):
                    flow_obj = _parse_flow_mapping(item_content)
                    if isinstance(flow_obj, dict):
                        for fk in ('name', 'type', 'server', 'port', 'udp'):
                            if fk in flow_obj and flow_obj[fk] != '':
                                curr_proxy[fk] = str(flow_obj[fk])
                elif ':' in item_content:
                    k, v = item_content.split(':', 1)
                    k = _yaml_unquote(k)
                    v = _yaml_unquote(v)
                    if k in ('name', 'type', 'server', 'port', 'udp'):
                        curr_proxy[k] = v
            elif curr_proxy is not None:
                if not stripped.startswith('- '):
                    if base_sub_indent is None or lead_spaces < base_sub_indent:
                        base_sub_indent = lead_spaces
                    if lead_spaces == base_sub_indent and ':' in stripped:
                        k, v = stripped.split(':', 1)
                        k = _yaml_unquote(k)
                        v = _yaml_unquote(v)
                        if k in ('name', 'type', 'server', 'port', 'udp'):
                            curr_proxy[k] = v

        elif current_section == 'proxy-groups':
            lead_spaces = len(line) - len(line.lstrip(' '))
            if (stripped.startswith('- ') or stripped == '-') and (item_dash_indent is None or lead_spaces <= item_dash_indent):
                if item_dash_indent is None:
                    item_dash_indent = lead_spaces
                after_dash = stripped[2:].strip() if len(stripped) > 1 else ''
                if after_dash.startswith('{'):
                    flow_grp = _parse_flow_mapping(after_dash) or {}
                    g_name = str(flow_grp.get('name', ''))
                    g_prx = [str(x) for x in (flow_grp.get('proxies') or [])] if isinstance(flow_grp.get('proxies'), list) else []
                    curr_group = {'name': g_name, 'proxies': g_prx}
                elif ':' in after_dash:
                    gk, gv = after_dash.split(':', 1)
                    curr_group = {'name': _yaml_unquote(gv) if _yaml_unquote(gk) == 'name' else '', 'proxies': []}
                else:
                    curr_group = {'name': '', 'proxies': []}
                proxy_groups.append(curr_group)
            elif curr_group is not None:
                if stripped.startswith('- '):
                    node_name = _yaml_unquote(stripped[2:].strip())
                    curr_group['proxies'].append(node_name)
                elif ':' in stripped:
                    gk, gv = stripped.split(':', 1)
                    gk_u = _yaml_unquote(gk)
                    if gk_u == 'name' and not curr_group['name']:
                        curr_group['name'] = _yaml_unquote(gv)
                    elif gk_u == 'proxies' and gv.strip().startswith('['):
                        curr_group['proxies'].extend(_parse_flow_sequence(gv.strip()))

    proxy_map = {}
    for p in proxies:
        name = p.get('name')
        if name:
            proxy_map[name] = p
    return proxies, proxy_groups, proxy_map

_VPN_PROFILE_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}")


def _valid_vpn_profile_id(profile_id):
    """防路径穿越：profile_id 只允许字母数字与 _.-，且不含路径分隔符"""
    return isinstance(profile_id, str) and bool(_VPN_PROFILE_ID_RE.fullmatch(profile_id))



def get_vpn_nodes(profile_id=None):
    ov_ids = _get_overlay_source_ids()
    sources = discover_vpn_sources()
    if not profile_id or profile_id in ov_ids or (len(sources) > 1 and any(s["id"] == profile_id for s in sources)):
        profile_id = "mihomo"
    if not _valid_vpn_profile_id(profile_id):
        return {"ok": 0, "error": "无效的 profile 标识", "groups": [], "ui_meta": get_vpn_ui_meta([])}

    merged_cfg = f"{VPN_BASE_DIR}/profiles/{profile_id}/config.yaml"
    if os.path.exists(merged_cfg):
        if _merged_config_needs_overlay_sync(merged_cfg):
            build_merged_vpn_config(apply_live=True)
    elif sources or _has_any_overlay_profile():
        build_merged_vpn_config(apply_live=True)

    yaml_path = "/run/mu300-vpn/mihomo.yaml"
    if VPN_BASE_DIR != "/etc/mu300/vpn" or not os.path.exists(yaml_path) or os.path.getsize(yaml_path) == 0:
        if os.path.exists(merged_cfg):
            yaml_path = merged_cfg
    if not os.path.exists(yaml_path):
        return {
            "ok": 0,
            "error": "暂未配置 VPN 订阅，请先在「订阅管理」中添加订阅链接",
            "groups": [],
            "ui_meta": get_vpn_ui_meta([]),
        }

    proxies, proxy_groups, proxy_map = parse_mihomo_proxies_and_groups(yaml_path)

    sel_path = f"{VPN_BASE_DIR}/profiles/{profile_id}/panel-selection.json"
    saved_selection = {}
    if os.path.exists(sel_path):
        try:
            with open(sel_path, "r", encoding="utf-8") as sf:
                saved_selection = json.load(sf)
        except Exception:
            pass

    live_proxies = {}
    status_code, live_data = mihomo_controller_request("GET", "/proxies", timeout=1.5)
    if status_code == 200 and isinstance(live_data, dict):
        live_proxies = live_data.get("proxies", {})

    groups = []
    for g in proxy_groups:
        g_name = g["name"]
        if not g_name:
            continue
        live_group = live_proxies.get(g_name, {}) if isinstance(live_proxies, dict) else {}
        g_nodes = []
        for n_name in g["proxies"]:
            live_node = live_proxies.get(n_name, {}) if isinstance(live_proxies, dict) else {}
            hist = live_node.get("history") or []
            last_delay = hist[-1].get("delay") if hist and isinstance(hist[-1], dict) else None
            delay_val = last_delay if isinstance(last_delay, int) and last_delay > 0 else None
            if n_name in proxy_map:
                p_info = proxy_map[n_name]
                p_meta = _format_vpn_protocol_meta(
                    p_info.get("type", "vless"),
                    live_node=live_node,
                    p_info=p_info,
                    live_proxies=live_proxies,
                )
                g_nodes.append({
                    "name": p_info["name"],
                    "type": p_meta["type"],
                    "udp": p_meta["udp"],
                    "xudp": p_meta["xudp"],
                    "udp_cap": p_meta["udp_cap"],
                    "type_label": p_meta["type_label"],
                    "delay": delay_val,
                    "tested": bool(hist),
                })
            else:
                fallback_raw = "Selector" if n_name not in ("DIRECT", "REJECT") else n_name.capitalize()
                p_meta = _format_vpn_protocol_meta(
                    fallback_raw,
                    live_node=live_node,
                    live_proxies=live_proxies,
                )
                g_nodes.append({
                    "name": n_name,
                    "type": p_meta["type"],
                    "udp": p_meta["udp"],
                    "xudp": p_meta["xudp"],
                    "udp_cap": p_meta["udp_cap"],
                    "type_label": p_meta["type_label"],
                    "delay": delay_val,
                    "tested": bool(hist),
                })

        selected = live_group.get("now") or (saved_selection.get(g_name) if isinstance(saved_selection, dict) else None)
        if not selected and g["proxies"]:
            selected = g["proxies"][0]

        groups.append({
            "name": g_name,
            "selected": selected,
            "nodes": g_nodes,
        })

    if not groups and proxies:
        all_nodes = []
        for p in proxy_map.values():
            p_meta = _format_vpn_protocol_meta(p.get("type", "vless"), p_info=p)
            all_nodes.append({
                "name": p["name"],
                "type": p_meta["type"],
                "udp": p_meta["udp"],
                "xudp": p_meta["xudp"],
                "udp_cap": p_meta["udp_cap"],
                "type_label": p_meta["type_label"],
                "delay": None,
                "tested": False,
            })
        groups.append({
            "name": "PROXY",
            "selected": all_nodes[0]["name"] if all_nodes else "",
            "nodes": all_nodes,
        })

    ui_meta = get_vpn_ui_meta(groups)
    pols = load_client_policies()
    pols["ui_meta"] = ui_meta
    return {
        "ok": 1,
        "id": profile_id,
        "groups": groups,
        "policies": pols,
        "ui_meta": ui_meta,
    }


def test_node_latency(profile_id, group_name, node_name):
    if not node_name:
        return {"ok": 0, "error": "missing node"}
    if profile_id and not _valid_vpn_profile_id(profile_id):
        return {"ok": 0, "error": "无效的 profile 标识"}
    if node_name == 'DIRECT':
        return {"ok": 1, "delay": 1}
    if node_name == 'REJECT':
        return {"ok": 1, "delay": None}

    # 优先通过 Mihomo 控制 socket 进行真实的代理链路 HTTPS 延迟测速 (真实反映经过代理节点的端到端延迟)
    for test_url in ["http://cp.cloudflare.com/generate_204", "https://www.gstatic.com/generate_204"]:
        q = urllib.parse.urlencode({"url": test_url, "timeout": 3000})
        code, res = mihomo_controller_request("GET", f"/proxies/{urllib.parse.quote(node_name, safe='')}/delay?{q}", timeout=3.5)
        if code == 200 and isinstance(res, dict) and isinstance(res.get("delay"), int) and res["delay"] > 0:
            return {"ok": 1, "delay": res["delay"]}

    # Fallback: 若控制 socket 未响应或临时异常，退化为 TCP 握手测速
    yaml_candidates = [
        '/run/mu300-vpn/mihomo.yaml',
        f'/etc/mu300/vpn/profiles/{profile_id or "mihomo"}/config.yaml'
    ]
    p_info = None
    for yp in yaml_candidates:
        _, _, p_map = parse_mihomo_proxies_and_groups(yp)
        if node_name in p_map:
            p_info = p_map[node_name]
            break

    if p_info and p_info.get('server'):
        server = p_info['server']
        port = int(p_info.get('port', 443))
        t0 = time.time()
        try:
            s = socket.create_connection((server, port), timeout=2.5)
            s.close()
            ms = max(1, round((time.time() - t0) * 1000))
            return {"ok": 1, "delay": ms}
        except Exception:
            pass

    return {"ok": 1, "delay": None, "error": "节点连接超时"}



def _persist_selected_node_in_yaml(cfg_path, group_name, node_name):
    """在指定 Mihomo YAML 文件的 proxy-groups 段内将选中节点原子重排至首位。"""
    if not os.path.exists(cfg_path):
        return
    with open(cfg_path, "r", encoding="utf-8", errors="ignore") as f:
        lines = f.readlines()

    new_lines = []
    in_pg = False
    cur_g_name = None
    cur_g_proxies = []
    in_g_proxies = False

    def flush_group():
        if cur_g_name and cur_g_proxies:
            reordered = list(cur_g_proxies)
            if cur_g_name == group_name and node_name in reordered:
                reordered.remove(node_name)
                reordered.insert(0, node_name)
            for px in reordered:
                new_lines.append(f"    - {_yaml_quote(px)}\n")

    for line in lines:
        st = line.strip()
        if not line.startswith(" ") and not line.startswith("\t") and st.endswith(":"):
            sec = st[:-1].strip()
            if in_g_proxies:
                flush_group()
                in_g_proxies = False
            in_pg = (sec == "proxy-groups")
            new_lines.append(line)
            continue

        if in_pg:
            if st.startswith("- name:"):
                if in_g_proxies:
                    flush_group()
                    in_g_proxies = False
                cur_g_name = _yaml_unquote(st.split(":", 1)[1])
                cur_g_proxies = []
                new_lines.append(f"  - name: {_yaml_quote(cur_g_name)}\n")
            elif st.startswith("proxies:"):
                in_g_proxies = True
                new_lines.append(line)
            elif in_g_proxies:
                if st.startswith("- "):
                    pname = _yaml_unquote(st[2:].strip())
                    cur_g_proxies.append(pname)
                else:
                    flush_group()
                    in_g_proxies = False
                    new_lines.append(line)
            else:
                new_lines.append(line)
        else:
            new_lines.append(line)

    if in_g_proxies:
        flush_group()

    _write_text_safe(cfg_path, "".join(new_lines))


def select_vpn_node(profile_id, group_name, node_name):
    ov_ids = _get_overlay_source_ids()
    sources = discover_vpn_sources()
    if not profile_id or profile_id in ov_ids or (len(sources) > 1 and any(s["id"] == profile_id for s in sources)):
        profile_id = "mihomo"
    if not _valid_vpn_profile_id(profile_id):
        return {"ok": 0, "error": "无效的 profile 标识", "groups": []}
    group_name = str(group_name or "").strip()
    node_name = str(node_name or "").strip()
    if not group_name or not node_name or any(ch in (group_name + node_name) for ch in "\r\n\x00"):
        return {"ok": 0, "error": "无效的策略组或节点名称", "groups": []}

    prof_cfg_path = f"{VPN_BASE_DIR}/profiles/{profile_id}/config.yaml"
    rt_cfg_path = "/run/mu300-vpn/mihomo.yaml"

    with _vpn_config_file_lock():
        check_yaml = prof_cfg_path if os.path.exists(prof_cfg_path) else (rt_cfg_path if (VPN_BASE_DIR == "/etc/mu300/vpn" and os.path.exists(rt_cfg_path)) else "")
        if check_yaml:
            _, parsed_groups, _ = parse_mihomo_proxies_and_groups(check_yaml)
            if parsed_groups:
                g_map = {g["name"]: g.get("proxies", []) for g in parsed_groups if g.get("name")}
                if group_name not in g_map:
                    return {"ok": 0, "error": f"策略组不存在: {group_name}", "groups": []}
                if g_map[group_name] and node_name not in g_map[group_name]:
                    return {"ok": 0, "error": f"节点不属于策略组 {group_name}: {node_name}", "groups": []}
        else:
            l_code, l_data = mihomo_controller_request("GET", "/proxies", timeout=1.5)
            if l_code == 200 and isinstance(l_data, dict) and isinstance(l_data.get("proxies"), dict):
                l_prx = l_data["proxies"]
                g_obj = l_prx.get(group_name)
                if not isinstance(g_obj, dict):
                    return {"ok": 0, "error": f"策略组不存在: {group_name}", "groups": []}
                g_all = g_obj.get("all")
                if isinstance(g_all, list) and g_all and node_name not in g_all:
                    return {"ok": 0, "error": f"节点不属于策略组 {group_name}: {node_name}", "groups": []}

        sel_path = f"{VPN_BASE_DIR}/profiles/{profile_id}/panel-selection.json"
        saved = {}
        if os.path.exists(sel_path):
            try:
                with open(sel_path, "r", encoding="utf-8") as f:
                    saved = json.load(f)
                if not isinstance(saved, dict):
                    saved = {}
            except Exception:
                saved = {}
        saved[group_name] = node_name
        try:
            os.makedirs(os.path.dirname(sel_path), exist_ok=True)
            _write_text_safe(sel_path, json.dumps(saved, ensure_ascii=False, indent=2))
        except Exception as e:
            print(f"[VPN Node Select] 保存选择配置失败: {e}")

        target_cfgs = [prof_cfg_path]
        if VPN_BASE_DIR == "/etc/mu300/vpn":
            target_cfgs.append(rt_cfg_path)
        for cfg_path in target_cfgs:
            try:
                _persist_selected_node_in_yaml(cfg_path, group_name, node_name)
            except Exception as e:
                print(f"[VPN Node Select] 重排失败: {e}")

    code, _ = mihomo_controller_request(
        "PUT",
        f"/proxies/{urllib.parse.quote(group_name, safe='')}",
        body={"name": node_name},
        timeout=2.5,
    )
    if code not in (200, 204):
        if isinstance(code, int) and 400 <= code < 500:
            res = get_vpn_nodes(profile_id)
            if isinstance(res, dict):
                res.setdefault("warning", f"Mihomo 拒绝切换 (HTTP {code})，已保存选择但未热生效")
            return res
        try:
            subprocess.run(["/opt/mu300/bin/mu300-vpn", "restart"], capture_output=True, timeout=12)
        except Exception as e:
            print(f"[VPN Restart] 失败: {e}")

    return get_vpn_nodes(profile_id)


def list_vpn_subscriptions():
    """返回所有已保存的订阅列表及对应策略组名称、节点数"""
    sources = discover_vpn_sources()
    subs = []
    for s in sources:
        if not s.get("url"):
            continue
        proxies, _ = extract_mihomo_sub_data(s["yaml_path"])
        host = ""
        try:
            host = urllib.parse.urlparse(s["url"]).netloc
        except Exception:
            pass
        subs.append({
            "id": s["id"],
            "name": s["name"],
            "group": s["group"],
            "host": host,
            "interval": s["interval"],
            "updated": s["updated"],
            "count": len(proxies),
        })
    return {"ok": 1, "subscriptions": subs}


def add_vpn_subscription(req):
    """新增或更新一条 Clash/Mihomo 订阅并立即拉取合成"""
    name = str(req.get("name", "")).strip()
    url = str(req.get("url", "")).strip()
    group = str(req.get("group", "")).strip() or name
    interval = str(req.get("interval", 24)).strip()
    sub_id = str(req.get("id", "")).strip().lower()

    if not name or not url or not url.startswith(("http://", "https://")):
        return {"ok": 0, "error": "请提供有效的订阅名称和 HTTP/HTTPS 订阅链接"}

    if sub_id in _RESERVED_VPN_SUB_IDS:
        return {"ok": 0, "error": f"订阅 ID {sub_id} 为内部配置保留，请更换 ID"}

    if not sub_id or not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,30}", sub_id):
        slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
        if not slug:
            slug = f"sub-{int(time.time()) % 100000}"
        sub_id = slug[:24]
        if sub_id in _RESERVED_VPN_SUB_IDS:
            sub_id += "-sub"

    s_dir = f"{VPN_BASE_DIR}/subscriptions/{sub_id}"
    os.makedirs(s_dir, exist_ok=True)
    _write_text_safe(os.path.join(s_dir, "url"), url + "\n")
    _write_kv_meta(os.path.join(s_dir, "meta"), {
        "NAME": name,
        "GROUP": group,
        "INTERVAL": interval,
        "ADDED": str(int(time.time())),
    })

    ref_res = refresh_vpn_subscription(sub_id)
    if not ref_res.get("ok"):
        return ref_res
    return {"ok": 1, "id": sub_id, "name": name, "group": group, "refresh": ref_res}


def remove_vpn_subscription(req):
    """删除指定订阅及其缓存 Profile，并重新合成活动配置"""
    import shutil
    sub_id = str(req.get("id", "")).strip()
    if sub_id.lower() in _RESERVED_VPN_SUB_IDS or not re.fullmatch(r"[a-zA-Z0-9_-]{1,32}", sub_id):
        return {"ok": 0, "error": "无效的订阅 ID"}
    with VPN_SUB_REFRESH_LOCK, _vpn_config_file_lock():
        sub_dir = f"{VPN_BASE_DIR}/subscriptions/{sub_id}"
        if not os.path.isdir(sub_dir):
            return {"ok": 0, "error": "未找到指定订阅"}
        if not any(s["id"] != sub_id for s in discover_vpn_sources()):
            return {"ok": 0, "id": sub_id, "error": "为避免代理中断，已保留最后一个订阅，请先添加替代订阅"}

        # 同分区暂存至发现范围外，融合或应用失败时连同订阅缓存一起恢复。
        moved = {}
        try:
            tmp = tempfile.mkdtemp(prefix=".sub-remove-", dir=VPN_BASE_DIR)
            try:
                for kind in ("subscriptions", "profiles"):
                    src = f"{VPN_BASE_DIR}/{kind}/{sub_id}"
                    if os.path.exists(src):
                        dest = os.path.join(tmp, kind)
                        os.replace(src, dest)
                        moved[src] = dest
                merged = build_merged_vpn_config(apply_live=True)
                if not merged.get("ok"):
                    return {"ok": 0, "id": sub_id, "merged": merged, "error": merged["error"]}
                moved.clear()
            finally:
                for src, dest in moved.items():
                    os.replace(dest, src)
                shutil.rmtree(tmp)
        except OSError as exc:
            return {"ok": 0, "error": f"删除订阅失败：{exc}"}
        return {"ok": 1, "id": sub_id}


def load_sub_auto_refresh_state():
    """读取订阅 24 小时自动检测更新状态。"""
    default_state = {
        "enabled": True,
        "interval_hours": 24,
        "last_check_ts": 0,
        "last_check_at": "",
        "last_change_ts": 0,
        "last_change_at": "",
        "last_source": "",
        "changed_ids": [],
        "unchanged_ids": [],
        "failed_ids": [],
        "next_check_ts": 0,
        "next_check_at": "",
    }
    state_path = _vpn_sub_state_path()
    if os.path.exists(state_path):
        try:
            with open(state_path, "r", encoding="utf-8", errors="ignore") as f:
                data = json.load(f)
            if isinstance(data, dict):
                default_state.update(data)
        except Exception:
            pass
    return default_state


def save_sub_auto_refresh_state(state):
    """持久化订阅 24 小时自动检测更新状态。"""
    state_path = _vpn_sub_state_path()
    try:
        os.makedirs(os.path.dirname(state_path), exist_ok=True)
        _write_text_safe(state_path, json.dumps(state, ensure_ascii=False, indent=2))
    except Exception:
        pass


def refresh_vpn_subscription(sub_id="all", only_if_changed=False, force=False, source="manual"):
    """拉取全部或指定订阅最新节点，按需保存并应用融合配置。"""
    subs_dir = f"{VPN_BASE_DIR}/subscriptions"
    if not os.path.exists(subs_dir):
        return {"ok": 0, "error": "订阅目录不存在"}

    if isinstance(sub_id, dict):
        only_if_changed = bool(sub_id.get("only_if_changed", only_if_changed))
        force = bool(sub_id.get("force", force))
        sub_id = sub_id.get("id", "all")

    sid_str = str(sub_id or "").strip()
    if "/" in sid_str or "\\" in sid_str or ".." in sid_str:
        return {"ok": 0, "error": "订阅标识无效"}

    is_all_scope = sid_str in ("all", "mihomo", "")
    if is_all_scope:
        targets = sorted(d for d in os.listdir(subs_dir) if os.path.isdir(os.path.join(subs_dir, d)))
    else:
        if os.path.isdir(os.path.join(subs_dir, sid_str)):
            targets = [sid_str]
        else:
            return {"ok": 0, "error": f"未找到订阅: {sid_str}"}

    if not targets:
        return {"ok": 0, "error": "未找到匹配的订阅"}

    with VPN_SUB_REFRESH_LOCK:
        results = []
        changed_ids = []
        unchanged_ids = []
        failed_ids = []

        for sid in targets:
            s_path = os.path.join(subs_dir, sid)
            url_file = os.path.join(s_path, "url")
            if not os.path.exists(url_file):
                continue
            try:
                with open(url_file, "r", encoding="utf-8") as f:
                    url = f.read().strip()
                if not url:
                    continue

                content = ""
                # 默认严格校验 TLS 证书；自签名机场可在订阅目录放置 insecure 标记文件显式放行
                sub_insecure = os.path.exists(os.path.join(s_path, "insecure"))
                try:
                    ctx = _sub_ssl_context(sub_insecure)
                    req = urllib.request.Request(url, headers={"User-Agent": SUB_FETCH_USER_AGENT})
                    with urllib.request.urlopen(req, context=ctx, timeout=10) as resp:
                        content = resp.read(SUB_FETCH_MAX_BYTES).decode("utf-8", errors="ignore")
                except Exception as fetch_exc:
                    if _is_cert_verify_error(fetch_exc):
                        # 证书校验失败可能是中间人劫持，禁止静默回退到直连通道
                        raise RuntimeError(f"订阅服务器 TLS 证书校验失败: {fetch_exc}")
                    # 当代理节点因改 SNI 全挂导致 1.1.1.1 DNS 超时时，自动打标 0x2d0 绕过隧道直连蜂窝网卡拉取
                    content = _fetch_url_direct_uplink(url, timeout=15, insecure=sub_insecure)

                out_lines = _normalize_subscription_yaml(content)
                parsed_proxies, _ = _extract_mihomo_sub_data_lines(out_lines)
                if not parsed_proxies:
                    failed_ids.append(sid)
                    results.append({"id": sid, "ok": 0, "changed": False, "error": "订阅内容无效或无可用节点"})
                    continue

                new_text = "".join(out_lines)
                prof_target_dir = f"{VPN_BASE_DIR}/profiles/{sid}"
                cfg_target_path = f"{prof_target_dir}/config.yaml"
                existing_exists = os.path.exists(cfg_target_path)
                existing_text = ""
                if existing_exists:
                    try:
                        with open(cfg_target_path, "r", encoding="utf-8", errors="ignore") as ef:
                            existing_text = ef.read()
                    except Exception:
                        existing_text = ""

                is_changed = bool(
                    force
                    or (not existing_exists)
                    or (_subscription_content_fingerprint(existing_text) != _subscription_content_fingerprint(new_text))
                )

                if is_changed:
                    os.makedirs(prof_target_dir, exist_ok=True)
                    _write_text_safe(cfg_target_path, new_text)

                    now_ts = str(int(time.time()))
                    meta_file = os.path.join(s_path, "meta")
                    if os.path.exists(meta_file):
                        try:
                            with open(meta_file, "r", encoding="utf-8") as mf:
                                m_txt = mf.read()
                            if "UPDATED=" in m_txt:
                                m_txt = re.sub(r"UPDATED=.*", f"UPDATED='{now_ts}'", m_txt)
                            else:
                                m_txt += f"\nUPDATED='{now_ts}'\n"
                            if "COUNT=" in m_txt:
                                m_txt = re.sub(r"COUNT=.*", f"COUNT='{len(parsed_proxies)}'", m_txt)
                            else:
                                m_txt += f"COUNT='{len(parsed_proxies)}'\n"
                            _write_text_safe(meta_file, m_txt)
                        except Exception:
                            pass

                    changed_ids.append(sid)
                    results.append({"id": sid, "ok": 1, "changed": True, "count": len(parsed_proxies)})
                else:
                    unchanged_ids.append(sid)
                    results.append({"id": sid, "ok": 1, "changed": False, "skipped": True, "count": len(parsed_proxies)})
            except Exception as e:
                err_s = re.sub(r"https?://\S+", "<REDACTED_URL>", str(e))
                failed_ids.append(sid)
                results.append({"id": sid, "ok": 0, "changed": False, "error": err_s})

        any_changed = len(changed_ids) > 0
        merged_cfg_path = f"{VPN_BASE_DIR}/profiles/mihomo/config.yaml"
        need_init_merge = False
        if not only_if_changed:
            if not os.path.exists(merged_cfg_path):
                need_init_merge = True
            elif _merged_config_needs_overlay_sync(merged_cfg_path):
                need_init_merge = True

        # 原始订阅已更新但上次融合失败时，即使下载内容相同也要重试应用。
        state = load_sub_auto_refresh_state()
        pending = state.get("merge_pending", False)
        if any_changed or force or need_init_merge or pending:
            # 离线目录只生成文件，避免用另一份订阅改动本机 /run 下的活动配置。
            live = VPN_BASE_DIR == "/etc/mu300/vpn" or MIHOMO_RUNTIME_YAML != "/run/mu300-vpn/mihomo.yaml"
            merge_res = build_merged_vpn_config(apply_live=live)
            state["merge_pending"] = not merge_res.get("ok")
        else:
            merge_res = {"ok": 1, "skipped": True, "reason": "no_changes"}

        if is_all_scope or source == "auto":
            now_epoch = int(time.time())
            now_str = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now_epoch))
            interval_hours = max(1, int(state.get("interval_hours", 24) or 24))
            next_epoch = now_epoch + interval_hours * 3600
            state["last_check_ts"] = now_epoch
            state["last_check_at"] = now_str
            if any_changed:
                state["last_change_ts"] = now_epoch
                state["last_change_at"] = now_str
            state["last_source"] = source
            state["changed_ids"] = list(changed_ids)
            state["unchanged_ids"] = list(unchanged_ids)
            state["failed_ids"] = list(failed_ids)
            state["next_check_ts"] = next_epoch
            state["next_check_at"] = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(next_epoch))
            save_sub_auto_refresh_state(state)
        elif pending != state.get("merge_pending", False):
            save_sub_auto_refresh_state(state)

        any_ok = any(r.get("ok") == 1 for r in results)
        if not any_ok or not merge_res.get("ok"):
            err_msg = merge_res.get("error") or (results[0].get("error") if results else "") or "订阅更新失败"
            return {
                "ok": 0,
                "error": err_msg,
                "changed": False,
                "changed_ids": changed_ids,
                "unchanged_ids": unchanged_ids,
                "failed_ids": failed_ids,
                "results": results,
                "merged": merge_res,
                "auto_refresh": state,
            }

        return {
            "ok": 1,
            "changed": any_changed or bool(pending),
            "changed_ids": changed_ids,
            "unchanged_ids": unchanged_ids,
            "failed_ids": failed_ids,
            "results": results,
            "merged": merge_res,
            "auto_refresh": state,
        }


def maybe_auto_refresh_subscriptions(now_ts=None):
    """每 24 小时检测全部订阅，仅在内容变更或上次融合失败时更新配置。"""
    state = load_sub_auto_refresh_state()
    if not state.get("enabled", True):
        return None
    now_epoch = float(time.time() if now_ts is None else now_ts)
    interval_sec = max(3600, int(state.get("interval_hours", 24) or 24) * 3600)
    last_check = float(state.get("last_check_ts") or 0)
    if (now_epoch - last_check) < interval_sec:
        return None
    res = refresh_vpn_subscription("all", only_if_changed=True, force=False, source="auto")
    if isinstance(res, dict):
        changed_ids = res.get("changed_ids") or []
        unchanged_ids = res.get("unchanged_ids") or []
        failed_ids = res.get("failed_ids") or []
        print(f"[VPN AutoRefresh] ok={res.get('ok')} changed={changed_ids} unchanged={unchanged_ids} failed={failed_ids}")
    return res



def probe_vpn_group_exit_ips():
    """按需并发探测当前活动策略组 (自适应 1~3 个主力策略组) 各自真实的出口公网 IP 及 ISP/住宅属性 (100% 按需触发，0 后台轮询)"""
    rt_yaml = "/run/mu300-vpn/mihomo.yaml"
    prof_yaml = f"{VPN_BASE_DIR}/profiles/mihomo/config.yaml"
    cfg_for_groups = rt_yaml if (VPN_BASE_DIR == "/etc/mu300/vpn" and os.path.exists(rt_yaml)) else prof_yaml

    _, pgs, _ = parse_mihomo_proxies_and_groups(cfg_for_groups)
    yaml_groups = [g["name"] for g in pgs if g.get("name")]

    live_prx = {}
    code, pdata = mihomo_controller_request("GET", "/proxies", timeout=1.5)
    if code == 200 and isinstance(pdata, dict):
        live_prx = pdata.get("proxies") or {}

    raw_ov = load_vpn_overlay()
    ov_srcs = _get_overlay_sources_spec(raw_ov)
    if ov_srcs:
        g_home = str((ov_srcs.get("home") or {}).get("group") or "").strip()
        g_direct = str((ov_srcs.get("direct") or {}).get("group") or "").strip()
        g_backup = str((ov_srcs.get("backup") or {}).get("group") or "").strip()
        active_groups = [g for g in (g_home, g_direct) if g]
        if g_backup and (g_backup in yaml_groups or isinstance(live_prx.get(g_backup), dict)):
            active_groups.append(g_backup)
    else:
        active_groups = list(yaml_groups[:3]) or ["PROXY"]

    if VPN_BASE_DIR == "/etc/mu300/vpn" and os.path.exists(rt_yaml):
        try:
            with open(rt_yaml, "r", encoding="utf-8", errors="ignore") as f:
                rt_txt = f.read()
            if "checkip.amazonaws.com" not in rt_txt or (len(active_groups) >= 3 and "v4.ident.me" not in rt_txt):
                build_merged_vpn_config(apply_live=True)
        except Exception:
            pass

    probe_urls = [
        ["https://checkip.amazonaws.com", "https://api64.ipify.org"],
        ["https://ipv4.icanhazip.com", "https://ident.me"],
        ["https://v4.ident.me", "https://ifconfig.me/ip"],
    ]

    group_nodes = []
    for grp in active_groups[:3]:
        node_now = "--"
        if isinstance(live_prx.get(grp), dict):
            node_now = live_prx[grp].get("now") or node_now
        group_nodes.append(node_now)

    ctx = ssl.create_default_context()

    def _fetch_ip(urls):
        for u in urls:
            try:
                req = urllib.request.Request(u, headers={"User-Agent": "curl/8.5.0"})
                with urllib.request.urlopen(req, context=ctx, timeout=4.5) as resp:
                    txt = resp.read(256).decode("utf-8", errors="ignore").strip()
                    m = re.search(r"\b(?:\d{1,3}\.){3}\d{1,3}\b", txt)
                    if m:
                        return m.group(0)
                    if ":" in txt and len(txt) <= 45:
                        return txt
            except Exception:
                continue
        return ""

    def _enrich_ip(ip_str, label, node_name):
        info = {
            "group": label,
            "node": node_name,
            "ip": ip_str,
            "country": "",
            "city": "",
            "isp": "",
            "org": "",
            "asn": "",
            "hosting": None,
            "is_residential": None,
            "ok": bool(ip_str),
        }
        if not ip_str:
            return info
        try:
            api_u = f"http://ip-api.com/json/{urllib.parse.quote(ip_str)}?fields=status,country,regionName,city,isp,org,as,hosting,mobile,proxy&lang=zh-CN"
            req = urllib.request.Request(api_u, headers={"User-Agent": "curl/8.5.0"})
            with urllib.request.urlopen(req, timeout=3.5) as resp:
                meta = json.loads(resp.read(4096).decode("utf-8", errors="ignore"))
            if isinstance(meta, dict) and meta.get("status") == "success":
                info["country"] = meta.get("country", "")
                info["city"] = meta.get("city") or meta.get("regionName") or ""
                info["isp"] = meta.get("isp", "")
                info["org"] = meta.get("org", "")
                info["asn"] = meta.get("as", "")
                hosting = bool(meta.get("hosting", False))
                info["hosting"] = hosting
                isp_upper = (info["isp"] + " " + info["org"]).upper()
                info["is_residential"] = (not hosting) or any(
                    k in isp_upper for k in ("AT&T", "ATT", "VERIZON", "COMCAST", "CHARTER", "COX", "FRONTIER", "T-MOBILE")
                )
        except Exception:
            pass
        return info

    results = {}
    threads = []
    for idx, grp in enumerate(active_groups[:3]):
        def _make_worker(i, g_name, n_name, urls):
            def _w():
                ip = _fetch_ip(urls)
                results[i] = _enrich_ip(ip, g_name, n_name)
            return _w
        th = threading.Thread(target=_make_worker(idx, grp, group_nodes[idx], probe_urls[idx]), daemon=True)
        threads.append(th)

    for th in threads:
        th.start()
    for th in threads:
        th.join(timeout=8.0)

    group_infos = [
        results.get(idx) or _enrich_ip("", grp, group_nodes[idx])
        for idx, grp in enumerate(active_groups[:3])
    ]
    info0 = group_infos[0]
    info1 = group_infos[1] if len(group_infos) >= 2 else info0
    resp_obj = {
        "ok": 1,
        "groups": group_infos,
        "home": info0,
        "direct": info1,
        "exit_ip": next((x.get("ip") for x in group_infos if x.get("ip")), ""),
    }
    if len(group_infos) >= 3:
        resp_obj["backup"] = group_infos[2]
    return resp_obj


probe_dual_exit_ips = probe_vpn_group_exit_ips


MIHOMO_EXTRA_DIR = "/mnt/mu300-disk/extra/vpn-mihomo"
MIHOMO_BIN_DEFAULT = "/mnt/mu300-disk/extra/vpn-mihomo/bin/mihomo"
MIHOMO_SHARE_DIR = "/mnt/mu300-disk/extra/vpn-mihomo/share/mihomo"
MIHOMO_CACHE_DIR = "/etc/mu300/vpn/cache/mihomo"
MIHOMO_RELEASE_API = "https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
MIHOMO_GEO_RELEASE_API = "https://api.github.com/repos/MetaCubeX/meta-rules-dat/releases/latest"

MIHOMO_UPSTREAM_CACHE = {"time": 0.0, "data": None}
MIHOMO_UPDATE_LOCK = threading.Lock()
MIHOMO_UPDATE_STATE = {
    "running": False,
    "mode": "",
    "phase": "idle",
    "msg": "",
    "ok": None,
    "error": "",
    "started_at": 0.0,
    "finished_at": 0.0,
    "old_version": "",
    "new_version": "",
    "logs": [],
}


def _parse_semver_tuple(ver_str):
    nums = [int(x) for x in re.findall(r"\d+", str(ver_str or ""))[:4]]
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums)


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(262144)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def _locate_mihomo_bin():
    for cand in (MIHOMO_BIN_DEFAULT, "/opt/mu300/bin/mihomo", "/usr/local/bin/mihomo"):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return MIHOMO_BIN_DEFAULT


def get_mihomo_local_info():
    mbin = _locate_mihomo_bin()
    installed = os.path.isfile(mbin) and os.access(mbin, os.X_OK)
    version = ""
    go_version = ""
    build_tags = ""
    bin_size = 0
    rss_mb = None

    if installed:
        try:
            bin_size = os.path.getsize(mbin)
        except Exception:
            bin_size = 0
        try:
            proc = subprocess.run([mbin, "-v"], capture_output=True, text=True, timeout=4)
            out = proc.stdout or ""
            m_ver = re.search(r"Mihomo(?:\s+Meta)?\s+v?([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9._-]+)?)", out, re.I)
            if m_ver:
                version = m_ver.group(1)
            m_go = re.search(r"(go[0-9]+\.[0-9]+(?:\.[0-9]+)?)", out)
            if m_go:
                go_version = m_go.group(1)
            m_tag = re.search(r"Use tags:\s*([^\r\n]+)", out)
            if m_tag:
                build_tags = m_tag.group(1).strip()
        except Exception:
            pass

    if sys.platform.startswith("linux"):
        try:
            p_pid = subprocess.run(["pidof", "mihomo"], capture_output=True, text=True, timeout=2)
            pids = (p_pid.stdout or "").strip().split()
            if pids:
                with open(f"/proc/{pids[0]}/status", "r", encoding="utf-8", errors="ignore") as sf:
                    for ln in sf:
                        if ln.startswith("VmRSS:"):
                            kb = int(re.sub(r"[^0-9]", "", ln) or "0")
                            rss_mb = round(kb / 1024.0, 1)
                            break
        except Exception:
            pass

    geo_files = {}
    for gname in ("Country.mmdb", "GeoSite.dat"):
        gpath = os.path.join(MIHOMO_CACHE_DIR, gname)
        if not os.path.isfile(gpath):
            gpath = os.path.join(MIHOMO_SHARE_DIR, gname)
        if os.path.isfile(gpath):
            try:
                st = os.stat(gpath)
                age_days = max(0.0, round((time.time() - st.st_mtime) / 86400.0, 1))
                geo_files[gname] = {
                    "exists": True,
                    "size": st.st_size,
                    "mtime_str": time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime)),
                    "age_days": age_days,
                    "sha256": _sha256_file(gpath),
                }
            except Exception:
                geo_files[gname] = {"exists": False}
        else:
            geo_files[gname] = {"exists": False}

    return {
        "installed": installed,
        "bin_path": mbin,
        "version": version,
        "go_version": go_version,
        "build_tags": build_tags,
        "bin_size": bin_size,
        "rss_mb": rss_mb,
        "geo": geo_files,
    }


def _fetch_github_json(url, timeout=14):
    headers = {"User-Agent": "u30air-linux-updater/1.0", "Accept": "application/vnd.github+json"}
    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read(4 * 1024 * 1024).decode("utf-8"))
    except Exception as first_err:
        if "_fetch_url_direct_uplink" in globals() and sys.platform.startswith("linux"):
            try:
                raw = _fetch_url_direct_uplink(url, timeout=timeout, user_agent=headers["User-Agent"])
                return json.loads(raw if isinstance(raw, str) else raw.decode("utf-8"))
            except Exception:
                pass
        raise first_err


def _download_stream_verified(url, dest_path, expected_sha256="", timeout=180, progress_cb=None, require_sha256=False):
    exp_norm = str(expected_sha256 or "").lower().replace("sha256:", "").strip()
    if require_sha256 and not re.fullmatch(r"[0-9a-f]{64}", exp_norm):
        raise RuntimeError("上游未提供有效 SHA256 摘要，已拒绝替换可执行文件")
    os.makedirs(os.path.dirname(dest_path), exist_ok=True)
    headers = {"User-Agent": "u30air-linux-updater/1.0"}
    downloaded = 0
    h = hashlib.sha256()

    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=timeout) as resp, open(dest_path, "wb") as out_f:
            total = int(resp.headers.get("Content-Length") or 0)
            last_report = 0.0
            while True:
                chunk = resp.read(262144)
                if not chunk:
                    break
                out_f.write(chunk)
                h.update(chunk)
                downloaded += len(chunk)
                now = time.time()
                if progress_cb and (now - last_report >= 1.2):
                    last_report = now
                    progress_cb(downloaded, total)
    except Exception:
        # Fallback to curl with retry / cellular interface if tunnel fluctuated
        curl_cmd = ["curl", "-fsSL", "--connect-timeout", "12", "--max-time", str(timeout), "-o", dest_path, url]
        proc = subprocess.run(curl_cmd, capture_output=True, text=True, timeout=timeout + 10)
        if proc.returncode != 0:
            raise RuntimeError(f"下载失败: {(proc.stderr or 'network_error').strip()[:160]}")
        downloaded = os.path.getsize(dest_path)
        h_hex = _sha256_file(dest_path)
    else:
        h_hex = h.hexdigest()

    if downloaded < 65536:
        raise RuntimeError(f"下载文件体积异常偏小 ({downloaded} bytes)，已中止替换")
    if expected_sha256:
        exp = expected_sha256.lower().replace("sha256:", "").strip()
        if exp and h_hex.lower() != exp:
            raise RuntimeError(f"SHA256 完整性校验不匹配 (期望 {exp[:12]}..., 实际 {h_hex[:12]}...)")
    return downloaded, h_hex


def _select_arm64_mihomo_asset(assets):
    best = None
    for a in assets or []:
        name = str(a.get("name") or "")
        low = name.lower()
        if not (low.startswith("mihomo-linux-arm64-") and low.endswith(".gz")):
            continue
        if any(skip in low for skip in ("compatible", "go120", "go121", "go122", "go123", "cgo")):
            continue
        best = a
        break
    if best is None:
        for a in assets or []:
            low = str(a.get("name") or "").lower()
            if "linux-arm64" in low and low.endswith(".gz"):
                best = a
                break
    return best


def check_mihomo_upstream(force=False):
    local_info = get_mihomo_local_info()
    now = time.time()
    if (not force) and MIHOMO_UPSTREAM_CACHE["data"] and (now - MIHOMO_UPSTREAM_CACHE["time"] < 300):
        cached = dict(MIHOMO_UPSTREAM_CACHE["data"])
    else:
        try:
            rel = _fetch_github_json(MIHOMO_RELEASE_API, timeout=14)
            tag = str(rel.get("tag_name") or "").strip()
            latest_ver = tag.lstrip("vV")
            asset = _select_arm64_mihomo_asset(rel.get("assets") or [])
            if not latest_ver or not asset:
                return {"ok": 0, "error": "未能从官方仓库解析到 linux-arm64 正式版安装包", "local": local_info}

            notes_lines = []
            for ln in str(rel.get("body") or "").splitlines():
                s = ln.strip()
                if s.startswith(("* ", "- ")) and len(notes_lines) < 6:
                    notes_lines.append(re.sub(r"\s+by\s+@.*$", "", s[2:]).strip())

            geo_assets = {}
            geo_error = ""
            try:
                grel = _fetch_github_json(MIHOMO_GEO_RELEASE_API, timeout=12)
                for ga in grel.get("assets") or []:
                    gn = str(ga.get("name") or "").lower()
                    if gn == "country.mmdb":
                        geo_assets["Country.mmdb"] = {
                            "url": ga.get("browser_download_url", ""),
                            "size": int(ga.get("size") or 0),
                            "sha256": str(ga.get("digest") or "").replace("sha256:", ""),
                        }
                    elif gn == "geosite.dat":
                        geo_assets["GeoSite.dat"] = {
                            "url": ga.get("browser_download_url", ""),
                            "size": int(ga.get("size") or 0),
                            "sha256": str(ga.get("digest") or "").replace("sha256:", ""),
                        }
            except Exception as exc:
                geo_error = f"获取 Geo 规则库发布信息失败：{exc}"

            cached = {
                "tag": tag,
                "latest_version": latest_ver,
                "published_at": str(rel.get("published_at") or "")[:10],
                "asset_name": asset.get("name", ""),
                "asset_url": asset.get("browser_download_url", ""),
                "asset_size": int(asset.get("size") or 0),
                "asset_sha256": str(asset.get("digest") or "").replace("sha256:", ""),
                "notes": notes_lines,
                "geo_upstream": geo_assets,
                "geo_error": geo_error,
                "checked_at": time.strftime("%H:%M:%S"),
            }
            MIHOMO_UPSTREAM_CACHE["data"] = dict(cached)
            MIHOMO_UPSTREAM_CACHE["time"] = now
        except Exception as e:
            return {"ok": 0, "error": f"查询上游版本失败: {e}", "local": local_info}

    local_ver = local_info.get("version") or "0.0.0"
    has_kernel_update = _parse_semver_tuple(local_ver) < _parse_semver_tuple(cached["latest_version"])
    geo_up = cached.get("geo_upstream") or {}
    has_geo_update = False
    for gname in ("Country.mmdb", "GeoSite.dat"):
        loc_g = (local_info.get("geo") or {}).get(gname) or {}
        up_g = geo_up.get(gname) or {}
        if not loc_g.get("exists"):
            has_geo_update = True
        elif up_g.get("sha256") and loc_g.get("sha256") != up_g.get("sha256"):
            has_geo_update = True

    return {
        "ok": 1,
        "local": local_info,
        "upstream": cached,
        "has_kernel_update": has_kernel_update,
        "has_geo_update": has_geo_update,
        "update_state": get_mihomo_update_status(),
    }


def _sync_vpn_mihomo_extra_metadata(new_version):
    """同步更新 /mnt/mu300-disk/extra/vpn-mihomo 的 components 与 manifest，保持 mu300-vpn / mu300-extra 一致"""
    if not os.path.isdir(MIHOMO_EXTRA_DIR):
        return
    comp_path = os.path.join(MIHOMO_EXTRA_DIR, "components")
    if os.path.isfile(comp_path) and new_version:
        try:
            with open(comp_path, "r", encoding="utf-8", errors="ignore") as f:
                comp_txt = f.read()
            new_comp = re.sub(r"(mihomo[\s:=]+v?)[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9._-]+)?", rf"\g<1>{new_version}", comp_txt, flags=re.I)
            if new_comp == comp_txt and re.match(r"^v?[0-9]+\.[0-9]+\.[0-9]+", comp_txt.strip()):
                new_comp = f"{new_version}\n"
            _atomic_write_text(comp_path, new_comp, mode=0o644)
        except Exception:
            pass

    manifest_path = os.path.join(MIHOMO_EXTRA_DIR, "manifest")
    if os.path.isfile(manifest_path):
        try:
            with open(manifest_path, "r", encoding="utf-8", errors="ignore") as mf:
                m_lines = mf.read().splitlines()
            rebuilt = []
            for ln in m_lines:
                parts = ln.strip().split(None, 1)
                if len(parts) == 2:
                    rel_p = parts[1].strip()
                    abs_p = os.path.normpath(os.path.join(MIHOMO_EXTRA_DIR, rel_p))
                    if os.path.isfile(abs_p):
                        rebuilt.append(f"{_sha256_file(abs_p)}  {rel_p}")
                        continue
                if ln.strip():
                    rebuilt.append(ln)
            _atomic_write_text(manifest_path, "\n".join(rebuilt) + "\n", mode=0o644)
        except Exception:
            pass


def enrich_vpn_engines_list(engines):
    info = get_mihomo_local_info()
    up = MIHOMO_UPSTREAM_CACHE.get("data") or {}
    for item in engines:
        if isinstance(item, dict) and item.get("name") == "mihomo":
            if info.get("version"):
                item["version"] = info["version"]
            if info.get("bin_size"):
                item["size"] = info["bin_size"]
            if up.get("latest_version"):
                item["latest_version"] = up["latest_version"]
                item["has_update"] = _parse_semver_tuple(info.get("version") or "0") < _parse_semver_tuple(up["latest_version"])


def get_mihomo_update_status():
    with MIHOMO_UPDATE_LOCK:
        result_ok = MIHOMO_UPDATE_STATE["ok"]
        return {
            "ok": 1,
            "running": MIHOMO_UPDATE_STATE["running"],
            "mode": MIHOMO_UPDATE_STATE["mode"],
            "phase": MIHOMO_UPDATE_STATE["phase"],
            "msg": MIHOMO_UPDATE_STATE["msg"],
            "result_ok": result_ok,
            # 顶层 ok 表示轮询成功，任务结果独立返回，失败时前端仍能结束轮询。
            "result": {"ok": None if result_ok is None else int(result_ok), "error": MIHOMO_UPDATE_STATE["error"]},
            "error": MIHOMO_UPDATE_STATE["error"],
            "started_at": MIHOMO_UPDATE_STATE["started_at"],
            "finished_at": MIHOMO_UPDATE_STATE["finished_at"],
            "old_version": MIHOMO_UPDATE_STATE["old_version"],
            "new_version": MIHOMO_UPDATE_STATE["new_version"],
            "logs": list(MIHOMO_UPDATE_STATE["logs"]),
        }


def _append_mihomo_upd_log(phase, msg):
    with MIHOMO_UPDATE_LOCK:
        MIHOMO_UPDATE_STATE["phase"] = phase
        MIHOMO_UPDATE_STATE["msg"] = msg
        entry = f"[{time.strftime('%H:%M:%S')}] {msg}"
        logs = MIHOMO_UPDATE_STATE["logs"]
        if not logs or logs[-1] != entry:
            logs.append(entry)
            if len(logs) > 30:
                del logs[:-30]


def _install_mihomo_update(staged):
    """全部下载和预检完成后再替换，核心与两处 Geo 文件一起提交或回滚。"""
    with _vpn_config_file_lock():
        backups = _backup_vpn_files(staged)
        restarting = False
        try:
            for dest, src in staged.items():
                os.replace(src, dest)
            _append_mihomo_upd_log("restarting", "正在重启 mu300-vpn 服务并检查进程和控制器...")
            restarting = True
            _restart_mihomo()
        except Exception as exc:
            error = str(exc) if restarting else f"升级文件替换失败：{exc}"
            _append_mihomo_upd_log("rollback", f"{error}，正在回滚...")
            try:
                _finish_vpn_files(backups, restore=True)
                if restarting:
                    _restart_mihomo()
            except Exception as rollback_exc:
                raise RuntimeError(f"{error}，回滚也失败：{rollback_exc}") from rollback_exc
            raise RuntimeError(f"{error}，已回滚到升级前版本") from exc
        _finish_vpn_files(backups)


def start_mihomo_update_job(req_data):
    mode = str((req_data or {}).get("mode") or "all").strip().lower()
    if mode not in ("all", "kernel", "geo"):
        mode = "all"
    force_kernel = bool((req_data or {}).get("force", False))

    with MIHOMO_UPDATE_LOCK:
        if MIHOMO_UPDATE_STATE["running"]:
            return {"ok": 0, "error": "已有正在执行的 Mihomo 升级任务，请稍候"}
        local_now = get_mihomo_local_info()
        MIHOMO_UPDATE_STATE.update({
            "running": True,
            "mode": mode,
            "phase": "checking",
            "msg": "正在连接上游获取最新正式版信息与 SHA256 摘要...",
            "ok": None,
            "error": "",
            "started_at": time.time(),
            "finished_at": 0.0,
            "old_version": local_now.get("version") or "",
            "new_version": local_now.get("version") or "",
            "logs": [f"[{time.strftime('%H:%M:%S')}] 启动在线更新任务 (模式: {mode})"],
        })

    def _worker():
        import shutil as _shutil
        stage_tmp = None
        staged = {}
        try:
            stage_tmp = tempfile.mkdtemp(prefix="mu300-mihomo-upd-")
            stage_id = secrets.token_hex(6)

            chk = check_mihomo_upstream(force=True)
            if not chk.get("ok"):
                raise RuntimeError(chk.get("error") or "无法获取上游发布信息")

            local_info = chk["local"]
            up = chk["upstream"]
            target_bin = local_info["bin_path"]

            # 1. 更新 GeoIP / GeoSite 规则库
            if mode in ("all", "geo"):
                if up.get("geo_error"):
                    raise RuntimeError(up["geo_error"])
                geo_up = up.get("geo_upstream") or {}
                geo_names = ("Country.mmdb", "GeoSite.dat")
                # 两份资产都具备有效摘要后才开始下载，避免部分校验通过掩盖发布缺失。
                for gname in geo_names:
                    gmeta = geo_up.get(gname) or {}
                    if not gmeta.get("url"):
                        raise RuntimeError(f"Geo 规则库发布信息缺少 {gname} 下载地址")
                    if not re.fullmatch(r"[0-9a-fA-F]{64}", gmeta.get("sha256") or ""):
                        raise RuntimeError(f"{gname} 缺少有效 SHA256 摘要")
                for gname in geo_names:
                    gmeta = geo_up[gname]
                    loc_sha = ((local_info.get("geo") or {}).get(gname) or {}).get("sha256", "")
                    if loc_sha == gmeta["sha256"] and mode != "geo":
                        _append_mihomo_upd_log("geo", f"{gname} 已是最新 ({gmeta['sha256'][:10]}...)，跳过重复下载")
                        continue
                    _append_mihomo_upd_log("downloading_geo", f"正在下载并校验 {gname} ({round(gmeta.get('size', 0)/1048576, 2)} MB)...")
                    tmp_g = os.path.join(stage_tmp, gname)
                    _download_stream_verified(
                        gmeta["url"],
                        tmp_g,
                        expected_sha256=gmeta["sha256"],
                        require_sha256=True,
                        timeout=150,
                        progress_cb=lambda dl, tot, gn=gname: _append_mihomo_upd_log(
                            "downloading_geo",
                            f"正在下载 {gn}: {round(dl/1048576, 1)} / {round(tot/1048576, 1) if tot else '?'} MB",
                        ),
                    )
                    for dst_dir in (MIHOMO_SHARE_DIR, MIHOMO_CACHE_DIR):
                        if os.path.isdir(dst_dir) or dst_dir == MIHOMO_CACHE_DIR:
                            os.makedirs(dst_dir, exist_ok=True)
                            staged_dst = os.path.join(dst_dir, f".{gname}.new.{stage_id}")
                            staged[os.path.join(dst_dir, gname)] = staged_dst
                            _shutil.copyfile(tmp_g, staged_dst)
                            os.chmod(staged_dst, 0o600 if dst_dir == MIHOMO_CACHE_DIR else 0o644)
                    os.remove(tmp_g)
                    _append_mihomo_upd_log("geo_done", f"{gname} SHA256 校验通过，已暂存")

            # 2. 更新 Mihomo 核心二进制
            if mode in ("all", "kernel"):
                if chk.get("has_kernel_update") or force_kernel or not local_info.get("installed"):
                    gz_tmp = os.path.join(stage_tmp, "mihomo.gz")
                    _append_mihomo_upd_log(
                        "downloading_kernel",
                        f"正在下载 {up['asset_name']} ({round(up.get('asset_size', 0)/1048576, 1)} MB)...",
                    )
                    _download_stream_verified(
                        up["asset_url"],
                        gz_tmp,
                        expected_sha256=up.get("asset_sha256", ""),
                        require_sha256=True,
                        timeout=240,
                        progress_cb=lambda dl, tot: _append_mihomo_upd_log(
                            "downloading_kernel",
                            f"正在下载内核压缩包: {round(dl/1048576, 1)} / {round(tot/1048576, 1) if tot else '?'} MB",
                        ),
                    )
                    _append_mihomo_upd_log("verifying_kernel", "压缩包 SHA256 校验通过，正在流式解压并执行配置兼容预检...")
                    os.makedirs(os.path.dirname(target_bin), exist_ok=True)
                    staged_bin = os.path.join(os.path.dirname(target_bin), f".mihomo.new.{stage_id}")
                    staged[target_bin] = staged_bin
                    with gzip.open(gz_tmp, "rb") as gf, open(staged_bin, "wb") as bf:
                        _shutil.copyfileobj(gf, bf, length=262144)
                    os.remove(gz_tmp)
                    os.chmod(staged_bin, 0o755)

                    p_ver = subprocess.run([staged_bin, "-v"], capture_output=True, text=True, timeout=6)
                    if p_ver.returncode != 0 or "mihomo" not in (p_ver.stdout or "").lower():
                        raise RuntimeError(f"新内核可执行性自检未通过: {(p_ver.stderr or p_ver.stdout or '').strip()[:120]}")

                    live_cfg = MIHOMO_RUNTIME_YAML
                    if os.path.isfile(live_cfg) and os.path.isdir(MIHOMO_CACHE_DIR):
                        p_chk = subprocess.run([staged_bin, "-t", "-d", MIHOMO_CACHE_DIR, "-f", live_cfg], capture_output=True, text=True, timeout=12)
                        if p_chk.returncode != 0:
                            raise RuntimeError("新内核对当前活动配置的 -t 预检未通过，已自动中止替换保护原内核")
                else:
                    _append_mihomo_upd_log("kernel_skip", f"当前内核 v{local_info.get('version')} 已是最新正式版")

            # 3. 仅在运行验证通过后同步版本及 manifest
            if staged:
                _install_mihomo_update(staged)
            after_info = get_mihomo_local_info()
            _sync_vpn_mihomo_extra_metadata(after_info.get("version") or up.get("latest_version") or "")

            MIHOMO_UPSTREAM_CACHE["time"] = 0.0
            if staged:
                done_msg = f"升级完成！当前运行 Mihomo v{after_info.get('version') or up.get('latest_version')}"
            else:
                # 没有任何文件被替换：如实说明已跳过，不报"升级完成"，也不当作失败
                done_msg = f"已是最新，无需更新（Mihomo v{after_info.get('version') or local_info.get('version') or '?'}）"
            if after_info.get("rss_mb"):
                done_msg += f" (内存 {after_info['rss_mb']} MB)"
            _append_mihomo_upd_log("done", done_msg)
            with MIHOMO_UPDATE_LOCK:
                MIHOMO_UPDATE_STATE["running"] = False
                MIHOMO_UPDATE_STATE["ok"] = True
                MIHOMO_UPDATE_STATE["finished_at"] = time.time()
                MIHOMO_UPDATE_STATE["new_version"] = after_info.get("version") or up.get("latest_version") or ""
        except Exception as e:
            err_s = str(e)
            _append_mihomo_upd_log("error", f"更新中止: {err_s}")
            with MIHOMO_UPDATE_LOCK:
                MIHOMO_UPDATE_STATE["running"] = False
                MIHOMO_UPDATE_STATE["ok"] = False
                MIHOMO_UPDATE_STATE["error"] = err_s
                MIHOMO_UPDATE_STATE["finished_at"] = time.time()
        finally:
            for path in staged.values():
                try:
                    os.remove(path)
                except FileNotFoundError:
                    pass
                except OSError as exc:
                    print(f"[VPN] 清理升级暂存文件失败：{exc}")
            if stage_tmp:
                _shutil.rmtree(stage_tmp, ignore_errors=True)

    threading.Thread(target=_worker, daemon=True).start()
    return {"ok": 1, "started": True, "state": get_mihomo_update_status()}


def handle_mihomo_updater_api(method, req_data):
    req_data = req_data if isinstance(req_data, dict) else {}
    if method == "vpn.mihomo_check":
        return check_mihomo_upstream(force=bool(req_data.get("force", False)))
    if method == "vpn.mihomo_update":
        return start_mihomo_update_job(req_data)
    if method == "vpn.mihomo_update_status":
        return get_mihomo_update_status()
    return None
