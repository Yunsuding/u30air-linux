# -*- coding: utf-8 -*-
"""Battery/SQC telemetry, thermal zones, CPU/RPS performance tuning, memory drop & journald/log guardian."""

BATTERY_INFO_CACHE = {"time": 0, "data": None}

def get_battery_info(force=False):
    """Read policy and hardware independently; an attached cable is not charging."""
    try:
        import time as _time
        now = _time.time()
        cache = globals().get("BATTERY_INFO_CACHE")
        if not force and cache and cache.get("data") is not None and (now - cache.get("time", 0) < 8.0):
            return cache["data"]
    except Exception:
        now = 0
        cache = None

    def read(path):
        try:
            with open(path, encoding="utf-8") as f:
                return f.read().strip()
        except OSError:
            return None

    def number(value, scale=1):
        try:
            return int(value) if scale == 1 else round(int(value) / scale, 2)
        except (TypeError, ValueError):
            return None

    def int_div(value, div=1000):
        try:
            return int(int(value) / div)
        except (TypeError, ValueError):
            return None

    supply = "/sys/class/power_supply/"
    inputs = [read(supply + p + "/online") for p in ("ac", "usb", "bq2560x_charger")]
    plugged = True if "1" in inputs else (False if "0" in inputs else None)
    cap = number(read(supply + "battery/capacity"))
    volts = number(read(supply + "battery/voltage_now"), 1000000)
    raw = read(supply + "bq2560x_charger/status") or "Unknown"
    sysfs_ma = int_div(read(supply + "battery/current_now"), 1000)
    sysfs_temp = number(read(supply + "battery/temp"))
    full_mah = int_div(read(supply + "battery/charge_full"), 1000)
    design_mah = int_div(read(supply + "battery/charge_full_design"), 1000)
    soh_pct = round(min(105.0, (full_mah / design_mah) * 100.0), 1) if (full_mah and design_mah and design_mah > 0) else None

    policy = {}
    raw_pconf = read("/etc/mu300/power.conf")
    if raw_pconf is not None:
        # 零子进程高速读取路径 (实机 <0.4ms，避免频繁 fork mu300-api / sh)
        parsed_conf = _parse_power_conf(raw_pconf)
        policy = {
            "ok": 1,
            "supply": "plugged" if plugged else ("battery" if plugged is False else None),
            "charge_off": read("/run/mu300/power/charge-off") or None,
            "conf": parsed_conf,
            "battery": {"capacity": cap, "ma": sysfs_ma, "temp": sysfs_temp}
        }
    else:
        try:
            result = subprocess.run([API_BIN, "power.get"], input="{}", text=True,
                                    capture_output=True, timeout=3)
            if result.returncode == 0:
                candidate = json.loads(result.stdout)
                if isinstance(candidate, dict) and candidate.get("ok"):
                    policy = candidate
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass

    conf = policy.get("conf") if isinstance(policy.get("conf"), dict) else {}
    battery = policy.get("battery") if isinstance(policy.get("battery"), dict) else {}
    if plugged is None and policy.get("supply") in ("plugged", "battery"):
        plugged = policy["supply"] == "plugged"
    if cap is None:
        cap = number(battery.get("capacity"))
    if volts is None:
        volts = number(battery.get("mv"), 1000)

    # Compare SQC HAL read with the actual BQ CHG_CONFIG bit, rather than trusting policy markers.
    enabled = None
    verified = False
    input_limit_ma = None
    charge_current_limit_ma = None
    regs = read(supply + "bq2560x_charger/device/registers") or ""
    primary = regs.split("SLAVE Reg:")[0]
    match = re.search(r"^Reg\[01\] = 0x([0-9a-fA-F]{2})$", primary, re.M)
    m_r00 = re.search(r"^Reg\[00\] = 0x([0-9a-fA-F]{2})$", primary, re.M)
    m_r02 = re.search(r"^Reg\[02\] = 0x([0-9a-fA-F]{2})$", primary, re.M)
    hiz_active = None
    if m_r00:
        r00_val = int(m_r00[1], 16)
        hiz_active = bool(r00_val & 0x80)
        input_limit_ma = 0 if hiz_active else (100 + (r00_val & 0x1f) * 100)
    if m_r02:
        charge_current_limit_ma = (int(m_r02[1], 16) & 0x3f) * 60

    hal_val = None
    if raw_pconf is not None:
        try:
            import os as _os, struct as _struct
            if _os.uname().release == "5.4.254-gb50db5b6224c":
                fd = _os.open("/dev/sqc_chg_node", _os.O_RDONLY | _os.O_CLOEXEC)
                try:
                    _os.lseek(fd, 273, _os.SEEK_SET)
                    buf = _os.read(fd, 4)
                    if len(buf) == 4:
                        v = _struct.unpack("<I", buf)[0]
                        if v in (0, 1):
                            hal_val = (v == 1)
                finally:
                    _os.close(fd)
        except Exception:
            hal_val = None

    if hal_val is not None and match:
        if hal_val == bool(int(match[1], 16) & 0x10):
            enabled, verified = hal_val, True
    else:
        try:
            result = subprocess.run(["/opt/mu300/bin/mu300-sqc-charge", "get"],
                                    text=True, capture_output=True, timeout=2)
            if result.returncode == 0 and result.stdout.strip() in ("0", "1") and match:
                hal = result.stdout.strip() == "1"
                if hal == bool(int(match[1], 16) & 0x10):
                    enabled, verified = hal, True
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass

    reason = policy.get("charge_off")
    full_once = str(conf.get("FULL_ONCE", 0)) == "1"
    manual_pause = str(conf.get("CHARGE_PAUSE", 0)) == "1"
    cur_ma = sysfs_ma if sysfs_ma is not None else number(battery.get("ma"))
    bat_temp_c = number(sysfs_temp if sysfs_temp is not None else battery.get("temp"), 10)
    power_mw = round(volts * cur_ma) if (volts is not None and cur_ma is not None) else None

    charging = False
    state, text = "unknown", "充电状态未知"
    if plugged is False:
        state, text = "discharging", "电池供电（未充电）"
    elif plugged is True and verified and not enabled:
        if hiz_active:
            state = "draining"
            lim_hint = number(conf.get("CHARGE_TO"))
            text = ("免拔线放电 →%g%%" % lim_hint) if lim_hint else "免拔线放电回落"
        else:
            state = "paused"
            text = {"limit": "限充暂停", "manual": "手动暂停", "temp": "温度保护暂停"}.get(reason, "充电已关闭")
    elif plugged is True and verified and enabled:
        if raw.lower() == "full":
            state, text = "full", "已充满（充电开关开启）"
        elif raw.lower() == "charging" or (cur_ma or 0) > 20:
            charging = True
            state, text = "charging", "充电中（充满一次）" if full_once else "充电中"
        else:
            state, text = "enabled", "充电已允许（待充电）"
    elif plugged is True:
        text = "电源已连接，充电开关未核实"
    limit = number(conf.get("CHARGE_TO"))
    resume = number(conf.get("RESUME_AT"))
    saver_below = number(conf.get("SAVER_BELOW"))
    if limit is not None and (resume is None or resume <= 0 or resume >= limit):
        resume = max(0, limit - 5)
    detail = "硬件开关已核实" if verified else "硬件读取失败或当前驱动未适配"
    if verified and enabled and reason:
        detail += "；策略与硬件状态不一致，等待下一轮检查"
    if limit == 0:
        detail += "；禁止充电（低于 5% 的恢复保护除外）"
    elif limit == 100 and not conf.get("RESUME_AT"):
        detail += "；允许充至满电"
    elif limit is not None:
        detail += "；上限 %g%%，低于 %g%% 恢复" % (limit, resume if resume is not None else max(0, limit - 5))
    if state == "draining":
        detail += "；BQ2560x HIZ 免拔线内部放电中 (%smA)，降至上限后自动切回 0mA 直供" % (cur_ma if cur_ma is not None else "--")
    elif state == "paused" and input_limit_ma and input_limit_ma >= 1500 and cur_ma is not None and abs(cur_ma) <= 5:
        detail += "；零循环旁路供电生效 (0mA)"
    elif charging and charge_current_limit_ma and charge_current_limit_ma <= 1020 and not full_once:
        detail += "；%dmA 低温柔充保护中" % charge_current_limit_ma
    if full_once:
        detail += "；充满一次已开启（仍受温度保护）"
    res = {"capacity": cap, "plugged": plugged, "charging": charging,
            "state": state, "status_text": text, "voltage_v": volts,
            "raw_charger": raw, "switch_enabled": enabled, "control_verified": verified,
            "pause_reason": reason, "charge_limit": limit, "resume_below": resume,
            "saver_below": saver_below, "manual_pause": manual_pause,
            "full_once": full_once, "current_ma": cur_ma, "power_mw": power_mw,
            "soh_pct": soh_pct, "charge_full_mah": full_mah, "charge_design_mah": design_mah,
            "input_limit_ma": input_limit_ma, "charge_current_limit_ma": charge_current_limit_ma,
            "hiz_active": hiz_active, "auto_drain_enabled": read("/etc/mu300/hiz-drain-disabled") is None,
            "temperature_c": bat_temp_c, "detail_text": detail}
    if "get_thermal_details" in globals():
        thm = get_thermal_details(bat_temp_override=res["temperature_c"])
        res["thermal"] = thm
        res["temp_c"] = res["temperature_c"] if res["temperature_c"] is not None else thm.get("battery")
    if cache is not None:
        cache["time"] = now
        cache["data"] = res
    return res

