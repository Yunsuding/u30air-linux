package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

var (
	euOperationID = regexp.MustCompile(`^[0-9a-f]{32}$`)
	euOpIDRE      = regexp.MustCompile(`^[0-9a-f]{8,32}$`)
)

const (
	euCacheFreshTTL = 10 * time.Minute
	euCacheStaleTTL = 24 * time.Hour
)

type euCacheDiskRecord struct {
	Version  int   `json:"version"`
	Slot     int   `json:"slot"`
	CachedAt int64 `json:"cached_at"`
	View     M     `json:"view"`
}

var euState = struct {
	sync.Mutex
	view       [3]M
	at         [3]time.Time
	gen        [3]uint64
	refreshing [3]bool
	diskInfo   [3]os.FileInfo
	attempted  [3]bool
	swrWG      sync.WaitGroup
	job        M
	op         M
	// Keep only IDs after a job is replaced. Never retain activation codes.
	accepted map[string]bool
	request  [sha256.Size]byte
}{
	job: M{"running": false, "slot": 2, "phase": "idle", "smdp": "", "msg": "", "ok": nil, "error": "", "apdu_count": 0, "logs": []string{}, "started_at": 0, "finished_at": 0, "new_iccid": "", "new_iccid_masked": ""},
	op:  M{"id": "", "running": false, "slot": 2, "verb": "", "phase": "idle", "msg": "", "apdu_count": 0, "ok": nil, "error": "", "logs": []string{}, "started_at": 0, "finished_at": 0},
}

func euOpMaskICCID(cid string) string {
	cid = strings.ToUpper(strings.TrimSpace(cid))
	if len(cid) >= 10 {
		return cid[:4] + "…" + cid[len(cid)-4:]
	}
	if len(cid) >= 4 {
		return "…" + cid[len(cid)-4:]
	}
	return ""
}

func euOpLogBody(line string) string {
	if _, body, ok := strings.Cut(line, "] "); ok {
		return body
	}
	return line
}

func euOpStart(id string, slot int, verb, msg string) {
	if id == "" {
		return
	}
	now := time.Now()
	line := fmt.Sprintf("[%s] %s", now.Format("15:04:05"), msg)
	euState.Lock()
	euState.op = M{
		"id":          id,
		"running":     true,
		"slot":        slot,
		"verb":        verb,
		"phase":       "start",
		"msg":         msg,
		"apdu_count":  0,
		"ok":          nil,
		"error":       "",
		"logs":        []string{line},
		"started_at":  now.Unix(),
		"finished_at": 0,
	}
	euState.Unlock()
}

func euOpLog(id, phase, msg string, apdu int) {
	if id == "" {
		return
	}
	euState.Lock()
	defer euState.Unlock()
	if euState.op == nil || str(euState.op["id"]) != id {
		return
	}
	if phase != "" {
		euState.op["phase"] = phase
	}
	if apdu > num(euState.op["apdu_count"], 0) {
		euState.op["apdu_count"] = apdu
	}
	if msg != "" {
		euState.op["msg"] = msg
		logs, _ := euState.op["logs"].([]string)
		if len(logs) == 0 || euOpLogBody(logs[len(logs)-1]) != msg {
			line := fmt.Sprintf("[%s] %s", time.Now().Format("15:04:05"), msg)
			logs = append(logs, line)
			if len(logs) > 60 {
				logs = logs[len(logs)-60:]
			}
			euState.op["logs"] = logs
		}
	}
}

func euOpFinish(id string, res M) {
	if id == "" {
		return
	}
	ok := truth(res["ok"])
	errText := str(res["error"])
	finalPhase := "done"
	finalMsg := str(res["msg"])
	if !ok {
		finalPhase = "error"
		finalMsg = simFirst(errText, finalMsg, "操作失败")
	}
	euState.Lock()
	defer euState.Unlock()
	if euState.op == nil || str(euState.op["id"]) != id {
		return
	}
	euState.op["running"] = false
	euState.op["finished_at"] = time.Now().Unix()
	euState.op["ok"] = ok
	euState.op["error"] = errText
	euState.op["phase"] = finalPhase
	if finalMsg != "" {
		euState.op["msg"] = finalMsg
		logs, _ := euState.op["logs"].([]string)
		if len(logs) == 0 || euOpLogBody(logs[len(logs)-1]) != finalMsg {
			line := fmt.Sprintf("[%s] %s", time.Now().Format("15:04:05"), finalMsg)
			logs = append(logs, line)
			if len(logs) > 60 {
				logs = logs[len(logs)-60:]
			}
			euState.op["logs"] = logs
		}
	}
}

func euOpStatus(id string) M {
	euState.Lock()
	defer euState.Unlock()
	cur := euState.op
	if id != "" && (cur == nil || str(cur["id"]) != id) {
		return M{
			"ok":      1,
			"matched": false,
			"op": M{
				"id":          id,
				"running":     false,
				"phase":       "idle",
				"msg":         "",
				"apdu_count":  0,
				"ok":          nil,
				"error":       "",
				"logs":        []string{},
				"started_at":  0,
				"finished_at": 0,
			},
		}
	}
	copied := maps.Clone(cur)
	if copied == nil {
		copied = M{}
	}
	if logs, ok := cur["logs"].([]string); ok {
		copied["logs"] = slices.Clone(logs)
	} else {
		copied["logs"] = []string{}
	}
	return M{"ok": 1, "matched": true, "op": copied}
}

func euCachePath(slot int) string {
	return fmt.Sprintf("/run/mu300/euicc-cache-slot%d.json", slot)
}

func euViewEnabledICCID(view M) string {
	if cid := str(view["enabled_iccid"]); cid != "" {
		return cid
	}
	for _, raw := range arr(view["profiles"]) {
		p := obj(raw)
		if truth(p["enabled"]) {
			return str(p["iccid"])
		}
	}
	return ""
}

