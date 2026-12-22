package main

import (
	"errors"
	"fmt"
	"math"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

const euMetaFile = "/etc/mu300/euicc-meta.json"
const euDeployLock = "/run/u30air-deploy.lock"

var (
	euIDRE            = regexp.MustCompile(`^[0-9]{32}$`)
	euCIDRE           = regexp.MustCompile(`^[0-9A-F]{15,20}$`)
	euAddress         = regexp.MustCompile(`^[A-Za-z0-9._-]+(:[0-9]{1,5})?$`)
	euScheme          = regexp.MustCompile(`(?i)^https?://`)
	euSeqRE           = regexp.MustCompile(`^[0-9]{1,10}$`)
	euPlatformSession = func(path func(string) string, slot int, active func() int, progress euProgress) (euSession, error) {
		return nil, errors.New("本平台不支持 eUICC 通道")
	}
	euLockDeploy = func(path string) (func(), error) {
		if testRoot != "" {
			return func() {}, nil
		}
		return nil, errors.New("本平台不支持 eUICC 写卡锁")
	}
	euControlBusy = func(p string) bool { return euExists(p) }
	euOpen        = func(slot int, progress euProgress, noReset bool) (euSession, error) {
		if testRoot != "" {
			return nil, errors.New("测试模式禁用真实 eSIM 通道")
		}
		active := simActive
		if noReset {
			active = nil // No SFUN recovery on an in-use standby SIM.
		}
		return euPlatformSession(pathFor, slot, active, progress)
	}
)

// Lock before accepting a job. Only the worker releases both locks, after
// optional activation and IMS restoration, including gaps between APDU sessions.
func euBeginWrite() (func(), error) {
	if !simChangeLock.TryLock() {
		return nil, errors.New("当前正在操作 SIM 或 eSIM，请稍后重试")
	}
	release, err := euLockDeploy(pathFor(euDeployLock))
	if err != nil {
		simChangeLock.Unlock()
		return nil, err
	}
	return func() {
		release()
		simChangeLock.Unlock()
	}, nil
}

func euExists(p string) bool { _, err := os.Stat(p); return err == nil }
func euSwitchBusy(path func(string) string) bool {
	return euExists(path("/run/mu300/sim-switching")) ||
		(euExists(path("/run/mu300/sim-sequence")) && euControlBusy(path("/run/mu300/sim-control.lock")))
}
func simFirst(vals ...any) string {
	for _, v := range vals {
		if s := str(v); s != "" {
			return s
		}
	}
	return ""
}
func simMap(v any) M {
	m := obj(v)
	if m == nil {
		return M{}
	}
	return m
}
func simOpt(q M, key string, def bool) bool {
	v, ok := q[key]
	if !ok {
		return def
	}
	return truth(v)
}
func simClip(s string, n int) string { r := []rune(s); return string(r[:min(len(r), n)]) }
func euSMDP(raw string) string {
	return strings.Trim(euScheme.ReplaceAllString(strings.TrimSpace(raw), ""), "/ ")
}
func euParse(q M) M {
	ac := strings.Trim(strings.TrimSpace(str(q["activation_code"])), "'\"")
	smdp, mid, cc := strings.TrimSpace(str(q["smdp"])), strings.TrimSpace(str(q["matching_id"])), strings.TrimSpace(str(q["confirmation_code"]))
	oid, required := "", false
	if ac != "" {
		body := ac
		if len(body) >= 4 && strings.EqualFold(body[:4], "LPA:") {
			body = body[4:]
		}
		if strings.HasPrefix(body, "1$") {
			fields := strings.Split(body, "$")
			if v := strings.TrimSpace(fields[1]); v != "" {
				smdp = v
			}
			if len(fields) >= 3 {
				mid = strings.TrimSpace(fields[2])
			}
			if len(fields) >= 4 {
				oid = strings.TrimSpace(fields[3])
			}
			if len(fields) >= 5 {
				required = strings.TrimSpace(fields[4]) == "1"
			}
		} else if smdp == "" && strings.Contains(ac, ".") && !strings.ContainsAny(ac, "$ ") {
			smdp = ac
		} else if smdp != "" && mid == "" {
			mid = ac
		}
	}
	smdp = euSMDP(smdp)
	if !euAddress.MatchString(smdp) {
		return failure("无效的 SM-DP+ 服务器域名，请检查激活码格式")
	}
	if strings.ContainsAny(mid+cc+oid, "\r\n\x00") {
		return failure("激活码或确认码包含非法字符")
	}
	if required && cc == "" {
		return M{"ok": 0, "error": "该 eSIM 二维码要求填写确认码 (Confirmation Code)", "confirmation_required": true}
	}
	lpa := "LPA:1$" + smdp + "$" + mid
	if oid != "" || required {
		lpa += "$" + oid
	}
	if required {
		lpa += "$1"
	}
	return M{"ok": 1, "smdp": smdp, "matching_id": mid, "oid": oid, "confirmation_required": required, "confirmation_code": cc, "lpa_str": lpa}
}

func euRegion(cid string) M {
	mk := func(c, n, f string) M { return M{"code": c, "name": n, "flag": f} }
	if !strings.HasPrefix(cid, "89") {
		return mk("GLOBAL", "全球漫游", "🌐")
	}
	if len(cid) >= 16 && strings.Trim(cid[2:], cid[2:3]) == "" {
		return mk("SEED", "空白种子占位", "💳")
	}
	for _, r := range [][4]string{
		{"89852", "HK", "中国香港", "🇭🇰"},
		{"89853", "MO", "中国澳门", "🇲🇴"},
		{"89886", "TW", "中国台湾", "🇹🇼"},
		{"8986", "CN", "中国大陆", "🇨🇳"},
		{"8944", "GB", "英国", "🇬🇧"},
		{"8901", "US", "美国", "🇺🇸"},
		{"8981", "JP", "日本", "🇯🇵"},
		{"8982", "KR", "韩国", "🇰🇷"},
		{"8965", "SG", "新加坡", "🇸🇬"},
		{"8966", "TH", "泰国", "🇹🇭"},
		{"8960", "MY", "马来西亚", "🇲🇾"},
		{"8962", "ID", "印度尼西亚", "🇮🇩"},
		{"8963", "PH", "菲律宾", "🇵🇭"},
		{"8984", "VN", "越南", "🇻🇳"},
		{"8961", "AU", "澳大利亚", "🇦🇺"},
		{"8964", "NZ", "新西兰", "🇳🇿"},
		{"8949", "DE", "德国", "🇩🇪"},
		{"8933", "FR", "法国", "🇫🇷"},
		{"8931", "NL", "荷兰", "🇳🇱"},
		{"8934", "ES", "西班牙", "🇪🇸"},
		{"8939", "IT", "意大利", "🇮🇹"},
		{"8941", "CH", "瑞士", "🇨🇭"},
		{"8943", "AT", "奥地利", "🇦🇹"},
		{"8948", "PL", "波兰", "🇵🇱"},
		{"89353", "IE", "爱尔兰", "🇮🇪"},
		{"89351", "PT", "葡萄牙", "🇵🇹"},
		{"8946", "SE", "瑞典", "🇸🇪"},
		{"89358", "FI", "芬兰", "🇫🇮"},
		{"89372", "EE", "爱沙尼亚", "🇪🇪"},
		{"89302", "CA", "加拿大", "🇨🇦"},
		{"89971", "AE", "阿联酋", "🇦🇪"},
		{"8990", "TR", "土耳其", "🇹🇷"},
	} {
		if strings.HasPrefix(cid, r[0]) {
			return mk(r[1], r[2], r[3])
		}
	}
	return mk("INTL", "海外漫游", "🌍")
}

func euCapacity(free, count, peak int) M {
	round := func(n float64) float64 { return math.RoundToEven(n*10) / 10 }
	free = max(free, 0)
	peak = max(peak, free)
	tier, desc := round(float64(peak)/1024), "未知容量"
	switch {
	case peak >= 900*1024:
		tier = max(tier, 1220)
		desc = "1.2MB 大容量芯片 (U6 级)"
	case peak >= 430*1024:
		tier = max(tier, 480)
		desc = "512KB 中大容量芯片 (U3 级)"
	case peak >= 340*1024:
		tier = max(tier, 420)
		desc = "420KB 标准容量芯片"
	case peak >= 180*1024:
		tier = max(tier, 220)
		desc = "210KB 标准芯片 (U1 级)"
	case peak > 0:
		tier = max(128, round(float64(peak+count*35840)/1024))
		desc = "标准 eUICC 芯片"
	}
	kb := round(float64(free) / 1024)
	used, pct := round(max(0, tier-kb)), 0.0
	if tier > 0 {
		pct = round(used / tier * 100)
	}
	return M{"free_bytes": free, "free_kb": kb, "total_kb_est": tier, "used_kb_est": used, "used_pct_est": pct, "tier_label": desc, "est_profiles_remaining": free / (35 * 1024)}
}

type euProfile struct{ cid, aid, state string }

func euProfiles(res M) (map[string]euProfile, bool) {
	rows, ok := res["data"].([]any)
	if !truth(res["ok"]) || !ok || rows == nil {
		return nil, false
	}
	result := make(map[string]euProfile, len(rows))
	ids := map[string]bool{}
	for _, item := range rows {
		row := obj(item)
		raw, ok := row["iccid"].(string)
		p := euProfile{strings.ToUpper(raw), strings.ToUpper(str(row["isdpAid"])), strings.ToLower(str(row["profileState"]))}
		if !ok || !euCIDRE.MatchString(p.cid) || result[p.cid].cid != "" ||
			(p.state != "enabled" && p.state != "disabled") ||
			(p.aid != "" && (!euHex.MatchString(p.aid) || len(p.aid) > 32 || ids[p.aid])) {
			return nil, false
		}
		result[p.cid] = p
		ids[p.aid] = true
	}
	return result, true
}
func euNotifications(s euSession) map[int]M {
	res := s.run(30, "notification", "list")
	rows, ok := res["data"].([]any)
	if !truth(res["ok"]) || !ok || rows == nil {
		return nil
	}
	out := map[int]M{}
	for _, r := range rows {
		row := obj(r)
		raw := str(row["seqNumber"])
		id, err := strconv.ParseUint(raw, 10, 32)
		if err != nil || !euSeqRE.MatchString(raw) || out[int(id)] != nil {
			return nil
		}
		out[int(id)] = row
	}
	return out
}

func euEID(s euSession, expected string) (string, error) {
	res := s.run(30, "chip", "info")
	value := str(obj(res["data"])["eidValue"])
	if !truth(res["ok"]) || !euIDRE.MatchString(value) || (expected != "" && expected != value) {
		return "", errors.New("无法核实原 eUICC 芯片身份，请刷新卡槽后确认")
	}
	return value, nil
}

func euCanResetErr(msg string) bool {
	low := strings.ToLower(msg)
	return strings.Contains(msg, "无响应") || strings.Contains(msg, "超时") ||
		strings.Contains(low, "timed out") || strings.Contains(low, "timeout")
}

func euOverview(s euSession, slot int) M {
	info := s.run(35, "chip", "info")
	data := obj(info["data"])
	eid := str(data["eidValue"])
	if !truth(info["ok"]) || !euIDRE.MatchString(eid) {
		msg := simFirst(info["error"], "当前卡槽未检测到可用 eUICC 芯片")
		return M{"ok": 0, "slot": slot, "is_euicc": false, "can_reset": euCanResetErr(msg), "error": msg}
	}
	res := s.run(35, "profile", "list")
	records, valid := euProfiles(res)
	notices := euNotifications(s)
	addrs := obj(data["EuiccConfiguredAddresses"])
	ext := obj(data["EUICCInfo2"])
	resource := obj(ext["extCardResource"])
	free := num(resource["freeNonVolatileMemory"], 0)
	simDBLock.Lock()
	meta := simMap(readJSON(euMetaFile))
	chips := simMap(meta["chips"])
	chip := simMap(chips[eid])
	peak := num(chip["max_free_bytes"], 0)
	if free > peak {
		chip["max_free_bytes"] = free
		chip["updated_at"] = time.Now().Unix()
		chips[eid] = chip
		meta["chips"] = chips
		_ = saveJSON(euMetaFile, meta)
	}
	simDBLock.Unlock()
	nick := obj(meta["nicknames"])
	cards := obj(simCardDB()["cards"])
	rows := []any{}
	enabled := ""
	var count any
	if valid {
		count = len(records)
		for _, item := range arr(res["data"]) {
			r := obj(item)
			cid := strings.ToUpper(str(r["iccid"]))
			p := records[cid]
			if p.state == "enabled" {
				enabled = cid
			}
			region := euRegion(cid)
			provider := str(r["serviceProviderName"])
			rows = append(rows, M{"iccid": cid, "iccid_masked": simMaskICCID(cid), "isdp_aid": p.aid, "state": p.state, "enabled": p.state == "enabled",
				"nickname": simFirst(nick[cid], obj(cards[cid])["nickname"], r["profileNickname"]), "chip_nickname": str(r["profileNickname"]),
				"provider": simFirst(provider, region["name"]), "profile_name": simFirst(r["profileName"], provider, "eSIM Profile"),
				"profile_class": simFirst(r["profileClass"], "operational"), "region": region})
		}
		sort.Slice(rows, func(i, j int) bool {
			x, y := obj(rows[i]), obj(rows[j])
			if x["enabled"] != y["enabled"] {
				return truth(x["enabled"])
			}
			return str(x["iccid"]) < str(y["iccid"])
		})
	}
	list := []any{}
	for seq, r := range notices {
		cid := strings.ToUpper(str(r["iccid"]))
		list = append(list, M{"seq": seq, "operation": str(r["profileManagementOperation"]), "address": str(r["notificationAddress"]), "iccid": cid, "iccid_masked": simMaskICCID(cid)})
	}
	sort.Slice(list, func(i, j int) bool { return num(obj(list[i])["seq"], 0) > num(obj(list[j])["seq"], 0) })
	return M{"ok": 1, "slot": slot, "active_data_slot": simActive(), "is_euicc": true, "enabled_iccid": enabled,
		"profiles_ok": valid, "notifications_ok": notices != nil, "partial": !valid || notices == nil, "profiles": rows, "notifications": list,
		"chip": M{"eid": eid, "eid_masked": eid[:8] + "••••••" + eid[len(eid)-6:], "default_smdp": str(addrs["defaultDpAddress"]), "root_smds": str(addrs["rootDsAddress"]),
			"svn": str(ext["svn"]), "firmware_ver": str(ext["euiccFirmwareVer"]), "sas_accreditation": simFirst(ext["sasAcreditationNumber"], ext["sasAccreditationNumber"]),
			"free_ram_bytes": num(resource["freeVolatileMemory"], 0), "installed_count": count, "ci_count": len(arr(ext["euiccCiPKIdListForVerification"])),
			"capacity": euCapacity(free, max(len(records), num(resource["installedApplication"], 0)), peak)}}
}

func euSetNickname(s euSession, cid, nick string) M {
	if !euCIDRE.MatchString(cid) {
		return failure("无效的 ICCID")
	}
	nick = simClip(strings.TrimSpace(strings.NewReplacer("\r", " ", "\n", " ", "\x00", " ").Replace(nick)), 48)
	simDBLock.Lock()
	meta := simMap(readJSON(euMetaFile))
	names := simMap(meta["nicknames"])
	if nick == "" {
		delete(names, cid)
	} else {
		names[cid] = nick
	}
	meta["nicknames"] = names
	err := saveJSON(euMetaFile, meta)
	if err == nil {
		db := simCardDB()
		cards := simMap(db["cards"])
		rec := simMap(cards[cid])
		rec["nickname"] = nick
		rec["updated_at"] = time.Now().Unix()
		cards[cid] = rec
		db["cards"] = cards
		err = saveJSON(simCardsFile, db)
	}
	simDBLock.Unlock()
	if err != nil {
		return failure("卡片备注保存失败")
	}
	args := []string{"profile", "nickname", cid}
	if nick != "" {
		args = append(args, strings.ToValidUTF8(nick[:min(60, len(nick))], ""))
	}
	written := truth(s.run(25, args...)["ok"])
	return M{"ok": 1, "iccid": cid, "nickname": nick, "chip_written": written, "msg": fmt.Sprintf("备注已更新为「%s」", simFirst(nick, "（已清空）"))}
}
