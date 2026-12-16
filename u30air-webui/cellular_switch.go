package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

const simTool = "/opt/mu300/bin/mu300-sim"
const simFlashMarker = "/run/mu300/sim-flash-pending.json"

var simState = struct {
	sync.Mutex
	live, flash M
	cancel      context.CancelFunc
	ctx         context.Context
}{
	live:  M{"running": false, "phase": "idle", "from_slot": 1, "target_slot": 1, "started_at": 0, "finished_at": 0, "ok": nil, "msg": "", "error": "", "reason": ""},
	flash: M{"running": false, "phase": "idle", "orig_slot": 1, "target_slot": 2, "duration_sec": 120, "started_at": 0, "finished_at": 0, "deadline": 0, "return_on_sms": true, "radio_only": true, "captured_sms": []any{}, "msg": "", "error": ""},
	ctx:   context.Background(),
}

func simStatus() M {
	simState.Lock()
	sw, fl := maps.Clone(simState.live), maps.Clone(simState.flash)
	simState.Unlock()
	now := int(time.Now().Unix())
	end := num(sw["finished_at"], 0)
	if truth(sw["running"]) {
		end = now
	}
	sw["elapsed_s"] = max(0, end-num(sw["started_at"], 0))
	fl["remaining_s"] = 0
	if truth(fl["running"]) {
		fl["remaining_s"] = max(0, num(fl["deadline"], 0)-now)
	}
	return M{"ok": 1, "active_slot": simActive(), "switch": sw, "flash": fl}
}
func simUpdate(flash bool, fields M) {
	simState.Lock()
	defer simState.Unlock()
	if flash {
		maps.Copy(simState.flash, fields)
	} else {
		maps.Copy(simState.live, fields)
	}
}
func simHeld() bool {
	return euExists(pathFor("/run/mu300/wan-user-down")) || euExists(pathFor("/run/mu300-mobile-data-down"))
}

type simObservation struct {
	slot   int
	wan    any
	result string
}

func simObserve() simObservation {
	raw, e := runCmd(6*time.Second, simTool, "status", "--json")
	var state M
	if e != nil || json.Unmarshal([]byte(raw), &state) != nil || !truth(state["ok"]) || truth(state["busy"]) {
		return simObservation{result: "unknown"}
	}
	if !truth(obj(state["capabilities"])["temporary_switch"]) {
		return simObservation{result: "runtime_upgrade_required"}
	}
	slot := simSlot(M{"slot": state["active"]}, 0)
	var wan any
	if up, ok := state["wan_up"].(bool); ok {
		wan = up
	}
	return simObservation{slot, wan, str(state["result"])}
}
func (s simObservation) detail() string {
	label := "当前卡槽未确认"
	if s.slot > 0 {
		label = fmt.Sprintf("当前 SIM %d", s.slot)
	}
	if s.wan == true {
		return label + "，数据已连接"
	}
	if s.wan == false {
		return label + "，数据未连接"
	}
	return label + "，数据状态未知"
}
func (s simObservation) finish(phase, msg, reason string) M {
	var slot any
	if s.slot != 0 {
		slot = s.slot
	}
	ok := 0
	if reason == "" {
		ok = 1
	}
	return M{"running": false, "finished_at": time.Now().Unix(), "ok": ok, "phase": phase, "actual_slot": slot, "result": s.result, "wan_up": s.wan, "msg": msg, "error": reason}
}
func simSwitch(slot, wait int, persist, radio bool) error {
	if simStandbyProtected() {
		return errors.New(standbyBlocked)
	}
	flag := func(v bool) string {
		if v {
			return "1"
		}
		return "0"
	}
	env := []string{"MU300_SIM_WAN_WAIT=" + strconv.Itoa(wait), "MU300_SIM_PERSIST=" + flag(persist), "MU300_SIM_RADIO_ONLY=" + flag(radio)}
	_, err := runEnv(time.Duration(wait+95)*time.Second, env, nil, simTool, "switch", strconv.Itoa(slot))
	return err
}
func simReconcile(slot int) bool {
	simClearTraffic()
	euCachePut(1, nil)
	euCachePut(2, nil)
	if slot == 0 || simActive() != slot {
		return false
	}
	probe := simProbe(slot, false, false)
	return simCIDRE.MatchString(str(probe["iccid"])) && probe["ledger_ok"] == true
}