func euCacheClearLocked(slot int) {
	if slot != 1 && slot != 2 {
		return
	}
	euState.gen[slot]++
	euState.view[slot] = nil
	euState.at[slot] = time.Time{}
	euState.diskInfo[slot] = nil
	_ = os.Remove(pathFor(euCachePath(slot)))
}

func euCacheWriteLocked(slot int, view M) time.Time {
	now := time.Now()
	cloned := maps.Clone(view)
	rec := euCacheDiskRecord{Version: 1, Slot: slot, CachedAt: now.Unix(), View: cloned}
	var fi os.FileInfo
	if data, err := json.Marshal(rec); err == nil {
		if err = writeAtomic(euCachePath(slot), append(data, '\n'), 0600); err == nil {
			fi, _ = os.Stat(pathFor(euCachePath(slot)))
		}
	}
	euState.gen[slot]++
	euState.view[slot] = cloned
	euState.at[slot] = now
	euState.diskInfo[slot] = fi
	return now
}

func euCacheLoadLocked(slot int) (M, time.Time) {
	if slot != 1 && slot != 2 {
		return nil, time.Time{}
	}
	fi, err := os.Stat(pathFor(euCachePath(slot)))
	if err != nil {
		if euState.view[slot] != nil || !euState.at[slot].IsZero() || euState.diskInfo[slot] != nil {
			euState.gen[slot]++
		}
		euState.view[slot] = nil
		euState.at[slot] = time.Time{}
		euState.diskInfo[slot] = nil
		return nil, time.Time{}
	}
	if euState.view[slot] != nil && euState.diskInfo[slot] != nil &&
		os.SameFile(euState.diskInfo[slot], fi) &&
		euState.diskInfo[slot].ModTime().Equal(fi.ModTime()) &&
		euState.diskInfo[slot].Size() == fi.Size() {
		return euState.view[slot], euState.at[slot]
	}
	raw, err := os.ReadFile(pathFor(euCachePath(slot)))
	var rec euCacheDiskRecord
	if err != nil || json.Unmarshal(raw, &rec) != nil || rec.Version != 1 || rec.Slot != slot ||
		rec.CachedAt <= 0 || !truth(rec.View["ok"]) || truth(rec.View["partial"]) {
		euCacheClearLocked(slot)
		return nil, time.Time{}
	}
	ts := time.Unix(rec.CachedAt, 0)
	age := time.Since(ts)
	if age < -60*time.Second || age >= euCacheStaleTTL {
		euCacheClearLocked(slot)
		return nil, time.Time{}
	}
	euState.gen[slot]++
	euState.view[slot] = rec.View
	euState.at[slot] = ts
	euState.diskInfo[slot] = fi
	return rec.View, ts
}

func euCacheUsableLocked(slot int, view M, at time.Time, maxAge time.Duration) bool {
	if view == nil || !truth(view["ok"]) || truth(view["partial"]) || at.IsZero() {
		return false
	}
	age := time.Since(at)
	if age < -60*time.Second || age >= maxAge {
		return false
	}
	if euSwitchBusy(pathFor) {
		return false
	}
	if num(euState.job["slot"], 0) == slot && (truth(euState.job["running"]) || truth(euState.job["needs_confirmation"])) {
		return false
	}
	if slot == 2 {
		if voPending() || len(arr(voLive()["lines"])) > 0 {
			return false
		}
		live := voLive()
		if str(live["state"]) != "stopped" && num(live["slot"], 0) == 2 && str(live["iccid_masked"]) != "" && truth(view["profiles_ok"]) {
			enabled := euViewEnabledICCID(view)
			if enabled == "" || simMaskICCID(enabled) != str(live["iccid_masked"]) {
				euCacheClearLocked(slot)
				return false
			}
		}
	}
	return true
}

func euCacheGetMaxAge(slot int, maxAge time.Duration) (M, time.Time) {
	if slot != 1 && slot != 2 {
		return nil, time.Time{}
	}
	euState.Lock()
	defer euState.Unlock()
	view, at := euCacheLoadLocked(slot)
	if !euCacheUsableLocked(slot, view, at, maxAge) {
		return nil, time.Time{}
	}
	return maps.Clone(view), at
}

func euCachedViewRaw(slot int, maxAge time.Duration) M {
	if slot != 1 && slot != 2 {
		return nil
	}
	euState.Lock()
	defer euState.Unlock()
	view, at := euCacheLoadLocked(slot)
	if view == nil || !truth(view["ok"]) || truth(view["partial"]) || at.IsZero() {
		return nil
	}
	age := time.Since(at)
	if age < -60*time.Second || age >= maxAge {
		return nil
	}
	return maps.Clone(view)
}

func euCacheGet(slot int) M {
	view, _ := euCacheGetMaxAge(slot, euCacheFreshTTL)
	return view
}

func euCachedProfiles() []M {
	euState.Lock()
	defer euState.Unlock()
	var out []M
	for slot := 1; slot <= 2; slot++ {
		view, at := euCacheLoadLocked(slot)
		if view == nil || time.Since(at) >= euCacheStaleTTL {
			continue
		}
		for _, p := range arr(view["profiles"]) {
			out = append(out, obj(p))
		}
	}
	return out
}

func euCachePut(slot int, view M) {
	if slot != 1 && slot != 2 {
		return
	}
	euState.Lock()
	defer euState.Unlock()
	if truth(view["ok"]) {
		euState.attempted[slot] = false
	}
	if !truth(view["ok"]) || truth(view["partial"]) {
		euCacheClearLocked(slot)
		return
	}
	euCacheWriteLocked(slot, view)
}

