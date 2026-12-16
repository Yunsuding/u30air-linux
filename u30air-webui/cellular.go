package main

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func init() {
	registerBackend("sim", simAPI, simStart)
	registerCLI("mu300-euicc", euCLI)
}

func simAPI(method string, q M) M {
	if strings.HasPrefix(method, "euicc.") {
		res := euAPI(method, q)
		if method == "euicc.overview" && res != nil {
			res["sim2_standby"] = simStandbyStatus()
		}
		return res
	}
	switch method {
	case "sim.standby_set":
		return simStandbySet(q)
	case "radio.set", "voice.set", "data.set", "at.send":
		if simStandbyProtected() && (method == "at.send" || simSlot(q, 1) != 1 || (method == "data.set" && simActive() != 1)) {
			return failure(standbyBlocked)
		}
	case "_at_read":
		slot := simSlot(q, 0)
		if slot == 0 || slot != simActive() {
			return failure("活动槽已变化")
		}
		text, e := simAT(slot, str(q["cmd"]), 3, 3)
		if e != nil {
			return failure(e.Error())
		}
		return M{"ok": 1, "text": text}
	case "sim.overview":
		return simOverview(truth(q["refresh"]))
	case "sim.enable_live", "sim.probe_slot", "sim.set", "sim.select":
		if !simChangeLock.TryLock() {
			return failure("正在切卡或操作 eSIM，请稍后重试")
		}
		defer simChangeLock.Unlock()
		if simStandbyProtected() {
			return failure(standbyBlocked)
		}
		if method == "sim.set" || method == "sim.select" {
			if simVoiceBusy() {
				return failure("通话或自动接听窗口内不能更改卡槽")
			}
			return muAPI("sim.select", q)
		}
		if method == "sim.probe_slot" {
			targetSlot := simSlot(q, 2)
			euCachePut(targetSlot, nil)
			return simProbe(targetSlot, simOpt(q, "power_sim", true), simOpt(q, "check_euicc", true))
		}
		if err := simLiveBrokers(true); err != nil {
			return failure("双卡守护通道未就绪")
		}
		return M{"ok": 1, "msg": "双卡在线热切守护已就绪", "overview": simOverview(false)}
	case "sim.switch":
		return simBegin(q, false, "manual")
	case "sim.switch_status":
		return simStatus()
	case "sim.flash_switch":
		return simBegin(q, true, "manual")
	case "sim.flash_cancel":
		simState.Lock()
		if simState.cancel != nil {
			simState.cancel()
		}
		simState.Unlock()
		return M{"ok": 1, "msg": "已发送提前切回指令，正在恢复主流量卡"}
	case "sim.card_save":
		return simSaveCard(q)
	}
	return nil
}
func simAPN(slot int) M {
	path := "/etc/mu300/mobile-data.conf"
	if slot == 2 {
		path = "/etc/mu300/mobile-data-sim2.conf"
	}
	c := simConf(path)
	return M{"apn": c["MU300_APN"], "pdp": simFirst(c["MU300_PDP_TYPE"], "IPV4V6"), "auth": simFirst(c["MU300_APN_AUTH"], "none"),
		"user": c["MU300_APN_USER"], "password_set": c["MU300_APN_PASSWORD"] != "", "roaming": truth(simFirst(c["MU300_DATA_ROAMING"], "1"))}
}
func simOverview(refresh bool) M {
	info := obj(muAPI("sim.get", nil)["sim"])
	radio := obj(muAPI("radio.get", nil)["radio"])
	voice := arr(obj(muAPI("voice.get", nil)["voice"])["slots"])
	enabled := arr(radio["enabled"])
	active := simActive()
	boot := num(info["default"], active)
	cache := simSlotCache()
	prev := obj(cache[strconv.Itoa(active-1)])
	if active > 0 && (refresh || str(prev["iccid"]) == "") && !euSwitchBusy(pathFor) && simChangeLock.TryLock() {
		simProbe(active, false, prev["probed_at"] == nil)
		simChangeLock.Unlock()
		cache = simSlotCache()
	}
	phones := simCardPhones()
	cards := obj(simCardDB()["cards"])
	standby := simStandbyStatus()
	slots := []M{}
	for i := 0; i < 2; i++ {
		idx, slot := strconv.Itoa(i), i+1
		rec := obj(cache[idx])
		cid := str(rec["iccid"])
		profile := obj(cards[cid])
		masked := simMaskICCID(cid)
		label, dir := "外置 Nano 卡槽 (SIM 1)", cellBrokerDir(slot)
		if slot == 2 {
			label = "内置/改装小卡槽 (SIM 2)"
		}
		isActive := slot == active
		var usage M
		pin, fun := simFirst(rec["cpin"], "UNPROBED"), num(rec["cfun"], 0)
		if isActive {
			usage = simSlotSummary(slot, simLiveTraffic(false))
			pin = simFirst(rec["cpin"], "READY")
			fun = 1
		} else {
			usage = simArchiveSummary(cid, time.Now())
		}
		if slot == 2 && truth(standby["active"]) {
			fun = -1
			switch standby["radio"] {
			case "on":
				fun = 1
			case "off":
				fun = 0
			}
		}
		v := M{}
		if len(voice) > i {
			v = obj(voice[i])
		}
		p := M{"nickname": str(profile["nickname"]), "phone": simFirst(profile["phone"], phones[cid]),
			"traffic_pending": arr(profile["traffic_pending"]), "traffic_archive_pending": truth(profile["traffic_archive_pending"]),
			"carrier_custom": str(profile["carrier_custom"]), "notes": str(profile["notes"]), "reset_day": num(profile["reset_day"], 1), "warn_pct": num(profile["warn_pct"], 90),
			"over_limit_action": simFirst(profile["over_limit_action"], "none")}
		for _, field := range []string{"cap_gb", "daily_gb"} {
			p[field] = 0
			if value, ok := profile[field]; ok {
				p[field] = value
			}
		}
		slots = append(slots, M{"slot": slot, "label": label, "iface": simInterface(slot), "at_dir": dir, "broker_up": euExists(pathFor(dir + "/cmd")),
			"active": isActive, "boot_default": slot == boot, "radio_enabled": len(enabled) < 2 || truth(enabled[i]), "cpin": pin, "cfun": fun,
			"iccid": cid, "iccid_masked": masked, "imsi_masked": str(rec["imsi_masked"]), "carrier": simFirst(profile["carrier_custom"], rec["carrier"], simCarrier(cid, str(rec["imsi_plmn"]))),
			"is_euicc": truth(rec["is_euicc"]), "aids": arr(rec["aids"]), "probed_at": num(rec["probed_at"], 0), "apn_conf": simAPN(slot),
			"volte": simOpt(v, "volte", true), "vonr": truth(v["vonr"]), "profile": p, "traffic": usage})
	}
	state := simStatus()
	return M{"ok": 1, "supported": simOpt(info, "supported", true), "available": truth(info["available"]), "hot": truth(info["hot"]), "active_slot": active,
		"sim2_standby": standby, "boot_slot": boot, "airplane_mode": truth(radio["all_off"]), "wan_user_down": euExists(pathFor("/run/mu300/wan-user-down")), "slots": slots,
		"switch": state["switch"], "flash": state["flash"]}
}