_THERMAL_LAST_VALID = {}


def get_thermal_details(bat_temp_override=None):
    """读取 U30 Air (Unisoc T760) 全机多路硬件温度传感器 (纯 sysfs 内存读取，<1ms)"""
    raw_zones = {}
    thermal_base = "/sys/class/thermal"
    if os.path.exists(thermal_base):
        try:
            for entry in os.listdir(thermal_base):
                if not entry.startswith("thermal_zone"):
                    continue
                zdir = os.path.join(thermal_base, entry)
                t_file = os.path.join(zdir, "type")
                v_file = os.path.join(zdir, "temp")
                if os.path.exists(t_file) and os.path.exists(v_file):
                    try:
                        with open(t_file, "r") as f:
                            ztype = f.read().strip()
                        with open(v_file, "r") as f:
                            val_str = f.read().strip()
                        if val_str:
                            val = int(val_str)
                            if val > 1000:
                                deg = round(val / 1000.0, 1)
                                if 5.0 <= deg <= 125.0:
                                    raw_zones[ztype] = deg
                    except Exception:
                        pass
        except Exception:
            pass

    if bat_temp_override is not None:
        bat_c = bat_temp_override
    else:
        bat_c = None
        for bp in ["/sys/class/power_supply/battery/temp", "/sys/class/power_supply/sc27xx-fgu/temp"]:
            if os.path.exists(bp):
                try:
                    with open(bp, "r") as f:
                        rv = int(f.read().strip())
                        if -400 <= rv <= 1000:
                            bat_c = round(rv / 10.0, 1)
                            break
                except Exception:
                    pass

    sources = {"battery": "power_supply" if bat_c is not None else None}

    def _pick_max(name, keys):
        key = max((k for k in keys if k in raw_zones), key=raw_zones.get, default=None)
        sources[name] = key
        return raw_zones.get(key)

    soc_c = _pick_max("soc", ["soc-thmzone", "big7mid4-thmzone"])
    cpu_big_c = _pick_max("cpu_big", ["big7-thmzone", "mid6-thmzone", "mid5-thmzone", "mid4-thmzone", "apcpu1-thmzone"])
    cpu_lit_c = _pick_max("cpu_lit", ["lit0-thmzone", "lit1-thmzone", "lit2-thmzone", "lit3-thmzone", "apcpu0-thmzone"])
    modem_c = _pick_max("modem", ["nr-thmzone", "nr0-thmzone", "nr1-thmzone", "lte-thmzone"])
    pa_c = _pick_max("pa", ["pa-thmzone"])
    chg_c = _pick_max("charger", ["chg-thmzone"])
    board_c = _pick_max("board", ["board-thmzone"])
    gpu_c = _pick_max("gpu", ["gpu-thmzone", "mm-thmzone"])

    all_main = [x for x in [soc_c, cpu_big_c, cpu_lit_c, modem_c, pa_c, chg_c, board_c] if x is not None]
    max_c = round(max(all_main), 1) if all_main else None

    if max_c is None:
        level, level_text = "unknown", "未知"
    elif max_c < 43.0:
        level, level_text = "cool", "清凉"
    elif max_c < 55.0:
        level, level_text = "normal", "良好"
    elif max_c < 68.0:
        level, level_text = "warm", "偏热"
    else:
        level, level_text = "hot", "高温预警"

    sensors = [
        {"id": "soc", "name": "SoC 核心总温", "sub": "Unisoc T760 Die", "temp": soc_c},
        {"id": "cpu_big", "name": "CPU 大核集群", "sub": "4×Cortex-A76 (代理引擎)", "temp": cpu_big_c},
        {"id": "cpu_lit", "name": "CPU 小核集群", "sub": "4×Cortex-A55 (基带中断)", "temp": cpu_lit_c},
        {"id": "modem", "name": "5G NR 基带", "sub": "NR / LTE 调制解调器", "temp": modem_c},
        {"id": "pa", "name": "5G 射频功放", "sub": "RF Power Amplifier", "temp": pa_c},
        {"id": "battery", "name": "内置锂电池", "sub": "4500mAh 聚合物电芯", "temp": bat_c},
        {"id": "charger", "name": "充电管理芯片", "sub": "TI BQ2560X / SC2730", "temp": chg_c},
        {"id": "board", "name": "主板环境温度", "sub": "PCB Board Sensor", "temp": board_c},
    ]

    sampled_at = time.time()
    for sensor in sensors:
        name = sensor["id"]
        sensor["source"] = sources[name]
        if sensor["temp"] is not None:
            _THERMAL_LAST_VALID[name] = sampled_at
        sensor["last_valid_at"] = _THERMAL_LAST_VALID.get(name)
    return {
        "sampled_at": sampled_at,
        "soc": soc_c,
        "cpu_big": cpu_big_c,
        "cpu_lit": cpu_lit_c,
        "modem": modem_c,
        "pa": pa_c,
        "battery": bat_c,
        "charger": chg_c,
        "board": board_c,
        "gpu": gpu_c,
        "max_temp": max_c,
        "level": level,
        "level_text": level_text,
        "sensors": sensors
    }