func simOutcome(before, target int, held bool, err error, observed simObservation) M {
	phase, msg := "failed", "未能确认切换成功"
	switch {
	case observed.slot == 0:
		phase, msg = "unknown", "无线状态未知，请检查卡槽和数据连接"
	case observed.slot == target && observed.result == "no_data_kept":
		phase, msg = "no_data_kept", "两张卡均未连上数据，已保留目标卡，开机默认卡未变"
	case err == nil && observed.slot == target && ((held && observed.wan == false) || (!held && observed.wan == true)):
		phase, msg = "done", "已完成切换"
	case observed.slot == before && before != target && (observed.result == "rolled_back" || observed.result == "no_data"):
		phase, msg = "rolled_back", "切换失败，已回退"
	}
	msg += "，" + observed.detail()
	reason := ""
	if phase != "done" {
		reason = msg
	}
	return observed.finish(phase, msg, reason)
}
func simLiveWorker(original, target, wait int, persist bool) M {
	fail := func(msg string) M { return simObservation{slot: original}.finish("failed", msg, msg) }
	if err := simLiveBrokers(true); err != nil {
		return fail("双卡守护通道未就绪，保持原卡在线")
	}
	if euExists(pathFor(simTrafficBin)) {
		if _, err := runCmd(16*time.Second, simTrafficBin, "save"); err != nil {
			return fail("流量账本保存失败，保持原卡在线")
		}
	}
	if simObserve().slot != original || simCallsBusy(original) {
		return fail("原卡状态已变化或正在通话，已停止切换")
	}
	simUpdate(false, M{"phase": "switching", "msg": fmt.Sprintf("正在切换至 SIM %d，等待基带确认", target)})
	held := simHeld()
	err := simSwitch(target, wait, persist, held)
	observed := simObserve()
	result := simOutcome(original, target, held, err, observed)
	if observed.slot != 0 && !simReconcile(observed.slot) {
		if result["phase"] == "done" {
			result["phase"] = "partial"
		}
		detail := str(result["msg"]) + "，流量账本未确认"
		result["ok"], result["msg"], result["error"] = 0, detail, detail
	}
	return result
}

