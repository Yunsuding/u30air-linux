# -*- coding: utf-8 -*-
"""Phase 2 physical eUICC (lpac) profile management & Phase 3 userspace VoWiFi / unified inbox / Telegram Bot worker."""

EUICC_TOOL_CANDIDATES = (
    "/opt/mu300/bin/mu300-euicc",
    os.path.join(os.path.dirname(BASE_DIR), "standalone", "device-runtime", "opt-mu300", "bin", "mu300-euicc"),
    os.path.join(BASE_DIR, "..", "standalone", "device-runtime", "opt-mu300", "bin", "mu300-euicc"),
)
_EUICC_MOD_CACHE = None
EUICC_STATE_LOCK = threading.Lock()
EUICC_CHANGE_LOCK = threading.Lock()
VOWIFI_CONTROL_LOCK = threading.Lock()
VOWIFI_CONTROL_VERSION = 0
EUICC_OVERVIEW_TTL = 20.0
EUICC_OVERVIEW_CACHE = {1: {"time": 0.0, "data": None}, 2: {"time": 0.0, "data": None}}
# Recovery images share the browser UI with the Go panel.
_EUICC_ACCEPTED_IDS = set()
EUICC_DOWNLOAD_STATE = {
    "running": False,
    "slot": 2,
    "smdp": "",
    "phase": "idle",
    "msg": "",
    "apdu_count": 0,
    "started_at": 0.0,
    "finished_at": 0.0,
    "ok": None,
    "error": "",
    "new_iccid": "",
    "new_iccid_masked": "",
    "logs": [],
}


def _get_euicc_module():
    global _EUICC_MOD_CACHE
    if _EUICC_MOD_CACHE is not None:
        return _EUICC_MOD_CACHE
    import importlib.machinery
    import importlib.util

    for p in EUICC_TOOL_CANDIDATES:
        rp = os.path.abspath(p)
        if os.path.isfile(rp):
            try:
                loader = importlib.machinery.SourceFileLoader("mu300_euicc_mod", rp)
                spec = importlib.util.spec_from_loader("mu300_euicc_mod", loader)
                mod = importlib.util.module_from_spec(spec)
                loader.exec_module(mod)
                _EUICC_MOD_CACHE = mod
                return mod
            except Exception as e:
                print(f"[eUICC Loader] 加载 {rp} 失败: {e}")
    return None


def _invalidate_euicc_cache(slot=None):
    if slot in (1, 2):
        EUICC_OVERVIEW_CACHE[int(slot)]["time"] = 0.0
    else:
        EUICC_OVERVIEW_CACHE[1]["time"] = 0.0
        EUICC_OVERVIEW_CACHE[2]["time"] = 0.0


def get_euicc_download_status():
    now = time.time()
    with EUICC_STATE_LOCK:
        st = dict(EUICC_DOWNLOAD_STATE)
        st["logs"] = list(EUICC_DOWNLOAD_STATE.get("logs") or [])
    if st.get("running") and st.get("started_at"):
        st["elapsed_s"] = round(max(0.0, now - st["started_at"]), 1)
    else:
        st["elapsed_s"] = round(max(0.0, (st.get("finished_at") or 0.0) - (st.get("started_at") or 0.0)), 1)
    return {"ok": 1, "download": st}


def get_euicc_overview_cached(slot=2, force=False):
    s_num = 2 if int(slot or 2) == 2 else 1
    now = time.time()
    if not force:
        cached = EUICC_OVERVIEW_CACHE[s_num]
        if cached["data"] and not cached["data"].get("partial") and (now - cached["time"] < EUICC_OVERVIEW_TTL):
            out = _enrich_euicc_overview_phones(dict(cached["data"]))
            out["active_data_slot"] = get_active_sim_slot_idx() + 1
            out["download"] = get_euicc_download_status()["download"]
            return out

    mod = _get_euicc_module()
    if mod is None:
        return {"ok": 0, "slot": s_num, "error": "mu300-euicc 管理组件尚未安装"}

    lk = AT_SLOT_LOCKS[s_num - 1]
    if not lk.acquire(timeout=15.0):
        return {"ok": 0, "slot": s_num, "error": f"SIM {s_num} AT 通道忙，请稍后重试"}
    try:
        res = mod.get_full_euicc_overview(slot=s_num)
    finally:
        lk.release()

    reset_status = {}
    if (
        isinstance(res, dict)
        and not res.get("ok")
        and force and res.get("can_reset", res.get("error") == "无响应")
        and s_num != get_active_sim_slot_idx() + 1
        and not EUICC_DOWNLOAD_STATE.get("running")
        and mod.find_lpac_bin()
        and s_num not in _EUICC_RESET_ATTEMPTED
        and not any(x in str(res.get("error") or "") for x in ("非法", "无效", "缺少"))
    ):
        _EUICC_RESET_ATTEMPTED.add(s_num)
        rst = _run_euicc_change(mod, "euicc.sim_reset", s_num, {}, auto_reset=True)
        if rst.get("ok") and rst.get("overview"):
            res = rst["overview"]
            if res.get("ok"):
                res["sim_reset_recovered"] = True
        elif rst.get("error"):
            res["error"] = rst["error"]
        reset_status = {k: v for k, v in rst.items() if k.startswith("vowifi_")}

    if isinstance(res, dict) and res.get("ok"):
        _EUICC_RESET_ATTEMPTED.discard(s_num)
        EUICC_OVERVIEW_CACHE[s_num] = {"time": time.time(), "data": dict(res)}
        # 同步标记 sim-slots-cache 中的 is_euicc 字段，使移动网络页自动展示 eSIM 徽标
        slot_cache = load_sim_slot_cache()
        c_rec = dict(slot_cache.get(str(s_num - 1)) or {})
        if not c_rec.get("is_euicc"):
            c_rec["is_euicc"] = True
            slot_cache[str(s_num - 1)] = c_rec
            save_sim_slot_cache(slot_cache)
    if isinstance(res, dict):
        if not res.get("ok") or res.get("partial"):
            _invalidate_euicc_cache(s_num)
        if res.get("ok"):
            res = _enrich_euicc_overview_phones(res)
        res.update(reset_status)
        res["download"] = get_euicc_download_status()["download"]
    return res