func euCachePutIfGen(slot int, view M, gen uint64) bool {
	if slot != 1 && slot != 2 {
		return false
	}
	euState.Lock()
	defer euState.Unlock()
	_, _ = euCacheLoadLocked(slot)
	if euState.gen[slot] != gen || !truth(view["ok"]) || truth(view["partial"]) || euSwitchBusy(pathFor) {
		return false
	}
	if num(euState.job["slot"], 0) == slot && (truth(euState.job["running"]) || truth(euState.job["needs_confirmation"])) {
		return false
	}
	if slot == 2 && (voPending() || len(arr(voLive()["lines"])) > 0) {
		return false
	}
	euState.attempted[slot] = false
	euCacheWriteLocked(slot, view)
	return true
}

func euCacheInvalidateAll() {
	euCachePut(1, nil)
	euCachePut(2, nil)
}

func euAttachCacheMeta(r M, cached, stale, refreshing bool, at time.Time) M {
	if !truth(r["ok"]) {
		return r
	}
	r["cached"] = cached
	r["stale"] = stale
	r["refreshing"] = refreshing
	if !at.IsZero() {
		r["cached_at"] = at.Unix()
	}
	return r
}

func euAttachWorkspace(r M) M {
	if truth(r["ok"]) {
		r["download"] = euJobStatus()
		r["download_proxies"] = euHTTPSChoices()
	}
	return r
}

func euTriggerSWR(slot int, gen uint64, quiet bool) bool {
	if slot != 1 && slot != 2 {
		return false
	}
	euState.Lock()
	if euState.refreshing[slot] {
		euState.Unlock()
		return true
	}
	if euState.gen[slot] != gen || euSwitchBusy(pathFor) || simVoiceBusy() ||
		(num(euState.job["slot"], 0) == slot && (truth(euState.job["running"]) || truth(euState.job["needs_confirmation"]))) ||
		(slot == 2 && (voPending() || len(arr(voLive()["lines"])) > 0)) {
		euState.Unlock()
		return false
	}
	euState.refreshing[slot] = true
	euState.swrWG.Add(1)
	euState.Unlock()

	go func() {
		defer func() {
			euState.Lock()
			euState.refreshing[slot] = false
			euState.Unlock()
			euState.swrWG.Done()
		}()
		unlock, err := simATGuard(slot, 2)
		if err != nil {
			return
		}
		defer unlock()
		var s euSession
		if quiet {
			s, err = voQuietOpen(slot)
		} else {
			s, err = euOpen(slot, nil, true)
		}
		if err != nil {
			return
		}
		view := euOverview(s, slot)
		s.close()
		euCachePutIfGen(slot, view, gen)
	}()
	return true
}
func euJobStatus() M {
	euState.Lock()
	defer euState.Unlock()
	return euJobStatusLocked()
}
func euJobStatusLocked() M {
	r := maps.Clone(euState.job)
	r["logs"] = slices.Clone(arr(r["logs"]))
	start, end := num(r["started_at"], 0), num(r["finished_at"], 0)
	if truth(r["running"]) {
		end = int(time.Now().Unix())
	}
	r["elapsed_s"] = max(0, end-start)
	return r
}

func euDownloadID(q M) (string, bool) {
	raw, present := q["operation_id"]
	id, ok := raw.(string)
	return id, !present || ok && euOperationID.MatchString(id)
}

func euDownloadResultLocked(id string, slot int) M {
	if euState.job["operation_id"] != id || slot != 0 && euState.job["slot"] != slot {
		return euUnknown("写卡任务无法匹配，结果待核实，请刷新号码和回执，勿重复提交激活码")
	}
	return M{"ok": 1, "download": euJobStatusLocked()}
}

func euWith(slot int, progress euProgress, noReset bool, fn func(euSession) M) M {
	unlock, err := simATGuard(slot, 20)
	if err != nil {
		return failure(err.Error())
	}
	defer unlock()
	s, err := euOpen(slot, progress, noReset)
	if err != nil {
		msg := err.Error()
		return M{"ok": 0, "is_euicc": false, "slot": slot, "can_reset": euCanResetErr(msg), "error": msg}
	}
	defer s.close()
	return fn(s)
}

func euEnrich(raw M) M {
	r := maps.Clone(raw)
	if v, ok := r["slot"]; ok && v != nil {
		r["slot"] = num(v, 0)
	}
	labels, phones, owners := simContactIndex(voLive(), false)
	simDBLock.Lock()
	nick := obj(simMap(readJSON(euMetaFile))["nicknames"])
	cards := obj(simCardDB()["cards"])
	simDBLock.Unlock()
	for _, key := range []string{"profiles", "notifications"} {
		rows := []any{}
		for _, item := range arr(raw[key]) {
			row := maps.Clone(obj(item))
			cid, im := str(row["iccid"]), str(row["iccid_masked"])
			identity := simFirst(cid, im)
			ph := phones[identity]
			row["phone"] = ph
			if key == "profiles" {
				row["nickname"] = simFirst(nick[cid], obj(cards[cid])["nickname"], row["chip_nickname"], row["nickname"])
				row["line_id"] = voLineID(cid)
				row["msisdn"] = ph
				if owner, known := owners[im]; known && (owner == "" || owner != cid) {
					row["iccid_ambiguous"] = true
				}
			} else {
				row["card_label"] = labels[identity]
			}
			rows = append(rows, row)
		}
		r[key] = rows
	}
	r["active_data_slot"] = simActive()
	return r
}
func euView(slot int, force bool) M {
	if !force {
		if cached, _ := euCacheGetMaxAge(slot, euCacheFreshTTL); cached != nil {
			return euEnrich(cached)
		}
	}
	view := euWith(slot, nil, false, func(s euSession) M { return euOverview(s, slot) })
	euCachePut(slot, view)
	if truth(view["ok"]) {
		simSlotLock.Lock()
		cache := simSlotCache()
		rec := obj(cache[strconv.Itoa(slot-1)])
		if !truth(rec["is_euicc"]) {
			rec["is_euicc"] = true
			_ = saveJSON(simSlotFile, cache)
		}
		simSlotLock.Unlock()
		return euEnrich(view)
	}
	return view
}

