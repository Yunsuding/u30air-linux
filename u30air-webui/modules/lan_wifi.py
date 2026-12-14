# -*- coding: utf-8 -*-
"""Wi-Fi & USB LAN stations, live IPv4/IPv6 neighbor mapping, DHCP bindings, client policy routing & MAC blocklist."""

BLOCKLIST_FILE = os.path.join(BASE_DIR, "blocklist.json")

def load_blocklist():
    if os.path.exists(BLOCKLIST_FILE):
        try:
            with open(BLOCKLIST_FILE, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception:
            return []
    return []

def save_blocklist(data):
    try:
        _atomic_write_text(BLOCKLIST_FILE, json.dumps(data, ensure_ascii=False, indent=2), mode=0o644)
    except Exception:
        pass

def _iptables_mac_rule(action, chain, mac):
    """安全执行 iptables MAC 规则，避免 shell=True 注入风险"""
    if not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac):
        return
    try:
        if action == "add":
            chk = subprocess.run(
                ["iptables", "-C", chain, "-m", "mac", "--mac-source", mac, "-j", "DROP"],
                capture_output=True,
                timeout=5,
            )
            if chk.returncode != 0:
                subprocess.run(
                    ["iptables", "-I", chain, "-m", "mac", "--mac-source", mac, "-j", "DROP"],
                    capture_output=True,
                    timeout=5,
                )
        elif action == "del":
            subprocess.run(
                ["iptables", "-D", chain, "-m", "mac", "--mac-source", mac, "-j", "DROP"],
                capture_output=True,
                timeout=5,
            )
    except Exception:
        pass

def init_blocklist_iptables():
    """启动时恢复黑名单设备的 iptables 封禁规则"""
    items = load_blocklist()
    for item in items:
        mac = item.get("mac", "").lower().strip()
        if mac:
            _iptables_mac_rule("add", "FORWARD", mac)
            _iptables_mac_rule("add", "INPUT", mac)


STATIONS_CACHE = {"time": 0, "data": []}
STATION_COUNT_LOCK = threading.Condition()
LAST_KNOWN_MAC_IP = {}
LAST_KNOWN_MAC_IP_TTL_SEC = 1800
MIHOMO_CONNS_CACHE = {"time": 0, "data": {}}
CLIENT_POLICIES_FILE = "/etc/mu300/client_policies.json"
DHCP_HOSTS_FILE = "/etc/mu300/dhcp-hosts.conf"
LAN_START_FILE = "/opt/mu300/bin/lan-start"
LAN_LEASES_FILE = "/run/mu300-lan.leases"


def _set_last_known_mac_ip(mac, ip, now=None):
    mac_s = str(mac or "").lower().strip()
    ip_s = str(ip or "").strip()
    if mac_s and ip_s:
        LAST_KNOWN_MAC_IP[mac_s] = (ip_s, float(time.time() if now is None else now))


def _prune_last_known_mac_ip(now=None):
    cur_now = float(time.time() if now is None else now)
    valid = {}
    for m_k, raw_v in list(LAST_KNOWN_MAC_IP.items()):
        if isinstance(raw_v, (tuple, list)) and len(raw_v) >= 2:
            ip_v, ts_v = str(raw_v[0] or "").strip(), float(raw_v[1] or 0)
        elif isinstance(raw_v, str):
            ip_v, ts_v = raw_v.strip(), cur_now
            LAST_KNOWN_MAC_IP[m_k] = (ip_v, ts_v)
        else:
            LAST_KNOWN_MAC_IP.pop(m_k, None)
            continue
        if not ip_v or (cur_now - ts_v) > LAST_KNOWN_MAC_IP_TTL_SEC:
            LAST_KNOWN_MAC_IP.pop(m_k, None)
        else:
            valid[str(m_k).lower().strip()] = ip_v
    return valid


def _get_last_known_mac_ip(mac, now=None):
    valid = _prune_last_known_mac_ip(now=now)
    return valid.get(str(mac or "").lower().strip(), "")


def _is_lease_expired(expiry_token, now=None):
    """检查 dnsmasq 租约首列过期时间戳：0 表示永久静态租约；expiry > 0 且 < now 视为已过期"""
    try:
        exp = int(str(expiry_token).strip())
    except (TypeError, ValueError):
        return True
    if exp == 0:
        return False
    cur_now = float(time.time() if now is None else now)
    return exp < cur_now