def start_euicc_download_job(req_data):
    operation_id = req_data.get("operation_id", "")
    if "operation_id" in req_data and (not isinstance(operation_id, str) or not re.fullmatch(r"[0-9a-f]{32}", operation_id)):
        return {"ok": 0, "error": "无效的写卡操作编号"}
    mod = _get_euicc_module()
    if mod is None:
        return {"ok": 0, "error": "mu300-euicc 管理组件尚未安装"}

    s_num = 2 if int(req_data.get("slot", 2) or 2) == 2 else 1
    ac_str = str(req_data.get("activation_code", "") or "").strip()
    smdp_str = str(req_data.get("smdp", "") or "").strip()
    mid_str = str(req_data.get("matching_id", "") or "").strip()
    cc_str = str(req_data.get("confirmation_code", "") or "").strip()
    nickname_str = str(req_data.get("nickname", "") or "").strip()[:48]
    auto_enable = req_data.get("auto_enable") is True
    auto_notify = bool(req_data.get("auto_notify", True))
    imei_str = re.sub(r"[^0-9]", "", str(req_data.get("imei", "") or ""))
    attach_imei = bool(req_data.get("attach_imei", False))

    parsed = mod.parse_lpa_activation_code(ac_str, smdp_str, mid_str, cc_str)
    if not parsed.get("ok"):
        return parsed

    if attach_imei and not imei_str:
        for imei_slot in dict.fromkeys([s_num - 1, 0]):
            ok_imei, out_imei = _slot_at(imei_slot, "AT+CGSN", timeout=4)
            if ok_imei:
                m_im = re.search(r"([0-9]{15})", out_imei)
                if m_im:
                    imei_str = m_im.group(1)
                    break

    with EUICC_STATE_LOCK:
        if operation_id in _EUICC_ACCEPTED_IDS:
            return {"ok": 0, "needs_confirmation": True, "error": "写卡请求已受理，请核对号码与回执"}
        if EUICC_CHANGE_LOCK.locked():
            return {"ok": 0, "error": "当前正在操作 eSIM，请稍后重试"}
        if EUICC_DOWNLOAD_STATE["running"]:
            return {"ok": 0, "error": "当前已有正在执行的 eSIM 下载写卡任务，请等待其完成"}
        if operation_id:
            _EUICC_ACCEPTED_IDS.add(operation_id)
        EUICC_DOWNLOAD_STATE.update({
            "operation_id": operation_id,
            "running": True,
            "slot": s_num,
            "smdp": parsed["smdp"],
            "phase": "starting",
            "msg": f"正在连接 {parsed['smdp']} 发起写卡会话...",
            "apdu_count": 0,
            "started_at": time.time(),
            "finished_at": 0.0,
            "ok": None,
            "error": "",
            "new_iccid": "",
            "new_iccid_masked": "",
            "enable_result": None,
            "warning": "",
            "notification_sync": None,
            "needs_confirmation": False,
            "logs": [f"[{time.strftime('%H:%M:%S')}] 启动写卡任务 -> {parsed['smdp']} (SIM {s_num})"],
        })

    def _on_progress(step_key, human_msg, apdu_cnt):
        with EUICC_STATE_LOCK:
            EUICC_DOWNLOAD_STATE["phase"] = str(step_key or "working")
            EUICC_DOWNLOAD_STATE["msg"] = str(human_msg or "正在写入...")
            EUICC_DOWNLOAD_STATE["apdu_count"] = int(apdu_cnt or 0)
            logs = EUICC_DOWNLOAD_STATE["logs"]
            entry = f"[{time.strftime('%H:%M:%S')}] {human_msg}"
            if not logs or logs[-1] != entry:
                logs.append(entry)
                if len(logs) > 25:
                    del logs[:-25]

    def _dl_worker():
        lk = AT_SLOT_LOCKS[s_num - 1]
        res = {"ok": 0, "error": "未知异常"}
        try:
            if not lk.acquire(timeout=25.0):
                raise RuntimeError(f"SIM {s_num} AT 串口正忙，请稍后重试")
            try:
                res = mod.download_profile(
                    slot=s_num,
                    activation_code=ac_str,
                    smdp=smdp_str,
                    matching_id=mid_str,
                    confirmation_code=cc_str,
                    imei=imei_str,
                    nickname=nickname_str,
                    auto_enable=False,
                    auto_notify=auto_notify,
                    progress_cb=_on_progress,
                    expected_eid=str(req_data.get("eid") or "").strip(),
                )
            finally:
                lk.release()

            _invalidate_euicc_cache(s_num)
            if res.get("ok") and not res.get("needs_confirmation") and auto_enable and res.get("new_iccid"):
                res["msg"] = res.get("msg") or "eSIM 写入完成"
                _on_progress("enable", "已下载，正在确认卡槽与会话状态...", res.get("apdu_count"))
                activation = _run_euicc_change(mod, "euicc.enable", s_num, {
                    "eid": res.get("eid") or "",
                    "iccid": res["new_iccid"], "isdp_aid": res.get("new_isdp_aid"), "auto_notify": auto_notify,
                }, after_download=True)
                res["enable_result"] = {k: activation[k] for k in (
                    "ok", "msg", "error", "vowifi_auto_started", "vowifi_auto_start_error",
                    "vowifi_restore_skipped", "refresh_error", "notification_sync", "warning", "needs_confirmation") if k in activation}
                if not activation.get("ok"):
                    res["warning"] = "未自动启用，请稍后手动启用：" + (activation.get("error") or "状态未知")
                    res["msg"] += "。" + res["warning"]
                else:
                    res["msg"] += "。" + (activation.get("msg") or "已启用")
                    if activation.get("vowifi_auto_started"):
                        res["msg"] += "，已启动 VoWiFi，请查看注册状态"
                    if any(activation.get(k) for k in ("refresh_error", "vowifi_auto_start_error", "error", "warning")):
                        res["warning"] = activation.get("refresh_error") or activation.get("vowifi_auto_start_error") or activation.get("error") or activation["warning"]
                        if res["warning"] not in res["msg"]:
                            res["msg"] += "。" + res["warning"]
        except Exception as e:
            if res.get("ok"):
                res["warning"] = "已下载，后续步骤未确认，请刷新查看：" + str(e)
                res["msg"] = res["warning"]
            else:
                res = {"ok": 0, "error": str(e)}
        finally:
            with EUICC_STATE_LOCK:
                ok_flag = 1 if res.get("ok") else 0
                final_msg = res.get("msg") if ok_flag else (res.get("error") or "写卡失败")
                EUICC_DOWNLOAD_STATE.update({
                    "running": False,
                    "phase": "unconfirmed" if res.get("needs_confirmation") else ("done" if ok_flag else "failed"),
                    "msg": final_msg,
                    "apdu_count": int(res.get("apdu_count", EUICC_DOWNLOAD_STATE.get("apdu_count", 0)) or 0),
                    "finished_at": time.time(),
                    "ok": ok_flag,
                    "error": "" if ok_flag else str(res.get("error") or "写卡失败"),
                    "enable_result": res.get("enable_result"),
                    "notification_sync": res.get("notification_sync"),
                    "needs_confirmation": bool(res.get("needs_confirmation")),
                    "warning": res.get("warning", ""),
                    "new_iccid": str(res.get("new_iccid") or ""),
                    "new_iccid_masked": str(res.get("new_iccid_masked") or ""),
                })
                EUICC_DOWNLOAD_STATE["logs"].append(f"[{time.strftime('%H:%M:%S')}] {'✅ ' if ok_flag else '❌ '}{final_msg}")
            record_comm_event(
                "euicc",
                f"SIM {s_num} eSIM 写卡{'成功' if res.get('ok') else '失败'}",
                res.get("msg") or res.get("error") or parsed["smdp"],
                ok=bool(res.get("ok")),
            )

    threading.Thread(target=_dl_worker, daemon=True).start()
    return {
        "ok": 1,
        "started": True,
        "slot": s_num,
        "smdp": parsed["smdp"],
        "download": get_euicc_download_status()["download"],
    }


def _euicc_vowifi_command(action):
    try:
        proc = subprocess.run(["systemctl", action, VOWIFI_SERVICE], capture_output=True, text=True, timeout=15)
        if proc.returncode:
            return (proc.stderr or proc.stdout or "").strip() or f"systemctl {action} 失败"
    except Exception as exc:
        return str(exc) or f"systemctl {action} 异常"
    return ""


class _VoWiFiStopError(RuntimeError):
    """已确认服务运行且发出了停止命令，但未能确认停服成功。"""


def _quiesce_vowifi_for_slot(slot_num: int) -> bool:
    """仅暂停同槽运行中的服务。停服超时也可能已生效，交给调用方恢复。"""
    if not _systemctl_flag(["is-active", "--quiet"]):
        return False
    vmod = _get_vowifi_module()
    if int((vmod.load_config() if vmod else {}).get("slot") or 2) != slot_num:
        return False
    error = _euicc_vowifi_command("stop")
    if error:
        raise _VoWiFiStopError(f"停止 VoWiFi 失败：{error}")
    return True


def _resume_euicc_vowifi(res, s_num, control_version, auto_iccid=""):
    """切号只按新卡策略启动，其余情况只恢复原来运行的同槽服务。"""
    key = "vowifi_auto_started" if auto_iccid else "vowifi_restored"

    def manually_changed():
        if control_version == VOWIFI_CONTROL_VERSION:
            return False
        res[key] = False
        res["vowifi_restore_skipped"] = "期间用户手动调整了 VoWiFi，未自动恢复"
        field = "msg" if res.get("ok") else "error"
        res[field] = f"{res.get(field) or 'eSIM 操作完成'}（{res['vowifi_restore_skipped']}）"
        return True

    with VOWIFI_CONTROL_LOCK:
        if manually_changed():
            return
    try:
        mod = _get_vowifi_module()
        cfg = mod.load_config() if mod else {}
        if int(cfg.get("slot") or 2) != s_num:
            return
        if auto_iccid:
            pol = (cfg.get("card_policies") or {}).get(auto_iccid) or {}
            if not pol.get("auto_start_on_switch") or s_num == get_active_sim_slot_idx() + 1:
                return
            lk = AT_SLOT_LOCKS[s_num - 1]
            if not lk.acquire(timeout=10.0):
                raise RuntimeError(f"SIM {s_num} AT 串口正忙")
            try:
                prof = mod.read_sim_ims_profile(slot=s_num, preset_hint=pol.get("preset") or cfg.get("preset") or "vodafone_nl")
            finally:
                lk.release()
            if not prof.get("ready_for_vowifi") or (prof.get("_internal") or {}).get("iccid") != auto_iccid:
                return
        # 身份核验期间允许手动控制，最后一次比对与启动不能被手动命令插入。
        with VOWIFI_CONTROL_LOCK:
            if manually_changed():
                return
            error = _euicc_vowifi_command("start")
    except Exception as exc:
        error = str(exc) or "VoWiFi 启动异常"
    res[key] = not error
    if error:
        res["vowifi_auto_start_error" if auto_iccid else "vowifi_restore_error"] = error
        field = "msg" if res.get("ok") else "error"
        res[field] = f"{res.get(field) or 'eSIM 操作完成'}（VoWiFi 启动失败：{error}）"