def get_mem_available_mb():
    """从 /proc/meminfo 读取当前可用内存 MB (零子进程开销)"""
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    kb = int(line.split()[1])
                    return round(kb / 1024.0, 1)
    except Exception:
        pass
    return None

def drop_memory_caches():
    """安全释放 Linux 内核 PageCache / dentries / inodes 缓存，不影响任何运行中进程"""
    before_mb = get_mem_available_mb()
    try:
        if hasattr(os, "sync"):
            os.sync()
        with open("/proc/sys/vm/drop_caches", "w", encoding="utf-8") as f:
            f.write("3\n")
    except Exception as e:
        return {"ok": 0, "error": f"释放缓存失败: {e}"}
    time.sleep(0.08)
    after_mb = get_mem_available_mb()
    freed_mb = round(max(0.0, (after_mb or 0.0) - (before_mb or 0.0)), 1)
    OVERVIEW_API_CACHE["time"] = 0
    return {
        "ok": 1,
        "before_avail_mb": before_mb,
        "after_avail_mb": after_mb,
        "freed_mb": freed_mb,
        "msg": f"已释放 {freed_mb} MB 内核缓存，当前可用内存 {after_mb} MB"
    }


LOG_POLICY_FILE = os.path.join(BASE_DIR, "log_policy.json")
DEFAULT_LOG_POLICY = {
    "auto_clean": True,
    "max_journal_mb": 8,
    "retention_days": 3,
    "max_logcat_kb": 512,
    "min_free_disk_mb": 500,
    "mihomo_log_level": "warning"
}
DEFAULT_LOG_CLEAN_STATS = {
    "last_clean_time": "--",
    "last_freed_kb": 0
}
LOG_CLEAN_STATS = {}

def load_log_policy():
    policy = {**DEFAULT_LOG_POLICY, **DEFAULT_LOG_CLEAN_STATS}
    if os.path.exists(LOG_POLICY_FILE):
        try:
            with open(LOG_POLICY_FILE, "r", encoding="utf-8") as f:
                saved = json.load(f)
                if isinstance(saved, dict):
                    policy.update(saved)
        except Exception:
            pass
    # 兼容旧策略文件中的统计，新巡检结果只保存在进程内存中。
    policy.update(LOG_CLEAN_STATS)
    return policy

def save_log_policy(policy):
    current = load_log_policy()
    settings = {key: value for key, value in policy.items() if key not in DEFAULT_LOG_CLEAN_STATS}
    for key in DEFAULT_LOG_CLEAN_STATS:
        current.pop(key, None)
    if settings != current:
        _atomic_write_text(LOG_POLICY_FILE, json.dumps(settings, ensure_ascii=False, indent=2), mode=0o644)
    return True


def _dir_or_file_size_bytes(path):
    """快速统计文件或目录真实磁盘占用字节数 (优先 st_blocks*512 识别 journal 稀疏文件，零子进程开销)"""
    if not os.path.exists(path):
        return 0
    if os.path.isfile(path):
        try:
            st = os.stat(path)
            return (st.st_blocks * 512) if hasattr(st, "st_blocks") and st.st_blocks > 0 else st.st_size
        except Exception:
            return 0
    total = 0
    try:
        for root, _, files in os.walk(path):
            for fn in files:
                fp = os.path.join(root, fn)
                try:
                    if not os.path.islink(fp):
                        st = os.stat(fp)
                        total += (st.st_blocks * 512) if hasattr(st, "st_blocks") and st.st_blocks > 0 else st.st_size
                except Exception:
                    pass
    except Exception:
        pass
    return total

def truncate_file_inplace(filepath, max_bytes=524288, keep_lines=500):
    """
    原地截断正在被守护进程追加写入(O_APPEND)的日志文件(如 android-logcat.txt)。
    保持 inode 不变，防止 logdw 等进程继续向已删除的孤立文件描述符写入导致空间无法释放。
    返回释放的字节数。
    """
    if not os.path.exists(filepath) or not os.path.isfile(filepath):
        return 0
    try:
        sz = os.path.getsize(filepath)
        if sz <= max_bytes:
            return 0
        with open(filepath, "r+", encoding="utf-8", errors="ignore") as f:
            # 仅读取末尾最多 128KB 以提取最后 keep_lines 行
            seek_pos = max(0, sz - 131072)
            f.seek(seek_pos)
            tail_lines = f.readlines()[-keep_lines:]
            new_content = "".join(tail_lines)
            f.seek(0)
            f.write(new_content)
            f.truncate()
        new_sz = os.path.getsize(filepath)
        return max(0, sz - new_sz)
    except Exception as e:
        print(f"[Log Truncate Error] {filepath}: {e}")
        return 0