func simRestoreFlash(orig int, held, recovering bool) (simObservation, string) {
	obs := simObserve()
	if recovering {
		if obs.slot == 0 || obs.result == "reboot_required" || obs.result == "restarting" {
			return obs, "卡槽状态未确认"
		}
		if !euExists(pathFor(cellBrokerDir(obs.slot)+"/cmd")) || simCallsBusy(obs.slot) {
			return obs, "正在通话或无法确认通话状态"
		}
	}
	for i := 0; i < 2 && obs.slot != orig && obs.result != "reboot_required" && obs.result != "restarting"; i++ {
		if simVoiceBusy() {
			return obs, "正在通话，未能确认原卡槽"
		}
		_ = simSwitch(orig, 45, false, true)
		obs = simObserve()
		if recovering {
			break // A new attempt must back off and recheck all guards.
		}
	}
	if obs.slot != orig {
		return obs, "未能确认原卡槽"
	}
	if held || euExists(pathFor("/run/mu300/wan-user-down")) {
		if obs.wan != false {
			return obs, "未能确认数据已保持关闭"
		}
		return obs, ""
	}
	if obs.wan != true || euExists(pathFor("/run/mu300-mobile-data-down")) {
		if _, e := runCmd(10*time.Second, "systemctl", "restart", "--no-block", "mu300-mobile-data.service"); e != nil {
			return obs, "恢复拨号请求失败"
		}
		for i := 0; i < 23; i++ {
			if testRoot == "" {
				time.Sleep(2 * time.Second)
			}
			obs = simObserve()
			if obs.slot == orig && obs.wan == true && !simHeld() {
				return obs, ""
			}
			if euExists(pathFor("/run/mu300/wan-user-down")) && obs.slot == orig && obs.wan == false {
				return obs, ""
			}
		}
		return obs, "未确认原卡数据连接已恢复"
	}
	return obs, ""
}
func simFlashFinish(orig int, held bool, captured []M, issue string) M {
	simUpdate(true, M{"phase": "returning", "msg": fmt.Sprintf("正在自动切回主流量卡 SIM %d 并恢复数据连接", orig)})
	observed, restoreErr := simRestoreFlash(orig, held, false)
	if restoreErr == "" {
		_ = simRemove(simFlashMarker)
	}
	if observed.slot > 0 && !simReconcile(observed.slot) {
		restoreErr = strings.TrimSpace(restoreErr + " 流量账本未确认")
	}
	issue = strings.Trim(issue+"；"+restoreErr, "；")
	phase, msg := "done", fmt.Sprintf("闪切结束，收到 %d 条新短信。", len(captured))
	if issue != "" {
		phase = "failed"
		msg = "闪切异常：" + issue + "。"
	}
	result := observed.finish(phase, msg+observed.detail(), issue)
	result["captured_sms"] = captured
	return result
}
func simFlashWorker(ctx context.Context, orig, target, duration int, early, radio bool) (result M) {
	held := simHeld()
	captured := []M{}
	confirmedCaptured := 0
	fail := func(msg string) M { return simObservation{slot: orig}.finish("failed", msg, msg) }
	if e := simLiveBrokers(true); e != nil {
		return fail("双卡通道未就绪")
	}
	card := commSMSCard(target)
	seen := map[string]bool{}
	var switchStart time.Time
	baseline := false
	read := func(initial bool) bool {
		messages := callBackend("comm", "sms.list", M{"slot": target})
		if !truth(messages["ok"]) || commSMSCard(target) != card {
			return false
		}
		rows := commListOf(messages["messages"])
		if initial {
			commTrackSMS(target, card, rows, "")
		}
		for _, msg := range rows {
			key := commSMSKey(card, msg)
			if !initial && !seen[key] {
				if !baseline {
					cutoff := switchStart.Add(-15 * time.Second)
					ts, err := time.ParseInLocation(time.DateTime, strings.TrimSpace(str(msg["time"])), time.Local)
					if err == nil {
						if ts.Before(cutoff) {
							commTrackSMS(target, card, []M{msg}, "")
							seen[key] = true
							continue
						}
						captured = append(captured, msg)
						if !ts.Before(switchStart) {
							confirmedCaptured++
						}
					} else {
						captured = append(captured, msg)
					}
				} else {
					captured = append(captured, msg)
					confirmedCaptured++
				}
			}
			seen[key] = true
		}
		return true
	}
	baseline = read(true)
	if ctx.Err() != nil || simObserve().slot != orig || simCallsBusy(orig) {
		return fail("闪切已取消、正在通话或卡槽状态已变化")
	}
	// /run survives a panel restart but not a device reboot. The marker never
	// contains message text, activation codes or card identifiers.
	if saveJSON(simFlashMarker, M{"orig_slot": orig, "target_slot": target, "held": held}) != nil {
		return fail("无法保存闪切恢复信息")
	}
	issue := ""
	note := ""
	defer func() {
		result = simFlashFinish(orig, held, captured, issue)
		if note != "" {
			result["note"] = note
			if issue == "" {
				result["msg"] = str(result["msg"]) + "（" + note + "）"
			}
		}
		if len(captured) != 0 {
			commTrackSMS(target, card, captured, "flash_sms")
		}
	}()
	switchStart = time.Now()
	if e := simSwitch(target, 25, false, radio || held); e != nil || simObserve().slot != target {
		issue = "切往接码卡失败"
		return
	}
	if !baseline {
		card = commSMSCard(target)
		messages := callBackend("comm", "sms.list", M{"slot": target})
		if !truth(messages["ok"]) || commSMSCard(target) != card {
			issue = "闪切期间短信读取失败"
			return
		}
		cutoff := switchStart.Add(-15 * time.Second)
		rows := commListOf(messages["messages"])
		var baseRows []M
		unparsed := false
		for _, msg := range rows {
			key := commSMSKey(card, msg)
			ts, err := time.ParseInLocation(time.DateTime, strings.TrimSpace(str(msg["time"])), time.Local)
			if err != nil {
				unparsed = true
				baseRows = append(baseRows, msg)
				seen[key] = true
				continue
			}
			if ts.Before(cutoff) {
				baseRows = append(baseRows, msg)
				seen[key] = true
				continue
			}
			if !seen[key] {
				captured = append(captured, msg)
				if !ts.Before(switchStart) {
					confirmedCaptured++
				}
				seen[key] = true
			}
		}
		commTrackSMS(target, card, baseRows, "")
		if len(baseRows) == len(rows) && (unparsed || len(rows) == 0) {
			note = "目标卡切前未就绪，已按保守基线建档"
		} else {
			note = "目标卡切前未就绪，已保留切卡期间疑似新短信"
		}
		if len(captured) > 0 {
			simUpdate(true, M{"captured_sms": append([]M{}, captured...), "note": note, "msg": fmt.Sprintf("已捕获 %d 条新短信", len(captured))})
			if early && confirmedCaptured > 0 {
				return
			}
		}
	}
	end := time.Now().Add(time.Duration(duration) * time.Second)
	listening := M{"phase": "listening", "deadline": end.Unix(), "msg": fmt.Sprintf("SIM %d 正在驻网监听短信", target)}
	if note != "" {
		listening["note"] = note
	}
	simUpdate(true, listening)
	ticker := time.NewTicker(4500 * time.Millisecond)
	defer ticker.Stop()
	timer := time.NewTimer(time.Until(end))
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			return
		case <-ticker.C:
			if !read(false) {
				issue = "闪切期间短信读取失败"
				return
			}
			if len(captured) > 0 {
				simUpdate(true, M{"captured_sms": append([]M{}, captured...), "msg": fmt.Sprintf("已捕获 %d 条新短信", len(captured))})
				if early && confirmedCaptured > 0 {
					return
				}
			}
		}
	}
}