def _euicc_change_block_reason(method, s_num, iccid, aid):
    if os.path.exists("/run/mu300/sim-switching") or os.path.exists("/run/mu300/sim-active-unknown"):
        return "当前正在执行双卡切换，请稍后重试"
    if s_num != get_active_sim_slot_idx() + 1:
        return ""
    if method == "euicc.sim_reset":
        return f"拒绝复位当前活跃上网卡槽 SIM {s_num}"

    # 底层启停会重启移动数据。只允许删除近期概览确认已停用的号码，AID 回退也必须指向同一号码。
    blocked = f"SIM {s_num} 正在提供移动数据，请先切换到另一张卡上网"
    if method != "euicc.delete":
        return blocked
    cached = EUICC_OVERVIEW_CACHE[s_num]
    ov = cached["data"] or {}
    if not ov.get("ok") or ov.get("profiles_ok") is False or ov.get("slot") != s_num or ov.get("enabled_iccid") == iccid:
        return blocked
    if not 0 <= time.time() - cached["time"] < EUICC_OVERVIEW_TTL:
        return blocked
    for p in ov.get("profiles") or []:
        if p.get("iccid") == iccid and p.get("enabled") is False and (not aid or p.get("isdp_aid") == aid):
            return ""
    return blocked


def _run_euicc_change(mod, method, s_num, req_data, auto_reset=False, after_download=False):
    reset = method == "euicc.sim_reset"
    iccid = str(req_data.get("iccid") or "").strip().upper()
    aid = str(req_data.get("isdp_aid") or "").strip().upper()
    if not reset:
        # 与 mu300-euicc 一致，启停允许仅使用 ISD-P AID，删除必须有 ICCID。
        if aid and not re.fullmatch(r"[0-9A-F]+", aid):
            return {"ok": 0, "error": "无效的 ISD-P AID"}
        if (iccid or not aid or method == "euicc.delete") and not re.fullmatch(r"[0-9A-F]{15,20}", iccid):
            return {"ok": 0, "error": "无效的 ICCID"}

    # 使停服、操作、恢复成为一次互斥操作，systemctl 始终在 AT 锁外执行。
    with EUICC_STATE_LOCK:
        if (EUICC_DOWNLOAD_STATE["running"] and not after_download) or not EUICC_CHANGE_LOCK.acquire(blocking=False):
            return {"ok": 0, "error": "当前正在操作 eSIM，请稍后重试"}
    res = {"ok": 0}
    restore = False
    auto_iccid = ""
    try:
        blocked = _euicc_change_block_reason(method, s_num, iccid, aid)
        if blocked:
            return {"ok": 0, "error": blocked}
        try:
            with VOWIFI_CONTROL_LOCK:
                control_version = VOWIFI_CONTROL_VERSION
                old_id = _get_live_vowifi_identity()[1] if method in ("euicc.disable", "euicc.delete") else ""
                if after_download:
                    # 不自动打断运行中的会话。服务状态无法确定时也只完成下载。
                    svc = subprocess.run(["systemctl", "is-active", VOWIFI_SERVICE], capture_output=True, text=True, timeout=4)
                    if svc.stdout.strip() not in ("inactive", "failed"):
                        vmod = _get_vowifi_module()
                        bound = (vmod.load_config() if vmod else {}).get("slot")
                        if (svc.stdout.strip() != "active" or str(bound) != str(3 - s_num)
                                or str((vmod.get_status().get("status") or {}).get("slot")) != str(3 - s_num)):
                            return {"ok": 0, "error": "VoWiFi 正使用该槽或服务状态未知"}
                else:
                    restore = _quiesce_vowifi_for_slot(s_num)
        except _VoWiFiStopError as exc:
            restore = True
            res["error"] = str(exc)
            return res
        if restore:
            res["vowifi_quiesced"] = True
        lk = AT_SLOT_LOCKS[s_num - 1]
        if not lk.acquire(timeout=20.0):
            res["error"] = f"SIM {s_num} AT 串口正忙，请稍后重试"
            return res
        try:
            # 停服或等待 AT 锁期间可能发生双卡切换。
            blocked = _euicc_change_block_reason(method, s_num, iccid, aid)
            if blocked:
                res["error"] = blocked
                return res
            if after_download and control_version != VOWIFI_CONTROL_VERSION:
                return {"ok": 0, "error": "VoWiFi 状态已改变，请手动确认"}
            if reset:
                result = mod.reset_standby_sim_slot(slot=s_num)
            else:
                kwargs = {"isdp_aid": aid, "auto_notify": bool(req_data.get("auto_notify", True)),
                          "expected_eid": str(req_data.get("eid") or "").strip()}
                if method == "euicc.delete":
                    result = mod.delete_profile(s_num, iccid, **kwargs)
                else:
                    result = mod.switch_profile_state(s_num, iccid, action=method.split(".")[1], standby_only=True, **kwargs)
            res.update(result)
            _invalidate_euicc_cache(s_num)
            if not res.get("ok"):
                if res.get("disabled") or res.get("needs_confirmation"):
                    # 无法确认原号码仍在工作时，不按旧绑定重启 VoWiFi。
                    restore = False
                return res

            # 卡操作已提交，后续探测异常也不能误拉起已切走或已停用的号码。
            if method == "euicc.enable":
                restore = False
                auto_iccid = res.get("iccid") or iccid
            elif not reset:
                restore = bool(restore and old_id and iccid and mask_iccid(iccid) != old_id)
            if not auto_reset:
                probe_sim_slot(s_num, power_sim=True, check_euicc=True)
                if method != "euicc.delete":
                    _invalidate_cellular_caches()
            ov = mod.get_full_euicc_overview(slot=s_num)
            if res.get("vowifi_quiesced") and method in ("euicc.disable", "euicc.delete") and ov.get("ok"):
                restore = any(
                    p.get("enabled") and p.get("iccid") and p["iccid"] != iccid
                    and (not old_id or mask_iccid(p["iccid"]) == old_id)
                    for p in ov.get("profiles") or []
                )
            res["overview"] = ov if auto_reset else _enrich_euicc_overview_phones(ov)
            if not auto_reset and res["overview"].get("ok"):
                EUICC_OVERVIEW_CACHE[s_num] = {"time": time.time(), "data": dict(res["overview"])}
        finally:
            lk.release()
    except Exception as exc:
        res["error"] = str(exc)
    finally:
        try:
            if restore or auto_iccid:
                _resume_euicc_vowifi(res, s_num, control_version, auto_iccid)
        finally:
            EUICC_CHANGE_LOCK.release()
    return res