def get_mac_to_live_ips(now=None):
    """读取当前局域网各 MAC 正在使用的实时 IP (邻居表 IPv4/IPv6 + ARP + 未过期 DHCP 租约 + 30min 内变更缓存)"""
    cur_now = float(time.time() if now is None else now)
    subnet_prefix, gw_ip = get_lan_subnet()
    mac_v6 = {}
    # 记录候选 IPv4: ip_str -> (best_tier, owner_mac); mac_v4_order: [(mac, ip, tier)]
    # 优先级 tier: 3=活跃邻居(REACHABLE/DELAY/PROBE/PERMANENT), 2=未过期DHCP租约, 1=STALE邻居/ARP缓存, 0=LAST_KNOWN_MAC_IP缓存
    v4_owner = {}
    v4_candidates = []

    def _valid_mac(mac_str):
        return bool(re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac_str)) and mac_str != "00:00:00:00:00:00"

    def _record(mac_str, ip_str, tier):
        mac_str = str(mac_str or "").lower().strip()
        ip_str = str(ip_str or "").strip()
        if not _valid_mac(mac_str):
            return
        is_lan_v4 = ip_str.startswith(subnet_prefix) and ip_str != gw_ip
        is_global_v6 = ":" in ip_str and not ip_str.startswith("fe80:") and not ip_str.startswith("::")
        if is_global_v6:
            lst6 = mac_v6.setdefault(mac_str, [])
            if ip_str not in lst6:
                lst6.append(ip_str)
            return
        if not is_lan_v4:
            return
        prev = v4_owner.get(ip_str)
        if prev is None or tier > prev[0]:
            v4_owner[ip_str] = (tier, mac_str)
        v4_candidates.append((mac_str, ip_str, tier))

    # 1. 优先读取 ip -br neigh 获取所有活动邻居 (同时覆盖 IPv4 与 IPv6，区分 REACHABLE/DELAY/PROBE 与 STALE)
    try:
        proc = subprocess.run(["ip", "-br", "neigh", "show", "dev", "br-lan"], capture_output=True, text=True, timeout=0.8)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                parts = line.split()
                if len(parts) < 2:
                    continue
                ip_p = parts[0]
                if "lladdr" in parts:
                    li = parts.index("lladdr")
                    mac_p = parts[li + 1].lower() if (li + 1) < len(parts) else ""
                else:
                    mac_p = parts[1].lower()
                state_tok = parts[-1].upper() if len(parts) >= 3 else ""
                if state_tok in ("FAILED", "INCOMPLETE", "NOARP"):
                    continue
                tier = 3 if state_tok in ("REACHABLE", "DELAY", "PROBE", "PERMANENT") else 1
                _record(mac_p, ip_p, tier)
    except Exception:
        pass

    # 2. 补充 /run/mu300-lan.leases 中未过期的有效租约 IP
    leases_file = "/run/mu300-lan.leases"
    if os.path.exists(leases_file):
        try:
            with open(leases_file, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    parts = line.split()
                    if len(parts) >= 3 and not _is_lease_expired(parts[0], now=cur_now):
                        _record(parts[1].lower(), parts[2], 2)
        except Exception:
            pass

    # 3. 读取 /proc/net/arp 中活跃的局域网邻居 IP
    if os.path.exists("/proc/net/arp"):
        try:
            with open("/proc/net/arp", "r", encoding="utf-8", errors="ignore") as f:
                for line in f.readlines()[1:]:
                    parts = line.split()
                    if len(parts) >= 6:
                        ip, flags, mac, dev = parts[0], parts[2], parts[3].lower(), parts[5]
                        if dev == "br-lan" and flags != "0x0":
                            _record(mac, ip, 1)
        except Exception:
            pass

    # 4. 补充 30 分钟内记录的变更前活跃 IP (支持修改固定 IP 后免重连 Wi-Fi 立即生效，过期自动淘汰)
    cached_mac_ips = _prune_last_known_mac_ip(now=cur_now)
    for m_k, ip_v in cached_mac_ips.items():
        _record(m_k, ip_v, 0)

    mac_ips = {}
    for mac_str, ip_str, _tier in v4_candidates:
        owner = v4_owner.get(ip_str)
        if owner and owner[1] != mac_str:
            # 该动态 IPv4 已被更高优先级的活跃设备占用（如 DHCP 回收再分配），禁止误绑定到旧 MAC
            if cached_mac_ips.get(mac_str) == ip_str:
                LAST_KNOWN_MAC_IP.pop(mac_str, None)
            continue
        lst = mac_ips.setdefault(mac_str, [])
        if ip_str not in lst:
            lst.append(ip_str)

    for mac_str, v6_list in mac_v6.items():
        lst = mac_ips.setdefault(mac_str, [])
        for ip6 in v6_list:
            if ip6 not in lst:
                lst.append(ip6)

    return mac_ips



def get_mihomo_client_stats(force=False):
    """按需通过 Mihomo Unix Socket 读取各局域网客户端的实时活跃连接数与命中的策略组/节点 (0 子进程开销，支持任意自定义策略组)"""
    now = time.time()
    if not force and MIHOMO_CONNS_CACHE["time"] and (now - MIHOMO_CONNS_CACHE["time"] < 2.5):
        return MIHOMO_CONNS_CACHE["data"]

    code, data = mihomo_controller_request("GET", "/connections", timeout=1.5)
    stats_by_ip = {}
    if code == 200 and isinstance(data, dict):
        conns = data.get("connections") or []
        for c in conns:
            meta = c.get("metadata") or {}
            src_ip = str(meta.get("sourceIP") or "").strip()
            if not src_ip:
                continue
            st = stats_by_ip.get(src_ip)
            if not st:
                st = {
                    "active_conns": 0,
                    "pure_direct_conns": 0,
                    "group_conns": {},
                    "active_group": "",
                    "active_node": "",
                    "active_dl_bytes": 0,
                    "active_ul_bytes": 0,
                }
                stats_by_ip[src_ip] = st
            st["active_conns"] += 1
            st["active_dl_bytes"] += int(c.get("download") or 0)
            st["active_ul_bytes"] += int(c.get("upload") or 0)
            chains = [str(x).strip() for x in (c.get("chains") or []) if str(x).strip()]
            if chains:
                top_grp = chains[-1]
                leaf_node = chains[0]
                if top_grp in ("DIRECT", "REJECT") and len(chains) == 1:
                    st["pure_direct_conns"] += 1
                    if not st["active_group"]:
                        st["active_group"] = top_grp
                else:
                    cnt = st["group_conns"].get(top_grp, 0) + 1
                    st["group_conns"][top_grp] = cnt
                    cur_grp = st["active_group"]
                    if not cur_grp or cur_grp in ("DIRECT", "REJECT") or cnt >= st["group_conns"].get(cur_grp, 0):
                        st["active_group"] = top_grp
                        if leaf_node not in (top_grp, "DIRECT", "REJECT"):
                            st["active_node"] = leaf_node
            else:
                st["pure_direct_conns"] += 1

    MIHOMO_CONNS_CACHE["time"] = now
    MIHOMO_CONNS_CACHE["data"] = stats_by_ip
    return stats_by_ip


def get_lan_subnet():
    """读取当前 br-lan 局域网网段前缀 (默认 192.168.78.)"""
    if os.path.exists("/etc/mu300/lan.conf"):
        try:
            with open("/etc/mu300/lan.conf", "r", encoding="utf-8") as f:
                for line in f:
                    if line.startswith("LAN_IP="):
                        ip = line.split("=", 1)[1].strip().strip("'\"")
                        parts = ip.split(".")
                        if len(parts) == 4:
                            return ".".join(parts[:3]) + ".", ip
        except Exception:
            pass
    return "192.168.78.", "192.168.78.1"



def get_default_policy_group_fallback():
    """动态推断当前配置下的默认策略组名称"""
    candidates = []
    if VPN_BASE_DIR == "/etc/mu300/vpn":
        candidates.append("/run/mu300-vpn/mihomo.yaml")
    candidates.append(f"{VPN_BASE_DIR}/profiles/mihomo/config.yaml")
    for yp in candidates:
        if os.path.exists(yp):
            try:
                _, pgs, _ = parse_mihomo_proxies_and_groups(yp)
                if pgs:
                    for g in pgs:
                        if g.get("name") in ("PROXY", "节点选择", "默认代理"):
                            return g["name"]
                    return pgs[0]["name"]
            except Exception:
                pass
    return "PROXY"


def get_vpn_ui_meta(groups=None):
    """构建前端策略组分流与 VPN 面板动态 UI 元数据 (同时兼容私有 Overlay 与开源任意多订阅模式)。"""
    raw_ov = load_vpn_overlay()
    active = bool(raw_ov.get("enabled"))
    ov = raw_ov if active else {}
    ui = dict(ov.get("ui") or {})
    grp_names = []
    for g in (groups or []):
        if isinstance(g, dict) and g.get("name"):
            grp_names.append(str(g["name"]))
        elif isinstance(g, str) and g:
            grp_names.append(g)

    if not grp_names and not active:
        for yp in (
            (["/run/mu300-vpn/mihomo.yaml"] if VPN_BASE_DIR == "/etc/mu300/vpn" else [])
            + [f"{VPN_BASE_DIR}/profiles/mihomo/config.yaml"]
        ):
            if os.path.exists(yp):
                try:
                    _, pgs, _ = parse_mihomo_proxies_and_groups(yp)
                    grp_names = [str(g["name"]) for g in pgs if g.get("name")]
                    if grp_names:
                        break
                except Exception:
                    pass

    default_grp = str(ov.get("default_group") or "").strip()
    if not default_grp:
        default_grp = grp_names[0] if grp_names else get_default_policy_group_fallback()

    raw_allowed = ov.get("allowed_groups")
    if isinstance(raw_allowed, list) and raw_allowed:
        quick_groups = [str(x).strip() for x in raw_allowed if str(x).strip()]
        for gn in grp_names:
            if gn not in quick_groups:
                if "DIRECT" in quick_groups:
                    quick_groups.insert(quick_groups.index("DIRECT"), gn)
                else:
                    quick_groups.append(gn)
    else:
        quick_groups = list(grp_names)
        if not quick_groups and default_grp and default_grp != "DIRECT":
            quick_groups.append(default_grp)
        if "DIRECT" not in quick_groups:
            quick_groups.append("DIRECT")

    return {
        "overlay_active": active,
        "default_group": default_grp,
        "group_icons": dict(ov.get("group_icons") or {}),
        "group_subtitles": dict(ov.get("group_subtitles") or {}),
        "quick_groups": quick_groups,
        "lan_title": str(ui.get("lan_title") or ""),
        "lan_default_badge": str(ui.get("lan_default_badge") or ""),
        "vpn_subtitle": str(ui.get("vpn_subtitle") or ""),
        "profile_label": str(ui.get("profile_label") or ""),
    }


def _policy_key(c):
    mac = str(c.get("mac") or "").strip().lower()
    return "mac:" + mac if mac else "ip:" + str(c.get("ip") or "").strip()


def _validate_client_owners(clients):
    owners = {}
    keys = set()
    for c in clients:
        key = _policy_key(c)
        ip = str(c.get("ip") or "").strip()
        if key in keys or (ip and ip in owners):
            raise ValueError(f"终端策略冲突：{ip or key} 已被绑定，请先编辑或删除重复项")
        keys.add(key)
        if ip:
            owners[ip] = key
    return owners


def load_client_policies():
    """读取终端静态 IP 绑定与 VPN 策略组分流配置 (自适应 Overlay 与开源多订阅模式)"""
    raw_ov = load_vpn_overlay()
    ov = raw_ov if raw_ov.get("enabled") else {}
    allowed = [str(x).strip() for x in (ov.get("allowed_groups") or []) if str(x).strip()]
    fallback_grp = str(ov.get("default_group") or "").strip() or get_default_policy_group_fallback()
    default_data = {
        "default_group": fallback_grp,
        "clients": [],
        "ui_meta": get_vpn_ui_meta(),
    }
    if os.path.exists(CLIENT_POLICIES_FILE):
        try:
            with open(CLIENT_POLICIES_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                clients = data.get("clients", [])
                if isinstance(clients, list):
                    ids = set()
                    for index, client in enumerate(clients):
                        key = client.get("policy_id") or _policy_key(client)
                        if key in ids:
                            key = f"{key}:{index}"
                        client["policy_id"] = key
                        ids.add(key)
                    default_data["clients"] = clients
                saved_def = str(data.get("default_group", "")).strip()
                if saved_def and (not allowed or saved_def in allowed):
                    default_data["default_group"] = saved_def
                default_data["ui_meta"] = get_vpn_ui_meta()
                return default_data
        except Exception:
            pass
    return default_data


def sync_dhcp_hosts(policies=None, backups=None):
    """将固定 IP 绑定同步至 /etc/mu300/dhcp-hosts.conf 并更新 dnsmasq 租约"""
    if policies is None:
        policies = load_client_policies()
    clients = policies.get("clients", [])
    _validate_client_owners(clients)

    lines = ["# Auto-generated by u30air-webui static DHCP manager\n"]
    mac_to_ip = {}
    ip_to_mac = {}
    for c in clients:
        mac = str(c.get("mac", "")).lower().strip()
        ip = str(c.get("ip", "")).strip()
        static_dhcp = bool(c.get("static_dhcp", True))
        if static_dhcp and re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac) and re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
            lines.append(f"{mac},{ip},infinite\n")
            mac_to_ip[mac] = ip
            ip_to_mac[ip] = mac

    # 仅备份本次实际写入的文件，避免还原时误删并发产生的租约。
    def write(path, data, mode=None):
        if backups is not None:
            backups.update(_backup_vpn_files([path]))
        _atomic_write_text(path, data, mode=mode)

    write(DHCP_HOSTS_FILE, "".join(lines), mode=0o644)

    # 确保 /opt/mu300/bin/lan-start 启用了 --dhcp-hostsfile (必须保留 0o755 可执行权限)
    lan_start = LAN_START_FILE
    need_lan_restart = False
    if os.path.exists(lan_start):
        try:
            with open(lan_start, "r", encoding="utf-8") as f:
                ls_txt = f.read()
            if "--dhcp-hostsfile=" not in ls_txt and "--dhcp-leasefile=/run/mu300-lan.leases" in ls_txt:
                ls_txt = ls_txt.replace(
                    "--dhcp-leasefile=/run/mu300-lan.leases",
                    f"--dhcp-leasefile=/run/mu300-lan.leases --dhcp-hostsfile={DHCP_HOSTS_FILE}"
                )
                write(lan_start, ls_txt, mode=0o755)
                need_lan_restart = True
        except Exception as e:
            raise RuntimeError(f"更新 lan-start 失败：{e}") from e

    # 检查 /run/mu300-lan.leases 是否有旧租约冲突
    leases_file = LAN_LEASES_FILE
    lease_modified = False
    if os.path.exists(leases_file):
        try:
            with open(leases_file, "r", encoding="utf-8", errors="ignore") as f:
                lease_lines = f.readlines()
            new_leases = []
            for l in lease_lines:
                parts = l.split()
                if len(parts) >= 3:
                    l_mac = parts[1].lower()
                    l_ip = parts[2]
                    if l_mac in mac_to_ip and mac_to_ip[l_mac] != l_ip:
                        _set_last_known_mac_ip(l_mac, l_ip)
                        parts[2] = mac_to_ip[l_mac]
                        new_leases.append(" ".join(parts) + "\n")
                        lease_modified = True
                        continue
                    if l_ip in ip_to_mac and ip_to_mac[l_ip] != l_mac:
                        lease_modified = True
                        continue
                new_leases.append(l)
            if lease_modified:
                write(leases_file, "".join(new_leases))
        except Exception as e:
            raise RuntimeError(f"更新租约文件失败：{e}") from e

    restart = need_lan_restart or lease_modified
    _reload_dhcp(restart)
    STATIONS_CACHE["time"] = 0
    return restart


def _reload_dhcp(restart):
    cmd = ["systemctl", "restart", "mu300-lan.service"] if restart else ["killall", "-HUP", "dnsmasq"]
    result = subprocess.run(cmd, capture_output=True, timeout=8)
    if result.returncode:
        raise RuntimeError(f"DHCP 加载失败（退出码 {result.returncode}）")


def save_client_policies(data, apply_dhcp=True, apply_vpn=True, kick_mac=None):
    """各阶段共用一把锁，失败还原旧文件和 DHCP，VPN 合成器负责自身回滚。"""
    with _vpn_config_file_lock():
        backups = {}
        stage = "策略校验"
        dhcp_changed = False
        restart = True
        vpn = {}
        try:
            _validate_client_owners(data.get("clients", []))
            stage = "策略保存"
            backups = _backup_vpn_files([CLIENT_POLICIES_FILE])
            disk_payload = {k: v for k, v in data.items() if k != "ui_meta"}
            _write_text_safe(CLIENT_POLICIES_FILE, json.dumps(disk_payload, ensure_ascii=False, indent=2))
            if apply_dhcp:
                stage = "DHCP 同步"
                restart = sync_dhcp_hosts(data, backups=backups)
                dhcp_changed = True
            if apply_vpn:
                stage = "VPN 分流"
                if discover_vpn_sources() or _has_any_overlay_profile():
                    live = _merged_profile_active()
                    vpn = build_merged_vpn_config(apply_live=live)
                    if not vpn.get("ok"):
                        raise RuntimeError(vpn.get("error") or "应用失败")
                    if not live:
                        vpn["msg"] = "当前使用其他配置，切换到融合配置后生效"
                else:
                    vpn["msg"] = "暂无订阅，添加后应用分流"
        except Exception as exc:
            error = f"{stage}失败：{exc}"
            try:
                # 写入之前的异常无需打断正在工作的服务。
                if stage == "DHCP 同步" and DHCP_HOSTS_FILE in backups:
                    old = backups[DHCP_HOSTS_FILE]
                    dhcp_changed = os.path.exists(DHCP_HOSTS_FILE) and (not old or not os.path.samefile(DHCP_HOSTS_FILE, old))
                    restart = LAN_START_FILE in backups or LAN_LEASES_FILE in backups
                _finish_vpn_files(backups, restore=True)
                if dhcp_changed:
                    _reload_dhcp(restart)
            except Exception as rollback:
                error += f"，回退未完成：{rollback}"
            STATIONS_CACHE["time"] = 0
            return {"ok": 0, "stage": stage, "error": error + "，请检查后重试", "policies": load_client_policies()}
        _finish_vpn_files(backups)
        STATIONS_CACHE["time"] = 0
        notice = vpn.get("msg", "")
        if kick_mac:
            try:
                result = subprocess.run(["iw", "dev", "wlan0", "station", "del", kick_mac], capture_output=True, timeout=3)
                if result.returncode:
                    notice += " 请手动重新连接终端以更新租约"
            except (OSError, subprocess.TimeoutExpired):
                notice += " 请手动重新连接终端以更新租约"
        return {"ok": 1, "notice": notice.strip()}


def bind_client_policy(req):
    """新增或更新单台终端的固定 IP 绑定与 VPN 策略组分流 (兼容 Overlay 白名单校验与开源任意策略组)"""
    raw_ov = load_vpn_overlay()
    ov = raw_ov if raw_ov.get("enabled") else {}
    allowed_groups = [str(x).strip() for x in (ov.get("allowed_groups") or []) if str(x).strip()]
    default_bind_grp = allowed_groups[0] if allowed_groups else get_default_policy_group_fallback()

    mac = str(req.get("mac", "")).lower().strip()
    ip = str(req.get("ip", "")).strip()
    name = str(req.get("name", "")).strip()
    raw_grp = req.get("group")
    group = str(raw_grp if raw_grp is not None else "").strip() or default_bind_grp
    static_dhcp = bool(req.get("static_dhcp", True))
    reconnect = bool(req.get("reconnect", False))

    if allowed_groups:
        if group not in allowed_groups:
            return {"ok": 0, "error": f"无效的策略组，仅支持：{'、'.join(allowed_groups)}"}
    else:
        if not group or len(group) > 64 or "," in group or any(ord(ch) < 32 for ch in group):
            return {"ok": 0, "error": "无效的策略组名称"}

    subnet_prefix, gw_ip = get_lan_subnet()
    if mac and not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac):
        return {"ok": 0, "error": "MAC 地址格式无效 (示例: 02:1a:2b:3c:4d:5e)"}
    if not mac and not ip:
        return {"ok": 0, "error": "MAC 地址与 IP 地址不能同时为空"}

    if ip:
        try:
            ipaddress.IPv4Address(ip)
            if not ip.startswith(subnet_prefix) or ip == gw_ip or ip.endswith(".0") or ip.endswith(".255"):
                return {"ok": 0, "error": f"IP 地址必须在局域网段 {subnet_prefix}2 ~ {subnet_prefix}250 范围内，且不能为网关 {gw_ip}"}
        except Exception:
            return {"ok": 0, "error": "无效的 IPv4 地址"}
    else:
        static_dhcp = False

    if not mac:
        static_dhcp = False

    with VPN_CONFIG_LOCK:
        policies = load_client_policies()
        clients = policies.get("clients", [])

        requested_id = str(req.get("policy_id") or "").strip()
        now_str = time.strftime("%Y-%m-%d %H:%M:%S")
        updated = False
        for c in clients:
            match = (c.get("policy_id") == requested_id if requested_id else
                     _policy_key(c) == _policy_key({"mac": mac, "ip": ip}))
            if match:
                c["mac"] = mac
                if ip or requested_id:
                    c["ip"] = ip
                if name:
                    c["name"] = name
                c["group"] = group
                c["static_dhcp"] = static_dhcp
                c["updated"] = now_str
                updated = True
                break

        if requested_id and not updated:
            return {"ok": 0, "error": "原策略不存在，请刷新列表"}
        if not updated:
            clients.append({
                "policy_id": secrets.token_hex(12),
                "mac": mac,
                "ip": ip,
                "name": name or (f"终端-{ip.split('.')[-1]}" if ip else f"终端-{mac[-5:].replace(':', '')}"),
                "group": group,
                "static_dhcp": static_dhcp,
                "updated": now_str,
            })

        if req.get("default_group"):
            cand_def = str(req["default_group"]).strip()
            if (not cand_def or "," in cand_def or any(ord(ch) < 32 for ch in cand_def)
                    or (allowed_groups and cand_def not in allowed_groups)):
                return {"ok": 0, "error": "无效的默认策略组"}
            policies["default_group"] = cand_def

        policies["clients"] = clients
        kick_target = mac if (reconnect and mac) else None
        result = save_client_policies(policies, apply_dhcp=True, apply_vpn=True, kick_mac=kick_target)
        if not result["ok"]:
            return result
        policies["ui_meta"] = get_vpn_ui_meta()
    return {
        "ok": 1,
        "msg": f"已保存：{name or mac or ip} -> {ip or '动态IP'} [{group}] {result['notice']}".strip(),
        "policies": policies,
        "ui_meta": policies["ui_meta"],
        "clients": get_connected_stations(force=True),
    }