func euReset(slot int, verify bool) M {
	unlock, err := simATGuard(slot, 20)
	if err != nil {
		return failure(err.Error())
	}
	defer unlock()
	steps := []M{}
	fail := func(reason string) M { return M{"ok": 0, "slot": slot, "steps": steps, "error": reason} }
	for _, cmd := range []string{"AT+CFUN=0", "AT+SFUN=2"} {
		if simActive() != 3-slot || euSwitchBusy(pathFor) {
			return fail("无法确认备用卡槽，已停止复位")
		}
		out, err := simATLocked(slot, cmd, 12, 6)
		steps = append(steps, M{"cmd": cmd, "reply": simClip(out, 120)})
		confirmed := err == nil && slices.Contains(strings.Split(out, "\n"), "OK")
		if !confirmed && cmd == "AT+CFUN=0" {
			if simActive() != 3-slot || euSwitchBusy(pathFor) {
				return fail("无法确认备用卡槽，已停止复位")
			}
			// A wedged SIM2 UICC may power down without emitting the final OK.
			cfun, cerr := simATLocked(slot, "AT+CFUN?", 4, 6)
			steps = append(steps, M{"cmd": "AT+CFUN?", "reply": simClip(cfun, 120)})
			confirmed = cerr == nil && slices.Contains(strings.Split(cfun, "\n"), "OK") && strings.Contains(cfun, "+CFUN: 0")
		}
		if !confirmed {
			return fail("卡槽复位未确认 (" + cmd + ")")
		}
		if testRoot == "" {
			delay := 500 * time.Millisecond
			if cmd == "AT+SFUN=2" {
				delay = 800 * time.Millisecond
			}
			if verify {
				delay *= 2
			}
			time.Sleep(delay)
		}
	}
	if verify {
		if out, e := simATLocked(slot, "AT+CPIN?", 4, 6); e != nil || !strings.Contains(out, "+CPIN: READY") {
			return fail("复位后卡槽尚未就绪，请稍后刷新")
		}
	}
	return M{"ok": 1, "slot": slot, "steps": steps, "msg": fmt.Sprintf("SIM %d 待机副卡已完成复位", slot)}
}

func euBlocked(slot int, verb string, q M) string {
	active := simActive()
	if active == 0 || euSwitchBusy(pathFor) {
		return "正在切卡或活动卡未知，请稍后重试"
	}
	if active != slot {
		return ""
	}
	if verb == "delete" {
		cached := euCacheGet(slot)
		if truth(cached["profiles_ok"]) && cached["enabled_iccid"] != q["iccid"] {
			for _, raw := range arr(cached["profiles"]) {
				p := obj(raw)
				if p["enabled"] == false && p["iccid"] == q["iccid"] && (str(q["isdp_aid"]) == "" || p["isdp_aid"] == q["isdp_aid"]) {
					return ""
				}
			}
		}
	}
	return fmt.Sprintf("SIM %d 正在提供移动数据，无法复位或切换该卡槽", slot)
}
func simVoiceBusy() bool {
	live := voLive()
	if num(live["voice_otp_until"], 0) > int(time.Now().Unix()) || truth(live["voice_call_active"]) {
		return true
	}
	call := obj(live["active_call"])
	return len(call) > 0 && !slices.Contains([]string{"ended", "failed", "idle", "terminated"}, str(call["state"]))
}
func simCallsBusy(slot int) bool {
	if simVoiceBusy() {
		return true
	}
	if !euExists(pathFor(cellBrokerDir(slot) + "/cmd")) {
		return false
	}
	st := callBackend("comm", "call.status", M{"slot": slot})
	return !truth(st["ok"]) || len(arr(st["calls"])) > 0
}
func euResume(slot int, version uint64, cid string, res M, opID string) {
	if slot == 2 && simStandbyProtected() {
		res["vowifi_restore_skipped"] = "已预约或启用双待，待确认号码激活后再启动 Wi-Fi Calling"
		euOpLog(opID, "vowifi_skip", str(res["vowifi_restore_skipped"]), 0)
		return
	}
	key, errKey := "vowifi_restored", "vowifi_restore_error"
	if cid != "" {
		key = "vowifi_auto_started"
		errKey = "vowifi_auto_start_error"
	}
	simVoiceLock.Lock()
	defer simVoiceLock.Unlock()
	if simVoiceVersion != version {
		res[key] = false
		res["vowifi_restore_skipped"] = "用户已手动调整 VoWiFi，未自动恢复"
		euOpLog(opID, "vowifi_skip", str(res["vowifi_restore_skipped"]), 0)
		return
	}
	cfg := voConfig()
	if num(cfg["slot"], 2) != slot || simActive() != 3-slot {
		return
	}
	if cid != "" {
		policy := obj(obj(cfg["card_policies"])[cid])
		if !truth(policy["auto_start_on_switch"]) {
			res["vowifi_auto_start_disabled"] = true
			euOpLog(opID, "vowifi_skip", "该号码未开启切卡自启 Wi-Fi Calling，跳过自动启动", 0)
			return
		}
		euOpLog(opID, "vowifi_check", fmt.Sprintf("已命中切卡自启策略，正在等待 SIM %d 副卡就绪并核对身份...", slot), 0)
		profile := voInspect(M{"action": "sim_check", "slot": slot, "ForPolicy": true}, 27*time.Second)
		if !truth(profile["ready_for_vowifi"]) || profile["iccid"] != cid || simActive() != 3-slot {
			res["vowifi_auto_start_error"] = "副卡尚未就绪或卡号不匹配"
			euOpLog(opID, "vowifi_error", "副卡尚未就绪或卡号不匹配，未能自动启动 Wi-Fi Calling", 0)
			return
		}
	}
	euOpLog(opID, "vowifi_start", "正在拉起 Wi-Fi Calling 守护进程 (mu300-vowifi)...", 0)
	err := voService("start")
	res[key] = err == nil
	if err != nil {
		res[errKey] = err.Error()
		euOpLog(opID, "vowifi_error", "启动 Wi-Fi Calling 失败："+err.Error(), 0)
		field := "msg"
		if !truth(res["ok"]) {
			field = "error"
		}
		res[field] = str(res[field]) + "（VoWiFi 恢复失败，请核对服务状态）"
	} else {
		euOpLog(opID, "vowifi_started", "Wi-Fi Calling 服务已启动，等待隧道握手与 IMS 注册...", 0)
	}
}