def handle_euicc_api(method, req_data):
    """统一路由 Phase 2 实体 eUICC (eSIM) 扫码写卡、切号、备注与通知回执管理接口"""
    if not str(method or "").startswith("euicc."):
        return None
    req_data = req_data if isinstance(req_data, dict) else {}
    raw_slot = req_data.get("slot")
    slot = "2" if raw_slot in (None, "") else str(raw_slot).strip()  # 未指定卡槽时沿用默认卡 2
    if slot not in ("1", "2"):
        return {"ok": 0, "error": "无效的 SIM 卡槽"}
    s_num = int(slot)
    expected_eid = str(req_data.get("eid") or "").strip()
    if expected_eid and not re.fullmatch(r"[0-9]{32}", expected_eid):
        return {"ok": 0, "error": "无效的芯片 EID，请刷新卡槽"}

    if method == "euicc.overview":
        return get_euicc_overview_cached(slot=s_num, force=bool(req_data.get("force", False)))

    if method == "euicc.download_status":
        result = get_euicc_download_status()
        task = result["download"]
        if "operation_id" in req_data and (not req_data["operation_id"]
                or req_data["operation_id"] != task.get("operation_id")
                or ("slot" in req_data and s_num != task.get("slot"))):
            return {"ok": 0, "needs_confirmation": True, "error": "写卡任务不匹配，请核对号码与回执"}
        return result

    mod = _get_euicc_module()
    if mod is None:
        return {"ok": 0, "error": "mu300-euicc 管理组件尚未安装"}

    if method == "euicc.parse_lpa":
        return mod.parse_lpa_activation_code(
            req_data.get("activation_code", ""),
            req_data.get("smdp", ""),
            req_data.get("matching_id", ""),
            req_data.get("confirmation_code", ""),
        )

    if (method in ("euicc.enable", "euicc.disable", "euicc.delete", "euicc.download",
                   "euicc.notif_process", "euicc.notif_remove", "euicc.sim_reset")
            and not getattr(mod, "VERIFIED_PROFILE_WRITES", False)):
        return {"ok": 0, "error": "设备的 eSIM 组件版本过旧，请同步更新 mu300-euicc 后再操作"}
    if method in ("euicc.notif_process", "euicc.notif_remove") and req_data.get("seq", "all") in (None, ""):
        return {"ok": 0, "error": "请指定有效回执序号，或明确选择全部"}

    if method == "euicc.download":
        result = start_euicc_download_job(req_data)
        if not result.get("needs_confirmation"):
            result["accepted"] = bool(result.get("ok"))
        return result

    if method == "euicc.set_phone":
        ph_res = save_sim_card_profile({
            "iccid": req_data.get("iccid", ""),
            "phone": req_data.get("phone", ""),
            "slot": s_num,
        })
        if not ph_res.get("ok"):
            return ph_res
        _invalidate_euicc_cache(s_num)
        ov = get_euicc_overview_cached(slot=s_num, force=False)
        clean_id = re.sub(r"[^0-9A-Fa-f]", "", str(req_data.get("iccid") or "")).upper()
        saved_ph = str(((load_sim_cards_db().get("cards") or {}).get(clean_id) or {}).get("phone") or "") if clean_id else ""
        if not saved_ph and clean_id:
            saved_ph = _lookup_card_phone(_collect_card_phones(), iccid=clean_id)
        return {
            "ok": 1,
            "phone": saved_ph,
            "msg": f"已保存卡片号码: {saved_ph}" if saved_ph else "已清除手动录入的卡片号码",
            "overview": ov,
        }

    if EUICC_DOWNLOAD_STATE.get("running"):
        return {"ok": 0, "error": "当前正在下载写入新 eSIM，请等待写卡完成后再执行其他操作"}

    if method in ("euicc.enable", "euicc.disable", "euicc.delete", "euicc.sim_reset"):
        return _run_euicc_change(mod, method, s_num, req_data)

    lk = AT_SLOT_LOCKS[s_num - 1]
    if not lk.acquire(timeout=20.0):
        return {"ok": 0, "error": f"SIM {s_num} AT 串口正忙，请稍后重试"}
    try:
        if method == "euicc.nickname":
            res = mod.set_profile_nickname(s_num, req_data.get("iccid", ""), req_data.get("nickname", ""))
            _invalidate_euicc_cache(s_num)
            if res.get("ok"):
                res["overview"] = _enrich_euicc_overview_phones(mod.get_full_euicc_overview(slot=s_num))
                if res["overview"].get("ok"):
                    EUICC_OVERVIEW_CACHE[s_num] = {"time": time.time(), "data": dict(res["overview"])}
            return res

        if method == "euicc.notif_process":
            res = mod.process_notifications(
                slot=s_num,
                seq=req_data.get("seq", "all"),
                remove_after=bool(req_data.get("remove_after", True)),
                expected_eid=expected_eid,
            )
            _invalidate_euicc_cache(s_num)
            return res

        if method == "euicc.notif_remove":
            res = mod.remove_notifications(slot=s_num, seq=req_data.get("seq", "all"), expected_eid=expected_eid)
            _invalidate_euicc_cache(s_num)
            return res

        if method == "euicc.set_smdp":
            res = mod.set_default_smdp_addr(slot=s_num, smdp=req_data.get("smdp", ""))
            _invalidate_euicc_cache(s_num)
            return res
    finally:
        lk.release()

    return {"ok": 0, "error": f"未知的 eUICC 接口: {method}"}


# =========================================================================
# Phase 3: 用户态 VoWiFi (SWu IKEv2/EAP-AKA + IMS SMS-over-IP) 控制台接口
# =========================================================================
VOWIFI_BIN_CANDIDATES = (
    "/opt/mu300/bin/mu300-vowifi",
    os.path.join(os.path.dirname(BASE_DIR), "standalone", "device-runtime", "opt-mu300", "bin", "mu300-vowifi"),
    os.path.join(BASE_DIR, "..", "standalone", "device-runtime", "opt-mu300", "bin", "mu300-vowifi"),
)
VOWIFI_SERVICE = "mu300-vowifi.service"
VOWIFI_EVENTS_PATH = os.environ.get("MU300_VOWIFI_EVENTS", "/run/mu300/vowifi-events.jsonl")
_VOWIFI_MOD = None
_VOWIFI_MOD_LOCK = threading.Lock()
_PUSH_RETRY_QUEUE = None
_TG_BOT_WORKER = None
_TG_BOT_LOCK = threading.Lock()
_CELLULAR_SMS_CACHE = {"time": 0.0, "slot": 0, "data": []}
_EUICC_RESET_ATTEMPTED = set()
VOWIFI_PROBE_LOCK = threading.Lock()
VOWIFI_PROBE_STATE = {
    "running": False,
    "started_at": "",
    "finished_at": "",
    "result": None,
    "error": "",
}


def _get_vowifi_module():
    global _VOWIFI_MOD
    with _VOWIFI_MOD_LOCK:
        if _VOWIFI_MOD is not None:
            return _VOWIFI_MOD
        import importlib.machinery
        import importlib.util

        for p in VOWIFI_BIN_CANDIDATES:
            rp = os.path.abspath(p) if p else ""
            if rp and os.path.isfile(rp):
                try:
                    loader = importlib.machinery.SourceFileLoader("mu300_vowifi_mod", rp)
                    spec = importlib.util.spec_from_loader("mu300_vowifi_mod", loader)
                    mod = importlib.util.module_from_spec(spec)
                    loader.exec_module(mod)
                    _VOWIFI_MOD = mod
                    return mod
                except Exception as e:
                    print(f"[VoWiFi Loader] 加载 {rp} 失败: {e}")
        return None


def _get_vowifi_helper(mod_name):
    if _get_vowifi_module() is None:
        vowifi_lib = os.path.abspath(os.path.join(os.path.dirname(BASE_DIR), "standalone", "device-runtime", "opt-mu300", "lib"))
        if os.path.isdir(vowifi_lib) and vowifi_lib not in sys.path:
            sys.path.insert(0, vowifi_lib)
    try:
        return __import__(mod_name, fromlist=["*"])
    except Exception:
        return None


def _get_push_retry_queue():
    global _PUSH_RETRY_QUEUE
    if _PUSH_RETRY_QUEUE is not None:
        return _PUSH_RETRY_QUEUE
    extra_mod = _get_vowifi_helper("vowifi.push_extra")
    if extra_mod:
        _PUSH_RETRY_QUEUE = extra_mod.PushReliabilityQueue()
    return _PUSH_RETRY_QUEUE


