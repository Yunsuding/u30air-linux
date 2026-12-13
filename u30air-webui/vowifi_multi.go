package main

import (
	"errors"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
)

const voPendingSwitch = "/etc/mu300/ims-profile-pending.json"

var voLinePattern = regexp.MustCompile("^[a-f0-9]{24}$")
var voProfilePattern = regexp.MustCompile("^[0-9]{19,20}$")

func voProfileCID(s string) string {
	if len(s) == 20 {
		s = strings.TrimSuffix(strings.ToUpper(s), "F")
	}
	if !voProfilePattern.MatchString(s) {
		return ""
	}
	return s
}

// Same namespace as ims-go. Masks, labels, array indices and phone numbers
// can all collide or change. Keep full ICCIDs in the private config only.
func voLineID(cid string) string {
	if cid = voProfileCID(cid); cid == "" {
		return ""
	}
	return commDigest("u30air/ims-line/v1\x00" + cid)[:24]
}

func voPublicLines(cfg M) []string {
	keys := []string{}
	for _, cid := range commStrings(cfg["multi_profiles"]) {
		if id := voLineID(cid); id != "" {
			keys = append(keys, id)
		}
	}
	return keys
}

func voCandidates(cfg M) ([]M, map[string]string) {
	rows := []M{}
	known := map[string]string{}
	euState.Lock()
	view := euState.view[2]
	fresh := time.Since(euState.at[2]) < 5*time.Minute
	euState.Unlock()
	if fresh && truth(view["profiles_ok"]) {
		for _, p := range commListOf(view["profiles"]) {
			cid := voProfileCID(str(p["iccid"]))
			id := voLineID(cid)
			if id == "" {
				continue
			}
			if _, exists := known[id]; exists {
				return []M{}, nil
			}
			known[id] = cid
			label := simFirst(p["nickname"], obj(obj(cfg["card_policies"])[cid])["label"], p["provider"], p["profile_name"])
			rows = append(rows, M{"line_id": id, "iccid_masked": simMaskICCID(cid), "label": label, "enabled": p["enabled"] == true, "available": true})
		}
	}
	for _, cid := range commStrings(cfg["multi_profiles"]) {
		if id := voLineID(cid); id != "" && known[id] == "" {
			rows = append(rows, M{"line_id": id, "iccid_masked": simMaskICCID(cid), "label": str(obj(obj(cfg["card_policies"])[cid])["label"]), "enabled": false, "available": false})
		}
	}
	return rows, known
}

func voPatchLines(cfg, q M) error {
	if v, ok := q["busy_call_mode"]; ok {
		if v != "reject" && v != "record" {
			return errors.New("忙时来电策略无效")
		}
		cfg["busy_call_mode"] = v
	}
	enabled := cfg["multi_enabled"] == true
	before := enabled
	if raw, present := q["multi_enabled"]; present {
		var ok bool
		if enabled, ok = raw.(bool); !ok {
			return errors.New("多号码开关无效")
		}
	}
	if enabled && num(cfg["slot"], 0) != 2 {
		return errors.New("多号码待机仅允许使用 SIM 2 副卡")
	}
	old := voPublicLines(cfg)
	keys := old
	if raw, present := q["multi_profiles"]; present {
		switch raw.(type) {
		case []any, []string:
		default:
			return errors.New("待机号码列表无效")
		}
		keys = commStrings(raw)
	}
	if len(keys) > 8 || enabled && len(keys) < 2 {
		return errors.New("请在 SIM 2 上选择 2 至 8 个待机号码")
	}
	if enabled && !before || !slices.Equal(old, keys) {
		rows, known := voCandidates(cfg)
		var selected []string
		active := 0
		for _, id := range keys {
			cid := known[id]
			if !voLinePattern.MatchString(id) || cid == "" || slices.Contains(selected, cid) {
				return errors.New("待机号码重复或无法确认，请重新读取 SIM 2")
			}
			selected = append(selected, cid)
		}
		for _, row := range rows {
			if row["enabled"] == true {
				active++
				if enabled && !slices.Contains(keys, str(row["line_id"])) {
					return errors.New("待机列表须包含副卡当前已启用的号码")
				}
			}
		}
		if enabled && active != 1 {
			return errors.New("无法确认 SIM 2 当前启用的号码，请重新读取")
		}
		if enabled && simActive() != 1 {
			return errors.New("请先确认 SIM 1 正在提供数据连接")
		}
		cfg["multi_profiles"] = append([]string{}, selected...)
	}
	cfg["multi_enabled"] = enabled
	return nil
}