// simChangeLock covers the full transaction, including VoWiFi pause/resume.
// systemctl is never invoked while holding a per-slot AT mutex.
func euChange(slot int, verb string, q M, postDownload, autoReset bool) (res M) {
	reset := verb == "sim_reset"
	cid, aid := strings.ToUpper(strings.TrimSpace(str(q["iccid"]))), strings.ToUpper(strings.TrimSpace(str(q["isdp_aid"])))
	opID := strings.ToLower(strings.TrimSpace(str(q["op_id"])))
	if !euOpIDRE.MatchString(opID) {
		opID = ""
	}
	startAction := map[string]string{
		"enable":    fmt.Sprintf("开始启用 SIM %d eSIM 号码", slot),
		"disable":   fmt.Sprintf("开始停用 SIM %d eSIM 号码", slot),
		"delete":    fmt.Sprintf("开始删除 SIM %d eSIM 号码", slot),
		"sim_reset": fmt.Sprintf("开始复位 SIM %d 副卡槽", slot),
	}[verb]
	if startAction == "" {
		startAction = fmt.Sprintf("开始执行 SIM %d 卡槽操作", slot)
	}
	if masked := euOpMaskICCID(cid); masked != "" {
		startAction += " (" + masked + ")"
	}
	euOpStart(opID, slot, verb, startAction)
	// Register euOpFinish before euResume so LIFO defers run euResume first and mark completion last.
	defer func() { euOpFinish(opID, res) }()
	if !reset && ((aid != "" && (!euHex.MatchString(aid) || len(aid) > 32)) || ((cid != "" || aid == "" || verb == "delete") && !euCIDRE.MatchString(cid))) {
		return failure("无效的 ICCID 或 ISD-P AID")
	}
	q = maps.Clone(q)
	if q == nil {
		q = M{}
	}
	q["iccid"], q["isdp_aid"] = cid, aid
	if why := euBlocked(slot, verb, q); why != "" {
		return failure(why)
	}
	if simCallsBusy(slot) {
		return failure("通话期间无法操作卡片")
	}
	simVoiceLock.Lock()
	version := simVoiceVersion
	live := voLive()
	old := str(live["iccid_masked"])
	bound := num(voConfig()["slot"], 2)
	svc, _ := runCmd(4*time.Second, "systemctl", "is-active", voUnit)
	if svc != "inactive" && svc != "failed" && (svc != "active" || postDownload && (bound != 3-slot || num(live["slot"], 0) != 3-slot)) {
		simVoiceLock.Unlock()
		return failure("VoWiFi 正使用该槽或服务状态未知")
	}
	paused := svc == "active" && (bound == slot || num(live["slot"], 0) == slot)
	var stopErr error
	if paused {
		euOpLog(opID, "vowifi_stop", "检测到 Wi-Fi Calling 正在使用副卡，先暂停服务以安全访问芯片...", 0)
		stopErr = voService("stop")
		if stopErr == nil {
			euOpLog(opID, "vowifi_stop", "Wi-Fi Calling 已暂停，准备建立 eUICC 通道", 0)
		}
	}
	simVoiceLock.Unlock()
	restore, auto := paused, ""
	defer func() {
		if paused {
			res["vowifi_quiesced"] = true
		}
		if restore || auto != "" {
			euResume(slot, version, auto, res, opID)
		}
	}()
	if stopErr != nil {
		return failure("停止 VoWiFi 失败：" + stopErr.Error())
	}
	if why := euBlocked(slot, verb, q); why != "" {
		return failure(why)
	}
	if reset {
		euOpLog(opID, "modem_reset", fmt.Sprintf("正在软复位 SIM %d 副卡槽...", slot), 0)
		res = euReset(slot, true)
	} else {
		euOpLog(opID, "euicc_open", fmt.Sprintf("正在打开 SIM %d eUICC 通道并写入芯片指令...", slot), 0)
		var opProgress euProgress
		if opID != "" {
			opProgress = func(stage, detail string, count int) {
				if detail != "" {
					euOpLog(opID, stage, detail, count)
				}
			}
		}
		res = euWith(slot, opProgress, false, func(s euSession) M {
			if why := euBlocked(slot, verb, q); why != "" {
				return failure(why)
			}
			return euProfileChange(s, slot, verb, q)
		})
	}
	euCachePut(slot, nil)
	if !truth(res["ok"]) {
		if truth(res["disabled"]) || truth(res["needs_confirmation"]) {
			restore = false
		}
		return res
	}
	if !reset {
		euOpLog(opID, "euicc_written", "芯片指令执行成功，准备刷新卡槽状态", 0)
	}
	if truth(res["refresh"]) {
		euOpLog(opID, "modem_reset", fmt.Sprintf("正在软复位 SIM %d 卡槽 (AT+CFUN=0 → AT+SFUN=2) 使变更生效...", slot), 0)
		if r := euReset(slot, false); !truth(r["ok"]) {
			res["refresh_error"] = r["error"]
			res["msg"] = str(res["msg"]) + "。" + str(r["error"])
			euOpLog(opID, "modem_reset", "卡槽复位提示："+str(r["error"]), 0)
		} else {
			euOpLog(opID, "modem_reset", fmt.Sprintf("SIM %d 卡槽复位完成", slot), 0)
		}
	}
	delete(res, "refresh")
	if verb == "enable" {
		restore = false
		auto = str(res["iccid"])
	} else if !reset {
		restore = false
	}
	if !autoReset {
		euOpLog(opID, "sim_probe", fmt.Sprintf("正在探测 SIM %d 卡槽状态与卡片信息...", slot), 0)
		simProbe(slot, false, true)
	}
	euOpLog(opID, "euicc_refresh", "正在重新读取 eUICC 号码列表并刷新本地缓存...", 0)
	var view M
	if slot == 2 && voPending() {
		view = voQuietOverview(slot)
	} else {
		view = euView(slot, true)
	}
	if truth(view["ok"]) {
		euState.Lock()
		at := euState.at[slot]
		euState.Unlock()
		euAttachCacheMeta(view, false, false, false, at)
		euAttachWorkspace(view)
	}
	res["overview"] = view
	if paused && (verb == "disable" || verb == "delete") && truth(view["profiles_ok"]) {
		for _, raw := range arr(view["profiles"]) {
			p := obj(raw)
			if truth(p["enabled"]) && p["iccid"] != res["iccid"] && old != "" && p["iccid_masked"] == old {
				restore = true
			}
		}
	}
	return res
}