def _drain_push_retry_queue(force_all=False):
    q = _get_push_retry_queue()
    if not q or not _PUSH_RETRY_LOCK.acquire(blocking=False):
        return 0
    attempted = 0
    try:
        for item in q.due_items(include_future=bool(force_all)):
            category = item.get("category") or "sms"
            meta = item.get("meta") or {}
            if item.get("otp_code") and time.time() - float(item.get("created_at") or 0) >= 300:
                q.mark_result(item["id"], True)
                continue
            if meta.get("source") == "vowifi" and meta.get("voice_msg_id"):
                mod = _get_vowifi_module()
                if not mod:
                    continue
                if not any(m.get("id") == meta["voice_msg_id"] for m in mod.load_messages(500)):
                    q.mark_result(item["id"], True)
                    continue
            if not _push_allowed(load_comm_push_conf(), category, meta):
                continue
            if category == "keepalive":
                store = _get_vowifi_helper("vowifi.sms_store")
                if not store or not store.ack_keepalive_alert(meta, check_only=True):
                    q.mark_result(item["id"], True)
                    continue
            r = dispatch_comm_push(
                item.get("title") or "重试通知", item.get("body") or "",
                category=category, otp_code=item.get("otp_code") or "", meta=meta,
                _from_retry=True, only_channel=item.get("channel"), _target=item.get("target") or "",
            )
            if r.get("skipped") and not r.get("blocked_keyword"):
                continue
            # 整条任务已投递，失败目标独立入队，不能再次全量重发。
            done = bool(r.get("ok") or r.get("blocked_keyword") or (r.get("targets") and not item.get("target")))
            q.mark_result(item["id"], done, error=r.get("summary") or r.get("error") or "")
            attempted += 1
        return attempted
    finally:
        _PUSH_RETRY_LOCK.release()


def _sync_tg_bot_worker():
    global _TG_BOT_WORKER
    cfg = load_comm_push_conf()
    want = bool(cfg.get("tg_bot_enabled") and str(cfg.get("tg_bot_token") or "").strip() and str(cfg.get("tg_chat_id") or "").strip())
    with _TG_BOT_LOCK:
        if not want and _TG_BOT_WORKER is None:
            return
        if _TG_BOT_WORKER is None:
            bot_mod = _get_vowifi_helper("vowifi.tg_bot")
            if bot_mod is None:
                return
            _TG_BOT_WORKER = bot_mod.TelegramBotWorker(
                get_config_cb=load_comm_push_conf,
                get_status_cb=lambda: handle_vowifi_api("vowifi.status", {}),
                list_sms_cb=lambda n=5: handle_vowifi_api("vowifi.inbox", {"include_cellular": True}) or {},
                send_sms_cb=lambda to, txt: handle_vowifi_api("vowifi.send_sms", {"to": to, "text": txt}),
                control_vowifi_cb=lambda act: handle_vowifi_api("vowifi.status" if act == "status" else f"vowifi.{act}", {}),
                list_esim_cb=lambda: get_euicc_overview_cached(slot=2),
                enable_esim_cb=lambda iccid, aid="": handle_euicc_api("euicc.enable", {"slot": 2, "iccid": iccid, "isdp_aid": aid}),
                list_keepalive_cb=_list_keepalive_enriched,
            )
        _TG_BOT_WORKER.sync_state()


def _get_tg_bot_worker_state():
    cfg = load_comm_push_conf()
    if _TG_BOT_WORKER is not None:
        return _TG_BOT_WORKER.get_state()
    tok = str(cfg.get("tg_bot_token") or "").strip()
    chat = str(cfg.get("tg_chat_id") or "").strip()
    return {
        "enabled": bool(cfg.get("tg_bot_enabled", False)),
        "configured": bool(cfg.get("tg_bot_enabled") and tok and chat),
        "running": False,
        "last_poll_at": "",
        "last_error": "",
        "handled_count": 0,
    }


def _collect_card_labels(mod):
    labels = {"slot:1": "SIM 1", "slot:2": "SIM 2"}
    ov = (EUICC_OVERVIEW_CACHE.get(2) or {}).get("data") or {}
    for p in (ov.get("profiles") or []):
        lbl = str(p.get("nickname") or p.get("provider") or p.get("profile_name") or "").strip()
        if not lbl:
            continue
        im = str(p.get("iccid_masked") or "").strip()
        if im:
            labels[im] = lbl
        iccid_clean = re.sub(r"[^0-9A-Fa-f]", "", str(p.get("iccid") or "")).upper()
        if len(iccid_clean) >= 4:
            labels[iccid_clean[-4:]] = lbl
    for k_id, rec in ((load_sim_cards_db().get("cards") or {}).items()):
        if not isinstance(rec, dict):
            continue
        lbl = str(rec.get("nickname") or rec.get("operator") or "").strip()
        iccid_raw = str(rec.get("iccid") or k_id or "").strip()
        if lbl and iccid_raw:
            labels[mask_iccid(iccid_raw)] = lbl
            iccid_clean = re.sub(r"[^0-9A-Fa-f]", "", iccid_raw).upper()
            if len(iccid_clean) >= 4:
                labels.setdefault(iccid_clean[-4:], lbl)
    try:
        san_pol = (mod.sanitize_config(mod.load_config()).get("card_policies") or {})
        for disp_k, pol in san_pol.items():
            lbl = str((pol or {}).get("label") or "").strip()
            if lbl:
                labels.setdefault(disp_k.split("#", 1)[0], lbl)
                suf = str((pol or {}).get("iccid_suffix") or "").strip()
                if suf:
                    labels.setdefault(suf, lbl)
    except Exception:
        pass
    return labels


def _build_unified_inbox(mod, req_data):
    store_mod = _get_vowifi_helper("vowifi.sms_store")
    if store_mod is None:
        msgs = mod.load_messages(int(req_data.get("limit") or 50))
        return {"ok": 1, "total_unread": 0, "count": len(msgs), "thread_count": 0, "cards": [], "threads": [], "items": msgs, "messages": msgs}

    vowifi_msgs = mod.load_messages(500)
    cellular_msgs = []
    cellular_ok = True
    if req_data.get("include_cellular", True):
        now = time.time()
        active_slot = get_active_sim_slot_idx() + 1
        force_cell = bool(req_data.get("force_cellular", False))
        if not force_cell and _CELLULAR_SMS_CACHE["slot"] == active_slot and (now - _CELLULAR_SMS_CACHE["time"] < 20.0):
            cellular_msgs = list(_CELLULAR_SMS_CACHE["data"])
        else:
            try:
                slot_cache = load_sim_slot_cache()
                cur_iccid = str((slot_cache.get(str(active_slot - 1)) or {}).get("iccid") or "")
                iccid_m = mask_iccid(cur_iccid) if cur_iccid else ""
                sms_res = list_slot_sms(active_slot)
                if sms_res.get("ok"):
                    for m in (sms_res.get("messages") or []):
                        item = dict(m)
                        item.setdefault("direction", "inbound")
                        item.setdefault("kind", "sms")
                        item["channel"] = "cellular"
                        item["slot"] = active_slot
                        if iccid_m and not item.get("iccid_masked"):
                            item["iccid_masked"] = iccid_m
                        item.setdefault("unread", False)
                        cellular_msgs.append(item)
                    _CELLULAR_SMS_CACHE.update({"time": now, "slot": active_slot, "data": list(cellular_msgs)})
                else:
                    cellular_ok = False
            except Exception:
                cellular_ok = False

    labels = _collect_card_labels(mod)
    phones = _collect_card_phones(mod)
    grouped = store_mod.merge_and_group_threads(
        vowifi_msgs,
        cellular_msgs=cellular_msgs,
        card_labels=labels,
        channel=str(req_data.get("channel") or "all"),
        card=str(req_data.get("card") or ""),
        query=str(req_data.get("query") or ""),
        kind=str(req_data.get("kind") or "all"),
    )
    for obj in (grouped.get("items") or []):
        if isinstance(obj, dict):
            obj["card_phone"] = _lookup_card_phone(phones, iccid_masked=obj.get("iccid_masked", ""))
    for obj in (grouped.get("threads") or []):
        if isinstance(obj, dict):
            obj["card_phone"] = _lookup_card_phone(phones, iccid_masked=obj.get("iccid_masked", ""))
            for sub_m in (obj.get("messages") or []):
                if isinstance(sub_m, dict) and not sub_m.get("card_phone"):
                    sub_m["card_phone"] = obj["card_phone"]
    for obj in (grouped.get("cards") or []):
        if isinstance(obj, dict):
            obj["card_phone"] = _lookup_card_phone(phones, iccid_masked=obj.get("iccid_masked", ""))
    grouped["cellular_ok"] = cellular_ok
    grouped["messages"] = grouped["items"][: max(1, int(req_data.get("limit") or 100))]
    return grouped


