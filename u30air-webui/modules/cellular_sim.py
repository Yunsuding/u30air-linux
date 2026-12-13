# -*- coding: utf-8 -*-
"""5G cellular telemetry, overview aggregator, dual-SIM probing/hot-switch/flash-switch, ICCID traffic ledger & NFC sync."""

NET_PREV = {"time": time.time(), "rx": 0, "tx": 0, "rx_rate": 0, "tx_rate": 0, "iface": "sipa_eth0"}


def get_realtime_traffic():
    """实时读取 /proc/net/dev 获取当前活动 SIM 承载网卡微秒级精确上下行网速"""
    global NET_PREV
    with STATE_LOCK:
        now = time.time()
        slot_idx = get_active_sim_slot_idx()
        active_iface = "sipa_eth8" if slot_idx == 1 else "sipa_eth0"
        if NET_PREV.get("iface") != active_iface:
            NET_PREV = {"time": now, "rx": 0, "tx": 0, "rx_rate": 0.0, "tx_rate": 0.0, "iface": active_iface}
        dt = max(0.2, now - NET_PREV["time"])
        try:
            with open("/proc/net/dev", "r") as f:
                lines = f.readlines()
            dev_map = {}
            for line in lines[2:]:
                parts = line.split(":")
                if len(parts) == 2:
                    dev_map[parts[0].strip()] = parts[1].split()
            chosen = active_iface if active_iface in dev_map else ("sipa_eth0" if "sipa_eth0" in dev_map else ("sipa_eth8" if "sipa_eth8" in dev_map else active_iface))
            fields = dev_map.get(chosen)
            if fields and len(fields) >= 9:
                rx = int(fields[0])
                tx = int(fields[8])
                if NET_PREV.get("iface") != chosen:
                    NET_PREV["iface"] = chosen
                    NET_PREV["rx"] = 0
                    NET_PREV["tx"] = 0
                if NET_PREV["rx"] > 0 and rx >= NET_PREV["rx"] and tx >= NET_PREV["tx"]:
                    rx_rate = max(0.0, (rx - NET_PREV["rx"]) / dt)
                    tx_rate = max(0.0, (tx - NET_PREV["tx"]) / dt)
                    NET_PREV["rx_rate"] = rx_rate
                    NET_PREV["tx_rate"] = tx_rate
                else:
                    NET_PREV["rx_rate"] = 0.0
                    NET_PREV["tx_rate"] = 0.0
                NET_PREV["rx"] = rx
                NET_PREV["tx"] = tx
                NET_PREV["time"] = now
        except Exception:
            pass
        return {
            "ok": 1,
            "iface": NET_PREV.get("iface", active_iface),
            "sim_slot": slot_idx + 1,
            "rx_rate": NET_PREV["rx_rate"],
            "tx_rate": NET_PREV["tx_rate"],
            "rx_bytes": NET_PREV["rx"],
            "tx_bytes": NET_PREV["tx"]
        }

CELLULAR_CACHE = {
    "time": 0,
    "static_time": 0,
    "data": {
        "qci": 8,
        "dl_rate_str": "512 Mbps",
        "ul_rate_str": "60 Mbps",
        "dl_kbps": 512000,
        "ul_kbps": 60000,
        "rsrp": -92,
        "rsrq": -9.5,
        "sinr": 8.0,
        "band": "n41",
        "rat": "5G SA",
        "operator": "46000",
        "operator_name": "中国移动",
        "connected": True
    }
}

def get_cellular_qos(force_static=False):
    """实时读取蜂窝射频与 QoS 签约状态 (信号 12s 缓存，运营商/签约速率 300s 长缓存，AT 串口互斥)"""
    global CELLULAR_CACHE
    now = time.time()
    slot_idx = get_active_sim_slot_idx()
    slot_changed = (CELLULAR_CACHE.get("slot") != slot_idx)
    if not force_static and not slot_changed and now - CELLULAR_CACHE["time"] < 12 and CELLULAR_CACHE["data"]:
        return CELLULAR_CACHE["data"]

    if os.path.exists("/run/mu300/sim-switching"):
        return dict(CELLULAR_CACHE["data"])

    if not AT_LOCK.acquire(timeout=1.5):
        return dict(CELLULAR_CACHE["data"])

    try:
        now = time.time()
        slot_idx = get_active_sim_slot_idx()
        slot_changed = (CELLULAR_CACHE.get("slot") != slot_idx)
        if not force_static and not slot_changed and now - CELLULAR_CACHE["time"] < 12 and CELLULAR_CACHE["data"]:
            return CELLULAR_CACHE["data"]

        data = dict(CELLULAR_CACHE["data"])
        data["sim_slot"] = slot_idx + 1
        data["iface"] = "sipa_eth8" if slot_idx == 1 else "sipa_eth0"
        at_bin = "/opt/mu300/bin/mu300-at"
        at_env = dict(os.environ, MU300_AT_DIR=get_slot_at_dir(slot_idx), MU300_SIM_SLOT=str(slot_idx))
        need_static = force_static or slot_changed or (now - CELLULAR_CACHE.get("static_time", 0) >= 300)
        if os.path.exists(at_bin):
            # 1. 信号质量 (CESQ: ss_rsrq, ss_rsrp, ss_sinr) - 每次缓存到期刷新
            proc = subprocess.run([at_bin, "AT+CESQ"], capture_output=True, text=True, timeout=3, env=at_env)
            out = proc.stdout
            m = re.search(r'\+CESQ:\s*(\d+),(\d+),(\d+),(\d+),(\d+),(\d+)(?:,(\d+),(\d+),(\d+))?', out)
            if m:
                ss_rsrq, ss_rsrp, ss_sinr = m.group(7), m.group(8), m.group(9)
                if ss_rsrp and ss_rsrp != '255':
                    data["rsrp"] = -156 + int(ss_rsrp)
                elif m.group(6) and m.group(6) != '255':
                    data["rsrp"] = int(m.group(6)) - 140

                if ss_rsrq and ss_rsrq != '255':
                    data["rsrq"] = round(-43.0 + int(ss_rsrq) * 0.5, 1)
                elif m.group(5) and m.group(5) != '255':
                    data["rsrq"] = round(-19.5 + int(m.group(5)) * 0.5, 1)

                if ss_sinr and ss_sinr != '255':
                    data["sinr"] = round(-23.0 + int(ss_sinr) * 0.5, 1)

            if need_static:
                # 2. 签约 QoS 状态 (C5GQOSRDP / CGEQOSRDP: QCI 与 AMBR 签约速率，5 分钟刷新一次)
                proc = subprocess.run([at_bin, "AT+C5GQOSRDP=1"], capture_output=True, text=True, timeout=3, env=at_env)
                out = proc.stdout
                if "+C5GQOSRDP:" not in out:
                    proc = subprocess.run([at_bin, "AT+CGEQOSRDP=1"], capture_output=True, text=True, timeout=3, env=at_env)
                    out = proc.stdout

                m = re.search(r'\+(?:C5GQOSRDP|CGEQOSRDP):\s*(\d+),(\d+),(\d+),(\d+),(\d+),(\d+),(\d+),(\d+)', out)
                if m:
                    qci = int(m.group(2))
                    dl = int(m.group(7))
                    ul = int(m.group(8))
                    data["qci"] = qci
                    data["dl_kbps"] = dl
                    data["ul_kbps"] = ul

                    def fmt(kbps):
                        if kbps >= 1000000:
                            val = kbps / 1000000.0
                            return f"{val:.1f} Gbps" if val % 1 != 0 else f"{int(val)} Gbps"
                        elif kbps >= 1000:
                            return f"{int(round(kbps / 1000.0))} Mbps"
                        else:
                            return f"{kbps} kbps"

                    data["dl_rate_str"] = fmt(dl)
                    data["ul_rate_str"] = fmt(ul)

                # 3. 运营商与制式 (COPS，5 分钟刷新一次)
                proc = subprocess.run([at_bin, "AT+COPS?"], capture_output=True, text=True, timeout=3, env=at_env)
                out = proc.stdout
                m = re.search(r'\+COPS:\s*(\d+),(\d+),"(\d+)"(?:,(\d+))?', out)
                if m:
                    oper = m.group(3)
                    act = m.group(4) or "11"
                    data["operator"] = oper
                    oper_map = {
                        "46000": "中国移动", "46002": "中国移动", "46007": "中国移动", "46008": "中国移动",
                        "46001": "中国联通", "46006": "中国联通", "46009": "中国联通",
                        "46011": "中国电信", "46003": "中国电信", "46005": "中国电信",
                        "46015": "中国广电"
                    }
                    data["operator_name"] = oper_map.get(oper, f"运营商 ({oper})")
                    rat_map = {"7": "4G LTE", "13": "5G NSA", "11": "5G SA", "12": "5G SA"}
                    data["rat"] = rat_map.get(act, "5G")
                CELLULAR_CACHE["static_time"] = now

            # 读取锁定配置或实际驻留频段 (本地内存文件系统 /var/run，0 子进程)
            oper = data.get("operator", "46000")
            lock_file = "/var/run/unisoc-modem/lock.json"
            locked_nr = None
            locked_lte = None
            serving_nr_band = None
            serving_lte_band = None
            if os.path.exists(lock_file):
                try:
                    with open(lock_file, "r") as lf:
                        lj = json.load(lf)
                        nr_obj = lj.get("nr", {}) if isinstance(lj.get("nr"), dict) else {}
                        lte_obj = lj.get("lte", {}) if isinstance(lj.get("lte"), dict) else {}
                        srv_obj = lj.get("serving", {}) if isinstance(lj.get("serving"), dict) else {}
                        locked_nr = str(nr_obj.get("locked", "") or "")
                        locked_lte = str(lte_obj.get("locked", "") or "")
                        serving_nr_band = str(nr_obj.get("band", "") or srv_obj.get("nr_band", "") or srv_obj.get("band", "") or "")
                        serving_lte_band = str(lte_obj.get("band", "") or srv_obj.get("lte_band", "") or "")
                except Exception:
                    pass

            if "5G" in data.get("rat", "5G"):
                if serving_nr_band:
                    b_clean = serving_nr_band.lstrip("nN")
                    data["band"] = f"n{b_clean}"
                elif locked_nr and "," not in locked_nr:
                    data["band"] = f"n{locked_nr.lstrip('nN')}"
                elif oper in ["46001", "46006", "46009", "46011", "46003", "46005"]:
                    data["band"] = "n78"
                elif oper == "46015":
                    data["band"] = "n28"
                else:
                    data["band"] = "n41"
            else:
                if serving_lte_band:
                    b_clean = serving_lte_band.lstrip("bB")
                    data["band"] = f"B{b_clean}"
                elif locked_lte and "," not in locked_lte:
                    data["band"] = f"B{locked_lte.lstrip('bB')}"
                elif oper in ["46001", "46006"]:
                    data["band"] = "B3"
                elif oper in ["46011", "46003"]:
                    data["band"] = "B1"
                else:
                    data["band"] = "B39"

        CELLULAR_CACHE["time"] = now
        CELLULAR_CACHE["slot"] = slot_idx
        CELLULAR_CACHE["data"] = data
    except Exception as e:
        print(f"[Cellular QoS Error] {e}")
    finally:
        AT_LOCK.release()

    return CELLULAR_CACHE["data"]

CELLULAR_IP_CACHE = {
    "time": 0,
    "slot": 0,
    "data": {
        "ipv4": "",
        "public_ipv4": "",
        "ipv6": "",
        "iface": "sipa_eth0"
    }
}

PUBLIC_IP_CACHE = {}
PUBLIC_IP_LOCK = threading.Lock()
PUBLIC_IP_INFLIGHT = set()