const simSwitchBusy = "设备正在部署、恢复或操作卡片，请稍后重试"

func simBegin(q M, flash bool, reason string) M {
	def := 1
	if flash {
		def = 2
	}
	target := simSlot(q, def)
	if target == 0 {
		return failure("无效的目标卡槽")
	}
	release, err := euBeginWrite()
	if err != nil {
		return failure(simSwitchBusy)
	}
	started := false
	defer func() {
		if !started {
			release()
		}
	}()
	if simStandbyProtected() {
		return failure(standbyBlocked)
	}
	if flash {
		simState.Lock()
		recovering := truth(simState.flash["running"])
		simState.Unlock()
		if _, err := os.Lstat(pathFor(simFlashMarker)); recovering || !os.IsNotExist(err) {
			return failure("上次闪切尚未恢复，请先核对并切回原卡")
		}
	}
	initial := simObserve()
	if initial.result == "runtime_upgrade_required" {
		return failure("请先更新双卡运行时，当前版本不支持临时切卡")
	}
	orig := initial.slot
	if orig == 0 {
		return failure("当前卡槽状态未知或正在切换")
	}
	if flash && orig == target {
		return failure("目标卡已在使用，无需闪切")
	}
	if simCallsBusy(orig) {
		return failure("通话期间无法切卡")
	}
	now := time.Now()
	if flash {
		duration := max(30, min(300, num(q["duration_sec"], 120)))
		early, radio := simOpt(q, "return_on_sms", true), simOpt(q, "radio_only", true)
		simState.Lock()
		ctx, cancel := context.WithCancel(simState.ctx)
		simState.cancel = cancel
		simState.flash = M{"running": true, "phase": "switching_out", "orig_slot": orig, "target_slot": target, "duration_sec": duration, "started_at": now.Unix(), "deadline": now.Unix() + int64(duration+35), "finished_at": 0,
			"ok": nil, "return_on_sms": early, "radio_only": radio, "captured_sms": []M{}, "msg": fmt.Sprintf("正在临时切往 SIM %d 驻网接码", target), "error": ""}
		simState.Unlock()
		started = true
		euCacheInvalidateAll()
		go func() {
			defer release()
			res := simFlashWorker(ctx, orig, target, duration, early, radio)
			cancel()
			simUpdate(true, res)
		}()
		return M{"ok": 1, "started": true, "orig_slot": orig, "target_slot": target, "duration_sec": duration}
	}
	wait := min(120, max(15, num(q["wan_wait"], 45)))
	persist := truth(q["make_default"])
	simState.Lock()
	simState.live = M{"running": true, "phase": "preparing", "from_slot": orig, "target_slot": target, "started_at": now.Unix(), "finished_at": 0, "ok": nil, "msg": fmt.Sprintf("正在准备切换至 SIM %d", target), "error": "", "reason": reason}
	simState.Unlock()
	started = true
	euCacheInvalidateAll()
	go func() {
		defer release()
		res := simLiveWorker(orig, target, wait, persist)
		simUpdate(false, res)
		if truth(res["ok"]) {
			_ = simRemove(simFlashMarker)
		}
	}()
	return M{"ok": 1, "started": true, "target_slot": target, "wan_wait": wait, "msg": fmt.Sprintf("已启动切换至 SIM %d", target)}
}
func simRecoverFlash() error {
	path := pathFor(simFlashMarker)
	info, err := os.Stat(path)
	if os.IsNotExist(err) {
		return nil
	}
	fail := func(err error) error {
		simUpdate(true, simObservation{}.finish("failed", "闪切恢复失败："+err.Error(), err.Error()))
		return err
	}
	marker, readErr := readJSONObject(path)
	orig, target := simSlot(M{"slot": marker["orig_slot"]}, 0), simSlot(M{"slot": marker["target_slot"]}, 0)
	held, ok := marker["held"].(bool)
	if err != nil || readErr != nil || !ok || orig == 0 || target != 3-orig {
		return fail(errors.New("闪切恢复信息无效"))
	}
	simState.Lock()
	ctx := simState.ctx
	simState.Unlock()
	simUpdate(true, M{"running": true, "phase": "returning", "orig_slot": orig, "target_slot": target, "started_at": time.Now().Unix()})
	// Cover the installer's 210-second acceptance window without holding
	// either lock during backoff. A manual recovery can supersede this job.
	const attempts = 8
	delay := 5 * time.Second
	for attempt := 1; attempt <= attempts; attempt++ {
		if ctx.Err() != nil {
			return fail(ctx.Err())
		}
		simUpdate(true, M{"attempt": attempt, "msg": fmt.Sprintf("正在恢复 SIM %d（第 %d 次）", orig, attempt)})
		err = simRecoverAttempt(info, orig, held)
		if err == nil {
			return nil
		}
		if attempt == attempts {
			break
		}
		simUpdate(true, M{"error": err.Error(), "deadline": time.Now().Add(delay).Unix(), "msg": fmt.Sprintf("%s，%d 秒后重试", err, delay/time.Second)})
		select {
		case <-ctx.Done():
			return fail(ctx.Err())
		case <-time.After(delay):
		}
		delay = min(2*delay, time.Minute)
	}
	return fail(err)
}