def _systemctl_flag(args):
    try:
        proc = subprocess.run(["systemctl", *args, VOWIFI_SERVICE], capture_output=True, text=True, timeout=4)
        return proc.returncode == 0
    except Exception:
        return False


def _list_keepalive_enriched():
    store_mod = _get_vowifi_helper("vowifi.sms_store")
    if store_mod is None:
        return []
    phones = _collect_card_phones()
    out = []
    for it in (store_mod.list_keepalive() or []):
        row = dict(it)
        row["phone"] = _lookup_card_phone(phones, iccid_masked=row.get("iccid_masked", ""))
        out.append(row)
    return out


def _drain_vowifi_push_events():
    ev_path = VOWIFI_EVENTS_PATH
    if not ev_path or not os.path.exists(ev_path):
        return
    drain_path = f"{ev_path}.draining.{os.getpid()}"
    try:
        os.replace(ev_path, drain_path)
    except OSError:
        return
    try:
        with open(drain_path, "r", encoding="utf-8", errors="ignore") as f:
            lines = [ln.strip() for ln in f.read().splitlines() if ln.strip()]
    except OSError:
        lines = []
    finally:
        try:
            os.remove(drain_path)
        except OSError:
            pass
    if not lines:
        return
    p_cfg = load_comm_push_conf()
    mod = _get_vowifi_module()
    phones = _collect_card_phones(mod)
    labels = _collect_card_labels(mod) if mod else {"slot:1": "SIM 1", "slot:2": "SIM 2"}
    live_msisdn, live_im, live_carrier, _ = _get_live_vowifi_identity(mod)
    for ln in lines:
        try:
            ev = json.loads(ln)
        except Exception:
            continue
        cat = str(ev.get("category") or "sms")
        if cat in ("sms", "call") and (not mod or not mod.load_config().get("push_calls" if cat == "call" else "push_sms", True)):
            continue
        if ev.get("voice_msg_id") and not any(m.get("id") == ev["voice_msg_id"] for m in mod.load_messages(500)):
            continue
        title = str(ev.get("title") or "VoWiFi 通知")
        body = str(ev.get("body") or "")
        otp = str(ev.get("otp_code") or "")
        record_comm_event(cat, title, body.splitlines()[0] if body else title, ok=True)
        if not p_cfg.get("enabled"):
            continue
        if cat == "sms" and not p_cfg.get("push_sms", True):
            continue
        if cat == "call" and not p_cfg.get("push_calls", True):
            continue
        ev_meta = dict(ev, source="vowifi")
        ev_im = str(ev_meta.get("iccid_masked") or "").strip()
        if not ev_im and int(ev_meta.get("slot") or 0) == 2 and live_im:
            ev_im = live_im
        ev_ph = _lookup_card_phone(phones, iccid_masked=ev_im) or (live_msisdn if int(ev_meta.get("slot") or 0) in (0, 2) else "")
        ev_lbl = str(labels.get(ev_im) or labels.get(f"slot:{ev_meta.get('slot', 2)}") or live_carrier or "").strip()
        if ev_ph and not ev_meta.get("card_phone"):
            ev_meta["card_phone"] = ev_ph
        if ev_lbl and not ev_meta.get("card_label"):
            ev_meta["card_label"] = ev_lbl
        dispatch_comm_push(title, body, category=cat, otp_code=otp, meta=ev_meta, _background=True)


def _get_vowifi_full_status(mod):
    res = mod.get_status()
    res["service_active"] = _systemctl_flag(["is-active", "--quiet"])
    res["service_enabled"] = _systemctl_flag(["is-enabled", "--quiet"])
    st = res.get("status") if isinstance(res.get("status"), dict) else {}
    if st.get("msisdn"):
        _sync_vowifi_msisdn_to_cards_db(st.get("msisdn"), iccid_masked=st.get("iccid_masked") or "")
    cfg = res.get("config")
    if isinstance(cfg, dict) and isinstance(cfg.get("card_policies"), dict) and cfg["card_policies"]:
        phones = _collect_card_phones(mod)
        pol_out = {}
        for disp_k, pol in cfg["card_policies"].items():
            if isinstance(pol, dict):
                p_copy = dict(pol)
                im_part = disp_k.split("#", 1)[0]
                ph = _lookup_card_phone(phones, iccid_masked=im_part) or str(p_copy.get("phone") or "")
                if ph:
                    p_copy["phone"] = ph
                pol_out[disp_k] = p_copy
            else:
                pol_out[disp_k] = pol
        cfg["card_policies"] = pol_out
    with VOWIFI_PROBE_LOCK:
        res["probe"] = dict(VOWIFI_PROBE_STATE)
    return res


_VOWIFI_SMS_LOCK = threading.Lock()
_VOWIFI_SMS_OPS = {}


def _send_vowifi_sms_once(mod, req, to, text):
    op = req.get("operation_id", "")
    query = bool(req.get("query_only"))
    if not isinstance(op, str) or ((op or query) and not re.fullmatch(r"[A-Za-z0-9_-]{8,80}", op)):
        return {"ok": 0, "error": "无效的短信操作编号"}
    unknown = {"ok": 0, "pending": True, "delivery_status": "unknown",
               "error": "短信可能已部分或全部提交，请核对收件方，勿重复发送"}
    # 查询必须用独立命令，旧引擎会忽略 send_sms 携带的 query_only 并再次发送。
    payload = {"cmd": "sms_status" if query else "send_sms", "to": to, "text": text}
    if op:
        payload["operation_id"] = op
        fp = hashlib.sha256(json.dumps([to, text]).encode()).digest()
        with _VOWIFI_SMS_LOCK:
            now = time.monotonic()
            for key, entry in list(_VOWIFI_SMS_OPS.items()):
                if not entry["busy"] and entry["expires"] <= now:
                    del _VOWIFI_SMS_OPS[key]
            entry = _VOWIFI_SMS_OPS.get(op)
            if entry:
                if entry["fp"] != fp:
                    return {"ok": 0, "error": "短信操作编号与内容不匹配"}
                if entry["busy"] or not (query and entry["result"].get("pending")):
                    return dict(entry["result"])
            elif len(_VOWIFI_SMS_OPS) >= 256:
                return unknown if query else {"ok": 0, "error": "发送操作过多，请稍后重试"}
            else:
                entry = _VOWIFI_SMS_OPS[op] = {"fp": fp, "result": unknown}
            entry["busy"] = True
    try:
        result = mod.send_ctl_command(payload, timeout=5.0 if query else 32.0)
    except Exception:
        result = None
    if not isinstance(result, dict) or (not result.get("ok") and (
            result.get("pending") or result.get("delivery_status") == "unknown" or
            (query and result.get("delivery_status") != "failed") or
            not result.get("error") or re.search(
                r"timed? ?out|超时|未返回有效响应|connection reset|broken pipe|no response|"
                r"expecting value|unterminated string|SIP.*\b(?:408|504)\b", str(result["error"]), re.I))):
        result = unknown
    if op:
        with _VOWIFI_SMS_LOCK:
            entry.update(busy=False, result=dict(result), expires=time.monotonic() + 600)
    return result