// Only a preflight rejection permits the caller to discard the operation ID.
func euRejectDownload(msg string) M {
	return M{"ok": 0, "accepted": false, "error": msg}
}

func euStartDownload(slot int, q M, async bool) M {
	if slot == 2 && simStandbyActive() {
		return euRejectDownload(standbyBlocked)
	}
	id, valid := euDownloadID(q)
	if !valid {
		return euRejectDownload("无效的写卡操作编号")
	}
	parsed := euParse(q)
	if !truth(parsed["ok"]) {
		parsed["accepted"] = false
		return parsed
	}
	q = maps.Clone(q)
	if id == "" {
		var nonce [16]byte
		rand.Read(nonce[:])
		id = fmt.Sprintf("%x", nonce)
		q["operation_id"] = id
	}
	data, err := json.Marshal(q)
	if err != nil {
		return euRejectDownload("无效的写卡参数")
	}
	request := sha256.Sum256(data)
	// Check and reserve under the same lock. A retry can arrive while the
	// initial HTTP response is still in flight, or after a different job.
	euState.Lock()
	if euState.accepted[id] {
		defer euState.Unlock()
		r := euDownloadResultLocked(id, slot)
		if !truth(r["ok"]) {
			return r
		}
		if request != euState.request {
			return euUnknown("写卡操作编号与原请求不符，请核对卡片状态")
		}
		r["accepted"], r["started"], r["slot"] = true, false, slot
		return r
	}
	release, err := euBeginWrite()
	if err != nil {
		euState.Unlock()
		return euRejectDownload(err.Error())
	}
	installOnly := q["install_only"] == true
	if err := euDownloadReady(slot, installOnly); err != nil {
		release()
		euState.Unlock()
		return euRejectDownload(err.Error())
	}
	proxy, err := euDownloadOptions(slot, q)
	if err != nil {
		release()
		euState.Unlock()
		return euRejectDownload(err.Error())
	}
	now := time.Now()
	if rejected := euReserveJournal(id, slot, int(now.Unix())); rejected != nil {
		release()
		euState.Unlock()
		return rejected
	}
	euState.request = request
	euState.job = M{"running": true, "operation_id": id, "slot": slot, "smdp": parsed["smdp"], "phase": "starting", "msg": "正在连接运营商发起写卡会话",
		"apdu_count": 0, "started_at": now.Unix(), "finished_at": 0, "ok": nil, "error": "", "new_iccid": "", "new_iccid_masked": "",
		"enable_result": nil, "notification_sync": nil, "warning": "", "needs_confirmation": false, "logs": []string{"[" + now.Format("15:04:05") + "] 启动写卡任务"}}
	euState.Unlock()
	euCachePut(slot, nil)
	progress := func(phase, msg string, count int) {
		euState.Lock()
		defer euState.Unlock()
		job := euState.job
		job["phase"], job["msg"], job["apdu_count"] = phase, msg, count
		logs, _ := job["logs"].([]string)
		line := "[" + time.Now().Format("15:04:05") + "] " + msg
		if len(logs) == 0 || logs[len(logs)-1] != line {
			logs = append(logs, line)
		}
		job["logs"] = logs[max(0, len(logs)-25):]
	}
	worker := func() M {
		defer release()
		if !installOnly && truth(q["attach_imei"]) && str(q["imei"]) == "" {
			for n := slot; n >= 1; n-- {
				text, err := simAT(n, "AT+CGSN", 4, 6)
				if id := simMatch(`(\d{15})`, text); err == nil && id != "" {
					q["imei"] = id
					break
				}
			}
		}
		var res M
		if simCallsBusy(slot) {
			res = failure("通话期间无法写卡")
		} else {
			res = euWith(slot, progress, installOnly, func(s euSession) M {
				s.setDownloadProxy(proxy)
				result := euDownload(s, slot, q, parsed)
				// Progress counts the whole session, including preflight,
				// verification and receipts. lpac reports one command only.
				result["apdu_count"] = s.apduCount()
				return result
			})
		}
		euCachePut(slot, nil)
		if !installOnly && truth(res["ok"]) && q["auto_enable"] == true && !truth(res["needs_confirmation"]) && str(res["new_iccid"]) != "" {
			progress("enable", "已下载，正在确认卡槽与会话状态", num(res["apdu_count"], 0))
			enable := euChange(slot, "enable", M{"iccid": res["new_iccid"], "isdp_aid": res["new_isdp_aid"], "eid": res["eid"], "auto_notify": simOpt(q, "auto_notify", true)}, true, false)
			delete(enable, "overview")
			res["enable_result"] = enable
			res["enabled"] = truth(enable["ok"])
			if !truth(enable["ok"]) {
				res["warning"] = "未自动启用，请手动确认：" + str(enable["error"])
				res["msg"] = str(res["msg"]) + "。" + str(res["warning"])
			} else {
				res["msg"] = str(res["msg"]) + "。" + str(enable["msg"])
				res["warning"] = simFirst(res["warning"], enable["warning"], enable["refresh_error"], enable["vowifi_auto_start_error"])
			}
		}
		phase := "failed"
		if truth(res["ok"]) {
			phase = "done"
		}
		if truth(res["needs_confirmation"]) {
			phase = "unconfirmed"
		}
		msg := simFirst(res["msg"], res["error"], "写卡失败")
		progress(phase, msg, num(res["apdu_count"], 0))
		euState.Lock()
		for _, key := range []string{"ok", "error", "new_iccid", "new_iccid_masked", "enable_result", "notification_sync", "warning", "needs_confirmation"} {
			if v, ok := res[key]; ok {
				if key == "new_iccid" {
					continue // Tracked browser jobs only need the masked ICCID.
				}
				if key == "enable_result" {
					enable := maps.Clone(obj(v))
					delete(enable, "iccid")
					v = enable
				}
				euState.job[key] = v
			}
		}
		euState.job["running"] = false
		euState.job["finished_at"] = time.Now().Unix()
		if !euFinishJournal(id, euState.job) {
			euState.job["warning"] = "写卡结果未能保存，重启后请核对号码与回执"
			res["warning"] = euState.job["warning"]
		}
		euState.Unlock()
		commEvent("euicc", fmt.Sprintf("SIM %d eSIM 写卡", slot), msg, truth(res["ok"]))
		res["operation_id"] = id
		return res
	}
	if !async {
		return worker()
	}
	initial := euJobStatus()
	go worker()
	return M{"ok": 1, "accepted": true, "started": true, "slot": slot, "smdp": parsed["smdp"], "download": initial}
}