func simRecoverAttempt(marker os.FileInfo, orig int, held bool) error {
	release, err := euBeginWrite()
	if err != nil {
		return errors.New(simSwitchBusy)
	}
	defer release()
	current, err := os.Stat(pathFor(simFlashMarker))
	if os.IsNotExist(err) || err == nil && !os.SameFile(marker, current) {
		simUpdate(true, simObservation{}.finish("cancelled", "恢复标记已变化，已停止自动恢复", "恢复标记已变化"))
		return nil
	}
	if err != nil || simStandbyProtected() || euSwitchBusy(pathFor) || voPending() ||
		truth(euJobStatus()["running"]) || euControlBusy(pathFor("/run/mu300/euicc.lock")) {
		return errors.New("卡片状态待确认，暂不能自动恢复")
	}
	if simVoiceBusy() {
		return errors.New("通话或自动接听窗口内不能恢复卡槽")
	}
	obs, issue := simRestoreFlash(orig, held, true)
	if issue != "" {
		return errors.New(issue)
	}
	if !simReconcile(orig) {
		return errors.New("原卡已恢复，流量账本未确认")
	}
	if simRemove(simFlashMarker) != nil {
		return errors.New("无法清除闪切恢复标记")
	}
	simUpdate(true, obs.finish("done", "闪切已恢复，"+obs.detail(), ""))
	return nil
}