def handle_vowifi_api(method, req_data):
    """统一路由 Phase 3 VoWiFi 隧道、预检探活、配置与短信接口"""
    if not str(method or "").startswith("vowifi."):
        return None
    req_data = req_data if isinstance(req_data, dict) else {}
    mod = _get_vowifi_module()
    if mod is None:
        return {"ok": 0, "error": "mu300-vowifi 组件尚未安装"}

    if method == "vowifi.status":
        return _get_vowifi_full_status(mod)

    if method == "vowifi.probe_status":
        with VOWIFI_PROBE_LOCK:
            return {"ok": 1, "probe": dict(VOWIFI_PROBE_STATE)}

    if method == "vowifi.config_set":
        try:
            saved = mod.validate_and_save_config(req_data)
            if "autostart" in req_data and isinstance(req_data["autostart"], bool):
                act = "enable" if req_data["autostart"] else "disable"
                proc = subprocess.run(["systemctl", act, VOWIFI_SERVICE], capture_output=True, text=True, timeout=6)
                if proc.returncode:
                    return {"ok": 0, "error": "配置文件已保存，但开机启动设置失败，请重试"}
            res = _get_vowifi_full_status(mod)
            res["config"] = mod.sanitize_config(saved)
            res["msg"] = "VoWiFi 配置已保存"
            return res
        except Exception as exc:
            return {"ok": 0, "error": str(exc)}

    if method == "vowifi.sim_check":
        cfg = mod.load_config()
        s_num = 1 if int(req_data.get("slot") or cfg.get("slot") or 2) == 1 else 2
        lk = AT_SLOT_LOCKS[s_num - 1]
        if not lk.acquire(timeout=15.0):
            return {"ok": 0, "error": f"SIM {s_num} AT 串口正忙，请稍后重试"}
        try:
            prof = mod.read_sim_ims_profile(slot=s_num, preset_hint=cfg.get("preset") or "vodafone_nl")
            return mod.sanitize_sim_profile(prof)
        finally:
            lk.release()

    if method == "vowifi.probe":
        try:
            cfg = mod.load_config()
            explicit_preset = str(req_data.get("preset") or "").strip().lower()
            preset_id = explicit_preset or str(cfg.get("preset") or "vodafone_nl")
            preset = mod.get_preset(preset_id)
            use_preset_defaults = bool(explicit_preset and explicit_preset != str(cfg.get("preset") or "").strip().lower())
            req_host = str(req_data.get("host") or "").strip()
            if req_host:
                host = req_host
            elif use_preset_defaults and preset.get("epdg_host"):
                host = preset["epdg_host"]
            else:
                host = str(cfg.get("epdg_host") or preset.get("epdg_host") or "").strip()
            if not host:
                return {"ok": 0, "error": "缺少目标 ePDG 域名或 IP"}
            modes = req_data.get("modes") or ["default", "direct"]
            if cfg.get("socks5_host") and "socks5" not in modes:
                modes = list(modes) + ["socks5"]
            raw_ports = req_data.get("ports", [cfg.get("epdg_port", 500), 4500])
            if not isinstance(raw_ports, (list, tuple)) or not raw_ports:
                raise ValueError("ePDG 端口列表无效")
            ports = [int(str(port)) for port in raw_ports]
            if any(not 1 <= port <= 65535 for port in ports):
                raise ValueError("ePDG 端口必须在 1~65535 之间")
            dh = int(str(req_data.get("dh_group", cfg.get("dh_group", 14))))
            if dh not in (2, 5, 14, 15, 16, 19, 20, 21):  # 与 lib/vowifi/presets.py 的 _ALLOWED_DH_GROUPS 保持一致
                raise ValueError("DH 组仅支持 2 / 5 / 14 / 15 / 16 / 19 / 20 / 21")
            fam = str(req_data.get("ip_family") or cfg.get("ip_family") or "ipv4")
            tout = float(str(req_data.get("timeout", 2.5)))
            if not 0 < tout <= 30:
                raise ValueError("探活超时必须大于 0 且不超过 30 秒")
        except (ValueError, TypeError, OverflowError) as exc:
            return {"ok": 0, "error": f"ePDG 探活参数无效：{exc}"}

        def _probe_failed(exc):
            with VOWIFI_PROBE_LOCK:
                VOWIFI_PROBE_STATE.update({
                    "running": False,
                    "finished_at": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "result": None,
                    "error": str(exc),
                })

        def _probe_worker():
            try:
                pr = mod.probe_epdg(host=host, route_modes=modes, ports=ports, family=fam, dh_group=dh, timeout=tout, socks5_cfg=cfg)
                with VOWIFI_PROBE_LOCK:
                    VOWIFI_PROBE_STATE.update({
                        "running": False,
                        "finished_at": time.strftime("%Y-%m-%d %H:%M:%S"),
                        "result": pr,
                        "error": "",
                    })
            except Exception as exc:
                _probe_failed(exc)

        with VOWIFI_PROBE_LOCK:
            if VOWIFI_PROBE_STATE.get("running"):
                return {"ok": 0, "error": "ePDG 探活任务正在运行中，请稍候", "probe": dict(VOWIFI_PROBE_STATE)}
            VOWIFI_PROBE_STATE.update({
                "running": True,
                "started_at": time.strftime("%Y-%m-%d %H:%M:%S"),
                "finished_at": "",
                "result": None,
                "error": "",
            })
        try:
            threading.Thread(target=_probe_worker, name="vowifi-probe", daemon=True).start()
        except Exception as exc:
            _probe_failed(exc)
            return {"ok": 0, "error": f"ePDG 探活线程启动失败：{exc}"}
        return {"ok": 1, "started": True, "host": host, "probe": dict(VOWIFI_PROBE_STATE)}

    if method in ("vowifi.start", "vowifi.stop", "vowifi.restart"):
        global VOWIFI_CONTROL_VERSION
        act = method.split(".", 1)[1]
        if act in ("start", "restart") and EUICC_DOWNLOAD_STATE.get("running"):
            return {"ok": 0, "error": "当前正在写入 eSIM，请等待写卡完成后再启动 VoWiFi"}
        with VOWIFI_CONTROL_LOCK:
            VOWIFI_CONTROL_VERSION += 1
            err = _euicc_vowifi_command(act)
        if err:
            return {"ok": 0, "error": err}
        time.sleep(0.6)
        res = _get_vowifi_full_status(mod)
        act_cn = {"start": "已启动 VoWiFi 服务", "stop": "已停止 VoWiFi 服务", "restart": "已重启 VoWiFi 服务"}[act]
        res["msg"] = act_cn
        return res

    if method == "vowifi.reregister":
        return mod.send_ctl_command({"cmd": "reregister"}, timeout=6.0)

    if method in ("vowifi.send_sms", "vowifi.sms_status"):
        if method == "vowifi.sms_status":
            req_data = dict(req_data, query_only=True)
        to_num = str(req_data.get("to") or "").strip()
        text = str(req_data.get("text") or "").strip()
        if not re.fullmatch(r"\+?[0-9]{3,20}", to_num):
            return {"ok": 0, "error": "收件号码格式不合法（例：+31612345678）"}
        if not (1 <= len(text) <= 600):
            return {"ok": 0, "error": "短信内容长度需在 1~600 字之间"}
        return _send_vowifi_sms_once(mod, req_data, to_num, text)

    if method == "vowifi.ussd":
        act = str(req_data.get("action") or "send").strip().lower()
        code = str(req_data.get("code") or "").strip()
        if act not in ("send", "reply", "close"):
            return {"ok": 0, "error": f"不支持的 USSI 操作: {act}"}
        if act != "close":
            if not (1 <= len(code) <= 64) or any(ord(c) < 0x20 or ord(c) > 0x7E for c in code):
                return {"ok": 0, "error": "USSI 指令需为 1~64 位可见 ASCII 字符（例：*#100#）"}
        return mod.send_ussd(code, action=act)

    if method == "vowifi.entitlement":
        return mod.check_entitlement()

    if method == "vowifi.call":
        act = str(req_data.get("action") or "").strip().lower()
        to_num = str(req_data.get("to") or "").strip()
        digits = str(req_data.get("digits") or "").strip()
        if act not in ("dial", "answer", "reject", "hangup", "dtmf"):
            return {"ok": 0, "error": f"不支持的通话信令操作: {act}"}
        if act == "dial" and not re.fullmatch(r"\+?[0-9*#]{2,24}", to_num):
            return {"ok": 0, "error": "被叫号码格式不合法（仅允许 + 与数字/*/#，长度 2~24）"}
        if act == "dtmf" and not re.fullmatch(r"[0-9*#A-Da-d]{1,16}", digits):
            return {"ok": 0, "error": "DTMF 按键需为 1~16 位 0-9/*/#/A-D"}
        call_id = str(req_data.get("call_id") or "")
        if (act == "dial" and call_id) or (act != "dial" and not re.fullmatch(r"[a-f0-9]{32}", call_id)):
            return {"ok": 0, "error": "请刷新通话状态后重试"}
        return mod.control_call(act, to=to_num, digits=digits, call_id=call_id)

    if method == "vowifi.audio":
        action = req_data.get("action")
        cid = str(req_data.get("call_id") or "")
        sid = str(req_data.get("stream_id") or "")
        if action not in ("open", "exchange", "close") or not all(
                re.fullmatch(r"[a-f0-9]{32}", ident) for ident in (cid, sid)):
            return {"ok": 0, "error": "通话或音频会话无效"}
        pcm = req_data.get("pcm", "")
        if not isinstance(pcm, str) or len(pcm) > 8536 or not re.fullmatch(r"[A-Za-z0-9+/]*={0,2}", pcm):
            return {"ok": 0, "error": "音频数据无效"}
        return mod.send_ctl_command({"cmd": "audio", "action": action, "call_id": cid,
                                     "stream_id": sid, "pcm": pcm}, timeout=2.0)

    if method == "vowifi.voice_arm":
        sec = int(req_data.get("seconds") or 300)
        ctl = mod.arm_voice_otp(sec)
        if not ctl.get("ok"):
            return ctl
        res = _get_vowifi_full_status(mod)
        res["voice_otp_until"] = ctl.get("voice_otp_until", 0)
        res["remaining_sec"] = ctl.get("remaining_sec", 0)
        res["msg"] = ctl.get("msg") or "已开启语音验证码接听窗口"
        return res

    if method == "vowifi.voice_disarm":
        ctl = mod.disarm_voice_otp()
        res = _get_vowifi_full_status(mod)
        if not ctl.get("ok") or (res.get("status") or {}).get("voice_otp_armed") is not False:
            res.update(ok=0, error="未确认接听窗口已关闭，请重新检查状态。" + (ctl.get("error") or ""))
            return res
        res["msg"] = ctl.get("msg") or "已关闭语音接听窗口"
        return res

    if method == "vowifi.gemini_test":
        return mod.test_gemini_config(req_data)

    if method == "vowifi.voice_retranscribe":
        msg_id = str(req_data.get("id") or "").strip()
        target_lang = str(req_data.get("target_lang") or "").strip()
        return mod.retranscribe_voice_message(msg_id, target_lang=target_lang)

    if method == "vowifi.messages":
        limit = int(req_data.get("limit") or 50)
        try:
            return {"ok": 1, "messages": mod.load_messages(limit)}
        except (OSError, ValueError):
            return {"ok": 0, "error": "消息历史无法读取，已保留原文件，请先备份并核对格式"}

    if method == "vowifi.messages_clear":
        delete_audio = req_data.get("delete_audio") is True
        try:
            mod.clear_messages(delete_audio=delete_audio)
        except (OSError, ValueError) as exc:
            return {"ok": 0, "error": f"未能清空记录，请刷新核对：{exc}"}
        return {"ok": 1, "messages": [], "msg": "已清空 VoWiFi 消息记录" + ("及关联录音" if delete_audio else "，已保留录音缓存")}

    if method == "vowifi.policy_save":
        try:
            cfg_patch = req_data.get("config") if isinstance(req_data.get("config"), dict) else None
            if cfg_patch:
                mod.validate_and_save_config(cfg_patch)
            cur_cfg = mod.load_config()
            s_num = 1 if int(req_data.get("slot") or cur_cfg.get("slot") or 2) == 1 else 2
            iccid_val = str(req_data.get("iccid") or "").strip()
            label_val = str(req_data.get("label") or "").strip()
            if not iccid_val:
                ov = (EUICC_OVERVIEW_CACHE.get(s_num) or {}).get("data") or {}
                for p in (ov.get("profiles") or []):
                    if p.get("enabled") and p.get("iccid"):
                        iccid_val = str(p["iccid"])
                        if not label_val:
                            label_val = str(p.get("nickname") or p.get("provider") or p.get("profile_name") or "").strip()
                        break
            if not iccid_val:
                lk = AT_SLOT_LOCKS[s_num - 1]
                if not lk.acquire(timeout=15.0):
                    return {"ok": 0, "error": f"SIM {s_num} AT 串口正忙，无法读取当前卡 ICCID"}
                try:
                    prof = mod.read_sim_ims_profile(slot=s_num, preset_hint=cur_cfg.get("preset") or "vodafone_nl")
                    iccid_val = str((prof.get("_internal") or {}).get("iccid") or "")
                finally:
                    lk.release()
            if not iccid_val:
                return {"ok": 0, "error": f"未能识别 SIM {s_num} 当前卡片 ICCID"}
            saved = mod.save_card_policy(iccid_val, label=label_val)
            res = _get_vowifi_full_status(mod)
            res["config"] = mod.sanitize_config(saved)
            res["msg"] = f"已保存当前卡专属 VoWiFi 策略 ({label_val or mod.mask_iccid(iccid_val)})"
            return res
        except Exception as exc:
            return {"ok": 0, "error": str(exc)}

    if method == "vowifi.policy_delete":
        key_val = str(req_data.get("key") or req_data.get("iccid") or "").strip()
        try:
            saved = mod.delete_card_policy(key_val)
            res = _get_vowifi_full_status(mod)
            res["config"] = mod.sanitize_config(saved)
            res["msg"] = "已移除该卡专属 VoWiFi 策略"
            return res
        except Exception as exc:
            return {"ok": 0, "error": str(exc)}

    if method == "vowifi.inbox":
        try:
            return _build_unified_inbox(mod, req_data)
        except (OSError, ValueError):
            return {"ok": 0, "error": "消息历史无法读取，已保留原文件，请先备份并核对格式"}

    if method == "vowifi.mark_read":
        store_mod = _get_vowifi_helper("vowifi.sms_store")
        if store_mod is None:
            return {"ok": 1, "marked": 0}
        cnt = store_mod.mark_messages_read(
            path=mod.MESSAGES_FILE,
            peer=str(req_data.get("peer") or ""),
            iccid_masked=str(req_data.get("iccid_masked") or ""),
            ids=req_data.get("ids"),
            mark_all=bool(req_data.get("all")),
        )
        return {"ok": 1, "marked": cnt}

    if method == "vowifi.export_messages":
        store_mod = _get_vowifi_helper("vowifi.sms_store")
        if store_mod is None:
            return {"ok": 0, "error": "短信导出组件未就绪"}
        try:
            inbox = _build_unified_inbox(mod, req_data)
            fmt = str(req_data.get("format") or "html").strip().lower()
            return store_mod.export_messages_payload(inbox.get("items") or [], fmt=fmt)
        except Exception as exc:
            return {"ok": 0, "error": str(exc)}

    if method == "vowifi.keepalive_list":
        return {"ok": 1, "items": _list_keepalive_enriched()}

    if method == "vowifi.keepalive_set":
        store_mod = _get_vowifi_helper("vowifi.sms_store")
        if store_mod is None:
            return {"ok": 0, "error": "保号提醒组件未就绪"}
        try:
            store_mod.set_keepalive(
                identifier=str(req_data.get("iccid") or req_data.get("key") or ""),
                label=str(req_data.get("label") or ""),
                cycle_days=int(req_data.get("cycle_days") or 180),
                last_activity=str(req_data.get("last_activity") or ""),
                note=str(req_data.get("note") or ""),
                enabled=bool(req_data.get("enabled", True)),
            )
            return {"ok": 1, "items": _list_keepalive_enriched(), "msg": "保号周期提醒已保存"}
        except Exception as exc:
            return {"ok": 0, "error": str(exc)}

    if method == "vowifi.keepalive_touch":
        store_mod = _get_vowifi_helper("vowifi.sms_store")
        if store_mod is None:
            return {"ok": 0, "error": "保号提醒组件未就绪"}
        ident = str(req_data.get("iccid") or req_data.get("key") or "").strip()
        ok_t = store_mod.touch_keepalive(ident, activity_date=str(req_data.get("last_activity") or ""), note=str(req_data.get("note") or ""))
        if not ok_t:
            return {"ok": 0, "error": "请先为该卡设置保号周期"}
        return {"ok": 1, "items": _list_keepalive_enriched(), "msg": "已更新最近保号活跃日期"}

    if method == "vowifi.bot_status":
        return {"ok": 1, "bot": _get_tg_bot_worker_state()}

    return {"ok": 0, "error": f"未知的 VoWiFi 接口: {method}"}
