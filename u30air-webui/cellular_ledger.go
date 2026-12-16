package main

import (
	"errors"
	"fmt"
	"maps"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const simTrafficLive = "/run/mu300/traffic"

var simLedgerLock sync.Mutex
var simFields = [][2]string{
	{"RESET_DAY", "reset_day"}, {"CAP", "cap_gb"}, {"DAILY", "daily_gb"}, {"WARN", "warn_pct"},
	{"CUT", "over_limit_action"}, {"DAILY_CUT", "over_limit_action"}, {"PLAN", "nickname"},
}

func simInterface(slot int) string {
	if slot == 2 {
		return "sipa_eth8"
	}
	return "sipa_eth0"
}
func simLimit(v any) int {
	n, _ := strconv.ParseFloat(str(v), 64)
	if n <= 0 || n > 9000000 || math.IsNaN(n) {
		return 0
	}
	return int(math.RoundToEven(n * (1 << 30)))
}
func simSettings(profile M) map[string]string {
	cut := "0"
	if profile["over_limit_action"] == "cut_data" {
		cut = "1"
	}
	plan := strings.TrimSpace(strings.NewReplacer("\r", " ", "\n", " ", "\t", " ").Replace(str(profile["nickname"])))
	return map[string]string{"RESET_DAY": strconv.Itoa(max(1, min(31, num(profile["reset_day"], 1)))), "CAP": strconv.Itoa(simLimit(profile["cap_gb"])),
		"DAILY": strconv.Itoa(simLimit(profile["daily_gb"])), "WARN": strconv.Itoa(max(1, min(100, num(profile["warn_pct"], 90)))),
		"CUT": cut, "DAILY_CUT": cut, "PLAN": simClip(plan, 64)}
}
func simInitialConf(p M, device string) string {
	settings := simSettings(p)
	var b strings.Builder
	for _, f := range simFields {
		fmt.Fprintf(&b, "%s=%s\n", f[0], settings[f[0]])
	}
	b.WriteString("COUNT=total\nDEVICE=" + device + "\n")
	return b.String()
}
func simReplaceConf(raw, key, value string) string {
	row := key + "=" + value
	lines := strings.Split(strings.TrimSuffix(raw, "\n"), "\n")
	found := false
	for i, s := range lines {
		if strings.HasPrefix(s, key+"=") {
			lines[i] = row
			found = true
		}
	}
	if !found {
		lines = append(lines, row)
	}
	return strings.Join(lines, "\n") + "\n"
}
func simReadFile(path, fallback string) (string, error) {
	data, err := os.ReadFile(pathFor(path))
	if os.IsNotExist(err) {
		return fallback, nil
	}
	return string(data), err
}
func simRemove(path string) error {
	err := os.Remove(pathFor(path))
	if os.IsNotExist(err) {
		return nil
	}
	return err
}
func simTrafficControl(action string) error {
	_, err := runCmd(16*time.Second, "systemctl", action, "mu300-traffic.service")
	return err
}
func simPutLedger(dir, conf, data string) error {
	if err := writeAtomic(filepath.Join(dir, "conf"), []byte(conf), 0644); err != nil {
		return err
	}
	return writeAtomic(filepath.Join(dir, "ledger"), []byte(data), 0644)
}
func simStartLedger(dir, conf, ledger string) error {
	if err := simPutLedger(dir, conf, ledger); err != nil {
		return err
	}
	for _, name := range []string{"ledger", "summary"} {
		if err := simRemove(filepath.Join(simTrafficLive, name)); err != nil {
			return err
		}
	}
	if err := simTrafficControl("start"); err != nil {
		return err
	}
	return simTrafficControl("is-active")
}
func simRestoreLedger(dir, prev string) error {
	if err := simTrafficControl("stop"); err != nil {
		return err
	}
	old := filepath.Join(dir, "by-iccid", prev)
	conf, e := os.ReadFile(pathFor(filepath.Join(old, "conf")))
	if e != nil {
		return e
	}
	ledger, e := os.ReadFile(pathFor(filepath.Join(old, "ledger")))
	if e != nil || len(ledger) == 0 {
		return errors.New("缺少流量回退副本")
	}
	if err := simStartLedger(dir, string(conf), string(ledger)); err != nil {
		return err
	}
	return simRemove(filepath.Join(dir, "swap-pending"))
}
func simActiveCard(slot int) string {
	if slot < 1 || slot > 2 || slot != simActive() || euSwitchBusy(pathFor) {
		return ""
	}
	return strings.ToUpper(str(obj(simSlotCache()[strconv.Itoa(slot-1)])["iccid"]))
}
func simSyncLedger(cid string, slot int) bool {
	simLedgerLock.Lock()
	defer simLedgerLock.Unlock()
	return simSwapLedger(cid, slot) == nil
}

// Commit the active marker only after the restarted service sees the new
// bearer. swap-pending survives an interrupted restart or failed rollback.
func simSwapLedger(cid string, slot int) error {
	if !simCIDRE.MatchString(cid) || simActiveCard(slot) != cid {
		return errors.New("活动卡无法确认")
	}
	dir := simTrafficStore()
	marker, pending := filepath.Join(dir, "active-iccid"), filepath.Join(dir, "swap-pending")
	by := filepath.Join(dir, "by-iccid")
	arch := filepath.Join(by, cid)
	device := simInterface(slot)
	prev, err := simReadFile(marker, "")
	if err != nil {
		return err
	}
	prev = strings.ToUpper(strings.TrimSpace(prev))
	if prev != "" && !simCIDRE.MatchString(prev) {
		return errors.New("账本卡号无效")
	}
	if euExists(pathFor(pending)) {
		if previous := readText(pending); previous == prev && prev != "" {
			if err = simRestoreLedger(dir, prev); err != nil {
				return err
			}
		} else if prev == "" || !simCIDRE.MatchString(previous) {
			return errors.New("账本归属待核实")
		} else if err = simRemove(pending); err != nil {
			return err
		}
	}
	conf, ledger := filepath.Join(dir, "conf"), filepath.Join(dir, "ledger")
	if prev == "" || prev == cid {
		if simTrafficConf(conf)["DEVICE"] != device {
			if _, err = runCmd(16*time.Second, simTrafficBin, "set", "device", device); err != nil {
				return err
			}
			simClearTraffic()
			if simTrafficConf(conf)["DEVICE"] != device {
				return errors.New("流量网卡回读与当前卡槽不符")
			}
		}
		if prev == "" {
			for _, name := range []string{"conf", "ledger"} {
				b, e := os.ReadFile(pathFor(filepath.Join(dir, name)))
				if os.IsNotExist(e) {
					continue
				}
				if e != nil {
					return e
				}
				if e = writeAtomic(filepath.Join(arch, name), b, 0644); e != nil {
					return e
				}
			}
			if simActiveCard(slot) != cid {
				return errors.New("活动卡已改变")
			}
			return writeAtomic(marker, []byte(cid+"\n"), 0644)
		}
		return nil
	}
	db, err := simReadCardDB()
	if err != nil {
		return err
	}
	profile := obj(obj(db["cards"])[cid])
	newConf, e := simReadFile(filepath.Join(arch, "conf"), simInitialConf(profile, device))
	if e != nil {
		return e
	}
	newConf = simReplaceConf(newConf, "DEVICE", device)
	newLedger, e := simReadFile(filepath.Join(arch, "ledger"), "mu300-traffic 1\n")
	if e != nil {
		return e
	}
	if !strings.HasPrefix(newLedger, "mu300-traffic 1\n") && !strings.HasPrefix(newLedger, "v 1\n") {
		return errors.New("归档账本格式无效")
	}
	if _, err = runCmd(16*time.Second, simTrafficBin, "save"); err != nil {
		return err
	}
	committed := false
	defer func() {
		simClearTraffic()
		if !committed {
			if euExists(pathFor(pending)) {
				_ = simRestoreLedger(dir, prev)
			} else {
				_ = simTrafficControl("start")
			}
		}
	}()
	if err = simTrafficControl("stop"); err != nil {
		return err
	}
	oldConf, e := simReadFile(conf, "")
	if e != nil {
		return e
	}
	data, e := simReadFile(filepath.Join(simTrafficLive, "ledger"), "")
	if e != nil {
		return e
	}
	if data == "" {
		data, e = simReadFile(ledger, "")
	}
	if e != nil || data == "" {
		return errors.New("保存后未找到原卡账本")
	}
	if e = simPutLedger(filepath.Join(by, prev), oldConf, data); e != nil {
		return e
	}
	if e = writeAtomic(pending, []byte(prev+"\n"), 0600); e != nil {
		return e
	}
	if e = simStartLedger(dir, newConf, newLedger); e != nil {
		return e
	}
	raw, e := runCmd(16*time.Second, simTrafficBin, "json", "1")
	if e != nil {
		return e
	}
	snapshot, e := simTrafficJSON(raw)
	if e != nil || snapshot["device"] != device || simActiveCard(slot) != cid {
		return errors.New("流量服务网卡或活动卡不符")
	}
	if err = writeAtomic(marker, []byte(cid+"\n"), 0644); err != nil {
		return err
	}
	committed = true
	return simRemove(pending)
}

func simApplyChanges(cid string, slotHint int, profile M, changes map[string]string, requireActive bool) M {
	dir := simTrafficStore()
	archive := filepath.Join(dir, "by-iccid", cid, "conf")
	failed := M{}
	failAll := func(reason string) M {
		for key := range changes {
			failed[strings.ToLower(key)] = reason
		}
		if truth(profile["traffic_archive_pending"]) || len(changes) == 0 {
			failed["archive"] = reason
		}
		return failed
	}
	slot := simActive()
	active := simActiveCard(slot)
	marker := filepath.Join(dir, "active-iccid")
	if slot == 0 || euSwitchBusy(pathFor) {
		return failAll("活动卡状态未知")
	}
	if requireActive && (slot != slotHint || active != cid) {
		return failAll("活动卡已改变，请刷新后重新保存")
	}
	if active != cid {
		if readText(marker) == cid {
			return failAll("活动卡和账本不符")
		}
		conf, err := simReadFile(archive, simInitialConf(profile, simInterface(slotHint)))
		if err != nil {
			return failAll("无法读取归档")
		}
		for _, f := range simFields {
			if v, ok := changes[f[0]]; ok {
				conf = simReplaceConf(conf, f[0], v)
			}
		}
		if err = writeAtomic(archive, []byte(conf), 0644); err != nil {
			return failAll("归档写入失败")
		}
		return failed
	}
	still := func() bool {
		return simActiveCard(slot) == cid && (!euExists(pathFor(marker)) || readText(marker) == cid)
	}
	if !still() || simSwapLedger(cid, slot) != nil {
		return failAll("活动卡或账本发生变化")
	}
	livePath := filepath.Join(dir, "conf")
	live := simTrafficConf(livePath)
	for _, field := range simFields {
		key := field[0]
		v, ok := changes[key]
		if !ok {
			continue
		}
		k := strings.ToLower(key)
		if !still() {
			failed[k] = "活动卡发生变化"
			continue
		}
		if current, found := live[key]; found && current == v {
			continue
		}
		if key == "CUT" || key == "DAILY_CUT" {
			if v == "1" {
				v = "on"
			} else {
				v = "off"
			}
		}
		row := muAPI("traffic.set", M{"key": k, "value": v})
		simClearTraffic()
		if !truth(row["ok"]) {
			failed[k] = simFirst(row["error"], "同步失败")
		}
	}
	data, err := os.ReadFile(pathFor(livePath))
	confirmed := simTrafficValues(data)
	if err != nil || !still() || confirmed["DEVICE"] != simInterface(slot) {
		failed["archive"] = "无法确认活动卡或流量网卡"
		return failAll("无法确认活动卡或流量网卡")
	}
	if writeAtomic(archive, data, 0644) != nil {
		failed["archive"] = "无法确认活动卡或归档失败"
	}
	for k, want := range changes {
		got, found := confirmed[k]
		if key := strings.ToLower(k); (!found || got != want) && failed[key] == nil {
			failed[key] = "回读与设定值不一致"
		}
	}
	return failed
}

// The quota form refers to the card shown when the form loaded. A normal
// profile edit can still target an inactive card, but a quota edit must not.
func simConfirmQuotaCard(slot int, cid string) bool {
	dir := simTrafficStore()
	marker := filepath.Join(dir, "active-iccid")
	if simActiveCard(slot) != cid || euExists(pathFor(filepath.Join(dir, "swap-pending"))) ||
		(euExists(pathFor(marker)) && readText(marker) != cid) {
		return false
	}
	release, err := simATGuard(slot, 3)
	if err != nil {
		return false
	}
	defer release()
	return simReadID(slot) == cid && simActiveCard(slot) == cid
}

func simSaveCard(q M) M {
	cid := strings.ToUpper(strings.TrimSpace(str(q["iccid"])))
	slot := simSlot(q, 0)
	requireActive := truth(q["require_active"])
	if cid == "" && slot != 0 && !requireActive {
		cid = str(obj(simSlotCache()[strconv.Itoa(slot-1)])["iccid"])
	}
	if !simCIDRE.MatchString(cid) {
		return failure("请先检测卡槽并读取有效 ICCID 后再保存卡片档案")
	}
	requested := map[string]bool{}
	for _, f := range simFields {
		if _, ok := q[f[1]]; ok {
			requested[f[0]] = true
		}
	}
	if len(requested) > 0 || requireActive {
		if !simChangeLock.TryLock() {
			return failure("正在切卡，请稍后再保存流量策略")
		}
		defer simChangeLock.Unlock()
		simLedgerLock.Lock()
		defer simLedgerLock.Unlock()
		if requireActive && !simConfirmQuotaCard(slot, cid) {
			return failure("无法确认当前 SIM 卡与账本归属，请重新检测卡槽后再保存")
		}
	}
	simDBLock.Lock()
	db, err := simReadCardDB()
	if err != nil {
		simDBLock.Unlock()
		return failure("卡片档案读取失败，已保留原文件")
	}
	cards := obj(db["cards"])
	prev := obj(cards[cid])
	p := maps.Clone(prev)
	for key, n := range map[string]int{"nickname": 40, "carrier_custom": 32, "notes": 120} {
		if v, ok := q[key]; ok {
			p[key] = simClip(strings.TrimSpace(str(v)), n)
		}
	}
	if v, ok := q["phone"]; ok {
		s := simClip(strings.TrimSpace(regexp.MustCompile(`[^0-9+ -]`).ReplaceAllString(str(v), "")), 24)
		p["phone"] = s
		p["phone_source"] = ""
		if s != "" {
			p["phone_source"] = "manual"
		}
	}
	if requested["RESET_DAY"] {
		p["reset_day"] = min(31, max(1, num(q["reset_day"], 1)))
	}
	if requested["WARN"] {
		p["warn_pct"] = min(100, max(1, num(q["warn_pct"], 90)))
	}
	for _, key := range []string{"cap_gb", "daily_gb"} {
		if value, ok := q[key]; ok {
			n, e := strconv.ParseFloat(simFirst(value, "0"), 64)
			if e != nil || math.IsNaN(n) || math.IsInf(n, 0) || n > 9000000 {
				simDBLock.Unlock()
				return failure("流量上限数值无效")
			}
			p[key] = max(0.0, math.RoundToEven(n*100)/100)
		}
	}
	if requested["CUT"] {
		action := simFirst(q["over_limit_action"], "none")
		if !slices.Contains([]string{"none", "switch_sim", "cut_data"}, action) {
			simDBLock.Unlock()
			return failure("无效的超额策略")
		}
		p["over_limit_action"] = action
	}
	prior := simSettings(prev)
	pending := map[string]bool{}
	for _, v := range arr(prev["traffic_pending"]) {
		pending[str(v)] = true
	}
	changes := map[string]string{}
	for k, v := range simSettings(p) {
		if requested[k] && (requireActive || v != prior[k] || pending[k] || k == "CUT" || k == "DAILY_CUT") {
			changes[k] = v
			pending[k] = true
		}
	}
	// A crash after the profile commit must not authorize a failover using
	// unconfirmed limits. The next save reconciles pending fields.
	if len(changes) > 0 {
		p["traffic_pending"] = slices.Sorted(maps.Keys(pending))
	}
	p["updated_at"] = time.Now().Unix()
	cards[cid] = p
	err = saveJSON(simCardsFile, db)
	simDBLock.Unlock()
	if err != nil {
		return failure("卡片档案保存失败")
	}
	result := M{"ok": 1, "iccid": cid, "iccid_masked": simMaskICCID(cid), "profile": p, "profile_saved": true, "msg": "SIM 卡片档案已保存"}
	if len(requested) == 0 {
		return result
	}
	if len(changes) == 0 && !truth(prev["traffic_archive_pending"]) {
		return result
	}
	failed := simApplyChanges(cid, slot, p, changes, requireActive)
	for k := range changes {
		if failed[strings.ToLower(k)] != nil {
			pending[k] = true
		} else {
			delete(pending, k)
		}
	}
	simDBLock.Lock()
	db, err = simReadCardDB()
	if current, ok := obj(db["cards"])[cid].(M); err != nil || !ok {
		failed["traffic_pending"] = "无法重新读取卡片档案，未更新待同步项目"
	} else {
		delete(current, "traffic_pending")
		delete(current, "traffic_archive_pending")
		if len(pending) > 0 {
			current["traffic_pending"] = slices.Sorted(maps.Keys(pending))
		}
		if failed["archive"] != nil {
			current["traffic_archive_pending"] = true
		}
		if saveJSON(simCardsFile, db) != nil {
			failed["traffic_pending"] = "待同步项目保存失败"
		} else {
			result["profile"] = current
		}
	}
	simDBLock.Unlock()
	if len(failed) > 0 {
		msg := "SIM 卡片档案已保存，流量策略同步失败：" + strings.Join(slices.Sorted(maps.Keys(failed)), "、")
		result["ok"], result["partial"], result["traffic_failed"], result["error"], result["msg"] = 0, true, failed, msg, msg
	} else {
		result["msg"] = "SIM 卡片档案与独立流量策略已保存"
	}
	return result
}