func euAPI(method string, q M) M {
	invalid := failure
	if method == "euicc.download" {
		invalid = euRejectDownload
	}
	slot := simSlot(q, 2)
	if slot == 0 {
		return invalid("无效的 SIM 卡槽")
	}
	eid := str(q["eid"])
	if eid != "" && !euIDRE.MatchString(eid) {
		return invalid("无效的芯片 EID，请刷新卡槽")
	}
	verb := strings.TrimPrefix(method, "euicc.")
	if slot == 2 && simStandbyActive() {
		switch verb {
		case "parse_lpa", "download_status", "download_ack", "overview", "set_phone", "op_status":
		default:
			return invalid(standbyBlocked)
		}
	}
	switch verb {
	case "op_status":
		id := strings.ToLower(strings.TrimSpace(str(q["op_id"])))
		if id != "" && !euOpIDRE.MatchString(id) {
			return failure("无效的操作追踪编号")
		}
		return euOpStatus(id)
	case "download_ack":
		return euAcknowledge(str(q["operation_id"]), slot)
	case "download_status":
		id, valid := euDownloadID(q)
		if !valid {
			return failure("无效的写卡操作编号")
		}
		if id == "" {
			return M{"ok": 1, "download": euJobStatus()}
		}
		if q["slot"] == nil {
			slot = 0 // An ID alone can identify a job on either slot.
		}
		euState.Lock()
		defer euState.Unlock()
		return euDownloadResultLocked(id, slot)
	case "parse_lpa":
		return euParse(q)
	case "download":
		return euStartDownload(slot, q, true)
	case "overview":
		force := truth(q["force"])
		multiActive := slot == 2 && (voPending() || len(arr(voLive()["lines"])) > 0)
		quiet := q["no_reset"] == true || slot == 2 && simStandbyActive() || multiActive
		if !force && !multiActive {
			euState.Lock()
			raw, at := euCacheLoadLocked(slot)
			usable := euCacheUsableLocked(slot, raw, at, euCacheStaleTTL)
			var cloned M
			var gen uint64
			var alreadyRef bool
			if usable {
				cloned = maps.Clone(raw)
				gen = euState.gen[slot]
				alreadyRef = euState.refreshing[slot]
			}
			euState.Unlock()
			if usable {
				stale := time.Since(at) >= euCacheFreshTTL
				refreshing := false
				if stale {
					refreshing = euTriggerSWR(slot, gen, quiet) || alreadyRef
				}
				view := euAttachWorkspace(euAttachCacheMeta(euEnrich(cloned), true, stale, refreshing, at))
				return view
			}
		}
		var view M
		if quiet {
			view = voQuietOverview(slot)
		} else {
			view = euView(slot, true)
		}
		if !quiet && force && !voPending() && !truth(voConfig()["multi_enabled"]) && !truth(view["ok"]) && truth(view["can_reset"]) && simActive() == 3-slot {
			release, err := euBeginWrite()
			if err != nil {
				view["error"] = err.Error()
				view["download"] = euJobStatus()
				view["download_proxies"] = euHTTPSChoices()
				return view
			}
			defer release()
			euState.Lock()
			tried := euState.attempted[slot]
			euState.attempted[slot] = true
			euState.Unlock()
			if !tried {
				recovery := euChange(slot, "sim_reset", M{}, false, true)
				if ov := obj(recovery["overview"]); truth(ov["ok"]) {
					view = ov
					view["sim_reset_recovered"] = true
				} else if !truth(recovery["ok"]) {
					view["error"] = recovery["error"]
				}
				for k, v := range recovery {
					if strings.HasPrefix(k, "vowifi_") {
						view[k] = v
					}
				}
			}
		}
		if force {
			euCheckRecovered(slot, view)
		}
		if truth(view["ok"]) {
			euState.Lock()
			at := euState.at[slot]
			euState.Unlock()
			euAttachCacheMeta(view, false, false, false, at)
			euAttachWorkspace(view)
		} else {
			view["download"] = euJobStatus()
			view["download_proxies"] = euHTTPSChoices()
		}
		return view
	case "set_phone":
		if !euCIDRE.MatchString(strings.ToUpper(str(q["iccid"]))) {
			return failure("无效的 ICCID")
		}
		r := simSaveCard(M{"slot": slot, "iccid": q["iccid"], "phone": q["phone"]})
		if truth(r["ok"]) {
			multiActive := slot == 2 && (voPending() || len(arr(voLive()["lines"])) > 0)
			if multiActive {
				euCachePut(slot, nil)
				ov := voQuietOverview(slot)
				euState.Lock()
				at := euState.at[slot]
				euState.Unlock()
				r["overview"] = euAttachWorkspace(euAttachCacheMeta(ov, false, false, false, at))
			} else if raw, at := euCacheGetMaxAge(slot, euCacheFreshTTL); raw != nil {
				r["overview"] = euAttachWorkspace(euAttachCacheMeta(euEnrich(raw), true, false, false, at))
			} else {
				var ov M
				if slot == 2 && simStandbyActive() {
					ov = voQuietOverview(slot)
				} else {
					ov = euView(slot, true)
				}
				euState.Lock()
				freshAt := euState.at[slot]
				euState.Unlock()
				r["overview"] = euAttachWorkspace(euAttachCacheMeta(ov, false, false, false, freshAt))
			}
			r["phone"] = simCardPhones()[str(q["iccid"])]
		}
		return r
	}
	release, err := euBeginWrite()
	if err != nil {
		return failure(err.Error())
	}
	defer release()
	if slot == 2 && (voPending() || len(arr(voLive()["lines"])) > 0) {
		allowPendingReset := false
		if verb == "sim_reset" && voPending() {
			live := voLive()
			if len(arr(live["lines"])) == 0 && num(live["pid"], 0) == 0 {
				svc, _ := runCmd(4*time.Second, "systemctl", "is-active", voUnit)
				allowPendingReset = svc == "inactive" || svc == "failed"
			}
		}
		if !allowPendingReset {
			return failure("请先停止多号码待机并核实副卡状态")
		}
	}
	switch verb {
	case "enable", "disable", "delete", "sim_reset":
		return euChange(slot, verb, q, false, false)
	case "nickname", "notif_process", "notif_remove", "set_smdp":
		if simCallsBusy(slot) {
			return failure("通话期间无法操作卡片")
		}
		// Only explicit per-request choices may route a pending receipt. A
		// stale saved node must fail before opening the card, never go direct.
		var proxy string
		if verb == "notif_process" {
			var err error
			proxy, err = euDownloadOptions(slot, q)
			if err != nil {
				return failure(err.Error())
			}
		}
		res := euWith(slot, nil, q["no_reset"] == true, func(s euSession) M {
			if strings.HasPrefix(verb, "notif_") {
				s.setDownloadProxy(proxy)
				return euNotify(s, q, verb == "notif_process")
			}
			if _, err := euEID(s, eid); err != nil {
				return failure(err.Error())
			}
			if verb == "nickname" {
				cid := strings.ToUpper(str(q["iccid"]))
				if !euCIDRE.MatchString(cid) {
					return failure("无效的 ICCID")
				}
				if _, err := euTarget(s, cid, "", false); err != nil {
					return failure(err.Error())
				}
				return euSetNickname(s, cid, str(q["nickname"]))
			}
			address := euSMDP(str(q["smdp"]))
			if !euAddress.MatchString(address) {
				return failure("请输入有效的默认 SM-DP+ 域名")
			}
			r := s.run(30, "chip", "defaultsmdp", address)
			if truth(r["ok"]) {
				return M{"ok": 1, "default_smdp": address, "msg": "已修改芯片默认 SM-DP+ 服务器"}
			}
			return r
		})
		euCachePut(slot, nil)
		if verb == "nickname" && truth(res["ok"]) {
			ov := euView(slot, true)
			if truth(ov["ok"]) {
				euState.Lock()
				at := euState.at[slot]
				euState.Unlock()
				euAttachCacheMeta(ov, false, false, false, at)
				euAttachWorkspace(ov)
			}
			res["overview"] = ov
		}
		return res
	}
	return failure("未知的 eUICC 接口")
}