type simQuota struct {
	switched map[string]bool
	cooldown map[string]time.Time
}

func simQuotaPeriod(usage, profile M, now time.Time) string {
	if truth(profile["traffic_archive_pending"]) {
		return "pending"
	}
	for _, field := range arr(profile["traffic_pending"]) {
		if field != "PLAN" {
			return "pending"
		}
	}
	if !truth(usage["trusted"]) {
		return ""
	}
	if limit := num(usage["yearly_cap_bytes"], 0); limit > 0 {
		if usage["yearly_bytes"] == nil {
			return "year:unknown"
		}
		if num(usage["yearly_bytes"], 0) >= limit {
			return "year:" + str(usage["yearly_start"])
		}
	}
	limit := num(usage["cap_bytes"], 0)
	if limit == 0 {
		limit = simLimit(profile["cap_gb"])
	}
	if limit > 0 && num(usage["cycle_bytes"], 0) >= limit {
		return "month:" + simCycleStart(now, num(profile["reset_day"], num(usage["reset_day"], 1)))
	}
	limit = num(usage["daily_cap_bytes"], 0)
	if limit == 0 {
		limit = simLimit(profile["daily_gb"])
	}
	if limit > 0 && num(usage["today_bytes"], 0) >= limit {
		return "day:" + now.Format(time.DateOnly)
	}
	return ""
}
func (q *simQuota) check(now time.Time) {
	release, err := euBeginWrite()
	if err != nil {
		return
	}
	defer release()
	slot := simActive()
	if slot == 0 || simHeld() || euSwitchBusy(pathFor) || euExists(pathFor(simFlashMarker)) {
		return
	}
	cid := simActiveCard(slot)
	if !simCIDRE.MatchString(cid) {
		return
	}
	db, err := simReadCardDB()
	if err != nil {
		return
	}
	cards := obj(db["cards"])
	profile := obj(cards[cid])
	store := simTrafficStore()
	if profile["over_limit_action"] != "switch_sim" && readText(filepath.Join(store, "active-iccid")) == cid &&
		!euExists(pathFor(filepath.Join(store, "swap-pending"))) && simTrafficConf(filepath.Join(store, "conf"))["DEVICE"] == simInterface(slot) {
		return
	}
	// A stale slot-cache entry must not trigger a ledger swap or a paid failover.
	unlock, err := simATGuard(slot, 3)
	if err != nil {
		return
	}
	current := simReadID(slot)
	unlock()
	if current != cid || !simSyncLedger(cid, slot) || simStandbyProtected() || profile["over_limit_action"] != "switch_sim" {
		return
	}
	usage := simActiveSummary(true)
	if usage["device"] != simInterface(slot) || simActiveCard(slot) != cid {
		return
	}
	period := simQuotaPeriod(usage, profile, now)
	if period == "" || period == "year:unknown" || period == "pending" {
		return
	}
	key := cid + "/" + period
	if q.switched[key] || now.Before(q.cooldown[key]) {
		return
	}
	q.cooldown[key] = now.Add(5 * time.Minute)
	if simCallsBusy(slot) {
		return
	}
	target := 3 - slot
	probe := simProbe(target, true, false)
	backup := str(probe["iccid"])
	if !truth(probe["ok"]) || probe["cpin"] != "READY" || !simCIDRE.MatchString(backup) || backup == cid {
		return
	}
	standby := simArchiveSummary(backup, now)
	if !truth(standby["trusted"]) || simQuotaPeriod(standby, obj(cards[backup]), now) != "" || simActiveCard(slot) != cid {
		return
	}
	// Reserve the transfer before releasing the maintenance lock.
	simState.Lock()
	simState.live = M{"running": true, "phase": "preparing", "from_slot": slot, "target_slot": target, "started_at": now.Unix(), "reason": "quota_failover", "msg": "已达套餐上限，准备自动切卡"}
	simState.Unlock()
	commPush(fmt.Sprintf("[流量超限自动切卡] SIM %d -> SIM %d", slot, target), "已达套餐上限，正在切换至备用卡", "quota_switch", "", nil, true)
	if observed := simObserve(); observed.slot != slot {
		simUpdate(false, observed.finish("failed", "卡槽状态未知", "自动切卡未执行"))
		return
	}
	result := simLiveWorker(slot, target, 45, false)
	simUpdate(false, result)
	if truth(result["ok"]) && simActive() == target {
		q.switched[key] = true
		delete(q.cooldown, key)
	} else {
		q.cooldown[key] = time.Now().Add(5 * time.Minute)
	}
}
func simStart(ctx context.Context) {
	if testRoot != "" {
		return
	}
	euRecoverDownload()
	go standbyWatch(ctx)
	simState.Lock()
	simState.ctx = ctx
	simState.Unlock()
	go func() {
		simRecoverFlash() // publishes retry and terminal states through sim.switch_status
		q := simQuota{switched: map[string]bool{}, cooldown: map[string]time.Time{}}
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case now := <-ticker.C:
				q.check(now)
			}
		}
	}()
}