// Fail closed on a stale UI, including requests to an older daemon that
// would silently ignore line_id. The daemon independently checks ownership.
func voLineGuard(q M, required bool) error {
	id := str(q["line_id"])
	if id == "" && !required {
		return nil
	}
	live := voLive()
	lines := commListOf(live["lines"])
	if id == "" {
		if len(lines) > 0 || truth(voConfig()["multi_enabled"]) {
			return errors.New("请先选择待机号码")
		}
		return nil
	}
	if voLinePattern.MatchString(id) {
		for _, line := range lines {
			if line["line_id"] == id {
				return nil
			}
		}
	}
	return errors.New("待机号码已变化，请刷新状态后重试")
}

// This path cannot start a radio or trigger the ordinary overview reset
// fallback. A nil active-slot callback forbids the Linux SFUN fallback.
var voQuietOpen = func(slot int) (euSession, error) {
	if testRoot != "" {
		return nil, errors.New("测试模式禁用真实 eSIM 通道")
	}
	return euPlatformSession(pathFor, slot, nil, nil)
}

func voQuietOverview(slot int) M {
	if slot != 2 || simActive() != 1 || euSwitchBusy(pathFor) || simVoiceBusy() || truth(euJobStatus()["running"]) {
		return failure("请确认 SIM 2 为副卡，且未在通话、切卡或写卡")
	}
	unlock, err := simATGuard(slot, 10)
	if err != nil {
		return failure(err.Error())
	}
	defer unlock()
	session, err := voQuietOpen(slot)
	if err != nil {
		return failure("无法只读访问副卡，请稍后重试")
	}
	defer session.close()
	view := euOverview(session, slot)
	euCachePut(slot, view)
	return euEnrich(view)
}

func voPending() bool {
	_, err := os.Lstat(pathFor(voPendingSwitch))
	return !os.IsNotExist(err)
}

func voAcknowledgeSwitch(q M) M {
	id := str(q["line_id"])
	if q["confirm"] != true || !voLinePattern.MatchString(id) || !voPending() {
		return failure("请核对副卡当前号码，再明确确认解除锁定")
	}
	release, err := euBeginWrite()
	if err != nil {
		return failure(err.Error())
	}
	defer release()
	stopped := func() bool {
		s, _ := runCmd(4*time.Second, "systemctl", "is-active", voUnit)
		return (s == "inactive" || s == "failed") && num(voLive()["pid"], 0) == 0
	}
	if !stopped() {
		return failure("请先停止 Wi-Fi Calling 服务并核对副卡")
	}
	view := voQuietOverview(2)
	if !truth(view["ok"]) || !truth(view["profiles_ok"]) || truth(view["partial"]) {
		return failure("无法完整读取副卡，已保留锁定")
	}
	var active []string
	for _, p := range commListOf(view["profiles"]) {
		if p["enabled"] == true {
			active = append(active, str(p["line_id"]))
		}
	}
	if len(active) != 1 || active[0] != id {
		return failure("当前启用号码与确认目标不一致，已保留锁定")
	}
	// Read EF_ICCID independently of the eUICC list. No reset or retry.
	raw, err := simAT(2, "AT+CRSM=176,12258,0,0,10", 4, 6)
	bcd := []byte(simMatch(`(?i)\+CRSM:\s*144,\s*0,\s*"?([0-9a-f]{20})"?`, raw))
	for i := 0; i+1 < len(bcd); i += 2 {
		bcd[i], bcd[i+1] = bcd[i+1], bcd[i]
	}
	if err != nil || voLineID(string(bcd)) != id || simActive() != 1 || euSwitchBusy(pathFor) || !stopped() {
		return failure("副卡身份或服务状态不一致，已保留锁定")
	}
	if err := os.Remove(pathFor(voPendingSwitch)); err != nil {
		return failure("未能解除切换锁定，请重新核对状态")
	}
	return M{"ok": 1, "msg": "已解除切换锁定，服务保持停止"}
}
