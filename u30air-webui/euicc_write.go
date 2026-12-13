package main

import (
	"errors"
	"fmt"
	"maps"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// The list is reread on the same leased channel. A missing target is success
// only for a post-delete read of a verified, complete list.
func euTarget(s euSession, cid, aid string, deleted bool) (euProfile, error) {
	rows, valid := euProfiles(s.run(25, "profile", "list"))
	if !valid {
		return euProfile{}, errors.New("无法确认号码列表或状态，请刷新后核对")
	}
	for _, p := range rows {
		if (cid != "" && p.cid == cid) || (aid != "" && p.aid == aid) {
			if (cid != "" && p.cid != cid) || (aid != "" && p.aid != aid) {
				return euProfile{}, errors.New("ICCID 与 ISD-P AID 不属于同一号码，已停止操作")
			}
			return p, nil
		}
	}
	if deleted {
		return euProfile{}, nil
	}
	return euProfile{}, errors.New("目标号码不在该芯片上，请刷新后核对")
}
func euUnknown(reason string) M { return M{"ok": 0, "needs_confirmation": true, "error": reason} }
func euWrite(s euSession, slot int, eid string, target euProfile, verb string) M {
	desired := map[string]string{"enable": "enabled", "disable": "disabled", "delete": ""}[verb]
	if target.state == desired {
		return M{"ok": 1, "unchanged": true}
	}
	tries := [][]string{{target.cid, "1"}, {target.cid, "0"}}
	if verb == "delete" {
		tries = [][]string{{target.cid}}
	}
	if len(target.aid) == 32 {
		if verb == "delete" {
			tries = append(tries, []string{target.aid})
		} else {
			tries = append(tries, []string{target.aid, "0"}, []string{target.aid, "1"})
		}
	}
	refusal := regexp.MustCompile(`(?i)^es10c_` + verb + `_profile: (refresh refused|iccid or aid not found|internal error, maybe illegal iccid/aid coding)$`)
	for i, a := range tries {
		active := simActive()
		if euSwitchBusy(pathFor) || active == 0 || (verb != "delete" && active != 3-slot) {
			return failure("目标槽可能正在提供数据，已停止操作")
		}
		res := s.run(45, append([]string{"profile", verb}, a...)...)
		if _, err := euEID(s, eid); err != nil {
			return euUnknown("无法核实操作后的原芯片，请刷新列表，勿重复操作")
		}
		cur, err := euTarget(s, target.cid, target.aid, verb == "delete")
		if err != nil {
			return euUnknown("操作结果待核实，请刷新号码列表，勿重复操作。" + err.Error())
		}
		if cur.state == desired {
			return M{"ok": 1}
		}
		reason := str(res["error"])
		if truth(res["ok"]) || truth(res["needs_confirmation"]) || cur != target || regexp.MustCompile(`(?i)超时|timed? ?out|无响应`).MatchString(reason) {
			return euUnknown("操作结果待核实，请刷新号码列表，勿重复操作")
		}
		if !refusal.MatchString(reason) || i+1 == len(tries) {
			return failure(simFirst(reason, "芯片拒绝操作"))
		}
	}
	return failure("芯片拒绝操作")
}

func euSync(s euSession, before map[int]M, cid, eid string, operations []string, expected string) M {
	if before == nil {
		return failure("操作前回执列表不可用")
	}
	after := euNotifications(s)
	if after == nil {
		return failure("操作后回执列表不可用")
	}
	var sent []int
	for _, seq := range slices.Sorted(maps.Keys(after)) {
		row := after[seq]
		if before[seq] != nil || !slices.Contains(operations, strings.ToLower(str(row["profileManagementOperation"]))) {
			continue
		}
		if expected != "" && strconv.Itoa(seq) != expected {
			continue
		}
		c := strings.ToUpper(str(row["iccid"]))
		if (c != "" && c != cid) || (c == "" && expected == "") {
			continue
		}
		if seq == 0 {
			return failure("当前 lpac 不支持单独处理序号 0")
		}
		if _, err := euEID(s, eid); err != nil {
			return failure(err.Error())
		}
		r := s.run(45, "notification", "process", "-r", strconv.Itoa(seq))
		if !truth(r["ok"]) {
			return failure(simFirst(r["error"], "回执上报失败"))
		}
		sent = append(sent, seq)
	}
	if expected != "" && len(sent) == 0 {
		return failure("未确认本次安装回执")
	}
	if len(sent) > 0 {
		left := euNotifications(s)
		for _, seq := range sent {
			if left == nil || left[seq] != nil {
				return failure("回执清理未确认")
			}
		}
	}
	return M{"ok": 1, "processed": len(sent)}
}

func euNotify(s euSession, q M, process bool) M {
	seq := "all"
	if val, exists := q["seq"]; exists {
		seq = str(val)
	}
	id, err := strconv.ParseUint(seq, 10, 32)
	if seq != "all" && (!euSeqRE.MatchString(seq) || err != nil) {
		return failure("无效的回执序号")
	}
	eid, err := euEID(s, str(q["eid"]))
	if err != nil {
		return failure(err.Error())
	}
	before := euNotifications(s)
	if before == nil {
		return failure("回执列表读取失败，未执行操作")
	}
	if seq != "all" && before[int(id)] == nil {
		return failure("未找到目标回执，请刷新列表")
	}
	if len(before) == 0 {
		return M{"ok": 1, "msg": "没有待处理回执"}
	}
	if seq != "all" && id == 0 {
		return failure("当前 lpac 不支持单独处理序号 0，请核对回执列表")
	}
	args := []string{"notification", "remove"}
	remove, timeout, msg := true, 30, "芯片内待处理通知记录已移除"
	if process {
		args[1] = "process"
		timeout = 60
		msg = "运营商通知回执已成功上报"
		remove = simOpt(q, "remove_after", true)
		if remove {
			args = append(args, "-r")
			msg += "并清理"
		}
	}
	if seq == "all" {
		args = append(args, "-a")
	} else {
		args = append(args, strconv.Itoa(int(id)))
	}
	res := s.run(timeout, args...)
	if !truth(res["ok"]) {
		return failure(simFirst(res["error"], "回执处理未完成，请刷新列表核对"))
	}
	if remove {
		if _, err := euEID(s, eid); err != nil {
			return failure(err.Error())
		}
		after := euNotifications(s)
		for n := range before {
			if after == nil || ((seq == "all" || n == int(id)) && after[n] != nil) {
				return failure("回执清理未确认，请刷新列表核对")
			}
		}
	}
	return M{"ok": 1, "msg": msg}
}

func euProfileChange(s euSession, slot int, verb string, q M) M {
	cid, aid := strings.ToUpper(str(q["iccid"])), strings.ToUpper(str(q["isdp_aid"]))
	eid, err := euEID(s, str(q["eid"]))
	if err != nil {
		return failure(err.Error())
	}
	notify := simOpt(q, "auto_notify", true)
	var before map[int]M
	if notify {
		before = euNotifications(s)
	}
	target, err := euTarget(s, cid, aid, false)
	if err != nil {
		return failure(err.Error())
	}
	disabled := false
	ops := []string{verb}
	if verb == "delete" && target.state == "enabled" {
		disable := euWrite(s, slot, eid, target, "disable")
		if !truth(disable["ok"]) {
			disable["error"] = "删除前自动停用失败：" + str(disable["error"])
			return disable
		}
		target.state = "disabled"
		disabled = true
		ops = append(ops, "disable")
	}
	r := euWrite(s, slot, eid, target, verb)
	if !truth(r["ok"]) {
		if disabled {
			r["disabled"] = true
			r["error"] = "号码已停用。" + str(r["error"])
		}
		return r
	}
	var sync M
	warning := ""
	if notify {
		sync = euSync(s, before, target.cid, eid, ops, "")
		if !truth(sync["ok"]) {
			warning = "回执同步未确认，请查看待处理回执"
		}
	}
	if verb == "delete" {
		simDBLock.Lock()
		meta := readJSON(euMetaFile)
		names := obj(meta["nicknames"])
		if _, ok := names[target.cid]; ok {
			delete(names, target.cid)
			if saveJSON(euMetaFile, meta) != nil {
				warning = strings.Trim(warning+"。本地备注清理失败", "。")
			}
		}
		simDBLock.Unlock()
	}
	action := map[string]string{"enable": "启用", "disable": "停用", "delete": "永久删除"}[verb]
	msg := fmt.Sprintf("已%s号码 %s", action, simMaskICCID(target.cid))
	if warning != "" {
		msg += "。" + warning
	}
	return M{"ok": 1, "slot": slot, "iccid": target.cid, "action": verb, "notification_sync": sync, "refresh_error": "", "warning": warning,
		"msg": msg, "refresh": disabled || (verb != "delete" && !truth(r["unchanged"]))}
}

func euAdded(before, after map[string]euProfile, reported string) euProfile {
	if len(after) != len(before)+1 {
		return euProfile{}
	}
	for k, v := range before {
		if a, ok := after[k]; !ok || a.aid != v.aid {
			return euProfile{}
		}
	}
	for k, v := range after {
		if _, ok := before[k]; !ok && (reported == "" || k == reported) {
			return v
		}
	}
	return euProfile{}
}

func euDownload(s euSession, slot int, q, parsed M) M {
	imei := simNonDigit.ReplaceAllString(str(q["imei"]), "")
	if imei != "" && (len(imei) < 14 || len(imei) > 16) {
		return failure("附带的 IMEI 长度需为 14 至 16 位数字")
	}
	args := []string{"profile", "download", "-s", str(parsed["smdp"])}
	for _, arg := range [][2]string{{"-m", str(parsed["matching_id"])}, {"-c", str(parsed["confirmation_code"])}, {"-i", imei}} {
		if arg[1] != "" {
			args = append(args, arg[0], arg[1])
		}
	}
	eid, err := euEID(s, str(q["eid"]))
	if err != nil {
		return failure(err.Error())
	}
	before, ok := euProfiles(s.run(30, "profile", "list"))
	if !ok {
		return failure("写卡前无法确认号码列表，未提交激活码，请先刷新")
	}
	var pending map[int]M
	notify := simOpt(q, "auto_notify", true)
	if notify {
		pending = euNotifications(s)
	}
	only := q["install_only"] == true
	if only && !euInstallReady(slot) {
		return failure("仅安装条件已变化，请先核对卡槽和通话状态，未提交激活码")
	}
	if id := str(q["operation_id"]); id != "" && !euBeforeSubmit(id, eid, before) {
		return failure("无法保存写卡前的校验记录，未提交激活码")
	}
	response := s.run(240, args...)
	uncertain := "写卡结果待核实，请刷新号码和回执，勿重复提交激活码"
	if _, err = euEID(s, eid); err != nil {
		return euUnknown(uncertain)
	}
	after, ok := euProfiles(s.run(30, "profile", "list"))
	data := obj(response["data"])
	fresh := euAdded(before, after, strings.ToUpper(simFirst(data["iccid"], response["iccid"])))
	if !truth(response["ok"]) {
		if !ok || !maps.Equal(before, after) || truth(response["needs_confirmation"]) || regexp.MustCompile(`(?i)超时|timed? ?out`).MatchString(str(response["error"])) {
			if fresh.cid != "" {
				uncertain = "检测到新增号码 " + simMaskICCID(fresh.cid) + "，" + uncertain
			}
			return euUnknown(uncertain)
		}
		return failure(simFirst(response["error"], "下载写入 eSIM 失败"))
	}
	if only && fresh.cid != "" {
		// One profile must have been added disabled; every old profile
		// including its enabled state must still match the preflight.
		delete(after, fresh.cid)
		if fresh.state != "disabled" || !maps.Equal(before, after) {
			return euUnknown("写入后号码启用状态与预期不符，请核实卡片，勿重复写卡")
		}
	}
	var sync M
	warning, msg := "", "eSIM 写入成功！卡号: "+simMaskICCID(fresh.cid)
	if fresh.cid == "" {
		warning = "无法唯一确认新号码，未改名或启用，请刷新号码列表核对"
		msg = "芯片已响应，写卡结果待核实"
	} else {
		if notify {
			sync = euSync(s, pending, fresh.cid, eid, []string{"install"}, str(data["seqNumber"]))
			if !truth(sync["ok"]) {
				warning = "安装回执同步未确认，请查看待处理回执"
			}
		}
		if nick := str(q["nickname"]); nick != "" {
			n := euSetNickname(s, fresh.cid, nick)
			if !truth(n["ok"]) {
				warning = strings.Trim(warning+"。备注保存失败", "。")
			}
		}
	}
	if warning != "" {
		msg += "。" + warning
	}
	return M{"ok": 1, "slot": slot, "smdp": parsed["smdp"], "eid": eid, "new_iccid": fresh.cid, "new_isdp_aid": fresh.aid, "new_iccid_masked": simMaskICCID(fresh.cid),
		"apdu_count": num(response["apdu_count"], 0), "notification_sync": sync, "enabled": false, "enable_result": nil, "needs_confirmation": fresh.cid == "", "warning": warning, "msg": msg}
}