def unbind_client_policy(req):
    """删除某台终端的固定 IP 绑定或策略组分流规则"""
    mac = str(req.get("mac", "")).lower().strip()
    ip = str(req.get("ip", "")).strip()
    with VPN_CONFIG_LOCK:
        policies = load_client_policies()
        def_grp = policies.get("default_group") or get_default_policy_group_fallback()
        requested_id = str(req.get("policy_id") or "").strip()
        clients = policies["clients"]
        match = [idx for idx, c in enumerate(clients) if (
            c.get("policy_id") == requested_id if requested_id else _policy_key(c) == _policy_key({"ip": ip, "mac": mac})
        )]
        if len(match) != 1:
            return {"ok": 0, "error": "未找到唯一匹配的终端策略，请刷新后重试"}
        clients.pop(match[0])
        result = save_client_policies(policies, apply_dhcp=True, apply_vpn=True)
        if not result["ok"]:
            return result
        policies["ui_meta"] = get_vpn_ui_meta()
    return {
        "ok": 1,
        "removed": 1,
        "msg": f"已移除该设备的固定 IP 与分流绑定（恢复默认策略组：{def_grp}）{result['notice']}",
        "policies": policies,
        "ui_meta": policies["ui_meta"],
        "clients": get_connected_stations(force=True),
    }