func euCLI(args []string) int {
	if len(args) == 0 {
		return 2
	}
	verb := strings.ReplaceAll(args[0], "-", "_")
	if verb == "info" {
		verb = "overview"
	}
	fs := flag.NewFlagSet("mu300-euicc", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fields := map[string]*string{}
	for _, key := range []string{"slot", "iccid", "aid", "nickname", "lpa", "smdp", "matching-id", "confirmation-code", "imei", "seq", "eid", "operation-id"} {
		fields[key] = fs.String(key, "", "")
	}
	enable := fs.Bool("auto-enable", false, "")
	quiet := fs.Bool("no-notify", false, "")
	if fs.Parse(args[1:]) != nil || fs.NArg() != 0 {
		return 2
	}
	q := M{"auto_enable": *enable, "auto_notify": !*quiet}
	for key, p := range fields {
		if *p == "" {
			continue
		}
		if key == "aid" {
			key = "isdp_aid"
		} else if key == "lpa" {
			key = "activation_code"
		}
		q[strings.ReplaceAll(key, "-", "_")] = *p
	}
	if verb == "download_status" || verb == "download_ack" {
		euRecoverDownload()
	}
	var r M
	if slot := simSlot(q, 2); slot != 0 && verb == "download" && (str(q["eid"]) == "" || euIDRE.MatchString(str(q["eid"]))) {
		r = euStartDownload(slot, q, false)
	} else {
		r = euAPI("euicc."+verb, q)
	}
	_ = json.NewEncoder(os.Stdout).Encode(r)
	if truth(r["ok"]) {
		return 0
	}
	return 1
}