def apply_journald_policy(max_journal_mb=8, retention_days=3):
    """更新 systemd-journald 限额配置"""
    conf_dir = "/etc/systemd/journald.conf.d"
    conf_file = os.path.join(conf_dir, "10-mu300.conf")
    try:
        os.makedirs(conf_dir, exist_ok=True)
        file_max = max(1, int(max_journal_mb) // 4)
        content = (
            "[Journal]\n"
            "SyncIntervalSec=5min\n"
            "ReadKMsg=no\n"
            f"RuntimeMaxUse={int(max_journal_mb)}M\n"
            f"SystemMaxUse={int(max_journal_mb)}M\n"
            f"SystemMaxFileSize={file_max}M\n"
            f"MaxRetentionSec={int(retention_days)}day\n"
        )
        if os.path.isfile(conf_file):
            with open(conf_file, encoding="utf-8") as f:
                if f.read() == content:
                    return True
        _atomic_write_text(conf_file, content, mode=0o644)
        return subprocess.run(["systemctl", "restart", "systemd-journald.service"], capture_output=True, timeout=5).returncode == 0
    except Exception as e:
        print(f"[Journald Policy Error] {e}")
        return False

def apply_mihomo_log_level(level="warning"):
    """设置 Mihomo 日志级别 (默认 warning)，避免海量 [TCP] dial 刷屏 journald 与磨损 eMMC"""
    if level not in ("silent", "error", "warning", "info", "debug"):
        level = "warning"
    with _vpn_config_file_lock():
        return _apply_mihomo_logs_locked(level)


def _apply_mihomo_logs_locked(level):
    applied = True
    candidates = [MIHOMO_RUNTIME_YAML]
    prof_dir = os.path.join(VPN_BASE_DIR, "profiles")
    if os.path.exists(prof_dir):
        try:
            for d in os.listdir(prof_dir):
                if os.path.exists(os.path.join(VPN_BASE_DIR, "subscriptions", d, "url")):
                    continue  # 原始订阅内容用于更新比对，日志策略只应用于运行配置。
                p = os.path.join(prof_dir, d, "config.yaml")
                if os.path.exists(p):
                    candidates.append(p)
        except Exception:
            applied = False
    for yp in candidates:
        if not os.path.exists(yp):
            continue
        try:
            with open(yp, "r", encoding="utf-8", errors="ignore") as f:
                txt = f.read()
            if re.search(r"(?m)^log-level:\s*\S+", txt):
                new_txt = re.sub(r"(?m)^log-level:\s*\S+", f"log-level: {level}", txt)
            else:
                new_txt = f"log-level: {level}\n" + txt
            if new_txt != txt:
                _write_text_safe(yp, new_txt)
        except Exception:
            applied = False
    return applied


def run_log_cleanup(target="all", force_truncate=False):
    """
    执行日志与缓存清理
    target: 'all' | 'journal' | 'logcat' | 'apt'
    """
    policy = load_log_policy()
    max_j_mb = int(policy.get("max_journal_mb", 8))
    ret_days = int(policy.get("retention_days", 3))
    max_lc_kb = int(policy.get("max_logcat_kb", 512))
    freed_bytes = 0
    low_disk = False
    if target == "all" and not force_truncate:
        try:
            st = os.statvfs("/")
            low_disk = st.f_bavail * st.f_frsize < int(policy.get("min_free_disk_mb", 500)) * 1024 * 1024
        except (AttributeError, OSError):
            pass
    aggressive = force_truncate or low_disk

    # 1. 处理 android-logcat.txt 及常规 /var/log 日志
    if target in ("all", "logcat"):
        threshold = 64 * 1024 if aggressive else max_lc_kb * 1024
        keep_n = 200 if aggressive else 500
        freed_bytes += truncate_file_inplace("/var/log/android-logcat.txt", max_bytes=threshold, keep_lines=keep_n)
        for extra_log in ["/var/log/dpkg.log", "/var/log/alternatives.log", "/var/log/bootstrap.log"]:
            freed_bytes += truncate_file_inplace(extra_log, max_bytes=128 * 1024 if aggressive else 512 * 1024, keep_lines=200)

    # 2. 处理 systemd-journald 归档与超限日志
    if target in ("all", "journal"):
        before_j = _dir_or_file_size_bytes("/var/log/journal") + _dir_or_file_size_bytes("/run/log/journal")
        if force_truncate or before_j > max_j_mb * 1024 * 1024:
            vacuum_mb = 2 if aggressive else max_j_mb
            try:
                subprocess.run(["journalctl", "--rotate"], capture_output=True, timeout=8)
                subprocess.run(["journalctl", f"--vacuum-size={vacuum_mb}M", f"--vacuum-time={ret_days}d"], capture_output=True, timeout=10)
            except Exception:
                pass
            after_j = _dir_or_file_size_bytes("/var/log/journal") + _dir_or_file_size_bytes("/run/log/journal")
            freed_bytes += max(0, before_j - after_j)
        else:
            # 未超限时仍按用户设定的保留天数淘汰过期归档；没有过期文件时 journalctl 不写盘。
            try:
                subprocess.run(["journalctl", f"--vacuum-time={ret_days}d"], capture_output=True, timeout=10)
            except Exception:
                pass
            after_j = _dir_or_file_size_bytes("/var/log/journal") + _dir_or_file_size_bytes("/run/log/journal")
            freed_bytes += max(0, before_j - after_j)

    # 3. APT 目录只在根分区空间不足或手动清理时扫描。
    if target == "apt" or (target == "all" and aggressive):
        apt_lists = "/var/lib/apt/lists"
        before_apt = _dir_or_file_size_bytes(apt_lists) + _dir_or_file_size_bytes("/var/cache/apt/archives")
        try:
            if os.path.exists(apt_lists):
                for root, _, files in os.walk(apt_lists):
                    for fn in files:
                        if fn != "lock":
                            try:
                                os.remove(os.path.join(root, fn))
                            except Exception:
                                pass
            subprocess.run(["apt-get", "clean"], capture_output=True, timeout=10)
        except Exception:
            pass
        after_apt = _dir_or_file_size_bytes(apt_lists) + _dir_or_file_size_bytes("/var/cache/apt/archives")
        freed_bytes += max(0, before_apt - after_apt)

    # 清理 /tmp 下的订阅缓存文件：内含订阅原文（节点凭据），且设备 /tmp 位于 eMMC 根分区，存在即删除。
    try:
        for fn in os.listdir("/tmp"):
            if fn.startswith("norm_sub_") and fn.endswith(".yaml"):
                fp = os.path.join("/tmp", fn)
                freed_bytes += _dir_or_file_size_bytes(fp)
                os.remove(fp)
    except Exception:
        pass

    last_clean_time = time.strftime("%Y-%m-%d %H:%M:%S")
    freed_kb = round(freed_bytes / 1024.0, 1)
    LOG_CLEAN_STATS.update(last_clean_time=last_clean_time, last_freed_kb=freed_kb)
    return {
        "ok": 1,
        "freed_bytes": freed_bytes,
        "freed_kb": freed_kb,
        "freed_str": f"{round(freed_bytes / 1024.0, 1)} KB" if freed_bytes < 1048576 else f"{round(freed_bytes / 1048576.0, 2)} MB",
        "last_clean_time": last_clean_time
    }

def get_storage_and_logs_status():
    """获取当前磁盘空间、各类日志详细占用及自动清理策略"""
    policy = load_log_policy()
    disk_total = 0
    disk_used = 0
    disk_avail = 0
    try:
        st = os.statvfs("/")
        disk_total = st.f_blocks * st.f_frsize
        disk_avail = st.f_bavail * st.f_frsize
        disk_used = disk_total - (st.f_bfree * st.f_frsize)
    except Exception:
        pass

    journal_bytes = _dir_or_file_size_bytes("/var/log/journal") + _dir_or_file_size_bytes("/run/log/journal")
    logcat_bytes = _dir_or_file_size_bytes("/var/log/android-logcat.txt")
    var_log_bytes = _dir_or_file_size_bytes("/var/log")
    apt_bytes = _dir_or_file_size_bytes("/var/lib/apt/lists") + _dir_or_file_size_bytes("/var/cache/apt/archives")
    used_pct = round((disk_used / disk_total) * 100, 1) if disk_total > 0 else 0

    return {
        "ok": 1,
        "disk": {
            "total_bytes": disk_total,
            "used_bytes": disk_used,
            "avail_bytes": disk_avail,
            "pct": used_pct,
            "used_pct": used_pct
        },
        "logs": {
            "journal_bytes": journal_bytes,
            "logcat_bytes": logcat_bytes,
            "var_log_bytes": var_log_bytes,
            "apt_cache_bytes": apt_bytes,
            "total_cleanable_bytes": journal_bytes + logcat_bytes + apt_bytes
        },
        "policy": policy
    }


def start_log_guardian():
    """后台日志与磁盘守护线程 (每 15 分钟自动巡检一次，0 额外进程开销)"""
    def _guardian_loop():
        try:
            pol = load_log_policy()
            apply_journald_policy(pol.get("max_journal_mb", 8), pol.get("retention_days", 3))
            apply_mihomo_log_level(pol.get("mihomo_log_level", "warning"))
            sync_dhcp_hosts()
            if pol.get("auto_clean", True):
                run_log_cleanup(target="all", force_truncate=False)
        except Exception as e:
            print(f"[Guardian Init] {e}")

        while True:
            try:
                maybe_auto_refresh_subscriptions()
            except Exception as e:
                print(f"[VPN AutoRefresh] {e}")
            time.sleep(900)
            try:
                pol = load_log_policy()
                if not pol.get("auto_clean", True):
                    continue
                run_log_cleanup(target="all")
                apply_perf_tuning()
            except Exception:
                pass

    t = threading.Thread(target=_guardian_loop, daemon=True)
    t.start()


def get_bluetooth_status():
    """读取蓝牙服务状态 (bluetooth.service & mu300-bluetooth.service)"""
    running = False
    enabled = False
    try:
        proc = subprocess.run(["systemctl", "is-active", "bluetooth.service"], capture_output=True, text=True, timeout=4)
        proc_mu = subprocess.run(["systemctl", "is-active", "mu300-bluetooth.service"], capture_output=True, text=True, timeout=4)
        running = (proc.stdout.strip() == "active") or (proc_mu.stdout.strip() == "active")
        proc_en = subprocess.run(["systemctl", "is-enabled", "mu300-bluetooth.service"], capture_output=True, text=True, timeout=4)
        enabled = proc_en.stdout.strip() == "enabled"
    except Exception:
        pass
    return {"ok": 1, "running": running, "enabled": enabled}

def toggle_bluetooth_service(desired=None):
    """切换蓝牙服务启停状态 (默认禁用以节省功耗并消除 SC2355_TX_THREA D态挂起)"""
    st = get_bluetooth_status()
    turn_on = (not st["running"]) if desired is None else bool(desired)
    if turn_on:
        subprocess.run(["systemctl", "enable", "mu300-bluetooth.service", "bluetooth.service"], capture_output=True, timeout=10)
        subprocess.run(["systemctl", "start", "mu300-bluetooth.service", "bluetooth.service"], capture_output=True, timeout=15)
        return {"ok": 1, "running": True, "enabled": True, "msg": "蓝牙服务已开启"}
    else:
        subprocess.run(["systemctl", "stop", "bluetooth.service", "mu300-bluetooth.service"], capture_output=True, timeout=10)
        subprocess.run(["systemctl", "disable", "bluetooth.service", "mu300-bluetooth.service"], capture_output=True, timeout=10)
        return {"ok": 1, "running": False, "enabled": False, "msg": "蓝牙服务已关闭并设为默认禁用"}


PERF_CONF_FILE = "/etc/mu300/perf-tuning.json"
RPS_TARGET_IFACES = ("sipa_eth0", "sipa_eth8", "wlan0", "br-lan", "usb0", "rndis0", "mh-mu300")


def load_perf_conf():
    base = {
        "rps_enabled": True,
        "rps_mask": "e",
        "swappiness": 20,
        "cpu_eco_active": False,
    }
    if os.path.exists(PERF_CONF_FILE):
        try:
            with open(PERF_CONF_FILE, "r", encoding="utf-8", errors="ignore") as f:
                data = json.load(f)
            if isinstance(data, dict):
                base["rps_enabled"] = bool(data.get("rps_enabled", True))
                mask = str(data.get("rps_mask", "e") or "e").strip().lower()
                if re.fullmatch(r"[0-9a-f]{1,2}", mask):
                    base["rps_mask"] = mask
                base["swappiness"] = max(5, min(100, int(data.get("swappiness", 20))))
                base["cpu_eco_active"] = bool(data.get("cpu_eco_active", False))
        except Exception:
            pass
    return base


def save_perf_conf(conf):
    _atomic_write_text(PERF_CONF_FILE, json.dumps(conf, ensure_ascii=False, indent=2) + "\n", mode=0o644)


def _write_sysfs_quiet(path, val):
    try:
        if os.path.exists(path):
            with open(path, "w", encoding="utf-8") as f:
                f.write(str(val) + "\n")
            return True
    except Exception:
        pass
    return False


def apply_perf_tuning(conf=None):
    """恢复 RPS/RFS 和 swappiness，CPU 档位由原生服务管理。"""
    cfg = conf if isinstance(conf, dict) else load_perf_conf()
    if not sys.platform.startswith("linux"):
        return cfg
    rps_on = bool(cfg.get("rps_enabled", True))
    rps_mask = str(cfg.get("rps_mask", "e") or "e") if rps_on else "0"
    swp = max(5, min(100, int(cfg.get("swappiness", 20))))

    rps_dis_flag = "/etc/mu300/rps-disabled"
    try:
        flag_exists = os.path.exists(rps_dis_flag)
        if rps_on and flag_exists:
            os.remove(rps_dis_flag)
        elif not rps_on and not flag_exists:
            _atomic_write_text(rps_dis_flag, "1\n", mode=0o644)
    except Exception:
        pass

    _write_sysfs_quiet("/proc/sys/vm/swappiness", swp)
    _write_sysfs_quiet("/proc/sys/net/core/rps_sock_flow_entries", 16384 if rps_on else 0)
    _write_sysfs_quiet("/proc/sys/net/core/netdev_max_backlog", 4096)

    for iface in RPS_TARGET_IFACES:
        qroot = f"/sys/class/net/{iface}/queues"
        if not os.path.isdir(qroot):
            continue
        try:
            for qname in os.listdir(qroot):
                if not qname.startswith("rx-"):
                    continue
                _write_sysfs_quiet(os.path.join(qroot, qname, "rps_cpus"), rps_mask)
                _write_sysfs_quiet(os.path.join(qroot, qname, "rps_flow_cnt"), 4096 if rps_on else 0)
        except Exception:
            pass

    return cfg


def _read_cpu_limits():
    def number(path):
        try:
            with open("/sys/devices/system/cpu/" + path, encoding="utf-8") as f:
                return int(f.read().strip())
        except (OSError, ValueError):
            return None
    online = number("cpu7/online")
    max_khz = number("cpufreq/policy4/scaling_max_freq")
    hardware = number("cpufreq/policy4/cpuinfo_max_freq")
    return (bool(online) if online in (0, 1) else None, max_khz, hardware)


def set_cpu_eco_live(enable):
    """记录请求档位；只有命令、sysfs 和独立回读一致才标记成功。"""
    eco = bool(enable)
    cfg = load_perf_conf()
    cfg["cpu_eco_active"] = eco
    failures = []
    try:
        save_perf_conf(cfg)
        if not sys.platform.startswith("linux"):
            raise RuntimeError("当前系统不支持 CPU 调节")
        if os.path.isfile("/run/mu300/thermal-alarm"):
            raise RuntimeError("温控保护中，暂不调整频率")
        power_bin = "/opt/mu300/bin/mu300-power"
        cpu_bin = "/opt/mu300/bin/mu300-cpu"
        for args in ([power_bin, "set", "plugged.CPU", "eco" if eco else "full"],
                     [power_bin, "set", "battery.CPU", "eco" if eco else "full"],
                     [cpu_bin, "profile", "saving" if eco else "balanced"]):
            if subprocess.run(args, capture_output=True, timeout=6).returncode:
                failures.append(args[2])
        if not failures:
            _, _, hardware = _read_cpu_limits()
            if not _write_sysfs_quiet("/sys/devices/system/cpu/cpu7/online", int(not eco)):
                failures.append("CPU7")
            freq = 1500000 if eco else hardware
            if not freq or not _write_sysfs_quiet("/sys/devices/system/cpu/cpufreq/policy4/scaling_max_freq", freq):
                failures.append("频率上限")
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        failures.append(str(exc))
    st = get_perf_status()
    if st["cpu_eco_active"] is not eco or st["cpu_eco_requested"] is not eco:
        failures.append("实测档位不符或不可读")
    if failures:
        st.update(ok=0, partial=True, error="CPU 调节未完全生效：" + "、".join(failures))
    return st


def get_perf_status():
    cfg = load_perf_conf()
    live_swp = cfg["swappiness"]
    rps_ifaces = {}
    cpu7_online, max_khz, hw_max = _read_cpu_limits()
    big_max_mhz = round(max_khz / 1000) if max_khz else None
    mihomo_cpus = ""
    mihomo_rss_mb = None

    if sys.platform.startswith("linux"):
        try:
            with open("/proc/sys/vm/swappiness", "r", encoding="utf-8") as f:
                live_swp = int(f.read().strip())
        except Exception:
            pass
        for iface in ("sipa_eth0", "wlan0", "br-lan"):
            rp = f"/sys/class/net/{iface}/queues/rx-0/rps_cpus"
            if os.path.exists(rp):
                try:
                    with open(rp, "r", encoding="utf-8") as f:
                        rps_ifaces[iface] = f.read().strip()
                except Exception:
                    pass
        try:
            proc_p = subprocess.run(["pidof", "mihomo"], capture_output=True, text=True, timeout=2)
            mpids = (proc_p.stdout or "").strip().split()
            if mpids:
                with open(f"/proc/{mpids[0]}/status", "r", encoding="utf-8", errors="ignore") as sf:
                    for line in sf:
                        if line.startswith("Cpus_allowed_list:"):
                            mihomo_cpus = line.split(":", 1)[1].strip()
                        elif line.startswith("VmRSS:"):
                            kb = int(re.sub(r"[^0-9]", "", line) or "0")
                            mihomo_rss_mb = round(kb / 1024.0, 1)
        except Exception:
            pass

    eco_now = None
    if cpu7_online is False and max_khz and 0 < max_khz <= 1550000:
        eco_now = True
    elif cpu7_online is True and max_khz and max_khz == hw_max:
        eco_now = False
    return {
        "ok": 1,
        "rps_enabled": bool(cfg.get("rps_enabled", True)),
        "rps_mask": cfg.get("rps_mask", "e"),
        "rps_live": rps_ifaces,
        "swappiness": live_swp,
        "cpu_eco_active": eco_now,
        "cpu_eco_requested": bool(cfg.get("cpu_eco_active")),
        "cpu7_online": cpu7_online,
        "big_cluster_max_mhz": big_max_mhz,
        "mihomo_cpus": mihomo_cpus or "4-7",
        "mihomo_rss_mb": mihomo_rss_mb,
        "geodata_memconservative": True,
    }


def handle_perf_api(method, req_data):
    req_data = req_data if isinstance(req_data, dict) else {}
    if method == "perf.get":
        return get_perf_status()
    if method == "perf.set":
        cfg = load_perf_conf()
        msgs = []
        if "rps_enabled" in req_data:
            cfg["rps_enabled"] = bool(req_data["rps_enabled"])
            msgs.append(f"多核软中断加速 RPS 已{'开启 (CPU 1-3)' if cfg['rps_enabled'] else '关闭'}")
        if "swappiness" in req_data:
            cfg["swappiness"] = max(5, min(100, int(req_data["swappiness"])))
            msgs.append(f"内存交换倾向 swappiness={cfg['swappiness']}")
        save_perf_conf(cfg)
        apply_perf_tuning(cfg)
        if "cpu_eco_active" in req_data:
            eco = bool(req_data["cpu_eco_active"])
            st = set_cpu_eco_live(eco)
            if not st["ok"]:
                return st
            msgs.append("已开启 CPU Eco 低温省电档 (关超大核 + 1.5GHz)" if eco else "已恢复 8 核满血智能调度")
        else:
            st = get_perf_status()
        st["msg"] = "；".join(msgs) if msgs else "系统性能调优参数已更新"
        return st
    return None


def _parse_power_conf(raw):
    """与 mu300-power 的 default / valid 一致，重复项只看最后一个值。"""
    conf = {
        "PROFILE": "auto", "CHARGE_TO": 100, "RESUME_AT": 0, "SAVER_BELOW": 20,
        "CHARGE_PAUSE": 0, "FULL_ONCE": 0, "POWER_ON_CHARGER": 0,
        "plugged_WIFI_IDLE": 0, "battery_WIFI_IDLE": 10, "saver_WIFI_IDLE": 5,
        "plugged_CPU": "full", "battery_CPU": "full", "saver_CPU": "eco",
        "plugged_RADIO_IDLE": "keep", "battery_RADIO_IDLE": "off", "saver_RADIO_IDLE": "off",
        "plugged_LEDS_IDLE": "on", "battery_LEDS_IDLE": "off", "saver_LEDS_IDLE": "off",
    }
    values = dict(line.split("=", 1) for line in raw.splitlines() if "=" in line)
    for key, default in conf.items():
        value = values.get(key, "")
        if isinstance(default, int):
            maximum = 9999 if key.endswith("_WIFI_IDLE") else {
                "SAVER_BELOW": 100, "CHARGE_TO": 100, "RESUME_AT": 99,
            }.get(key, 1)
            if re.fullmatch(r"0|[1-9][0-9]{0,3}", value) and int(value) <= maximum:
                conf[key] = int(value)
        elif ((key == "PROFILE" and value in ("auto", "plugged", "battery", "saver"))
              or (key.endswith("_RADIO_IDLE") and value in ("keep", "lte", "off"))
              or (key.endswith("_LEDS_IDLE") and value in ("on", "off"))
              or (key.endswith("_CPU") and value in ("eco", "full"))):
            conf[key] = value
    return conf


def _read_power_conf_dict():
    try:
        with open("/etc/mu300/power.conf", encoding="utf-8") as f:
            return _parse_power_conf(f.read())
    except (OSError, UnicodeError):
        return _parse_power_conf("")


def _apply_power_guard_reload():
    try:
        proc = subprocess.run(["systemctl", "restart", "mu300-power.service"], capture_output=True, timeout=8)
        return proc.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False
    finally:
        BATTERY_INFO_CACHE["time"] = 0
        OVERVIEW_API_CACHE["time"] = 0


HIZ_LOCK = threading.Lock()
POWER_STATE_DIR = "/run/mu300/power"
HIZ_DISABLED = "/etc/mu300/hiz-drain-disabled"


def _set_hiz_policy(action):
    enable = action in ("auto_drain_on", "hiz_drain_now")
    force_path = os.path.join(POWER_STATE_DIR, "hiz-force")
    stop_path = os.path.join(POWER_STATE_DIR, "hiz-stop-pending")
    drain_path = os.path.join(POWER_STATE_DIR, "hiz-drain")
    helper = "/opt/mu300/bin/mu300-sqc-charge"
    saved = False
    with HIZ_LOCK:
        try:
            if enable:
                if os.path.exists(stop_path):
                    raise RuntimeError("上次停止放电尚未确认，请先重试停止")
                if action == "hiz_drain_now":
                    battery = get_battery_info(force=True)
                    limit = _read_power_conf_dict()["CHARGE_TO"]
                    if (not battery.get("plugged") or not 25 <= limit <= 95
                            or (battery.get("capacity") or 0) <= limit or battery.get("full_once")
                            or battery.get("manual_pause") or not os.path.exists(helper)):
                        raise RuntimeError("当前供电、电量、限充设置或硬件不满足放电条件")
                    _atomic_write_text(force_path, "1\n", mode=0o644)
                if os.path.exists(HIZ_DISABLED):
                    os.unlink(HIZ_DISABLED)
            else:
                _atomic_write_text(HIZ_DISABLED, "1\n", mode=0o644)
                _atomic_write_text(stop_path, "1\n", mode=0o644)
            saved = True
            # start 对运行中的服务无副作用，不触发旧守护的 TERM 清理。
            service = subprocess.run(["systemctl", "start", "mu300-power.service"], capture_output=True, timeout=5)
            if not enable:
                stopped = subprocess.run([helper, "hiz-off"], capture_output=True, timeout=5)
                if stopped.returncode:
                    raise RuntimeError("停止 HIZ 失败，已保留待重试状态")
            if service.returncode:
                raise RuntimeError("电源守护服务未能启动，策略尚未确认")
            if action == "auto_drain_on":
                return {"ok": 1, "msg": "已开启自动回落，放电由电源守护按电量和温度决定"}
            # 开启由守护统一执行温度、低电量和充电保护，等待一个完整周期及硬件回读。
            for _ in range(24 if enable else 5):
                time.sleep(0.5)
                battery = get_battery_info(force=True)
                if battery.get("hiz_active") is enable and (not enable or os.path.exists(drain_path)):
                    if not enable:
                        for path in (drain_path, force_path, stop_path):
                            try:
                                os.unlink(path)
                            except FileNotFoundError:
                                pass
                    return {"ok": 1, "battery": battery, "msg": "已确认 HIZ 放电开启" if enable else "已确认 HIZ 放电停止"}
            raise RuntimeError("尚未确认 HIZ 状态，请检查电源守护与硬件读数")
        except (RuntimeError, OSError, subprocess.SubprocessError) as exc:
            return {"ok": 0, "partial": saved, "error": str(exc), "battery": get_battery_info(force=True)}
        finally:
            BATTERY_INFO_CACHE["time"] = 0
            OVERVIEW_API_CACHE["time"] = 0


def handle_power_api(method, req_data):
    """增强电源与电池养护控制：支持 60%/50% 长期插电养护、80%/70% 随身备电、来电自动开机、Wi-Fi 空闲休眠与 CPU Eco"""
    req_data = req_data if isinstance(req_data, dict) else {}
    power_bin = "/opt/mu300/bin/mu300-power"

    if method == "power.get":
        resp = run_mu300_api("power.get", req_data)
        if not isinstance(resp, dict):
            resp = {"ok": 1}
        pconf = _read_power_conf_dict()
        conf_obj = pconf
        native = resp.get("conf") or {}
        for key, val in native.items():
            if val is None:
                continue
            conf_obj[key] = val
            if key in ("plugged", "battery", "saver") and isinstance(val, dict):
                conf_obj.update({f"{key}_{k}": v for k, v in val.items() if v is not None})
        resp["policy_source"] = "mu300-power" if native else "power.conf/defaults"
        resp["conf"] = conf_obj
        resp["charge_to"] = conf_obj.get("CHARGE_TO", 100)
        resp["resume_at"] = conf_obj.get("RESUME_AT", 0)
        resp["saver_below"] = conf_obj.get("SAVER_BELOW", 20)
        resp["charge_pause"] = conf_obj.get("CHARGE_PAUSE", 0)
        resp["full_once"] = conf_obj.get("FULL_ONCE", 0)
        resp["power_on_charger"] = conf_obj.get("POWER_ON_CHARGER", 0)
        resp["plugged_wifi_idle"] = conf_obj.get("plugged_WIFI_IDLE", 0)
        resp["battery_wifi_idle"] = conf_obj.get("battery_WIFI_IDLE", 10)
        resp["auto_drain_enabled"] = not os.path.exists("/etc/mu300/hiz-drain-disabled")
        resp["hiz_active"] = get_battery_info().get("hiz_active")
        resp["hiz_stop_pending"] = os.path.exists("/run/mu300/power/hiz-stop-pending")
        resp["perf"] = get_perf_status()
        return resp

    allowed_set_keys = {
        "CHARGE_TO", "RESUME_AT", "SAVER_BELOW", "CHARGE_PAUSE", "FULL_ONCE", "POWER_ON_CHARGER",
        "plugged.WIFI_IDLE", "battery.WIFI_IDLE", "saver.WIFI_IDLE",
        "plugged.LEDS_IDLE", "battery.LEDS_IDLE", "saver.LEDS_IDLE",
        "plugged.CPU", "battery.CPU", "saver.CPU",
    }
    if method == "power.set" and os.path.exists(power_bin):
        key = str(req_data.get("key", "")).strip()
        val = req_data.get("value", "")
        if key in allowed_set_keys:
            proc = subprocess.run([power_bin, "set", key, str(val)], capture_output=True, text=True, timeout=6)
            if proc.returncode != 0:
                return {"ok": 0, "error": (proc.stderr or proc.stdout or "power_set_failed").strip()}
            if req_data.get("reload", True):
                if not _apply_power_guard_reload():
                    return {"ok": 0, "partial": True, "error": "已保存，电源服务重启失败"}
            else:
                BATTERY_INFO_CACHE["time"] = 0
                OVERVIEW_API_CACHE["time"] = 0
            return {"ok": 1, "conf": _read_power_conf_dict()}

    if method == "power.control":
        if not os.path.exists(power_bin):
            return {"ok": 0, "error": "mu300-power 未安装"}
        action = str(req_data.get("action", "")).strip()
        steps = []
        msg = "电池养护配置已生效"
        if action == "preset_server_60":
            steps = [("set", "CHARGE_TO", "60"), ("set", "RESUME_AT", "50"), ("set", "CHARGE_PAUSE", "0"), ("set", "FULL_ONCE", "0")]
            msg = "已切换至「长期插电养护模式」(60% 停充零循环旁路 / 低于 50% 涓流补电)"
        elif action == "preset_portable_80":
            steps = [("set", "CHARGE_TO", "80"), ("set", "RESUME_AT", "70"), ("set", "CHARGE_PAUSE", "0"), ("set", "FULL_ONCE", "0")]
            msg = "已切换至「日常随身均衡模式」(80% 停充旁路 / 低于 70% 自动回充)"
        elif action == "full_once":
            steps = [("charge", "full")]
            msg = "已开启「出门前单次充满 100%」，充满 100% 后自动恢复日常养护上限"
        elif action == "cancel_full_once":
            steps = [("set", "FULL_ONCE", "0")]
            msg = "已取消单次充满，恢复按设定上限停充保护"
        elif action == "pause":
            steps = [("charge", "pause")]
            msg = "已手动暂停充电（插电状态直供主板，电池零循环）"
        elif action == "resume":
            steps = [("charge", "resume")]
            msg = "已恢复自动充电护航策略"
        elif action in ("power_on_charger_on", "power_on_charger_off"):
            poc_v = "1" if action == "power_on_charger_on" else "0"
            steps = [("set", "POWER_ON_CHARGER", poc_v)]
            msg = "已开启「断电再来电自动开机进系统」（无人值守推荐）" if poc_v == "1" else "已关闭来电自动进系统（关机插电仅停留在充电态）"
        elif action in ("auto_drain_on", "auto_drain_off", "hiz_drain_now", "hiz_drain_stop"):
            return _set_hiz_policy(action)
        elif action in ("cpu_eco_on", "cpu_eco_off"):
            eco_on = (action == "cpu_eco_on")
            perf = set_cpu_eco_live(eco_on)
            if not perf["ok"]:
                return {"ok": 0, "partial": True, "error": perf["error"], "perf": perf}
            BATTERY_INFO_CACHE["time"] = 0
            OVERVIEW_API_CACHE["time"] = 0
            return {
                "ok": 1,
                "msg": "已开启「🍃 CPU Eco 低温长续航」(下线超大核 CPU7 + 大核限频 1.5GHz)" if eco_on else "已恢复「🚀 8 核满血智能调度」(CPU7 上线 + 2.3GHz)",
                "conf": _read_power_conf_dict(),
                "perf": perf,
            }
        else:
            if "charge_to" in req_data:
                ct = max(50, min(100, int(req_data["charge_to"])))
                steps.append(("set", "CHARGE_TO", str(ct)))
                if "resume_at" in req_data:
                    ra = max(0, min(99, int(req_data["resume_at"])))
                    if ct < 100 and ra >= ct:
                        ra = max(40, ct - 5)
                    elif ct == 100:
                        ra = 0
                    steps.append(("set", "RESUME_AT", str(ra)))
            elif "resume_at" in req_data:
                ra = max(0, min(99, int(req_data["resume_at"])))
                steps.append(("set", "RESUME_AT", str(ra)))
            if "saver_below" in req_data:
                sb = max(5, min(50, int(req_data["saver_below"])))
                steps.append(("set", "SAVER_BELOW", str(sb)))
            if "power_on_charger" in req_data:
                steps.append(("set", "POWER_ON_CHARGER", "1" if req_data["power_on_charger"] else "0"))
            if "battery_wifi_idle" in req_data:
                bwi = max(0, min(9999, int(req_data["battery_wifi_idle"])))
                steps.append(("set", "battery.WIFI_IDLE", str(bwi)))
            if "plugged_wifi_idle" in req_data:
                pwi = max(0, min(9999, int(req_data["plugged_wifi_idle"])))
                steps.append(("set", "plugged.WIFI_IDLE", str(pwi)))
            if "saver_wifi_idle" in req_data:
                steps.append(("set", "saver.WIFI_IDLE", str(max(0, min(9999, int(req_data["saver_wifi_idle"]))))))
            if "idle_only_save" in req_data:
                msg = "无人值守与无线休眠策略已保存并生效"

        for st_cmd in steps:
            proc = subprocess.run([power_bin] + list(st_cmd), capture_output=True, text=True, timeout=6)
            if proc.returncode != 0:
                return {"ok": 0, "error": (proc.stderr or proc.stdout or "power_control_failed").strip()}

        if not _apply_power_guard_reload():
            return {"ok": 0, "partial": True, "error": "已保存，电源服务重启失败"}
        return {
            "ok": 1,
            "msg": msg,
            "conf": _read_power_conf_dict(),
            "battery": get_battery_info(force=True),
            "perf": get_perf_status(),
        }

    return None