def fetch_public_ipv4():
    """获取移动蜂窝网络真实公网出口 IPv4 (优先绑定当前活动 sipa_eth* 网卡，防止被本地代理干扰)"""
    primary_iface = get_active_cellular_iface()
    candidate_ifaces = [primary_iface] + [x for x in ("sipa_eth0", "sipa_eth8") if x != primary_iface]
    for c_iface in candidate_ifaces:
        if not os.path.exists(f"/sys/class/net/{c_iface}"):
            continue
        try:
            proc = subprocess.run(
                ["curl", "--interface", c_iface, "-4", "-s", "--connect-timeout", "2", "http://myip.ipip.net"],
                capture_output=True, text=True, timeout=2.5
            )
            m = re.search(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', proc.stdout)
            if m:
                ip = m.group(0)
                if not ip.startswith(("10.", "192.168.", "172.16.", "127.", "100.")):
                    return ip
        except Exception:
            pass

    # 方式 2: 国内外高可用接口直连
    endpoints = [
        "http://myip.ipip.net",
        "http://cip.cc",
        "https://api.ipify.org"
    ]
    for url in endpoints:
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "curl/7.88.1"})
            with urllib.request.urlopen(req, timeout=2.0) as resp:
                text = resp.read(65536).decode("utf-8", errors="ignore")
                m = re.search(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', text)
                if m:
                    candidate = m.group(0)
                    if not candidate.startswith(("10.", "192.168.", "172.16.", "127.", "100.")):
                        return candidate
        except Exception:
            continue
    return ""

def update_public_ip_async(slot_idx=None, refresh=True):
    """返回当前槽的上次结果。探测成功或失败均从结束时起缓存 60 秒。"""
    global PUBLIC_IP_CACHE
    with PUBLIC_IP_LOCK:
        active = get_active_sim_slot_idx()
        if slot_idx is not None and active != slot_idx:
            return ""
        if PUBLIC_IP_CACHE.get("slot") != active:
            PUBLIC_IP_CACHE = {"slot": active, "ip": ""}
        cache = PUBLIC_IP_CACHE
        previous = cache["ip"]
        if not refresh or active in PUBLIC_IP_INFLIGHT or (
                "time" in cache and time.time() - cache["time"] < 60):
            return previous
        PUBLIC_IP_INFLIGHT.add(active)

    def _worker():
        try:
            ip = fetch_public_ipv4()
        except Exception:
            ip = ""
        with PUBLIC_IP_LOCK:
            PUBLIC_IP_INFLIGHT.discard(active)
            # 切卡或重拨使旧缓存失效，即使切回原槽也不接收旧任务的结果。
            if cache is PUBLIC_IP_CACHE and cache.get("slot") == active == get_active_sim_slot_idx():
                cache.update(ip=ip or previous, time=time.time())

    try:
        threading.Thread(target=_worker, daemon=True).start()
    except RuntimeError:
        with PUBLIC_IP_LOCK:
            PUBLIC_IP_INFLIGHT.discard(active)
            cache["time"] = time.time()
    return previous

def get_cellular_ip_info(refresh_public=True):
    """获取移动蜂窝网络的内网 IPv4、公网出口 IPv4 与 IPv6 地址 (毫秒级响应，支持 SIM1 sipa_eth0 / SIM2 sipa_eth8)"""
    global CELLULAR_IP_CACHE
    now = time.time()
    slot_idx = get_active_sim_slot_idx()
    primary_iface = "sipa_eth8" if slot_idx == 1 else "sipa_eth0"
    public_ip = update_public_ip_async(slot_idx, refresh_public)
    cache = CELLULAR_IP_CACHE
    if cache.get("slot") == slot_idx and now - cache["time"] < 3 and (cache["data"].get("ipv4") or cache["data"].get("ipv6")):
        return dict(cache["data"], public_ipv4=public_ip)

    info = {
        "ipv4": "",
        "public_ipv4": public_ip,
        "ipv6": "",
        "iface": primary_iface,
        "sim_slot": slot_idx + 1,
    }

    # 1. 获取蜂窝接口内网 IPv4 (优先通过 socket ioctl 获取活动 sipa_eth* 地址，零子进程)
    target_ifaces = [primary_iface] + [x for x in ("sipa_eth0", "sipa_eth8", "sipa_eth1") if x != primary_iface]
    for iface in target_ifaces:
        if fcntl:
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                ip = socket.inet_ntoa(fcntl.ioctl(
                    s.fileno(),
                    0x8915,  # SIOCGIFADDR
                    struct.pack('256s', iface[:15].encode('utf-8'))
                )[20:24])
                s.close()
                if ip and not ip.startswith("127."):
                    info["ipv4"] = ip
                    info["iface"] = iface
                    break
            except Exception:
                pass

    # 2. 如果 ioctl 未获取到，解析 ip -4 addr show <iface>
    if not info["ipv4"]:
        for iface in target_ifaces[:2]:
            try:
                proc = subprocess.run(["ip", "-4", "addr", "show", iface], capture_output=True, text=True, timeout=1.5)
                m = re.search(r'inet\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)', proc.stdout)
                if m:
                    info["ipv4"] = m.group(1)
                    info["iface"] = iface
                    break
            except Exception:
                pass

    # 3. 获取移动蜂窝网络 IPv6 地址 (优先 sipa_eth*，其次为蜂窝前缀桥接的 br-lan)
    # 在 MU300 Linux 中，基带分配的公共 IPv6 /64 地址由 sipa_eth0 获取并委派给 br-lan (供随身Wi-Fi客户端)
    candidates_sipa = []
    candidates_lan = []
    if os.path.exists("/proc/net/if_inet6"):
        try:
            with open("/proc/net/if_inet6", "r") as f:
                for line in f:
                    parts = line.strip().split()
                    if len(parts) >= 6:
                        hex_ip, _, _, scope, _, dev = parts[:6]
                        if scope == "00":  # 全局单播地址 (Global Scope)
                            try:
                                addr_obj = ipaddress.IPv6Address(int(hex_ip, 16))
                                ip_str = addr_obj.compressed
                                # 排除私有 ULA (fd/fc, 如 tailscale / clash) 及 link-local
                                if addr_obj.is_global and not ip_str.lower().startswith(("fe8", "fd", "fc")):
                                    if dev.startswith("sipa_"):
                                        candidates_sipa.append(ip_str)
                                    elif dev in ["br-lan", "wlan0", "usb0"]:
                                        candidates_lan.append(ip_str)
                            except Exception:
                                pass
        except Exception:
            pass

    if candidates_sipa:
        info["ipv6"] = candidates_sipa[0]
    elif candidates_lan:
        info["ipv6"] = candidates_lan[0]

    # 4. 兜底获取 IPv6: 执行 ip -6 addr show scope global
    if not info["ipv6"]:
        try:
            proc = subprocess.run(["ip", "-6", "addr", "show", "scope", "global"], capture_output=True, text=True, timeout=1.5)
            for line in proc.stdout.splitlines():
                line = line.strip()
                if line.startswith("inet6 "):
                    addr_str = line.split()[1].split("/")[0]
                    if not addr_str.lower().startswith(("fd", "fc", "fe8")):
                        info["ipv6"] = addr_str
                        break
        except Exception:
            pass

    CELLULAR_IP_CACHE = {"time": now, "slot": slot_idx, "data": info}
    return info


OVERVIEW_TAILSCALE_CACHE = {"time": 0, "data": None}
OVERVIEW_TAILSCALE_LOCK = threading.Lock()


def _overview_tailscale_status():
    with OVERVIEW_TAILSCALE_LOCK:
        cache = OVERVIEW_TAILSCALE_CACHE
        if cache["data"] is None or time.time() - cache["time"] >= 30:
            cache.update(data=get_tailscale_status(), time=time.time())
        return dict(cache["data"])


def get_overview_data(req=None):
    """The homepage POST and direct GET must expose the same live details (带 4.5s 缓存降低子进程开销)."""
    force = False
    if isinstance(req, dict):
        req = dict(req)
        force = bool(req.pop("force", False))
        if req.get("panel") is True:
            req.pop("panel")  # Go-only optimization, never forward to the device CLI.
    use_cache = req is None or req == {}
    now = time.time()
    cache = globals().get("OVERVIEW_API_CACHE")
    if use_cache and not force and cache and cache.get("data") is not None and (now - cache.get("time", 0) < 4.5):
        data = dict(cache["data"])
    else:
        data = run_mu300_api("overview") if use_cache else run_mu300_api("overview", req)
        if not isinstance(data, dict):
            return {"ok": 0, "error": "概览数据不可用"}
        if not data.get("ok"):
            return data
        if cache is not None and use_cache:
            cache.update(time=now, data=dict(data))
        data = dict(data)

    data["system_version"] = get_system_version()
    data["realtime"] = get_realtime_traffic()
    data["cellular_qos"] = get_cellular_qos()
    data["tailscale"] = _overview_tailscale_status()
    bat_det = get_battery_info()
    data["battery_details"] = bat_det
    if isinstance(bat_det, dict) and bat_det.get("thermal"):
        data["thermal_details"] = bat_det["thermal"]
    elif os.path.exists("/sys/class/thermal"):
        data["thermal_details"] = get_thermal_details()
    data["wifi_clients_count"] = get_connected_station_count()
    data["active_sim_slot"] = get_active_sim_slot_idx() + 1
    if os.path.exists("/sys/class/net/sipa_eth0") or os.path.exists("/sys/class/net/sipa_eth8"):
        cell_ip = get_cellular_ip_info()
        data["cellular_ip"] = cell_ip
        if "data" not in data or not isinstance(data["data"], dict):
            data["data"] = {}
        else:
            data["data"] = dict(data["data"])
        if not data["data"].get("address") and cell_ip.get("ipv4"):
            data["data"]["address"] = cell_ip["ipv4"]
        data["data"]["ipv4"] = cell_ip.get("ipv4", "")
        data["data"]["public_ipv4"] = cell_ip.get("public_ipv4", "")
        data["data"]["ipv6"] = cell_ip.get("ipv6", "")
    return data

get_overview_info = get_overview_data


SIM_CARDS_FILE = "/etc/mu300/sim-cards.json"
SIM_SLOT_CACHE_FILE = "/etc/mu300/sim-slot-cache.json"

AT_SLOT_LOCKS = [AT_LOCK, threading.RLock()]
SIM_SWITCH_LOCK = threading.Lock()
SIM_CARDS_DB_LOCK = threading.RLock()
FLASH_CANCEL_EVENT = threading.Event()
TRAFFIC_SWAP_LOCK = threading.RLock()
TRAFFIC_BIN = "/opt/mu300/bin/mu300-traffic"
TRAFFIC_RUN = "/run/mu300/traffic"
TRAFFIC_API_CACHE = {"time": 0.0, "data": None}

SIM_SWITCH_STATE = {
    "running": False,
    "phase": "idle",
    "from_slot": 1,
    "target_slot": 1,
    "started_at": 0.0,
    "finished_at": 0.0,
    "ok": None,
    "msg": "",
    "error": "",
    "reason": "",
}

FLASH_SWITCH_STATE = {
    "running": False,
    "phase": "idle",
    "orig_slot": 1,
    "target_slot": 2,
    "duration_sec": 120,
    "started_at": 0.0,
    "deadline": 0.0,
    "finished_at": 0.0,
    "return_on_sms": True,
    "radio_only": True,
    "captured_sms": [],
    "msg": "",
    "error": "",
}

EUICC_ISDR_AIDS = (
    "A0000005591010FFFFFFFF8900000100",
    "A0000005591010FFFFFFFF8900050500",
)

def mask_iccid(iccid):
    s = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()
    if len(s) >= 12:
        return f"{s[:6]}••••••{s[-4:]}"
    return s

def mask_imsi(imsi):
    s = re.sub(r"[^0-9]", "", str(imsi or ""))
    if len(s) >= 10:
        return f"{s[:5]}••••••{s[-2:]}"
    return s

def guess_carrier_from_ids(iccid="", imsi="", oper_code=""):
    imsi_s = re.sub(r"[^0-9]", "", str(imsi or ""))
    iccid_s = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()
    if iccid_s in ("89111111111111111111",) or (len(iccid_s) >= 16 and iccid_s.startswith("89") and len(set(iccid_s[2:])) == 1):
        return "空白 eUICC 种子卡"
    if imsi_s and len(imsi_s) >= 10 and len(set(imsi_s)) == 1:
        return "空白 eUICC 种子卡"
    plmn = str(oper_code or "")[:5] or imsi_s[:5]
    plmn_map = {
        "46000": "中国移动", "46002": "中国移动", "46004": "中国移动", "46007": "中国移动", "46008": "中国移动", "46013": "中国移动",
        "46001": "中国联通", "46006": "中国联通", "46009": "中国联通",
        "46003": "中国电信", "46005": "中国电信", "46011": "中国电信",
        "46015": "中国广电",
        "45400": "CSL HK", "45403": "3HK", "45406": "SmarTone", "45412": "中国移动香港", "45416": "PCCW-HKT", "45419": "ClubSim / HKT",
        "45501": "CTM 澳门电讯", "46692": "中华电信",
        "31026": "T-Mobile US", "31024": "T-Mobile US", "31041": "AT&T US", "31015": "AT&T US", "31148": "Verizon US",
        "23410": "O2 / giffgaff UK", "23415": "Vodafone UK", "23430": "EE UK",
        "44010": "NTT Docomo", "44020": "SoftBank", "44050": "KDDI au",
    }
    if plmn in plmn_map:
        return plmn_map[plmn]
    if iccid_s.startswith(("898600", "898602", "898604", "898607", "898608")):
        return "中国移动"
    if iccid_s.startswith(("898601", "898606", "898609")):
        return "中国联通"
    if iccid_s.startswith(("898603", "898611")):
        return "中国电信"
    if iccid_s.startswith("898615"):
        return "中国广电"
    intl_prefixes = (
        ("89852", "中国香港运营商"),
        ("89853", "中国澳门运营商"),
        ("89886", "中国台湾运营商"),
        ("8901", "美国运营商 (US)"),
        ("8944", "英国运营商 (UK)"),
        ("8981", "日本运营商 (JP)"),
        ("8982", "韩国运营商 (KR)"),
        ("8965", "新加坡运营商 (SG)"),
        ("8966", "泰国运营商 (TH)"),
        ("8960", "马来西亚运营商 (MY)"),
        ("8961", "澳大利亚运营商 (AU)"),
        ("8949", "德国运营商 (DE)"),
        ("8933", "法国运营商 (FR)"),
        ("8931", "荷兰运营商 (NL)"),
        ("8943", "奥地利运营商 (AT)"),
        ("8948", "波兰运营商 (PL)"),
        ("89353", "爱尔兰运营商 (IE)"),
        ("89302", "加拿大运营商 (CA)"),
    )
    for pfx, label in intl_prefixes:
        if iccid_s.startswith(pfx):
            return label
    return ""

def load_sim_cards_db():
    with SIM_CARDS_DB_LOCK:
        return _load_json_dict(SIM_CARDS_FILE, {"cards": {}})

def save_sim_cards_db(db):
    with SIM_CARDS_DB_LOCK:
        if not isinstance(db, dict):
            db = {"cards": {}}
        if not isinstance(db.get("cards"), dict):
            db["cards"] = {}
        _atomic_write_text(SIM_CARDS_FILE, json.dumps(db, ensure_ascii=False, indent=2), mode=0o600)

def load_sim_slot_cache():
    return _load_json_dict(SIM_SLOT_CACHE_FILE, {"0": {}, "1": {}})

def save_sim_slot_cache(cache_obj):
    _atomic_write_text(SIM_SLOT_CACHE_FILE, json.dumps(cache_obj, ensure_ascii=False, indent=2), mode=0o600)

def _bcd_swap_decode(hex_str):
    h = re.sub(r"[^0-9A-Fa-f]", "", str(hex_str or "")).upper()
    out = []
    for i in range(0, len(h) - 1, 2):
        b = h[i:i + 2]
        out.append(b[1] + b[0])
    return "".join(out).rstrip("F")

def _classify_uicc_aid(aid_hex):
    a = str(aid_hex or "").upper()
    if a.startswith("A0000005591010"):
        return "ISD-R(eUICC)"
    if a.startswith("A0000000871002"):
        return "USIM"
    if a.startswith("A0000000871004"):
        return "ISIM"
    return "UICC"

def _parse_ef_dir_aids(hex_payload):
    """解析 EF_DIR (2F00) TLV 中的 4F <len> <AID> 应用标识符列表，返回 (aid_items, is_euicc)"""
    chunks = hex_payload if isinstance(hex_payload, (list, tuple)) else [hex_payload]
    seen_hex = set()
    aid_items = []
    is_euicc = False
    for item in chunks:
        h = re.sub(r"[^0-9A-Fa-f]", "", str(item or "")).upper()
        idx = 0
        while idx + 4 <= len(h):
            pos = h.find("4F", idx)
            if pos < 0 or (pos % 2 != 0):
                idx = (pos + 1) if pos >= 0 else len(h)
                continue
            if pos + 4 > len(h):
                break
            ln = int(h[pos + 2:pos + 4], 16)
            end = pos + 4 + ln * 2
            if 5 <= ln <= 16 and end <= len(h):
                aid = h[pos + 4:end]
                if aid.startswith("A000000") and aid not in seen_hex:
                    seen_hex.add(aid)
                    atype = _classify_uicc_aid(aid)
                    if atype == "ISD-R(eUICC)":
                        is_euicc = True
                    aid_items.append({"aid": aid, "type": atype})
                idx = end
            else:
                idx = pos + 2
    return aid_items, is_euicc

def _slot_broker_pipe(slot_idx):
    return "/run/mu300-at4/cmd" if int(slot_idx) == 1 else "/run/mu300-at/cmd"

def _slot_at(slot_idx, cmd, timeout=4, lock_wait=6):
    """向指定卡槽的独立 AT 守护管道发送单条命令 (卡1: /run/mu300-at, 卡2: /run/mu300-at4)"""
    idx = 1 if int(slot_idx) == 1 else 0
    if os.path.exists("/run/mu300/sim-switching"):
        return False, "SIM_SWITCHING_BUSY"
    pipe_path = _slot_broker_pipe(idx)
    if not os.path.exists(pipe_path):
        return False, f"BROKER_NOT_READY:{pipe_path}"
    at_bin = "/opt/mu300/bin/mu300-at"
    if not os.path.exists(at_bin):
        return False, "MU300_AT_MISSING"
    lk = AT_SLOT_LOCKS[idx]
    if not lk.acquire(timeout=max(1.5, float(lock_wait))):
        return False, "AT_LOCK_BUSY"
    try:
        at_dir = "/run/mu300-at4" if idx == 1 else "/run/mu300-at"
        env = dict(
            os.environ,
            MU300_AT_DIR=at_dir,
            MU300_SIM_SLOT=str(idx),
            MU300_AT_LOCK_WAIT=str(int(lock_wait)),
        )
        proc = subprocess.run(
            [at_bin, "-t", str(max(1, min(30, int(timeout)))), cmd],
            capture_output=True,
            text=True,
            timeout=max(4, int(timeout) + int(lock_wait) + 4),
            env=env,
        )
        out = ((proc.stdout or "") + "\n" + (proc.stderr or "")).replace("\r", "").strip()
        return proc.returncode == 0, out
    except Exception as e:
        return False, str(e)
    finally:
        lk.release()

def ensure_dual_sim_brokers_ready(save_hot=True):
    """在已启动的 Ubuntu U30 Air 上无损拉起 mu300-atd4/atd5 双卡通道（零重启、不断流）"""
    prep_bin = "/opt/mu300/bin/mu300-sim-boot-prep"
    if not os.path.exists(prep_bin):
        return False, "mu300-sim-boot-prep 未安装"
    args = [prep_bin, "enable-live"]
    if not save_hot:
        args.append("--no-save")
    try:
        proc = subprocess.run(args, capture_output=True, text=True, timeout=30)
        out = (proc.stdout or proc.stderr or "").strip()
        return proc.returncode == 0, out
    except Exception as e:
        return False, str(e)

def probe_sim_slot(slot_num, power_sim=False, check_euicc=True):
    """
    无损检测指定卡槽 (1 或 2) 的 8 脚物理触点、CPIN 鉴权、ICCID、运营商及 eUICC (9eSIM/ESTK/5ber ISD-R) 能力。
    - 当检测非活动卡槽时，全程仅操作该卡独立 AT 通道 (不切射频、不断当前卡 1 的 5G 网络与 Tailscale)。
    """
    s_num = 2 if int(slot_num) == 2 else 1
    idx = s_num - 1
    active_idx = get_active_sim_slot_idx()
    is_active = (idx == active_idx)
    checks = []

    # 1. 检查 AT 通道守护进程
    pipe_path = _slot_broker_pipe(idx)
    if not os.path.exists(pipe_path) and idx == 1 and power_sim:
        ensure_dual_sim_brokers_ready(save_hot=True)
    broker_ok = os.path.exists(pipe_path)
    checks.append({
        "step": "broker",
        "title": "AT 独立通道守护",
        "ok": broker_ok,
        "detail": f"{pipe_path} 在线" if broker_ok else f"{pipe_path} 未就绪（可点击开启双卡热备自动拉起）",
    })
    if not broker_ok:
        return {
            "ok": 0,
            "slot": s_num,
            "active": is_active,
            "pin_ok": False,
            "cpin": "BROKER_DOWN",
            "checks": checks,
            "summary": f"SIM {s_num} 独立 AT 守护通道尚未就绪",
        }

    # 2. 读取当前射频/功能栈状态 CFUN
    ok_cfun, out_cfun = _slot_at(idx, "AT+CFUN?", timeout=4)
    m_cfun = re.search(r"\+CFUN:\s*(\d+)", out_cfun)
    cfun_val = int(m_cfun.group(1)) if m_cfun else None
    checks.append({
        "step": "cfun",
        "title": "基带协议栈响应",
        "ok": bool(ok_cfun and cfun_val is not None),
        "detail": f"CFUN={cfun_val} ({'主用全功能射频' if cfun_val == 1 else ('仅 SIM 接口上电' if cfun_val == 2 else '待机零射频')})" if cfun_val is not None else (out_cfun[:80] or "无响应"),
    })

    # 3. 读取 SIM 触点状态 CPIN (若为待机副卡且 CFUN=0 未给卡槽供电，按需发送 AT+SFUN=2 单独给 SIM 触点上电，不影响主卡上网)
    ok_cpin, out_cpin = _slot_at(idx, "AT+CPIN?", timeout=4)
    cpin_state = "UNKNOWN"
    if "+CPIN: READY" in out_cpin:
        cpin_state = "READY"
    elif re.search(r"\+CPIN:\s*(SIM PIN|SIM PUK)", out_cpin):
        cpin_state = "LOCKED"
    elif re.search(r"(\+CME ERROR:\s*(10|13)|NOT INSERTED)", out_cpin, re.IGNORECASE):
        cpin_state = "ABSENT"

    powered_up_sim = False
    if cpin_state != "READY" and (not is_active) and power_sim:
        _slot_at(idx, "AT+SFUN=2", timeout=10, lock_wait=8)
        time.sleep(1.2)
        powered_up_sim = True
        ok_cpin, out_cpin = _slot_at(idx, "AT+CPIN?", timeout=4)
        if "+CPIN: READY" in out_cpin:
            cpin_state = "READY"
        elif re.search(r"\+CPIN:\s*(SIM PIN|SIM PUK)", out_cpin):
            cpin_state = "LOCKED"
        elif re.search(r"(\+CME ERROR:\s*(10|13)|NOT INSERTED)", out_cpin, re.IGNORECASE):
            cpin_state = "ABSENT"

    pin_ok = cpin_state in ("READY", "LOCKED")
    checks.append({
        "step": "cpin",
        "title": "8 脚卡槽触点 (VCC/RST/CLK/IO)",
        "ok": pin_ok,
        "detail": (
            f"触点导通正常 (+CPIN: {cpin_state})" + (" [已独立上电检测，主卡不断网]" if powered_up_sim else "")
            if pin_ok else f"未检测到有效卡片响应 ({out_cpin.splitlines()[-1] if out_cpin else '无应答'}) — 改装后请检查 VCC/RST/CLK/IO 焊点与卡托方向"
        ),
    })

    iccid = ""
    imsi = ""
    aids = []
    is_euicc = False

    if cpin_state == "READY":
        # 4. 读取 ICCID (优先 AT+CCID，兜底 CRSM EF_ICCID 2FE2)
        _, out_ccid = _slot_at(idx, "AT+CCID", timeout=4)
        m_ccid = re.search(r"\+CCID:\s*([0-9A-Fa-f]{15,22})", out_ccid)
        if not m_ccid:
            m_ccid = re.search(r"(?<![0-9A-Fa-f])(89[0-9A-Fa-f]{16,20})(?![0-9A-Fa-f])", out_ccid)
        if m_ccid:
            iccid = m_ccid.group(1).upper().rstrip("F")
        if not iccid:
            _, out_crsm_iccid = _slot_at(idx, "AT+CRSM=176,12258,0,0,10", timeout=4)
            m_hex = re.search(r'\+CRSM:\s*144,\s*0,\s*"?([0-9A-Fa-f]{16,20})"?', out_crsm_iccid)
            if m_hex:
                iccid = _bcd_swap_decode(m_hex.group(1))

        # 5. 读取 IMSI
        _, out_cimi = _slot_at(idx, "AT+CIMI", timeout=4)
        m_imsi = re.search(r"(?<![0-9])([0-9]{14,15})(?![0-9])", out_cimi)
        if m_imsi:
            imsi = m_imsi.group(1)

        checks.append({
            "step": "identity",
            "title": "卡片身份标识 (ICCID / IMSI)",
            "ok": bool(iccid),
            "detail": f"ICCID: {mask_iccid(iccid)} · IMSI: {mask_imsi(imsi) or '--'}" if iccid else "未能读出 EF_ICCID",
        })

        # 6. 读取 EF_DIR 应用目录与 ISD-R (eUICC 转接卡识别：9eSIM / ESTK / 5ber)
        raw_dir_recs = []
        for rec_no in (1, 2, 3, 4):
            _, out_dir = _slot_at(idx, f"AT+CRSM=178,12032,{rec_no},4,0", timeout=4)
            m_dir = re.search(r'\+CRSM:\s*144,\s*0,\s*"?([0-9A-Fa-f]+)"?', out_dir)
            if m_dir:
                raw_dir_recs.append(m_dir.group(1))
        aids, dir_euicc = _parse_ef_dir_aids(raw_dir_recs)
        if dir_euicc:
            is_euicc = True

        if check_euicc and not is_euicc:
            seen_aid_set = {a["aid"] for a in aids if isinstance(a, dict)}
            for isdr_aid in EUICC_ISDR_AIDS:
                _, out_ccho = _slot_at(idx, f'AT+CCHO="{isdr_aid}"', timeout=5)
                m_ch = re.search(r"\+CCHO:\s*(\d+)", out_ccho)
                if m_ch:
                    ch_id = m_ch.group(1)
                    is_euicc = True
                    if isdr_aid not in seen_aid_set:
                        aids.append({"aid": isdr_aid, "type": "ISD-R(eUICC)"})
                    _slot_at(idx, f"AT+CCHC={ch_id}", timeout=4)
                    break

        first_aid_str = (aids[0]["aid"][:16] + "...") if aids else ""
        checks.append({
            "step": "euicc",
            "title": "USIM / eUICC (ISD-R) 应用能力",
            "ok": True,
            "detail": (
                "检测到 GSMA ISD-R 通道！支持 9eSIM / ESTK / 5ber 实体 eSIM 管理"
                if is_euicc else f"标准实体 USIM 卡 (AID: {first_aid_str})" if first_aid_str else "标准 SIM/USIM 卡"
            ),
        })

    carrier = guess_carrier_from_ids(iccid, imsi)
    cache_obj = load_sim_slot_cache()
    prev_slot_cache = cache_obj.get(str(idx), {}) if isinstance(cache_obj.get(str(idx)), dict) else {}
    same_card = bool(not iccid or iccid == prev_slot_cache.get("iccid", ""))
    if not check_euicc and not is_euicc and same_card and prev_slot_cache.get("is_euicc"):
        is_euicc = True
    if not carrier and is_euicc:
        carrier = "eUICC 可编程白卡"
    slot_record = {
        "cpin": cpin_state,
        "cfun": cfun_val,
        "iccid": iccid or (prev_slot_cache.get("iccid", "") if cpin_state == "UNKNOWN" else ""),
        "imsi_masked": mask_imsi(imsi) if imsi else (prev_slot_cache.get("imsi_masked", "") if same_card else ""),
        "imsi_plmn": imsi[:5] if len(imsi) >= 5 else (prev_slot_cache.get("imsi_plmn", "") if same_card else ""),
        "carrier": carrier or (prev_slot_cache.get("carrier", "") if same_card else ""),
        "is_euicc": bool(is_euicc),
        "aids": aids,
        "probed_at": int(time.time()),
    }
    cache_obj[str(idx)] = slot_record
    save_sim_slot_cache(cache_obj)

    ledger_ok = sync_iccid_traffic_ledger(iccid, idx) if is_active and iccid else None

    contact_ok = bool((cpin_state == "READY" and iccid) or cpin_state == "LOCKED")
    return {
        "ok": 1,
        "slot": s_num,
        "active": is_active,
        "pin_ok": pin_ok,
        "contact_ok": contact_ok,
        "ledger_ok": ledger_ok,
        "cpin": cpin_state,
        "cfun": cfun_val,
        "iccid": iccid,
        "iccid_masked": mask_iccid(iccid),
        "imsi_masked": mask_imsi(imsi),
        "carrier": slot_record["carrier"],
        "is_euicc": bool(is_euicc),
        "aids": aids,
        "checks": checks,
        "summary": (
            f"SIM {s_num} 触点与鉴权全部正常 ({slot_record['carrier'] or '已识别'} · {mask_iccid(iccid)})"
            if cpin_state == "READY" and iccid
            else (f"SIM {s_num} 触点导通，但开启了 PIN 锁" if cpin_state == "LOCKED" else f"SIM {s_num} 未检测到卡片 ({cpin_state})")
        ),
    }

# -------------------------------------------------------------------------
# 按 ICCID 独立隔离的流量账本与套餐策略 (自动随切卡/换卡无缝切换)
# -------------------------------------------------------------------------
def get_traffic_store_dir():
    for d in ("/mnt/mu300-disk", ""):
        cand = f"{d}/.mu300/traffic" if d else "/.mu300/traffic"
        if os.path.isdir(f"{d}/.mu300" if d else "/.mu300"):
            return cand
    return "/etc/mu300/traffic"

def _parse_kv_file(path):
    res = {}
    if os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    s = line.strip()
                    if not s or s.startswith("#") or "=" not in s:
                        continue
                    k, v = s.split("=", 1)
                    res[k.strip()] = v.strip().strip("'\"")
        except Exception:
            pass
    return res

def _cycle_start_ymd(reset_day):
    import calendar
    import datetime
    today = datetime.date.today()
    rd = max(1, min(31, int(reset_day or 1)))
    max_this = calendar.monthrange(today.year, today.month)[1]
    eff_this = min(rd, max_this)
    if today.day >= eff_this:
        return datetime.date(today.year, today.month, eff_this).strftime("%Y-%m-%d")
    if today.month == 1:
        py, pm = today.year - 1, 12
    else:
        py, pm = today.year, today.month - 1
    eff_prev = min(rd, calendar.monthrange(py, pm)[1])
    return datetime.date(py, pm, eff_prev).strftime("%Y-%m-%d")

def _safe_int_val(raw, default=0):
    try:
        return int(raw)
    except (TypeError, ValueError):
        return default


def _parse_traffic_ledger_totals(ledger_path, start_ymd, today_ymd, count="total", issues=None):
    """旧版归档或原生程序不可用时保留可读行，仅供显示。原生账本用 archive-json 归日。"""
    cycle = today = adjustment = 0
    issues = [] if issues is None else issues
    try:
        with open(ledger_path, encoding="utf-8") as f:
            header = f.readline().strip()
            if header == "v 1":
                issues.append("旧版账本尚未迁移")
            elif header != "mu300-traffic 1":
                issues.append("账本版本未知")
                f.seek(0)
            for line in f:
                p = line.split()
                if not p or p[0] in ("since", "base", "cut", "dcut", "ycut", "alert", "dalert", "yalert"):
                    continue
                try:
                    if p[0] in ("adj", "yadj") and len(p) in (3, 4):
                        mode = p[3] if len(p) == 4 else "total"
                        amount = int(p[2])
                        if p[0] == "adj":
                            adjustment = amount if p[1] == start_ymd and mode == count else 0
                        continue
                    if p[0] == "p" and len(p) == 5:
                        int(p[2])
                        date = today_ymd
                    elif p[0] in ("day", "d", "pending") and len(p) == 4:
                        if p[0] != "d" and header == "mu300-traffic 1":
                            issues.append("账本存在旧版记录")
                        date = today_ymd if p[0] == "pending" else p[1]
                        time.strptime(date, "%Y-%m-%d")
                    else:
                        raise ValueError
                    rx, tx = int(p[-2]), int(p[-1])
                    if rx < 0 or tx < 0:
                        raise ValueError
                    used = rx if count == "rx" else tx if count == "tx" else rx + tx
                    if start_ymd <= date <= today_ymd:
                        cycle += used
                    if date == today_ymd:
                        today += used
                except (ValueError, OverflowError):
                    issues.append("存在无效流量记录")
    except (OSError, UnicodeError):
        issues.append("账本缺失或不可读")
    return max(0, cycle + adjustment), today


def _traffic_command(cmd, **kwargs):
    p = subprocess.run(cmd, text=True, capture_output=True, timeout=16, **kwargs)
    if p.returncode:
        raise RuntimeError(f"{os.path.basename(cmd[0])} {cmd[1]} 失败 (rc={p.returncode})")
    return p.stdout


def _traffic_json(cmd, **kwargs):
    data = json.loads(_traffic_command(cmd, **kwargs))
    if not isinstance(data, dict) or not isinstance(data.get("cycle"), dict) or not isinstance(data.get("daily"), dict):
        raise ValueError("流量摘要格式无效")
    for key in ("cycle", "daily"):
        if not isinstance(data[key].get("used"), int) or data[key]["used"] < 0:
            raise ValueError("流量读数无效")
    return data


def read_iccid_traffic_summary(iccid, is_active=False, force=False):
    """使用原生实时统计与离线账本摘要，无法核验的读数仅供显示。"""
    if is_active:
        now = time.time()
        if not force and TRAFFIC_API_CACHE["data"] and (now - TRAFFIC_API_CACHE["time"] < 4.0):
            raw = TRAFFIC_API_CACHE["data"]
        else:
            raw = run_mu300_api("traffic.get")
            if isinstance(raw, dict) and raw.get("ok"):
                TRAFFIC_API_CACHE["time"] = now
                TRAFFIC_API_CACHE["data"] = raw
        t_obj = raw.get("traffic") if isinstance(raw, dict) and isinstance(raw.get("traffic"), dict) else {}
        cyc = t_obj.get("cycle") if isinstance(t_obj.get("cycle"), dict) else {}
        tdy = t_obj.get("today") if isinstance(t_obj.get("today"), dict) else {}
        cap_obj = t_obj.get("cap") if isinstance(t_obj.get("cap"), dict) else {}
        year_obj = t_obj.get("yearly") if isinstance(t_obj.get("yearly"), dict) else {}
        dly_obj = t_obj.get("daily") if isinstance(t_obj.get("daily"), dict) else {}
        used_b = int(
            cyc.get(
                "used",
                cyc.get(
                    "counted",
                    cyc.get("total", (int(cyc.get("rx", 0) or 0) + int(cyc.get("tx", 0) or 0))),
                ),
            )
            or 0
        )
        today_b = int(
            dly_obj.get(
                "used",
                tdy.get("total", (int(tdy.get("rx", 0) or 0) + int(tdy.get("tx", 0) or 0))),
            )
            or 0
        )
        cap_b = int(cap_obj.get("bytes", 0) or 0)
        pct = round((used_b / cap_b) * 100.0, 1) if cap_b > 0 else 0.0
        trusted = bool(isinstance(raw, dict) and raw.get("ok") and t_obj.get("clock") == 1
                       and t_obj.get("available") == 1 and all(
                           isinstance(section.get("used"), int) and section["used"] >= 0
                           for section in (cyc, dly_obj)))
        return {
            "active": True,
            "trusted": trusted,
            "warning": "" if trusted else "实时流量或时钟尚未确认",
            "yearly_bytes": int(year_obj.get("used") or 0),
            "yearly_cap_bytes": int(year_obj.get("bytes") or 0),
            "yearly_start": year_obj.get("start"),
            "today_bytes": today_b,
            "cycle_bytes": used_b,
            "cap_bytes": cap_b,
            "daily_cap_bytes": int(dly_obj.get("bytes", 0) or 0),
            "pct": pct,
            "used_pct": pct,
            "warn_pct": int(cap_obj.get("warn", cap_obj.get("warn_pct", 90)) or 90),
            "reset_day": int(t_obj.get("reset_day", 1) or 1),
            "plan": str(t_obj.get("plan") or ""),
            "device": str(t_obj.get("device") or ""),
            "cut_active": bool(cap_obj.get("cut_active") or dly_obj.get("cut_active") or year_obj.get("cut_active")),
        }

    clean_id = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()
    if not clean_id:
        return {"active": False, "today_bytes": 0, "cycle_bytes": 0, "cap_bytes": 0, "daily_cap_bytes": 0, "pct": 0.0, "used_pct": 0.0, "warn_pct": 90, "reset_day": 1, "plan": ""}
    arc_dir = os.path.join(get_traffic_store_dir(), "by-iccid", clean_id)
    conf = _parse_kv_file(os.path.join(arc_dir, "conf"))
    reset_day = max(1, min(31, _safe_int_val(conf.get("RESET_DAY", 1), 1) or 1))
    cap_b = max(0, _safe_int_val(conf.get("CAP", 0), 0))
    daily_b = max(0, _safe_int_val(conf.get("DAILY", 0), 0))
    warn_pct = max(1, min(100, _safe_int_val(conf.get("WARN", 90), 90) or 90))
    plan = str(conf.get("PLAN", "") or "")
    start_ymd = _cycle_start_ymd(reset_day)
    today_ymd = time.strftime("%Y-%m-%d")
    ledger_p = os.path.join(arc_dir, "ledger")
    issues = []
    yearly_b = _safe_int_val(conf.get("YEARLY"), 0)
    yearly_used = None
    count = conf.get("COUNT", "total")
    cyc_total, tdy_total = _parse_traffic_ledger_totals(ledger_p, start_ymd, today_ymd, count, issues)
    if (not conf or count not in ("total", "rx", "tx")
            or not re.fullmatch(r"[1-9]|[12][0-9]|3[01]", conf.get("RESET_DAY", "1"))
            or any(not re.fullmatch(r"0|[1-9][0-9]{0,15}", conf.get(k, "0")) for k in ("CAP", "DAILY", "YEARLY"))):
        issues.append("套餐配置不可用")
    if not issues:
        try:
            row = _traffic_json([TRAFFIC_BIN, "archive-json"],
                                env=dict(os.environ, MU300_TRAFFIC_STORE=arc_dir))
            year = row.get("yearly") or {}
            if yearly_b and (year.get("bytes") != yearly_b or not isinstance(year.get("used"), int)):
                issues.append("年度套餐未确认")
            yearly_used = year.get("used")
            if (row.get("count") != count or row.get("reset_day") != reset_day
                    or row["daily"].get("bytes") != daily_b
                    or (row.get("cap") or {}).get("bytes") != cap_b or not row.get("clock")):
                issues.append("套餐口径或时间未确认")
            else:
                cyc_total, tdy_total = row["cycle"]["used"], row["daily"]["used"]
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
            issues.append("未能核实原生账本")
    pct = round((cyc_total / cap_b) * 100.0, 1) if cap_b > 0 else 0.0
    return {
        "active": False,
        "trusted": not issues,
        "warning": issues[0] if issues else "",
        "yearly_cap_bytes": yearly_b,
        "yearly_bytes": yearly_used,
        "today_bytes": tdy_total,
        "cycle_bytes": cyc_total,
        "cap_bytes": cap_b,
        "daily_cap_bytes": daily_b,
        "pct": pct,
        "used_pct": pct,
        "warn_pct": warn_pct,
        "reset_day": reset_day,
        "plan": plan,
        "device": conf.get("DEVICE", ""),
        "cut_active": False,
    }

def _card_traffic_settings(card_prof):
    """统一按账本格式比较，避免表单默认值、单位转换和关联开关造成误写。"""
    rd = max(1, min(31, int(card_prof.get("reset_day", 1) or 1)))
    cap_gb = float(card_prof.get("cap_gb", 0) or 0)
    daily_gb = float(card_prof.get("daily_gb", 0) or 0)
    warn_pct = max(1, min(100, int(card_prof.get("warn_pct", 90) or 90)))
    action = str(card_prof.get("over_limit_action", "none") or "none")
    cut = 1 if action == "cut_data" else 0
    plan = re.sub(r"[\r\n\t]", " ", str(card_prof.get("nickname", "") or "")).strip()[:64]
    return {
        "RESET_DAY": rd,
        "CAP": str(int(round(cap_gb * 1073741824)) if cap_gb > 0 else 0),
        "DAILY": str(int(round(daily_gb * 1073741824)) if daily_gb > 0 else 0),
        "WARN": warn_pct,
        "CUT": cut,
        "DAILY_CUT": cut,
        "PLAN": plan,
    }

def _build_traffic_conf_from_card_profile(card_prof, device_name):
    lines = [f"{k}={v}" for k, v in _card_traffic_settings(card_prof).items()]
    lines.extend(["COUNT=total", f"DEVICE={device_name}"])
    return "\n".join(lines) + "\n"

def sync_iccid_traffic_ledger(active_iccid, slot_idx=None):
    """
    当检测到活动 SIM 卡的 ICCID 或卡槽变化时：
    1. 将原卡账本归档至 .mu300/traffic/by-iccid/<old_iccid>/
    2. 恢复新卡专属账本（首次升级自动继承原卡既有历史流量，新换上的副卡使用干净独立账本）
    3. 自动同步统计网卡 DEVICE=sipa_eth0 (SIM1) 或 sipa_eth8 (SIM2)
    """
    clean_id = re.sub(r"[^0-9A-Fa-f]", "", str(active_iccid or "")).upper()
    if len(clean_id) < 15:
        return False
    idx = get_active_sim_slot_idx() if slot_idx is None else int(slot_idx)
    target_dev = "sipa_eth8" if idx == 1 else "sipa_eth0"
    store = get_traffic_store_dir()
    by_dir = os.path.join(store, "by-iccid")
    active_marker = os.path.join(store, "active-iccid")
    service = "mu300-traffic.service"
    pending = os.path.join(store, "swap-pending")

    def read(path, default=None):
        try:
            with open(path, encoding="utf-8") as f:
                return f.read()
        except FileNotFoundError:
            return default

    def clear_live():
        for name in ("ledger", "summary"):
            try:
                os.unlink(os.path.join(TRAFFIC_RUN, name))
            except FileNotFoundError:
                pass

    def restore(prev):
        # 恢复必须在停服后执行。若再次失败保留 pending 和归档，下次重试不能把新卡记到旧卡。
        _traffic_command(["systemctl", "stop", service])
        for name in ("conf", "ledger"):
            original = read(os.path.join(by_dir, prev, name))
            if original is None:
                raise RuntimeError("缺少流量回退副本")
            _atomic_write_text(os.path.join(store, name), original, mode=0o644)
        clear_live()
        _traffic_command(["systemctl", "start", service])
        os.unlink(pending)

    with TRAFFIC_SWAP_LOCK:
        if (idx not in (0, 1) or os.path.exists("/run/mu300/sim-active-unknown")
                or os.path.exists("/run/mu300/sim-switching")):
            return False
        try:
            os.makedirs(by_dir, exist_ok=True)
            prev_id = read(active_marker, "").strip().upper()
            if prev_id and not re.fullmatch("[0-9A-F]{15,}", prev_id):
                return False
            if os.path.exists(pending):
                if read(pending, "").strip() == prev_id and prev_id:
                    restore(prev_id)
                else:
                    # 活动标记已原子提交，只有清理步骤未完成。
                    os.unlink(pending)

            conf_path = os.path.join(store, "conf")
            ledger_path = os.path.join(store, "ledger")
            if not prev_id or prev_id == clean_id:
                if _parse_kv_file(conf_path).get("DEVICE", "auto") != target_dev:
                    _traffic_command([TRAFFIC_BIN, "set", "device", target_dev])
                    TRAFFIC_API_CACHE["time"] = 0
                if not prev_id:
                    for name in ("conf", "ledger"):
                        content = read(os.path.join(store, name))
                        if content is not None:
                            _atomic_write_text(os.path.join(by_dir, clean_id, name), content, mode=0o644)
                    _atomic_write_text(active_marker, clean_id + "\n", mode=0o644)
                return True

            archive = os.path.join(by_dir, clean_id)
            profile = (load_sim_cards_db().get("cards") or {}).get(clean_id) or {}
            new_conf = read(os.path.join(archive, "conf"))
            if new_conf is None:
                new_conf = _build_traffic_conf_from_card_profile(profile, target_dev)
            elif re.search(r"(?m)^DEVICE=", new_conf):
                new_conf = re.sub(r"(?m)^DEVICE=.*$", f"DEVICE={target_dev}", new_conf)
            else:
                new_conf = new_conf.rstrip("\n") + f"\nDEVICE={target_dev}\n"
            new_ledger = read(os.path.join(archive, "ledger"), "mu300-traffic 1\n")
            if not new_ledger.startswith(("mu300-traffic 1\n", "v 1\n")):
                raise ValueError("归档账本格式无效")
            _traffic_command([TRAFFIC_BIN, "save"])
            try:
                _traffic_command(["systemctl", "stop", service])
                old_conf = read(conf_path, "")
                old_ledger = read(os.path.join(TRAFFIC_RUN, "ledger")) or read(ledger_path)
                if not old_ledger:
                    raise RuntimeError("保存后未找到原卡账本")
                for name, content in (("conf", old_conf), ("ledger", old_ledger)):
                    _atomic_write_text(os.path.join(by_dir, prev_id, name), content, mode=0o644)
                _atomic_write_text(pending, prev_id + "\n", mode=0o600)
                _atomic_write_text(conf_path, new_conf, mode=0o644)
                _atomic_write_text(ledger_path, new_ledger, mode=0o644)
                clear_live()
                _traffic_command(["systemctl", "start", service])
                _traffic_command(["systemctl", "is-active", service])
                snapshot = _traffic_json([TRAFFIC_BIN, "json", "1"])
                if snapshot.get("device") != target_dev:
                    raise RuntimeError("流量服务网卡不符")
                _atomic_write_text(active_marker, clean_id + "\n", mode=0o644)
            except Exception:
                if os.path.exists(pending):
                    restore(prev_id)
                else:
                    _traffic_command(["systemctl", "start", service])
                raise
            finally:
                TRAFFIC_API_CACHE["time"] = 0
            os.unlink(pending)
            return True
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
            print(f"[Traffic] 账本未切换 ({type(exc).__name__})", file=sys.stderr)
            return False


def _active_traffic_card():
    idx = get_active_sim_slot_idx()
    slot = load_sim_slot_cache().get(str(idx)) or {}
    return idx, re.sub(r"[^0-9A-Fa-f]", "", str(slot.get("iccid") or "")).upper()


def _sync_card_traffic_changes(iccid, slot_hint, profile, changes):
    """调用方持有账本切换锁。每次下发和复制活动配置前重新核对卡片。"""
    store = get_traffic_store_dir()
    archive = os.path.join(store, "by-iccid", iccid, "conf")
    idx, active = _active_traffic_card()
    if active != iccid:
        if os.path.exists(archive):
            with open(archive, encoding="utf-8") as f:
                content = f.read()
            for key, value in changes.items():
                line = f"{key}={value}"
                content, count = re.subn(f"(?m)^{key}=.*$", lambda _: line, content)
                if not count:
                    content = content.rstrip("\n") + "\n" + line + "\n"
        else:
            device = "sipa_eth8" if str(slot_hint) == "2" else "sipa_eth0"
            content = _build_traffic_conf_from_card_profile(profile, device)
        _atomic_write_text(archive, content, mode=0o644)
        return {}

    marker = os.path.join(store, "active-iccid")

    def still_active():
        if (SIM_SWITCH_STATE["running"] or FLASH_SWITCH_STATE["running"]
                or os.path.exists("/run/mu300/sim-switching")
                or os.path.exists("/run/mu300/sim-active-unknown")
                or _active_traffic_card() != (idx, iccid)):
            return False
        if os.path.exists(marker):
            with open(marker, encoding="utf-8") as f:
                return f.read().strip().upper() == iccid
        return True

    if not still_active() or sync_iccid_traffic_ledger(iccid, idx) is False:
        failed = {k.lower(): "活动卡或账本发生变化" for k in changes}
        if profile.get("traffic_archive_pending"):
            failed["archive"] = "活动卡或账本发生变化，已跳过归档"
        return failed
    live_path = os.path.join(store, "conf")
    live = _parse_kv_file(live_path)
    failed = {}
    keys = list(changes)
    for i, key in enumerate(keys):
        value = changes[key]
        if not still_active():
            failed.update({k.lower(): "活动卡发生变化" for k in keys[i:]})
            failed["archive"] = "活动卡发生变化，已跳过归档"
            return failed
        if live.get(key) == str(value):
            continue
        if key in ("CUT", "DAILY_CUT"):
            value = "on" if value else "off"
        res = run_mu300_api("traffic.set", {"key": key.lower(), "value": value})
        TRAFFIC_API_CACHE["time"] = 0
        if not isinstance(res, dict) or not res.get("ok"):
            failed[key.lower()] = (res.get("error") if isinstance(res, dict) else None) or "同步失败"
    if not still_active():
        failed["archive"] = "活动卡发生变化，已跳过归档"
    else:
        try:
            with open(live_path, encoding="utf-8", errors="ignore") as f:
                _atomic_write_text(archive, f.read(), mode=0o644)
        except OSError as exc:
            failed["archive"] = str(exc)
    return failed


_TRAFFIC_PROFILE_FIELDS = {
    "RESET_DAY": "reset_day", "CAP": "cap_gb", "DAILY": "daily_gb", "WARN": "warn_pct",
    "CUT": "over_limit_action", "DAILY_CUT": "over_limit_action", "PLAN": "nickname",
}


def save_sim_card_profile(req_data):
    """保存单张 SIM 卡 (按 ICCID 绑定) 的昵称、手机号、备注、账单日、流量上限与超额自动切卡策略"""
    # 策略保存与账本切换串行，单独改电话或备注无需等待底层命令。
    requested = {k for k, field in _TRAFFIC_PROFILE_FIELDS.items() if field in req_data}
    with TRAFFIC_SWAP_LOCK if requested else contextlib.nullcontext():
        return _save_card_profile(req_data, requested)


def _save_card_profile(req_data, requested):
    iccid = re.sub(r"[^0-9A-Fa-f]", "", str(req_data.get("iccid", "") or "")).upper()
    slot_hint = req_data.get("slot")
    if len(iccid) < 15 and slot_hint in (1, 2, "1", "2"):
        slot_cache = load_sim_slot_cache().get(str(int(slot_hint) - 1), {})
        iccid = re.sub(r"[^0-9A-Fa-f]", "", str(slot_cache.get("iccid", "") or "")).upper()
    if len(iccid) < 15:
        return {"ok": 0, "error": "请先点击「检测卡槽触点」读取有效 ICCID 后再保存卡片档案"}

    with SIM_CARDS_DB_LOCK:
        db = load_sim_cards_db()
        cards = db.setdefault("cards", {})
        previous = cards.get(iccid) or {}
        cur = dict(previous)
        if "nickname" in req_data:
            cur["nickname"] = str(req_data.get("nickname") or "").strip()[:40]
        if "phone" in req_data:
            raw_ph = str(req_data.get("phone") or "").strip()
            cur["phone"] = re.sub(r"[^0-9+\- ]", "", raw_ph).strip()[:24]
            cur["phone_source"] = "manual" if cur["phone"] else ""
        if "carrier_custom" in req_data:
            cur["carrier_custom"] = str(req_data.get("carrier_custom") or "").strip()[:32]
        if "notes" in req_data:
            cur["notes"] = str(req_data.get("notes") or "").strip()[:120]
        if "reset_day" in req_data:
            cur["reset_day"] = max(1, min(31, int(req_data.get("reset_day") or 1)))
        if "cap_gb" in req_data:
            cur["cap_gb"] = max(0.0, round(float(req_data.get("cap_gb") or 0), 2))
        if "daily_gb" in req_data:
            cur["daily_gb"] = max(0.0, round(float(req_data.get("daily_gb") or 0), 2))
        if "warn_pct" in req_data:
            cur["warn_pct"] = max(1, min(100, int(req_data.get("warn_pct") or 90)))
        if "over_limit_action" in req_data:
            act = str(req_data.get("over_limit_action") or "none")
            if act in ("none", "cut_data", "switch_sim"):
                cur["over_limit_action"] = act
        cur["updated_at"] = int(time.time())
        cards[iccid] = cur
        save_sim_cards_db(db)

    result = {"ok": 1, "iccid": iccid, "iccid_masked": mask_iccid(iccid), "profile": cur,
              "profile_saved": True, "msg": "SIM 卡片档案已保存"}
    if not requested:
        return result
    pending = set(previous.get("traffic_pending") or [])
    archive_pending = bool(previous.get("traffic_archive_pending"))
    old = _card_traffic_settings(previous)
    # none 和 switch_sim 都要求关闭原生断网，显式提交时需逐项核对实际账本。
    changes = {k: v for k, v in _card_traffic_settings(cur).items()
               if k in requested and (v != old[k] or k in pending or k in ("CUT", "DAILY_CUT"))}
    if not changes and not archive_pending:
        return result
    try:
        failed = _sync_card_traffic_changes(iccid, slot_hint, cur, changes)
    except (OSError, subprocess.SubprocessError) as exc:
        failed = {k.lower(): str(exc) for k in changes}
        if archive_pending:
            failed["archive"] = str(exc)
    # 档案已落盘，保留失败项供显式重试，不重放已成功的参数。
    retry = (pending - requested) | {k for k in changes if k.lower() in failed}
    retry_archive = "archive" in failed
    if retry != pending or retry_archive != archive_pending:
        try:
            with SIM_CARDS_DB_LOCK:
                db = load_sim_cards_db()
                card = db["cards"][iccid]
                if retry:
                    card["traffic_pending"] = sorted(retry)
                else:
                    card.pop("traffic_pending", None)
                if retry_archive:
                    card["traffic_archive_pending"] = True
                else:
                    card.pop("traffic_archive_pending", None)
                save_sim_cards_db(db)
                result["profile"] = card
        except (KeyError, OSError) as exc:
            failed["traffic_pending"] = str(exc)
    if failed:
        msg = "SIM 卡片档案已保存，流量策略同步失败：" + "、".join(failed)
        result.update(ok=0, partial=True, traffic_failed=failed, error=msg, msg=msg)
    else:
        result["msg"] = "SIM 卡片档案与独立流量策略已保存"
    return result

def _read_slot_apn_conf(slot_idx):
    p = "/etc/mu300/mobile-data-sim2.conf" if int(slot_idx) == 1 else "/etc/mu300/mobile-data.conf"
    kv = _parse_kv_file(p)
    roam_raw = str(kv.get("MU300_DATA_ROAMING", "1")).lower()
    return {
        "apn": kv.get("MU300_APN", ""),
        "pdp": kv.get("MU300_PDP_TYPE", "IPV4V6") or "IPV4V6",
        "auth": kv.get("MU300_APN_AUTH", "none") or "none",
        "user": kv.get("MU300_APN_USER", ""),
        "password_set": bool(kv.get("MU300_APN_PASSWORD")),
        "roaming": roam_raw not in ("0", "off", "false", "no"),
    }

def _invalidate_cellular_caches():
    CELLULAR_CACHE["time"] = 0
    CELLULAR_CACHE["static_time"] = 0
    CELLULAR_IP_CACHE["time"] = 0
    with PUBLIC_IP_LOCK:
        PUBLIC_IP_CACHE.clear()
    TRAFFIC_API_CACHE["time"] = 0
    if "OVERVIEW_API_CACHE" in globals() and isinstance(globals()["OVERVIEW_API_CACHE"], dict):
        globals()["OVERVIEW_API_CACHE"]["time"] = 0

def get_sim_switch_status():
    now = time.time()
    with SIM_SWITCH_LOCK:
        sw = dict(SIM_SWITCH_STATE)
        fl = dict(FLASH_SWITCH_STATE)
        fl["captured_sms"] = list(FLASH_SWITCH_STATE.get("captured_sms") or [])
    if sw.get("running") and sw.get("started_at"):
        sw["elapsed_s"] = round(max(0.0, now - sw["started_at"]), 1)
    else:
        sw["elapsed_s"] = round(max(0.0, (sw.get("finished_at") or 0) - (sw.get("started_at") or 0)), 1)
    if fl.get("running") and fl.get("deadline"):
        fl["remaining_s"] = max(0, int(round(fl["deadline"] - now)))
    else:
        fl["remaining_s"] = 0
    return {"ok": 1, "active_slot": get_active_sim_slot_idx() + 1, "switch": sw, "flash": fl}

def _clean_msisdn_str(val):
    s = re.sub(r"[^0-9+]", "", str(val or "").strip())
    if not s:
        return ""
    if "+" in s:
        s = ("+" if s.startswith("+") else "") + s.replace("+", "")
    if len(re.sub(r"[^0-9]", "", s)) < 5:
        return ""
    return s[:24]


def _get_live_vowifi_identity(mod=None):
    try:
        v_mod = mod or _get_vowifi_module()
        if v_mod is None:
            return "", "", "", ""
        st_wrap = v_mod.get_status() or {}
        st = st_wrap.get("status") if isinstance(st_wrap.get("status"), dict) else st_wrap
        return (
            _clean_msisdn_str(st.get("msisdn") or ""),
            str(st.get("iccid_masked") or "").strip(),
            str(st.get("carrier") or "").strip(),
            str(st.get("state") or "").strip(),
        )
    except Exception:
        return "", "", "", ""


def _sync_vowifi_msisdn_to_cards_db(msisdn, iccid_masked="", iccid=""):
    phone = _clean_msisdn_str(msisdn)
    im_target = str(iccid_masked or "").strip()
    if not phone:
        return False

    with SIM_CARDS_DB_LOCK:
        target_iccid = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()
        db = load_sim_cards_db()
        cards = db.get("cards") if isinstance(db.get("cards"), dict) else {}

        if len(target_iccid) < 15 and im_target:
            for k in cards:
                kc = re.sub(r"[^0-9A-Fa-f]", "", str(k or "")).upper()
                if len(kc) >= 15 and mask_iccid(kc) == im_target:
                    target_iccid = kc
                    break

        if len(target_iccid) < 15 and im_target:
            for s_idx in (2, 1):
                ov = (EUICC_OVERVIEW_CACHE.get(s_idx) or {}).get("data") or {}
                for p in (ov.get("profiles") or []):
                    if str(p.get("iccid_masked") or "").strip() == im_target and p.get("iccid"):
                        kc = re.sub(r"[^0-9A-Fa-f]", "", str(p.get("iccid") or "")).upper()
                        if len(kc) >= 15:
                            target_iccid = kc
                            break
                if len(target_iccid) >= 15:
                    break

        if len(target_iccid) < 15 and im_target:
            slot_cache = load_sim_slot_cache()
            for rec in slot_cache.values():
                if isinstance(rec, dict) and rec.get("iccid"):
                    kc = re.sub(r"[^0-9A-Fa-f]", "", str(rec.get("iccid") or "")).upper()
                    if len(kc) >= 15 and mask_iccid(kc) == im_target:
                        target_iccid = kc
                        break

        if len(target_iccid) < 15:
            return False

        cur = dict(cards.get(target_iccid) or {})
        if cur.get("phone") and cur.get("phone_source") == "manual":
            return False
        if cur.get("phone") == phone and cur.get("phone_source") == "ims":
            return False
        cur["phone"] = phone
        cur["phone_source"] = "ims"
        cur["updated_at"] = int(time.time())
        cards[target_iccid] = cur
        db["cards"] = cards
        save_sim_cards_db(db)
        return True


def _collect_card_phones(mod=None):
    phones = {}
    suffix_owner = {}

    def _bind(iccid_raw, im_raw, ph_raw, overwrite=False):
        ph = _clean_msisdn_str(ph_raw)
        if not ph:
            return
        ic = re.sub(r"[^0-9A-Fa-f]", "", str(iccid_raw or "")).upper()
        im = str(im_raw or (mask_iccid(ic) if len(ic) >= 8 else "")).strip()
        if ic and (overwrite or not phones.get(ic)):
            phones[ic] = ph
        if im and (overwrite or not phones.get(im)):
            phones[im] = ph
        suf_src = ic or re.sub(r"[^0-9A-Fa-f]", "", im).upper()
        suf = suf_src[-4:] if len(suf_src) >= 4 else ""
        owner = im or ic
        if suf:
            prev = suffix_owner.get(suf)
            if prev is None:
                suffix_owner[suf] = owner
                phones[suf] = ph
            elif prev == owner:
                if overwrite or not phones.get(suf):
                    phones[suf] = ph
            elif phones.get(suf) != ph:
                suffix_owner[suf] = "__COLLIDE__"
                phones[suf] = None

    db_cards = (load_sim_cards_db().get("cards") or {})
    for k_id, rec in db_cards.items():
        if isinstance(rec, dict) and rec.get("phone") and rec.get("phone_source") != "manual":
            _bind(rec.get("iccid") or k_id, "", rec.get("phone"), overwrite=False)

    live_msisdn, live_im, _, _ = _get_live_vowifi_identity(mod)
    if live_msisdn:
        _sync_vowifi_msisdn_to_cards_db(live_msisdn, iccid_masked=live_im)
        if live_im:
            _bind("", live_im, live_msisdn, overwrite=True)

    for k_id, rec in db_cards.items():
        if isinstance(rec, dict) and rec.get("phone") and rec.get("phone_source") == "manual":
            _bind(rec.get("iccid") or k_id, "", rec.get("phone"), overwrite=True)

    return {k: v for k, v in phones.items() if v}


def _lookup_card_phone(phones_map, iccid="", iccid_masked=""):
    if not isinstance(phones_map, dict):
        return ""
    ic = re.sub(r"[^0-9A-Fa-f]", "", str(iccid or "")).upper()
    im = str(iccid_masked or "").strip()
    for key in (ic, im):
        if key and phones_map.get(key):
            return str(phones_map[key])
    suf_src = ic or re.sub(r"[^0-9A-Fa-f]", "", im).upper()
    if len(suf_src) >= 4 and phones_map.get(suf_src[-4:]):
        return str(phones_map[suf_src[-4:]])
    return ""


def _enrich_euicc_overview_phones(res):
    if not isinstance(res, dict) or not res.get("ok"):
        return res
    out = dict(res)
    live_msisdn, live_im, _, _ = _get_live_vowifi_identity()
    profiles_raw = res.get("profiles") or []
    if live_msisdn and live_im:
        for p in profiles_raw:
            if isinstance(p, dict) and str(p.get("iccid_masked") or "").strip() == live_im and p.get("iccid"):
                _sync_vowifi_msisdn_to_cards_db(live_msisdn, iccid_masked=live_im, iccid=p.get("iccid", ""))
                break
    phones = _collect_card_phones()
    labels = _collect_card_labels(_get_vowifi_module())
    new_profiles = []
    for p in profiles_raw:
        if not isinstance(p, dict):
            continue
        pc = dict(p)
        ph = _lookup_card_phone(phones, iccid=pc.get("iccid", ""), iccid_masked=pc.get("iccid_masked", ""))
        pc["phone"] = ph
        pc["msisdn"] = ph
        new_profiles.append(pc)
    out["profiles"] = new_profiles
    new_notifs = []
    for n in (res.get("notifications") or []):
        if not isinstance(n, dict):
            continue
        nc = dict(n)
        im = str(nc.get("iccid_masked") or "").strip()
        nc["phone"] = _lookup_card_phone(phones, iccid_masked=im)
        nc["card_label"] = str(labels.get(im) or "").strip()
        new_notifs.append(nc)
    out["notifications"] = new_notifs
    return out


def get_sim_overview(refresh_active=False):
    """汇总双卡控制中心全量视图：热备状态、双卡触点/ICCID/eUICC、独立流量账本、APN、射频与 VoLTE/VoNR"""
    sim_res = run_mu300_api("sim.get")
    sim_info = sim_res.get("sim") if isinstance(sim_res, dict) and isinstance(sim_res.get("sim"), dict) else {}
    radio_res = run_mu300_api("radio.get")
    radio_info = radio_res.get("radio") if isinstance(radio_res, dict) and isinstance(radio_res.get("radio"), dict) else {}
    voice_res = run_mu300_api("voice.get")
    voice_info = voice_res.get("voice") if isinstance(voice_res, dict) and isinstance(voice_res.get("voice"), dict) else {}

    active_idx = get_active_sim_slot_idx()
    boot_slot = int(sim_info.get("default") or (active_idx + 1))

    slot_cache = load_sim_slot_cache()
    # 若当前活动卡尚未缓存 ICCID（或强制刷新），自动执行一次轻量读取并绑定独立流量账本
    active_cached = slot_cache.get(str(active_idx), {}) if isinstance(slot_cache.get(str(active_idx)), dict) else {}
    if (refresh_active or not active_cached.get("iccid")) and not os.path.exists("/run/mu300/sim-switching"):
        probe_sim_slot(active_idx + 1, power_sim=False, check_euicc=not bool(active_cached.get("probed_at")))
        slot_cache = load_sim_slot_cache()

    cards_db = load_sim_cards_db().get("cards", {})
    phones_map = _collect_card_phones()
    live_msisdn, _, _, _ = _get_live_vowifi_identity()
    radio_enabled_arr = radio_info.get("enabled") if isinstance(radio_info.get("enabled"), list) and len(radio_info.get("enabled")) >= 2 else [True, True]
    voice_slots = voice_info.get("slots") if isinstance(voice_info.get("slots"), list) else []

    slots_out = []
    for idx in (0, 1):
        s_num = idx + 1
        c_rec = slot_cache.get(str(idx), {}) if isinstance(slot_cache.get(str(idx)), dict) else {}
        iccid = str(c_rec.get("iccid") or "")
        prof = dict(cards_db.get(iccid) or {}) if iccid else {}
        v_obj = voice_slots[idx] if idx < len(voice_slots) and isinstance(voice_slots[idx], dict) else {}
        is_act = (idx == active_idx)
        qos_oper = CELLULAR_CACHE["data"].get("operator_name", "") if is_act else ""
        carrier = prof.get("carrier_custom") or c_rec.get("carrier") or (qos_oper if is_act else "") or guess_carrier_from_ids(iccid, c_rec.get("imsi_plmn", ""))
        slots_out.append({
            "slot": s_num,
            "label": "外置 Nano 卡槽 (SIM 1)" if idx == 0 else "内置/改装小卡槽 (SIM 2)",
            "iface": "sipa_eth0" if idx == 0 else "sipa_eth8",
            "at_dir": "/run/mu300-at" if idx == 0 else "/run/mu300-at4",
            "broker_up": os.path.exists(_slot_broker_pipe(idx)),
            "active": is_act,
            "boot_default": (boot_slot == s_num),
            "radio_enabled": bool(radio_enabled_arr[idx]),
            "cpin": c_rec.get("cpin") or ("READY" if is_act else "UNPROBED"),
            "cfun": 1 if is_act else c_rec.get("cfun", 0),
            "iccid": iccid,
            "iccid_masked": mask_iccid(iccid),
            "imsi_masked": c_rec.get("imsi_masked", ""),
            "carrier": carrier,
            "is_euicc": bool(c_rec.get("is_euicc")),
            "aids": c_rec.get("aids") or [],
            "probed_at": c_rec.get("probed_at") or 0,
            "apn_conf": _read_slot_apn_conf(idx),
            "volte": bool(v_obj.get("volte", True)),
            "vonr": bool(v_obj.get("vonr", False)),
            "profile": {
                "nickname": prof.get("nickname", ""),
                "phone": prof.get("phone") or _lookup_card_phone(phones_map, iccid=iccid, iccid_masked=mask_iccid(iccid)) or (live_msisdn if s_num == 2 and c_rec.get("is_euicc") else ""),
                "carrier_custom": prof.get("carrier_custom", ""),
                "notes": prof.get("notes", ""),
                "reset_day": int(prof.get("reset_day", 1) or 1),
                "cap_gb": float(prof.get("cap_gb", 0) or 0),
                "daily_gb": float(prof.get("daily_gb", 0) or 0),
                "warn_pct": int(prof.get("warn_pct", 90) or 90),
                "over_limit_action": prof.get("over_limit_action", "none"),
            },
            "traffic": read_iccid_traffic_summary(iccid, is_active=is_act),
        })

    sw_status = get_sim_switch_status()
    return {
        "ok": 1,
        "supported": bool(sim_info.get("supported", 1)),
        "available": bool(sim_info.get("available", 0)),
        "hot": bool(sim_info.get("hot", 0)),
        "active_slot": active_idx + 1,
        "boot_slot": boot_slot,
        "airplane_mode": bool(radio_info.get("all_off", False)),
        "wan_user_down": os.path.exists("/run/mu300/wan-user-down"),
        "slots": slots_out,
        "switch": sw_status["switch"],
        "flash": sw_status["flash"],
    }

def _read_sim_switch_state():
    """切换结果使用底层观测。未知时不能用概览默认值 SIM 1。"""
    try:
        p = subprocess.run(["/opt/mu300/bin/mu300-sim", "status", "--json"],
                           capture_output=True, text=True, timeout=6)
        state = json.loads(p.stdout)
        if not p.returncode and state.get("ok") and not state.get("busy"):
            if not (state.get("capabilities") or {}).get("temporary_switch"):
                return None, None, "runtime_upgrade_required"
            slot = state.get("active")
            return (slot if slot in (1, 2) else None, state.get("wan_up"), state.get("result"))
    except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
        pass
    return None, None, "unknown"


def _switch_sim(slot, wait, persist=False, radio_only=False):
    return subprocess.run(
        ["/opt/mu300/bin/mu300-sim", "switch", str(slot)],
        capture_output=True, text=True, timeout=wait + 95,
        env=dict(os.environ, MU300_SIM_WAN_WAIT=str(wait),
                 MU300_SIM_PERSIST="1" if persist else "0",
                 MU300_SIM_RADIO_ONLY="1" if radio_only else "0"),
    )


def _reconcile_switched_sim(slot):
    _invalidate_cellular_caches()
    if not slot:
        return False
    probe = probe_sim_slot(slot, power_sim=False, check_euicc=False) or {}
    update_public_ip_async()
    return bool(probe.get("iccid")) and probe.get("ledger_ok") is not False


def start_live_sim_switch(target_slot, wan_wait=45, make_default=False, reason="manual"):
    """异步热切换，以实际卡槽和数据连接状态判定结果。"""
    t_slot = int(target_slot)
    if t_slot not in (1, 2):
        return {"ok": 0, "error": "无效的目标卡槽 (仅支持 1 或 2)"}
    w_wait = max(15, min(120, int(wan_wait or 45)))
    orig_slot, _, initial_result = _read_sim_switch_state()
    if initial_result == "runtime_upgrade_required":
        return {"ok": 0, "error": "请先更新双卡运行时，当前版本不支持临时切卡"}
    if not orig_slot:
        return {"ok": 0, "error": "当前卡槽状态未知或正在切换，请确认射频状态后重试"}

    with SIM_SWITCH_LOCK:
        if SIM_SWITCH_STATE["running"] or FLASH_SWITCH_STATE["running"]:
            return {"ok": 0, "error": "当前已有切卡或闪切接码任务正在执行，请稍候"}
        SIM_SWITCH_STATE.update({
            "running": True,
            "phase": "preparing",
            "from_slot": orig_slot,
            "actual_slot": None, "wan_up": None, "result": None,
            "target_slot": t_slot,
            "started_at": time.time(),
            "finished_at": 0.0,
            "ok": None,
            "msg": f"正在准备切换至 SIM {t_slot} ...",
            "error": "",
            "reason": reason,
        })

    def _worker():
        try:
            ok_prep, prep_msg = ensure_dual_sim_brokers_ready(save_hot=True)
            if not ok_prep:
                with SIM_SWITCH_LOCK:
                    SIM_SWITCH_STATE.update({
                        "running": False,
                        "phase": "failed",
                        "finished_at": time.time(),
                        "ok": 0,
                        "error": f"双卡守护通道未就绪: {prep_msg}",
                        "msg": "切卡前自检未通过，保持原卡在线",
                    })
                return

            if os.path.exists("/opt/mu300/bin/mu300-traffic"):
                _traffic_command([TRAFFIC_BIN, "save"])

            with SIM_SWITCH_LOCK:
                SIM_SWITCH_STATE["phase"] = "switching"
                SIM_SWITCH_STATE["msg"] = f"正在切换至 SIM {t_slot}，等待基带确认..."

            held = os.path.exists("/run/mu300/wan-user-down") or os.path.exists("/run/mu300-mobile-data-down")
            proc = _switch_sim(t_slot, w_wait, persist=make_default, radio_only=held)
            cur_slot, wan, result = _read_sim_switch_state()
            ok = proc.returncode == 0 and cur_slot == t_slot and (held or wan is True)
            if cur_slot is None:
                phase, msg = "unknown", "无线状态未知，请检查卡槽和数据连接"
            elif ok:
                phase, msg = "done", f"已切换至 SIM {cur_slot}"
            elif cur_slot == t_slot and result == "no_data_kept":
                phase, msg = "no_data_kept", f"两张卡均未连上数据，已保留 SIM {cur_slot}，开机默认卡未变"
            elif cur_slot == orig_slot and result in ("rolled_back", "no_data") and orig_slot != t_slot:
                phase, msg = "rolled_back", f"切换失败，已回退至 SIM {cur_slot}"
            else:
                phase, msg = "failed", f"未能确认切换成功，当前为 SIM {cur_slot}"
            if cur_slot:
                msg += "，数据已连接" if wan else ("，数据未连接" if wan is False else "，数据状态未知")
            try:
                if cur_slot and not _reconcile_switched_sim(cur_slot):
                    msg += "，流量账本未确认"
                    ok = False
            except Exception:
                msg += "，流量账本同步失败"
                ok = False
            with SIM_SWITCH_LOCK:
                SIM_SWITCH_STATE.update({
                    "running": False, "phase": "partial" if phase == "done" and not ok else phase,
                    "finished_at": time.time(), "ok": int(ok), "actual_slot": cur_slot,
                    "result": result, "wan_up": wan, "msg": msg, "error": "" if ok else msg,
                })
        except Exception as e:
            _invalidate_cellular_caches()
            with SIM_SWITCH_LOCK:
                SIM_SWITCH_STATE.update({
                    "running": False,
                    "phase": "failed",
                    "finished_at": time.time(),
                    "ok": 0,
                    "msg": "切卡任务执行异常",
                    "error": str(e),
                })

    threading.Thread(target=_worker, daemon=True).start()
    return {"ok": 1, "started": True, "target_slot": t_slot, "wan_wait": w_wait, "msg": f"已启动切换至 SIM {t_slot}"}


def _restore_flash_sim(orig_slot, held):
    # 回切也只操作射频，避免原卡暂时无网时被底层反向回滚到接码卡。
    slot, wan, result = _read_sim_switch_state()
    for _ in range(2):
        if slot == orig_slot or result in ("reboot_required", "restarting"):
            break
        try:
            _switch_sim(orig_slot, 45, radio_only=True)
        except (OSError, subprocess.SubprocessError):
            pass
        slot, wan, result = _read_sim_switch_state()
    if slot != orig_slot:
        return slot, wan, result, "未能确认原卡槽"
    if held or os.path.exists("/run/mu300/wan-user-down"):
        return slot, wan, result, "" if wan is False else "未能确认数据已保持关闭"
    if not wan or os.path.exists("/run/mu300-mobile-data-down"):
        # mobile-data up 自行清理 down，绝不移除用户的停网标记。
        p = subprocess.run(["systemctl", "restart", "--no-block", "mu300-mobile-data.service"],
                           capture_output=True, timeout=10)
        if p.returncode:
            return slot, wan, result, "恢复拨号请求失败"
        for _ in range(23):
            time.sleep(2)
            slot, wan, result = _read_sim_switch_state()
            if slot == orig_slot and wan and not os.path.exists("/run/mu300-mobile-data-down"):
                break
        else:
            return slot, wan, result, "未确认原卡数据连接已恢复"
    return slot, wan, result, ""


def start_flash_switch(target_slot=2, duration_sec=120, return_on_sms=True, radio_only=True):
    """
    「⏱️ 闪切接码防失联模式」：
    临时切换至副卡驻网等待验证码短信（最长 duration_sec 秒，收到新短信可提前秒切回），
    在 finally 中尝试恢复原卡及数据连接意图，并分别报告监听和恢复结果。
    """
    t_slot = int(target_slot or 2)
    if t_slot not in (1, 2):
        return {"ok": 0, "error": "无效的目标卡槽"}
    orig_slot, _, initial_result = _read_sim_switch_state()
    if initial_result == "runtime_upgrade_required":
        return {"ok": 0, "error": "请先更新双卡运行时，当前版本不支持临时切卡"}
    if not orig_slot:
        return {"ok": 0, "error": "当前卡槽状态未知或正在切换，请确认射频状态后重试"}
    if orig_slot == t_slot:
        return {"ok": 0, "error": f"当前已经在 SIM {t_slot} 上，无需闪切"}
    dur = max(30, min(300, int(duration_sec or 120)))

    with SIM_SWITCH_LOCK:
        if SIM_SWITCH_STATE["running"] or FLASH_SWITCH_STATE["running"]:
            return {"ok": 0, "error": "已有切卡或闪切任务在运行"}
        FLASH_CANCEL_EVENT.clear()
        FLASH_SWITCH_STATE.update({
            "running": True,
            "phase": "switching_out",
            "orig_slot": orig_slot,
            "actual_slot": None, "wan_up": None, "result": None, "ok": None,
            "target_slot": t_slot,
            "duration_sec": dur,
            "started_at": time.time(),
            "deadline": time.time() + dur + 35,
            "finished_at": 0.0,
            "return_on_sms": bool(return_on_sms),
            "radio_only": bool(radio_only),
            "captured_sms": [],
            "msg": f"正在临时切往 SIM {t_slot} 驻网接码（期间远端网络短暂挂起，到时将自动切回 SIM {orig_slot}）...",
            "error": "",
        })

    def _flash_worker():
        had_wan_down = os.path.exists("/run/mu300/wan-user-down") or os.path.exists("/run/mu300-mobile-data-down")
        attempted = False
        captured = []
        try:
            ok_prep, prep_msg = ensure_dual_sim_brokers_ready(save_hot=True)
            if not ok_prep:
                raise RuntimeError(f"双卡通道未就绪: {prep_msg}")

            base_sms = list_slot_sms(t_slot).get("messages") or []
            seen_ids = {str(m.get("id")) + ":" + str(m.get("time")) for m in base_sms if isinstance(m, dict)}

            attempted = True
            proc = _switch_sim(t_slot, 25, radio_only=radio_only or had_wan_down)
            if proc.returncode != 0:
                err_s = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
                raise RuntimeError(err_s.splitlines()[-1] if err_s else f"切往 SIM {t_slot} 失败")

            wait_end = time.time() + dur
            with SIM_SWITCH_LOCK:
                FLASH_SWITCH_STATE["phase"] = "listening"
                FLASH_SWITCH_STATE["deadline"] = wait_end
                FLASH_SWITCH_STATE["msg"] = f"SIM {t_slot} 正在驻网监听短信验证码..."

            while time.time() < wait_end and not FLASH_CANCEL_EVENT.is_set():
                time.sleep(4.5)
                cur_msgs = list_slot_sms(t_slot).get("messages") or []
                for m in cur_msgs:
                    key = str(m.get("id")) + ":" + str(m.get("time"))
                    if key not in seen_ids:
                        seen_ids.add(key)
                        captured.append(m)
                if captured:
                    with SIM_SWITCH_LOCK:
                        FLASH_SWITCH_STATE["captured_sms"] = list(captured)
                        FLASH_SWITCH_STATE["msg"] = f"已捕获 {len(captured)} 条新短信，准备切回 SIM {orig_slot}..."
                    if return_on_sms:
                        break
        except Exception as e:
            with SIM_SWITCH_LOCK:
                FLASH_SWITCH_STATE["error"] = str(e)
        finally:
            with SIM_SWITCH_LOCK:
                FLASH_SWITCH_STATE["phase"] = "returning"
                FLASH_SWITCH_STATE["msg"] = f"正在自动切回主流量卡 SIM {orig_slot} 并恢复数据连接..."
            slot, wan, result, return_err = None, None, "unknown", ""
            try:
                if attempted:
                    slot, wan, result, return_err = _restore_flash_sim(orig_slot, had_wan_down)
                    if slot and not _reconcile_switched_sim(slot):
                        return_err += " 流量账本未确认"
            except Exception as exc:
                return_err += f" 恢复检查失败：{exc}"
            finally:
                with SIM_SWITCH_LOCK:
                    error = "；".join(filter(None, (FLASH_SWITCH_STATE.get("error"), return_err.strip())))
                    detail = f"当前 SIM {slot}" if slot else "当前卡槽未确认"
                    detail += "，数据已连接" if wan else ("，数据未连接" if wan is False else "，数据状态未知")
                    done_msg = f"闪切异常：{error}。{detail}" if error else f"闪切结束，收到 {len(captured)} 条新短信。{detail}"
                    FLASH_SWITCH_STATE.update({
                        "running": False, "phase": "failed" if error else "done", "ok": int(not error),
                        "actual_slot": slot, "wan_up": wan, "result": result, "error": error,
                        "finished_at": time.time(), "captured_sms": list(captured), "msg": done_msg,
                    })

            # 待主卡网络恢复后，立即将捕获到的副卡验证码短信推送出去
            if captured:
                time.sleep(3)
                for m in captured:
                    otp = m.get("otp_code") or extract_sms_otp(m.get("text", ""))
                    sender = m.get("sender") or "未知号码"
                    title = f"[SIM {t_slot} 闪切接码] {('验证码 ' + otp) if otp else ('来自 ' + sender)}"
                    body = f"发件人: {sender}\n时间: {m.get('time', '')}\n内容: {m.get('text', '')}"
                    dispatch_comm_push(title, body, category="flash_sms", otp_code=otp, meta={"slot": t_slot, "sender": sender})

    threading.Thread(target=_flash_worker, daemon=True).start()
    return {"ok": 1, "started": True, "orig_slot": orig_slot, "target_slot": t_slot, "duration_sec": dur}

# -------------------------------------------------------------------------
# Vonode 风格 5 步端到端蜂窝健康自检 & 秒级快速重拨换 IP & 信令语音保号
# -------------------------------------------------------------------------
def get_cellular_health():
    """5 步端到端蜂窝链路健康诊断：1.SIM 鉴权 -> 2.基站驻网 -> 3.数据双栈承载 -> 4.IMS 核心网 -> 5.5G 射频评级"""
    slot_idx = get_active_sim_slot_idx()
    slot_num = slot_idx + 1
    iface = "sipa_eth8" if slot_idx == 1 else "sipa_eth0"
    slot_cache = load_sim_slot_cache().get(str(slot_idx), {}) if isinstance(load_sim_slot_cache().get(str(slot_idx)), dict) else {}
    qos = get_cellular_qos()
    ip_info = get_cellular_ip_info()

    # Step 1: SIM Ready
    cpin = slot_cache.get("cpin") or "READY"
    if not slot_cache.get("iccid") and not os.path.exists("/run/mu300/sim-switching"):
        p_res = probe_sim_slot(slot_num, power_sim=False, check_euicc=False)
        cpin = p_res.get("cpin", cpin)
        slot_cache = load_sim_slot_cache().get(str(slot_idx), {})
    s1_ok = (cpin == "READY")
    step_sim = {
        "id": "sim",
        "title": "1. SIM 触点与鉴权",
        "status": "ok" if s1_ok else "error",
        "summary": f"SIM {slot_num} 就绪 ({mask_iccid(slot_cache.get('iccid', '')) or 'CPIN READY'})" if s1_ok else f"SIM {slot_num} 异常 ({cpin})",
    }

    # Step 2: Network Registration
    _, out_c5g = _slot_at(slot_idx, "AT+C5GREG?", timeout=3)
    _, out_c4g = _slot_at(slot_idx, "AT+CEREG?", timeout=3)
    m5 = re.search(r"\+C5GREG:\s*\d+,(\d+)", out_c5g)
    m4 = re.search(r"\+CEREG:\s*\d+,(\d+)", out_c4g)
    st5 = int(m5.group(1)) if m5 else 0
    st4 = int(m4.group(1)) if m4 else 0
    reg_ok = (st5 in (1, 5)) or (st4 in (1, 5))
    roam_tag = "漫游驻网" if (st5 == 5 or st4 == 5) else "本地驻网"
    step_reg = {
        "id": "reg",
        "title": "2. 运营商驻网",
        "status": "ok" if reg_ok else "error",
        "summary": f"{qos.get('operator_name', '未知')} · {qos.get('rat', '5G')} {qos.get('band', '')} ({roam_tag})" if reg_ok else f"未驻网 (5G={st5}, 4G={st4})",
    }

    # Step 3: Packet Bearer & Dual-Stack IP
    v4 = ip_info.get("ipv4", "")
    v6 = ip_info.get("ipv6", "")
    user_down = os.path.exists("/run/mu300/wan-user-down")
    s3_ok = bool(v4 or v6)
    step_data = {
        "id": "data",
        "title": "3. 数据承载与双栈",
        "status": "ok" if s3_ok else ("warn" if user_down else "error"),
        "summary": (
            f"{iface}: {v4 or v6}" + (" + IPv6 双栈" if v4 and v6 else (" (单栈 IPv4)" if v4 else " (单栈 IPv6)"))
            if s3_ok else ("已手动关闭移动数据" if user_down else f"{iface} 未获取到运营商 IP")
        ),
    }

    # Step 4: IMS (VoLTE / SMS over IP)
    _, out_ims = _slot_at(slot_idx, "AT+CAVIMS?", timeout=3)
    ims_on = "+CAVIMS: 1" in out_ims
    step_ims = {
        "id": "ims",
        "title": "4. IMS 短信/语音域",
        "status": "ok" if ims_on else "warn",
        "summary": "IMS 已激活 (5G 短信 / VoLTE 就绪)" if ims_on else "IMS 未激活 (回落传统信令)",
    }

    # Step 5: 5G RF Signal Grade
    rsrp = int(qos.get("rsrp", -110) or -110)
    sinr = float(qos.get("sinr", 0.0) or 0.0)
    if rsrp >= -85 and sinr >= 10:
        sig_st, sig_grade = "ok", "极佳"
    elif rsrp >= -98 and sinr >= 3:
        sig_st, sig_grade = "ok", "良好"
    elif rsrp >= -108:
        sig_st, sig_grade = "warn", "一般"
    else:
        sig_st, sig_grade = "error", "偏弱"
    step_sig = {
        "id": "signal",
        "title": "5. 射频信号质量",
        "status": sig_st,
        "summary": f"{sig_grade} · RSRP {rsrp} dBm / SINR {sinr} dB",
    }

    steps = [step_sim, step_reg, step_data, step_ims, step_sig]
    ok_cnt = sum(1 for s in steps if s["status"] == "ok")
    overall = "healthy" if (s1_ok and reg_ok and s3_ok) else ("degraded" if (s1_ok and reg_ok) else "offline")
    return {
        "ok": 1,
        "slot": slot_num,
        "iface": iface,
        "overall": overall,
        "score": ok_cnt,
        "steps": steps,
    }

def fast_cellular_redial():
    """秒级快速重拨刷新运营商公网 IPv4 / IPv6（配合 fast-redial.conf 跳过 15s 冷启动等待）"""
    global PUBLIC_IP_CACHE
    old_info = get_cellular_ip_info(refresh_public=False)
    if os.path.exists("/run/mu300/wan-user-down"):
        try:
            os.remove("/run/mu300/wan-user-down")
        except OSError:
            pass
    t0 = time.time()
    proc = subprocess.run(["systemctl", "restart", "mu300-mobile-data.service"], capture_output=True, text=True, timeout=45)
    _invalidate_cellular_caches()
    new_info = get_cellular_ip_info(refresh_public=False)
    # 用户主动换 IP 时愿意等待：同步探测一次新公网 IPv4，结果写回缓存，避免提示里只显示内网地址
    if proc.returncode == 0:
        with PUBLIC_IP_LOCK:
            probe_slot = get_active_sim_slot_idx()
            cache = PUBLIC_IP_CACHE
        try:
            fresh_pub = fetch_public_ipv4()
        except Exception:
            fresh_pub = ""
        if fresh_pub:
            with PUBLIC_IP_LOCK:
                if cache is PUBLIC_IP_CACHE and cache.get("slot") == probe_slot == get_active_sim_slot_idx():
                    PUBLIC_IP_CACHE = {"slot": probe_slot, "ip": fresh_pub, "time": time.time()}
                    new_info["public_ipv4"] = fresh_pub
    elapsed = round(time.time() - t0, 1)
    if proc.returncode != 0:
        return {"ok": 0, "error": (proc.stderr or proc.stdout or "重拨失败").strip(), "elapsed_s": elapsed}
    return {
        "ok": 1,
        "elapsed_s": elapsed,
        "old_ipv4": old_info.get("public_ipv4") or old_info.get("ipv4", ""),
        "new_ipv4": new_info.get("public_ipv4") or new_info.get("ipv4", ""),
        "new_ipv6": new_info.get("ipv6", ""),
        "iface": new_info.get("iface", ""),
        "msg": f"快速重拨完成（耗时 {elapsed}s），已刷新数据承载 IP",
    }


QUOTA_FAILOVER_COOLDOWN_SEC = 300


def _check_and_trigger_quota_failover(slot_idx, failover_ctx, now=None):
    """
    独立流量超额自动切卡巡检：
    - 按 (cur_iccid, cycle_key) 记录本账期已成功切卡标记，跨月/跨日新周期自动恢复可用
    - 仅在切卡真正成功时写入 auto_switched；失败或回滚写入 5 分钟冷却重试时间戳
    - 切卡前先探测备用卡槽物理在位 (CPIN=READY + 有效 ICCID) 且备用卡自身未超配额
    """
    cur_now = float(time.time() if now is None else now)
    auto_switched = failover_ctx.setdefault("auto_switched", set())
    cooldown_map = failover_ctx.setdefault("cooldown", {})
    pending = failover_ctx.get("pending")

    if pending is not None:
        if SIM_SWITCH_STATE.get("running"):
            return False
        p_key = pending["key"]
        if SIM_SWITCH_STATE.get("ok") == 1 and (get_active_sim_slot_idx() + 1) == pending["target_slot"]:
            auto_switched.add(p_key)
            cooldown_map.pop(p_key, None)
        else:
            cooldown_map[p_key] = cur_now + QUOTA_FAILOVER_COOLDOWN_SEC
        failover_ctx["pending"] = None

    slot_cache = load_sim_slot_cache()
    cur_iccid = re.sub(r"[^0-9A-Fa-f]", "", str((slot_cache.get(str(slot_idx)) or {}).get("iccid") or "")).upper()
    if not cur_iccid:
        return False

    if sync_iccid_traffic_ledger(cur_iccid, slot_idx) is False:
        failover_ctx["blocked"] = "活动卡账本同步失败"
        return False
    cards_map = load_sim_cards_db().get("cards") or {}
    prof = cards_map.get(cur_iccid) or {}
    if prof.get("over_limit_action") != "switch_sim":
        return False

    tr = read_iccid_traffic_summary(cur_iccid, is_active=True, force=True)
    if not tr.get("trusted", True):
        failover_ctx["blocked"] = "活动卡账本或时钟不可用"
        return False
    over_month = tr.get("cap_bytes", 0) > 0 and tr.get("cycle_bytes", 0) >= tr.get("cap_bytes", 0)
    over_day = tr.get("daily_cap_bytes", 0) > 0 and tr.get("today_bytes", 0) >= tr.get("daily_cap_bytes", 0)
    over_year = tr.get("yearly_cap_bytes", 0) > 0 and tr.get("yearly_bytes", 0) >= tr["yearly_cap_bytes"]
    if not (over_month or over_day or over_year):
        return False

    reset_day = max(1, min(31, _safe_int_val(prof.get("reset_day", tr.get("reset_day", 1)), 1) or 1))
    cycle_key = f"month:{_cycle_start_ymd(reset_day)}" if over_month else f"day:{time.strftime('%Y-%m-%d', time.localtime(cur_now))}"
    if over_year:
        cycle_key = "year:" + str(tr.get("yearly_start"))
    sw_key = (cur_iccid, cycle_key)
    if sw_key in auto_switched:
        return False
    if cur_now < float(cooldown_map.get(sw_key, 0)):
        return False

    backup_slot = 2 if int(slot_idx) == 0 else 1
    probe_res = probe_sim_slot(backup_slot, power_sim=True, check_euicc=False) or {}
    standby_iccid = re.sub(r"[^0-9A-Fa-f]", "", str(probe_res.get("iccid") or "")).upper()
    standby_cpin = str(probe_res.get("cpin") or "").upper()
    if not probe_res.get("ok") or standby_cpin != "READY" or len(standby_iccid) < 15:
        cooldown_map[sw_key] = cur_now + QUOTA_FAILOVER_COOLDOWN_SEC
        return False

    standby_tr = read_iccid_traffic_summary(standby_iccid, is_active=False)
    if standby_iccid == cur_iccid or not standby_tr.get("trusted", True):
        failover_ctx["blocked"] = standby_tr.get("warning") or "备用卡身份或流量未确认"
        cooldown_map[sw_key] = cur_now + QUOTA_FAILOVER_COOLDOWN_SEC
        return False
    failover_ctx.pop("blocked", None)
    standby_prof = cards_map.get(standby_iccid) or {}
    st_cap_b = int(standby_tr.get("cap_bytes", 0) or 0) or int(round(float(standby_prof.get("cap_gb", 0) or 0) * 1073741824))
    st_daily_b = int(standby_tr.get("daily_cap_bytes", 0) or 0) or int(round(float(standby_prof.get("daily_gb", 0) or 0) * 1073741824))
    yearly_cap = standby_tr.get("yearly_cap_bytes") or 0
    if yearly_cap and (standby_tr.get("yearly_bytes") is None or standby_tr["yearly_bytes"] >= yearly_cap):
        failover_ctx["blocked"] = "备用卡年度额度已用完或无法确认"
        cooldown_map[sw_key] = cur_now + QUOTA_FAILOVER_COOLDOWN_SEC
        return False
    if (st_cap_b > 0 and standby_tr.get("cycle_bytes", 0) >= st_cap_b) or (
        st_daily_b > 0 and standby_tr.get("today_bytes", 0) >= st_daily_b
    ):
        cooldown_map[sw_key] = cur_now + QUOTA_FAILOVER_COOLDOWN_SEC
        return False

    sw_r = start_live_sim_switch(backup_slot, wan_wait=45, make_default=False, reason="quota_failover") or {}
    if not sw_r.get("ok"):
        cooldown_map[sw_key] = cur_now + QUOTA_FAILOVER_COOLDOWN_SEC
        return False

    if SIM_SWITCH_STATE.get("running") or sw_r.get("started"):
        failover_ctx["pending"] = {"key": sw_key, "target_slot": backup_slot}
    else:
        auto_switched.add(sw_key)
        cooldown_map.pop(sw_key, None)

    dispatch_comm_push(
        f"[流量超限自动切卡] SIM {slot_idx + 1} -> SIM {backup_slot}",
        f"SIM {slot_idx + 1} ({prof.get('nickname') or mask_iccid(cur_iccid)}) 已达设定流量上限，正在自动热切换至备用卡 SIM {backup_slot}。",
        category="quota_switch",
    )
    return True


NFC_BIN = "/opt/mu300/bin/mu300-nfc"
HOTSPOT_CONF_PATH = "/etc/mu300/hotspot.conf"
I2C_MODULES_LOAD_CONF = "/etc/modules-load.d/mu300-i2c.conf"
NFC_LOCK = threading.Lock()
NFC_STATUS_CACHE = {"time": 0, "data": None}
_NFC_SUPPORTED_CACHE = None

def _ensure_i2c_dev_ready():
    """确保 Linux i2c-dev 模块已加载且开机自动加载，避免 5.4 内核缺失 /dev/i2c-2"""
    if not sys.platform.startswith("linux"):
        return
    try:
        if os.path.isdir("/etc/modules-load.d") and not os.path.exists(I2C_MODULES_LOAD_CONF):
            _atomic_write_text(I2C_MODULES_LOAD_CONF, "i2c-dev\n", mode=0o644)
    except Exception:
        pass
    if not os.path.exists("/dev/i2c-2"):
        for modprobe_bin in ("/sbin/modprobe", "/usr/sbin/modprobe", "modprobe"):
            try:
                subprocess.run([modprobe_bin, "i2c-dev"], capture_output=True, timeout=5)
                if os.path.exists("/dev/i2c-2"):
                    break
            except Exception:
                continue

_NFC_SYNC_GENERATION = None


def _hotspot_snapshot():
    # 不保存密码或其摘要。原子替换与原地写入都会改变该配置的文件代次。
    try:
        with open(HOTSPOT_CONF_PATH, encoding="utf-8") as f:
            stat = os.fstat(f.fileno())
            ssid, encrypted = "", False
            for line in f:
                if line.startswith("SSID="):
                    ssid = line[5:].rstrip("\r\n")
                elif line.startswith("PSK="):
                    encrypted = bool(line[4:].rstrip("\r\n"))
            return ssid, encrypted, (stat.st_ino, stat.st_mtime_ns, stat.st_size)
    except (OSError, UnicodeError):
        return "", None, None


def _read_current_hotspot_ssid():
    return _hotspot_snapshot()[0]


def _nfc_sync_status(status):
    ssid, encrypted, generation = _hotspot_snapshot()
    same = bool(status.get("mode") == "wifi" and ssid and status.get("wifi_ssid") == ssid)
    status.update(hotspot_ssid=ssid, ssid_matches=same,
                  in_sync=bool(same and status.get("wifi_encrypted") == encrypted and generation
                               and generation == _NFC_SYNC_GENERATION))
    return status


def _parse_nfc_status_output(stdout_text, hotspot_ssid=""):
    lines = [ln.strip() for ln in (stdout_text or "").splitlines() if ln.strip()]
    first = lines[0] if lines else "empty"
    rf_on = not any("NFC is off" in ln for ln in lines)
    mode = "other"
    wifi_ssid = ""
    wifi_encrypted = False
    value = ""
    summary = first

    if first.startswith("wifi: "):
        mode = "wifi"
        rest = first[6:]
        if rest.endswith(" (with its password)"):
            wifi_ssid = rest[:-20]
            wifi_encrypted = True
            summary = f"Wi-Fi 一碰连：{wifi_ssid}（含密码）"
        elif rest.endswith(" (open)"):
            wifi_ssid = rest[:-7]
            wifi_encrypted = False
            summary = f"Wi-Fi 一碰连：{wifi_ssid}（开放免密）"
        else:
            wifi_ssid = rest
            summary = f"Wi-Fi 一碰连：{wifi_ssid}"
    elif first.startswith("url: "):
        mode = "url"
        value = first[5:]
        summary = f"网址链接：{value}"
    elif first.startswith("text: "):
        mode = "text"
        value = first[6:]
        summary = f"纯文本：{value}"
    elif first in ("empty", "no NDEF message"):
        mode = "empty"
        summary = "空白标签（尚未写入数据）"
    elif first.startswith("other: "):
        mode = "other"
        value = first[7:]
        summary = f"自定义记录（{value}）"

    in_sync = bool(mode == "wifi" and hotspot_ssid and wifi_ssid == hotspot_ssid)
    return {
        "ok": 1,
        "supported": True,
        "enabled": rf_on,
        "mode": mode,
        "raw": first,
        "summary": summary,
        "wifi_ssid": wifi_ssid,
        "wifi_encrypted": wifi_encrypted,
        "hotspot_ssid": hotspot_ssid,
        "ssid_matches": in_sync,
        "in_sync": False,
        "value": value,
    }

def _is_nfc_supported():
    global _NFC_SUPPORTED_CACHE
    if _NFC_SUPPORTED_CACHE is not None:
        return _NFC_SUPPORTED_CACHE
    if not os.path.exists(NFC_BIN):
        _NFC_SUPPORTED_CACHE = False
        return False
    try:
        proc = subprocess.run([NFC_BIN, "supported"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=5)
        _NFC_SUPPORTED_CACHE = (proc.returncode == 0)
    except Exception:
        _NFC_SUPPORTED_CACHE = False
    return _NFC_SUPPORTED_CACHE

def get_nfc_status(force=False):
    now = time.time()
    if not force and NFC_STATUS_CACHE["data"] and (now - NFC_STATUS_CACHE["time"] < 120):
        return _nfc_sync_status(dict(NFC_STATUS_CACHE["data"]))

    if not _is_nfc_supported():
        return {
            "ok": 1,
            "supported": False,
            "enabled": False,
            "mode": "unsupported",
            "summary": "当前设备未检测到可编程 NFC 标签芯片",
            "hotspot_ssid": _read_current_hotspot_ssid(),
            "in_sync": False,
            "value": "",
        }

    if not NFC_LOCK.acquire(timeout=6.0):
        if NFC_STATUS_CACHE["data"]:
            return _nfc_sync_status(dict(NFC_STATUS_CACHE["data"]))
        return {"ok": 0, "error": "NFC 芯片正在读写中，请稍后重试"}

    try:
        _ensure_i2c_dev_ready()
        proc = subprocess.run([NFC_BIN, "status"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=8)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            return {"ok": 0, "supported": True, "error": f"读取 NFC 芯片失败: {err or f'exit {proc.returncode}'}"}
        parsed = _parse_nfc_status_output(proc.stdout, _read_current_hotspot_ssid())
        NFC_STATUS_CACHE["data"] = dict(parsed)
        NFC_STATUS_CACHE["time"] = time.time()
        return _nfc_sync_status(parsed)
    except Exception as e:
        return {"ok": 0, "supported": True, "error": f"读取 NFC 异常: {e}"}
    finally:
        NFC_LOCK.release()

def set_nfc_rf_power(enable):
    if not _is_nfc_supported():
        return {"ok": 0, "error": "当前设备不支持可编程 NFC"}
    target = "on" if bool(enable) else "off"
    if not NFC_LOCK.acquire(timeout=6.0):
        return {"ok": 0, "error": "NFC 芯片忙，请稍后重试"}
    parsed = None
    try:
        _ensure_i2c_dev_ready()
        proc = subprocess.run([NFC_BIN, target], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=8)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            return {"ok": 0, "error": f"切换 NFC 射频失败: {err or f'exit {proc.returncode}'}"}
        proc_st = subprocess.run([NFC_BIN, "status"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=8)
        if proc_st.returncode == 0:
            parsed = _parse_nfc_status_output(proc_st.stdout, _read_current_hotspot_ssid())
            NFC_STATUS_CACHE["data"] = dict(parsed)
            NFC_STATUS_CACHE["time"] = time.time()
        else:
            NFC_STATUS_CACHE["time"] = 0
    except Exception as e:
        return {"ok": 0, "error": f"切换 NFC 异常: {e}"}
    finally:
        NFC_LOCK.release()

    msg = "NFC 射频已开启（手机贴近机身即可感应）" if target == "on" else "NFC 射频已关闭（防他人贴近蹭网）"
    return {"ok": 1, "msg": msg, "status": _nfc_sync_status(parsed) if parsed else get_nfc_status(force=True)}

def write_nfc_payload(mode, value=""):
    global _NFC_SYNC_GENERATION
    if not _is_nfc_supported():
        return {"ok": 0, "error": "当前设备不支持可编程 NFC"}
    mode = str(mode or "").strip().lower()
    val = str(value or "").strip()

    if mode in ("wifi", "sync"):
        cmd = [NFC_BIN, mode]
        ok_msg = "已将当前 Wi-Fi 名称与密码同步写入 NFC 芯片"
    elif mode == "clear":
        cmd = [NFC_BIN, "clear"]
        ok_msg = "NFC 标签内容已清空"
    elif mode == "url":
        if not val or not re.match(r"^(https?://|tel:|mailto:)", val, re.I):
            return {"ok": 0, "error": "请输入以 https://、http://、tel: 或 mailto: 开头的有效链接"}
        if len(val) > 512 or any(c in val for c in ("\r", "\n", "\x00")):
            return {"ok": 0, "error": "链接长度超限或包含非法控制字符"}
        cmd = [NFC_BIN, "url", val]
        ok_msg = "已将自定义网址写入 NFC 芯片（安卓与 iPhone 均可一碰打开）"
    elif mode == "text":
        if not val:
            return {"ok": 0, "error": "请输入要写入标签的文本内容"}
        if len(val.encode("utf-8")) > 512 or "\x00" in val:
            return {"ok": 0, "error": "文本长度超过 NFC 标签容量上限"}
        cmd = [NFC_BIN, "text", val]
        ok_msg = "已将纯文本内容写入 NFC 芯片"
    else:
        return {"ok": 0, "error": f"不支持的 NFC 写入模式: {mode}"}

    if not NFC_LOCK.acquire(timeout=8.0):
        return {"ok": 0, "error": "NFC 芯片忙，请稍后重试"}
    parsed = None
    try:
        _NFC_SYNC_GENERATION = None
        NFC_STATUS_CACHE["time"] = 0
        before = _hotspot_snapshot()[2]
        _ensure_i2c_dev_ready()
        proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=12)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            return {"ok": 0, "error": f"NFC 写入失败: {err or f'exit {proc.returncode}'}"}
        proc_st = subprocess.run([NFC_BIN, "status"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=8)
        if proc_st.returncode == 0:
            parsed = _parse_nfc_status_output(proc_st.stdout, _read_current_hotspot_ssid())
            NFC_STATUS_CACHE["data"] = dict(parsed)
            NFC_STATUS_CACHE["time"] = time.time()
        else:
            NFC_STATUS_CACHE["time"] = 0
        if mode in ("wifi", "sync"):
            if parsed and mode == "sync" and parsed["mode"] != "wifi" and "left as it is" in (proc.stdout or ""):
                return {"ok": 1, "msg": "已保留原有自定义标签", "status": parsed}
            if parsed and parsed.get("ssid_matches") and before == _hotspot_snapshot()[2]:
                _NFC_SYNC_GENERATION = before
                _nfc_sync_status(parsed)
            if not parsed or not parsed.get("in_sync"):
                _NFC_SYNC_GENERATION = None
                return {"ok": 0, "error": "写入后未确认当前热点配置，请重新同步", "status": parsed}
    except Exception as e:
        return {"ok": 0, "error": f"NFC 写入异常: {e}"}
    finally:
        NFC_LOCK.release()

    return {"ok": 1, "msg": ok_msg, "status": parsed or get_nfc_status(force=True)}

def trigger_nfc_wifi_sync_async(delay_sec=3.0):
    """热点配置更新后延迟兜底同步 NFC 标签，与 hotspot-start 形成双保险且用 NFC_LOCK 防并发竞争"""
    global _NFC_SYNC_GENERATION
    _NFC_SYNC_GENERATION = None
    NFC_STATUS_CACHE["time"] = 0
    def _worker():
        time.sleep(max(0.5, float(delay_sec)))
        if _is_nfc_supported() and not write_nfc_payload("sync").get("ok"):
            print("[NFC Sync] 未确认热点同步")
    threading.Thread(target=_worker, daemon=True).start()

def handle_nfc_api(method, req_data):
    req_data = req_data if isinstance(req_data, dict) else {}
    if method == "nfc.status":
        return get_nfc_status(force=bool(req_data.get("force", False)))
    if method == "nfc.toggle":
        if "enable" in req_data:
            desired = bool(req_data["enable"])
        else:
            cur = get_nfc_status(force=False)
            desired = not bool(cur.get("enabled", True))
        return set_nfc_rf_power(desired)
    if method == "nfc.write":
        return write_nfc_payload(req_data.get("mode", "wifi"), req_data.get("value", ""))
    return None