def _read_lan_stations(now, count_only=False):
    """共用 Wi-Fi、有效租约和 ARP 的去重口径，首页仅记录 MAC。"""
    stations = {}
    subnet_prefix, gw_ip = get_lan_subnet()

    def ensure_station(mac_addr, conn_type="Wi-Fi"):
        mac_addr = mac_addr.lower().strip()
        if not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac_addr) or mac_addr == "00:00:00:00:00:00":
            return None
        if count_only:
            stations[mac_addr] = None
            return None
        if mac_addr not in stations:
            stations[mac_addr] = {
                "mac": mac_addr,
                "signal": None,
                "rx_bytes": 0,
                "tx_bytes": 0,
                "connected_time": 0,
                "tx_bitrate": "",
                "rx_bitrate": "",
                "ip": "",
                "name": "",
                "vendor": "无线终端",
                "conn_type": conn_type,
                "online": False,
                "is_static": False,
                "static_ip": "",
                "policy_group": "PROXY"
            }
        return stations[mac_addr]

    # 1. 读取 Wi-Fi 关联列表 (iw dev wlan0 station dump)
    try:
        proc = subprocess.run(["iw", "dev", "wlan0", "station", "dump"], capture_output=True, text=True, timeout=2.5)
        cur_mac = None
        for line in proc.stdout.splitlines():
            line = line.strip()
            if line.startswith("Station "):
                parts = line.split()
                cur_mac = parts[1].lower()
                st_obj = ensure_station(cur_mac, "Wi-Fi")
                if st_obj:
                    st_obj["online"] = True
            elif not count_only and cur_mac and cur_mac in stations and ":" in line:
                k, v = line.split(":", 1)
                k = k.strip()
                v = v.strip()
                if k == "signal":
                    try:
                        stations[cur_mac]["signal"] = int(v.split()[0])
                    except Exception:
                        pass
                elif k == "rx bytes":
                    try:
                        stations[cur_mac]["rx_bytes"] = int(v)
                    except Exception:
                        pass
                elif k == "tx bytes":
                    try:
                        stations[cur_mac]["tx_bytes"] = int(v)
                    except Exception:
                        pass
                elif k == "connected time":
                    try:
                        stations[cur_mac]["connected_time"] = int(v.split()[0])
                    except Exception:
                        pass
                elif k == "tx bitrate":
                    stations[cur_mac]["tx_bitrate"] = v
                elif k == "rx bitrate":
                    stations[cur_mac]["rx_bitrate"] = v
    except Exception as e:
        print(f"[Station Dump Error] {e}")

    # 2. 读取 DHCP 租约记录 (/run/mu300-lan.leases) 补充所有未过期租约的局域网终端
    leases_file = "/run/mu300-lan.leases"
    if os.path.exists(leases_file):
        try:
            with open(leases_file, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    parts = line.split()
                    if len(parts) >= 3 and not _is_lease_expired(parts[0], now=now):
                        mac = parts[1].lower()
                        ip = parts[2]
                        hostname = parts[3] if len(parts) > 3 and parts[3] != "*" else ""
                        st_obj = ensure_station(mac, "Wi-Fi/LAN")
                        if st_obj:
                            st_obj["ip"] = ip
                            if hostname:
                                st_obj["name"] = hostname
        except Exception:
            pass

    # 3. 读取 /proc/net/arp 及 ip neigh 补充 USB / 静态 IP 设备与在线状态
    arp_live_ip_by_mac = {}
    try:
        with open("/proc/net/arp", "r", encoding="utf-8", errors="ignore") as f:
            for line in f.readlines()[1:]:
                parts = line.split()
                if len(parts) >= 6:
                    ip, flags, mac, dev = parts[0], parts[2], parts[3].lower(), parts[5]
                    if dev == "br-lan" and ip.startswith(subnet_prefix) and ip != gw_ip and mac != "00:00:00:00:00:00":
                        st_obj = ensure_station(mac, "Wi-Fi/LAN")
                        if st_obj:
                            if not st_obj["ip"]:
                                st_obj["ip"] = ip
                            if flags != "0x0":
                                st_obj["online"] = True
                                arp_live_ip_by_mac[mac] = ip
    except Exception:
        pass

    return stations, arp_live_ip_by_mac


def get_connected_station_count():
    """优先复用近期详情或计数，不读取策略和 Mihomo 连接。"""
    with STATION_COUNT_LOCK:
        # 扫描期间只让首次取数的请求等待，已缓存的 0 也是有效计数。
        while STATIONS_CACHE.get("count_updating"):
            if "count" in STATIONS_CACHE:
                return STATIONS_CACHE["count"]
            if STATIONS_CACHE["time"]:
                return len(STATIONS_CACHE["data"])
            STATION_COUNT_LOCK.wait()
        now = time.time()
        if STATIONS_CACHE["time"] and now - STATIONS_CACHE["time"] < 2.0:
            return len(STATIONS_CACHE["data"])
        if "count_time" in STATIONS_CACHE and now - STATIONS_CACHE["count_time"] < 2.0:
            return STATIONS_CACHE["count"]
        STATIONS_CACHE["count_updating"] = True

    count = None
    try:
        stations, _ = _read_lan_stations(now, count_only=True)
        count = len(stations)
        return count
    finally:
        with STATION_COUNT_LOCK:
            if count is not None:
                STATIONS_CACHE.update(count_time=time.time(), count=count)
            STATIONS_CACHE.pop("count_updating", None)
            STATION_COUNT_LOCK.notify_all()


def get_connected_stations(force=False):
    """实时读取局域网 (Wi-Fi AP + USB) 在线终端详情，合并 iw station dump、DHCP 租约、ARP 邻居表与策略组状态"""
    now = time.time()
    if not force and STATIONS_CACHE["time"] and (now - STATIONS_CACHE["time"] < 2.0):
        return STATIONS_CACHE["data"]

    stations, arp_live_ip_by_mac = _read_lan_stations(now)
    # 4. 关联用户配置的固定 IP、VPN 策略组与 Mihomo 实时连接状态
    policies = load_client_policies()
    default_group = policies.get("default_group") or get_default_policy_group_fallback()
    pol_by_mac = {}
    pol_by_ip = {}
    for c in policies.get("clients", []):
        c_mac = str(c.get("mac", "")).lower().strip()
        c_ip = str(c.get("ip", "")).strip()
        if c_mac:
            pol_by_mac[c_mac] = c
        if c_ip:
            pol_by_ip[c_ip] = c

    mihomo_stats = get_mihomo_client_stats(force=force)

    oui_map = {
        "Apple": ["f0:18:98", "8c:88:2b", "3c:06:30", "a4:83:e7", "f4:0f:24", "ac:bc:32", "bc:d0:74", "a8:66:7f", "14:7d:da", "28:cf:e9"],
        "Xiaomi": ["64:cc:2e", "74:23:44", "28:6c:07", "18:55:06", "58:41:20", "04:cf:8c"],
        "Huawei": ["00:e0:fc", "48:46:fb", "70:72:0d", "38:bc:01", "dc:d2:fc", "04:25:c5"],
        "Samsung": ["00:00:f0", "50:01:d9", "34:14:5f", "94:65:2d"],
        "Vivo": ["c0:84:7d", "80:ea:96", "44:78:3e"],
        "Oppo": ["2c:59:8a", "b0:19:c6", "48:2c:a0"]
    }

    for s in stations.values():
        mac = s["mac"]
        ip = s["ip"]
        pol = pol_by_mac.get(mac) or (pol_by_ip.get(ip) if ip else None)
        s["policy_group"] = default_group
        if pol:
            s["policy_group"] = pol.get("group", default_group)
            if pol.get("ip") and pol.get("static_dhcp", True):
                s["is_static"] = True
                s["static_ip"] = pol.get("ip", "")
                if not s["ip"]:
                    s["ip"] = pol["ip"]
            if pol.get("name"):
                s["name"] = pol["name"]

        live_ip = arp_live_ip_by_mac.get(mac) or _get_last_known_mac_ip(mac, now=now) or s["ip"]
        s["live_ip"] = live_ip
        s["pending_rebind"] = bool(s["is_static"] and s["static_ip"] and live_ip and live_ip != s["static_ip"])

        # 汇总该终端在静态 IP 与实时在线 IP 下的 Mihomo 活跃连接与真实命中策略组
        st_primary = mihomo_stats.get(live_ip) or mihomo_stats.get(s["ip"]) or {}
        st_secondary = (mihomo_stats.get(s["ip"]) if live_ip != s["ip"] else None) or {}
        s["active_conns"] = int(st_primary.get("active_conns", 0)) + int(st_secondary.get("active_conns", 0))
        s["active_group"] = st_primary.get("active_group") or st_secondary.get("active_group") or ""
        s["active_node"] = st_primary.get("active_node") or st_secondary.get("active_node") or ""
        s["active_dl_bytes"] = int(st_primary.get("active_dl_bytes", 0)) + int(st_secondary.get("active_dl_bytes", 0))
        s["active_ul_bytes"] = int(st_primary.get("active_ul_bytes", 0)) + int(st_secondary.get("active_ul_bytes", 0))

        prefix = mac[:8]
        matched = False
        for brand, prefixes in oui_map.items():
            if any(prefix.startswith(p) for p in prefixes):
                s["vendor"] = brand
                matched = True
                break
        if not matched:
            hn_upper = (s["name"] or "").upper()
            if any(k in hn_upper for k in ("ALN-", "HUAWEI", "HONOR", "BRA-", "CET-", "NOH-", "TAS-")):
                s["vendor"] = "Huawei"
            elif any(k in hn_upper for k in ("IPHONE", "IPAD", "MACBOOK", "AIRPODS")):
                s["vendor"] = "Apple"
            elif any(k in hn_upper for k in ("XIAOMI", "REDMI", "MI-")):
                s["vendor"] = "Xiaomi"
            else:
                try:
                    first_octet = int(mac.split(":")[0], 16)
                    s["vendor"] = "随机MAC终端" if (first_octet & 2) else "无线终端"
                except Exception:
                    s["vendor"] = "无线终端"
        if not s["name"]:
            s["name"] = f"{s['vendor']} ({mac[-5:].replace(':', '')})"

    # 按在线状态与是否配置专属分流排序（在线优先，绑定规则设备优先）
    res_list = sorted(
        stations.values(),
        key=lambda x: (0 if x.get("online") else 1, 0 if (x.get("is_static") or x.get("policy_group") != default_group) else 1, x.get("ip") or "255.255.255.255")
    )
    STATIONS_CACHE.update(time=now, data=res_list)
    return res_list

def kick_station(mac):
    """踢出指定 MAC 设备 (802.11 Deauth 帧)"""
    mac = mac.lower().strip()
    if not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac):
        return False, "无效的 MAC 地址"
    try:
        subprocess.run(["iw", "dev", "wlan0", "station", "del", mac], capture_output=True, text=True, timeout=4)
    except Exception:
        pass
    STATIONS_CACHE["time"] = 0
    return True, f"设备 {mac} 已被成功踢下线"

def block_station(mac, name="", ip=""):
    """拉黑并断开设备连接 (阻止转发与通信)"""
    mac = mac.lower().strip()
    if not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac):
        return False, "无效的 MAC 地址"
    
    # 1. 踢掉设备
    try:
        subprocess.run(["iw", "dev", "wlan0", "station", "del", mac], capture_output=True, timeout=4)
    except Exception:
        pass
    
    # 2. 写入 iptables 拦截规则
    _iptables_mac_rule("add", "FORWARD", mac)
    _iptables_mac_rule("add", "INPUT", mac)
    
    # 3. 持久化至 blocklist.json
    bl = load_blocklist()
    if not any(x.get("mac") == mac for x in bl):
        bl.append({
            "mac": mac,
            "name": name or "黑名单设备",
            "ip": ip or "--",
            "time": time.strftime("%Y-%m-%d %H:%M:%S")
        })
        save_blocklist(bl)
    STATIONS_CACHE["time"] = 0
    return True, f"设备 {mac} 已被拉黑并断开网络"

def unblock_station(mac):
    """解除设备封禁"""
    mac = mac.lower().strip()
    if not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac):
        return False, "无效的 MAC 地址"
    _iptables_mac_rule("del", "FORWARD", mac)
    _iptables_mac_rule("del", "INPUT", mac)
    bl = load_blocklist()
    bl = [x for x in bl if x.get("mac") != mac]
    save_blocklist(bl)
    STATIONS_CACHE["time"] = 0
    return True, f"设备 {mac} 已解除封禁"
