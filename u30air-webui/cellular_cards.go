package main

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	simCardsFile = "/etc/mu300/sim-cards.json"
	simSlotFile  = "/etc/mu300/sim-slot-cache.json"
	simATBin     = "/opt/mu300/bin/mu300-at"
)

var (
	simChangeLock   sync.Mutex
	simVoiceLock    sync.Mutex
	simVoiceVersion uint64
	simDBLock       sync.Mutex
	simSlotLock     sync.Mutex
	simATLocks      = [2]chan struct{}{make(chan struct{}, 1), make(chan struct{}, 1)}
	simNonHex       = regexp.MustCompile(`[^A-F0-9]`)
	simNonDigit     = regexp.MustCompile(`[^0-9]`)
	simPhoneClean   = regexp.MustCompile(`[^0-9+]`)
)

func simActive() int {
	if euExists(pathFor("/run/mu300/sim-active-unknown")) {
		return 0
	}
	if state := readText("/run/mu300/sim-slot"); state == "0" || state == "1" {
		return num(state, -1) + 1
	}
	// A saved boot preference does not prove which slot currently carries data.
	raw, err := runCmd(3*time.Second, "/opt/mu300/bin/mu300-sim", "active")
	if err == nil && (raw == "0" || raw == "1") {
		return num(raw, -1) + 1
	}
	return 0
}
func simSlot(q M, def int) int {
	switch strings.TrimSpace(str(q["slot"])) {
	case "1":
		return 1
	case "2":
		return 2
	case "":
		return def
	}
	return 0
}
func simCardDB() M {
	db, err := simReadCardDB()
	if err != nil {
		return M{"cards": M{}, snapshotReadError: err}
	}
	return db
}
func simReadCardDB() (M, error) {
	db, err := readJSONObjectOr(pathFor(simCardsFile), M{"cards": M{}})
	if err != nil {
		return nil, err
	}
	cards, ok := db["cards"].(M)
	if !ok {
		return nil, errors.New("卡片档案格式无效")
	}
	for _, card := range cards {
		if _, ok := card.(M); !ok {
			return nil, errors.New("卡片记录格式无效")
		}
	}
	return db, nil
}
func simSlotCache() M {
	db := readJSON(simSlotFile)
	db["0"] = obj(db["0"])
	db["1"] = obj(db["1"])
	return db
}
func simCleanCID(v string) string { return simNonHex.ReplaceAllString(strings.ToUpper(v), "") }
func simMaskICCID(cid string) string {
	v := simCleanCID(cid)
	if len(v) >= 12 {
		return v[:6] + "••••••" + v[len(v)-4:]
	}
	return v
}
func simPhone(raw string) string {
	s := simPhoneClean.ReplaceAllString(raw, "")
	v := strings.ReplaceAll(s, "+", "")
	if len(v) < 5 {
		return ""
	}
	if strings.HasPrefix(s, "+") {
		v = "+" + v
	}
	return v[:min(24, len(v))]
}
func simSyncNumber(msisdn, masked, iccid string) bool {
	ph := simPhone(msisdn)
	if ph == "" {
		return false
	}
	simDBLock.Lock()
	defer simDBLock.Unlock()
	db, err := simReadCardDB()
	if err != nil {
		return false
	}
	cards := obj(db["cards"])
	target := simCleanCID(iccid)
	if masked != "" {
		found := map[string]bool{}
		add := func(id string) {
			if simCIDRE.MatchString(id) && simMaskICCID(id) == masked {
				found[id] = true
			}
		}
		for k := range cards {
			add(k)
		}
		for _, raw := range simSlotCache() {
			add(str(obj(raw)["iccid"]))
		}
		for _, p := range euCachedProfiles() {
			add(str(p["iccid"]))
		}
		if len(found) != 1 || (target != "" && !found[target]) {
			return false
		}
		for id := range found {
			target = id
		}
	} else if !simCIDRE.MatchString(target) {
		return false
	}
	rec := obj(cards[target])
	if (rec["phone_source"] == "manual" && str(rec["phone"]) != "") || (rec["phone_source"] == "ims" && rec["phone"] == ph) {
		return false
	}
	rec["phone"] = ph
	rec["phone_source"] = "ims"
	rec["updated_at"] = time.Now().Unix()
	cards[target] = rec
	return saveJSON(simCardsFile, db) == nil
}
func simSuffix(s string) string {
	if len(s) < 4 {
		return ""
	}
	return s[len(s)-4:]
}

func simRegistered(live M) bool {
	return live["registered"] == true && (str(live["state"]) == "" || live["state"] == "registered")
}

// An unnamed card with no phone still makes a shared mask or suffix ambiguous.
// A known alias with an empty owner must not be used to identify a card.
func simContactIndex(live M, preferPolicy bool) (labels, phones, owners map[string]string) {
	cards := obj(simCardDB()["cards"])
	labels = map[string]string{"slot:1": "SIM 1", "slot:2": "SIM 2"}
	phones = map[string]string{}
	owners = map[string]string{}
	claim := func(cid string) {
		if !simCIDRE.MatchString(cid) {
			return
		}
		if id := voLineID(cid); id != "" {
			owners[id] = cid
		}
		for _, key := range []string{simMaskICCID(cid), simSuffix(cid)} {
			if old, found := owners[key]; found && old != cid {
				owners[key] = ""
			} else {
				owners[key] = cid
			}
		}
	}
	for _, rec := range simSlotCache() {
		claim(str(obj(rec)["iccid"]))
	}
	for _, p := range euCachedProfiles() {
		cid := str(p["iccid"])
		if !simCIDRE.MatchString(cid) {
			continue
		}
		claim(cid)
		if label := simFirst(p["nickname"], p["provider"], p["profile_name"]); label != "" {
			labels[cid] = label
		}
	}
	for key, raw := range cards {
		rec := obj(raw)
		cid := simCleanCID(simFirst(rec["iccid"], key))
		if !simCIDRE.MatchString(cid) {
			continue
		}
		claim(cid)
		if label := simFirst(rec["nickname"], rec["operator"]); label != "" {
			labels[cid] = label
		}
		if ph := simPhone(str(rec["phone"])); ph != "" {
			phones[cid] = ph
		}
	}
	config := readJSON(voConf)
	for _, cid := range commStrings(config["multi_profiles"]) {
		claim(cid)
	}
	for key, raw := range obj(config["card_policies"]) {
		cid, _, _ := strings.Cut(key, "#")
		if cid == "" {
			continue
		}
		claim(cid)
		if label := str(obj(raw)["label"]); label != "" && (preferPolicy || labels[cid] == "") {
			labels[cid] = label
		}
	}
	for key := range obj(readJSON(voKeepPath)["cards"]) {
		claim(key)
	}

	// A stale MSISDN can survive in an older daemon's status during reconnect.
	// Do not use a mask to override full ICCID records or a manual number.
	mask, ph := str(live["iccid_masked"]), simPhone(str(live["msisdn"]))
	if simRegistered(live) && len(mask) > 4 {
		cid, known := owners[mask]
		if !known {
			tail := simSuffix(mask)
			if _, used := owners[tail]; used {
				owners[tail] = ""
			} else if ph != "" {
				phones[tail] = ph
			}
			if ph != "" {
				phones[mask] = ph
			}
		} else if cid != "" && ph != "" && phones[cid] != ph && simSyncNumber(ph, mask, cid) {
			phones[cid] = ph
		}
	}
	for alias, cid := range owners {
		if cid == "" {
			delete(labels, alias)
			delete(phones, alias)
			continue
		}
		if labels[cid] != "" {
			labels[alias] = labels[cid]
		}
		if phones[cid] != "" {
			phones[alias] = phones[cid]
		}
	}
	// Never write a per-line registration into the physical slot or
	// infer its owner from a masked ICCID. A manual contact takes priority.
	for _, line := range commListOf(live["lines"]) {
		id := str(line["line_id"])
		if voLinePattern.MatchString(id) && simRegistered(line) && phones[id] == "" {
			if ph := simPhone(str(line["msisdn"])); ph != "" {
				phones[id] = ph
			}
		}
	}
	return labels, phones, owners
}
func simContacts(live M, preferPolicy bool) (map[string]string, map[string]string) {
	labels, phones, _ := simContactIndex(live, preferPolicy)
	return labels, phones
}
func simCardPhones() map[string]string {
	_, phones := simContacts(voLive(), false)
	return phones
}
func cellBrokerDir(slot int) string {
	if slot == 2 {
		return "/run/mu300-at4"
	}
	return "/run/mu300-at"
}
func simATGuard(slot, wait int) (func(), error) {
	if slot != 1 && slot != 2 {
		return nil, errors.New("无效的 SIM 卡槽")
	}
	token := simATLocks[slot-1]
	deadline := time.NewTimer(time.Duration(max(wait, 1)) * time.Second)
	defer deadline.Stop()
	select {
	case token <- struct{}{}:
		return func() { <-token }, nil
	case <-deadline.C:
		return nil, errors.New("AT_LOCK_BUSY")
	}
}
func simAT(slot int, cmd string, timeout, lockWait int) (string, error) {
	unlock, err := simATGuard(slot, lockWait)
	if err != nil {
		return "", err
	}
	defer unlock()
	return simATLocked(slot, cmd, timeout, lockWait)
}
func simATLocked(slot int, cmd string, timeout, wait int) (string, error) {
	if euSwitchBusy(pathFor) {
		return "", errors.New("SIM_SWITCHING_BUSY")
	}
	dir := cellBrokerDir(slot)
	if !euExists(pathFor(dir + "/cmd")) {
		return "", errors.New("BROKER_NOT_READY:" + dir)
	}
	if !strings.HasPrefix(cmd, "AT") || strings.ContainsAny(cmd, "\r\n\x00") {
		return "", errors.New("无效的 AT 命令")
	}
	timeout = min(30, max(1, timeout))
	env := []string{"MU300_AT_DIR=" + dir, "MU300_SIM_SLOT=" + strconv.Itoa(slot-1), "MU300_AT_LOCK_WAIT=" + strconv.Itoa(wait)}
	out, err := runEnv(time.Duration(timeout+wait+4)*time.Second, env, nil, simATBin, "-t", strconv.Itoa(timeout), cmd)
	return strings.TrimSpace(strings.ReplaceAll(out, "\r", "")), err
}
func simLiveBrokers(save bool) error {
	args := []string{"enable-live"}
	if !save {
		args = append(args, "--no-save")
	}
	_, e := runCmd(30*time.Second, "/opt/mu300/bin/mu300-sim-boot-prep", args...)
	return e
}

var simPLMN = map[string]string{
	"23410": "O2 / giffgaff UK",
	"23415": "Vodafone UK",
	"23430": "EE UK",
	"31015": "AT&T US",
	"31024": "T-Mobile US",
	"31026": "T-Mobile US",
	"31041": "AT&T US",
	"31148": "Verizon US",
	"44010": "NTT Docomo",
	"44020": "SoftBank",
	"44050": "KDDI au",
	"45400": "CSL HK",
	"45403": "3HK",
	"45406": "SmarTone",
	"45412": "中国移动香港",
	"45416": "PCCW-HKT",
	"45419": "ClubSim / HKT",
	"45501": "CTM 澳门电讯",
	"46000": "中国移动",
	"46001": "中国联通",
	"46002": "中国移动",
	"46003": "中国电信",
	"46004": "中国移动",
	"46005": "中国电信",
	"46006": "中国联通",
	"46007": "中国移动",
	"46008": "中国移动",
	"46009": "中国联通",
	"46011": "中国电信",
	"46013": "中国移动",
	"46015": "中国广电",
	"46692": "中华电信",
}

func simCarrier(cid, plmn string) string {
	if euRegion(cid)["code"] == "SEED" || (len(plmn) >= 10 && strings.Trim(plmn, plmn[:1]) == "") {
		return "空白 eUICC 种子卡"
	}
	if s := simPLMN[plmn[:min(5, len(plmn))]]; s != "" {
		return s
	}
	for _, p := range [][2]string{
		{"898600", "中国移动"}, {"898602", "中国移动"}, {"898604", "中国移动"}, {"898607", "中国移动"}, {"898608", "中国移动"},
		{"898601", "中国联通"}, {"898606", "中国联通"}, {"898609", "中国联通"},
		{"898603", "中国电信"}, {"898611", "中国电信"}, {"898615", "中国广电"},
		{"89852", "中国香港运营商"},
		{"89853", "中国澳门运营商"},
		{"89886", "中国台湾运营商"},
		{"8901", "美国运营商 (US)"},
		{"8944", "英国运营商 (UK)"},
		{"8981", "日本运营商 (JP)"},
		{"8982", "韩国运营商 (KR)"},
		{"8965", "新加坡运营商 (SG)"},
		{"8966", "泰国运营商 (TH)"},
		{"8960", "马来西亚运营商 (MY)"},
		{"8961", "澳大利亚运营商 (AU)"},
		{"8949", "德国运营商 (DE)"},
		{"8933", "法国运营商 (FR)"},
		{"8931", "荷兰运营商 (NL)"},
		{"8943", "奥地利运营商 (AT)"},
		{"8948", "波兰运营商 (PL)"},
		{"89353", "爱尔兰运营商 (IE)"},
		{"89302", "加拿大运营商 (CA)"},
	} {
		if strings.HasPrefix(cid, p[0]) {
			return p[1]
		}
	}
	return ""
}

func simAIDs(h string, seen map[string]bool) (items []any, eu bool) {
	h = strings.ToUpper(h)
	for i := 0; i+4 <= len(h); i += 2 {
		if h[i:i+2] != "4F" {
			continue
		}
		n, err := strconv.ParseUint(h[i+2:i+4], 16, 8)
		end := i + 4 + int(n)*2
		if err != nil || n < 5 || n > 16 || end > len(h) {
			continue
		}
		aid := h[i+4 : end]
		i = end - 2
		if !strings.HasPrefix(aid, "A000000") || seen[aid] {
			continue
		}
		seen[aid] = true
		typ := "UICC"
		switch {
		case strings.HasPrefix(aid, "A0000005591010"):
			typ = "ISD-R(eUICC)"
			eu = true
		case strings.HasPrefix(aid, "A0000000871002"):
			typ = "USIM"
		case strings.HasPrefix(aid, "A0000000871004"):
			typ = "ISIM"
		}
		items = append(items, M{"aid": aid, "type": typ})
	}
	return
}
func simPinState(s string) string {
	switch {
	case strings.Contains(s, "+CPIN: READY"):
		return "READY"
	case strings.Contains(s, "SIM PIN") || strings.Contains(s, "SIM PUK"):
		return "LOCKED"
	case regexp.MustCompile(`(?i)NOT INSERTED|\+CME ERROR:\s*(10|13)\b`).MatchString(s):
		return "ABSENT"
	}
	return "UNKNOWN"
}
func simMatch(pattern, text string) string {
	if m := regexp.MustCompile(pattern).FindStringSubmatch(text); len(m) > 1 {
		return m[1]
	}
	return ""
}
func simReadID(slot int) string {
	raw, _ := simATLocked(slot, "AT+CCID", 4, 6)
	id := simMatch(`(?i)\+CCID:\s*"?([0-9A-F]{15,22})\b`, raw)
	if id == "" {
		id = simMatch(`(?i)\b(89[0-9A-F]{16,20})\b`, raw)
	}
	if id == "" {
		raw, _ = simATLocked(slot, "AT+CRSM=176,12258,0,0,10", 4, 6)
		h := []byte(simMatch(`(?i)\+CRSM:\s*144,\s*0,\s*"?([0-9a-f]{16,20})"?`, raw))
		for i := 0; i+1 < len(h); i += 2 {
			h[i], h[i+1] = h[i+1], h[i]
		}
		id = string(h)
	}
	return strings.TrimRight(strings.ToUpper(id), "F")
}

func simProbe(slot int, power, checkEU bool) M {
	active := slot == simActive()
	result := M{"ok": 0, "slot": slot, "active": active, "pin_ok": false}
	checks := []any{}
	add := func(key, label string, ok bool, detail string) {
		checks = append(checks, M{"step": key, "title": label, "ok": ok, "detail": detail})
		result["checks"] = checks
	}
	if slot < 1 || slot > 2 {
		return failure("无效的 SIM 卡槽")
	}
	pipe := cellBrokerDir(slot) + "/cmd"
	if power && slot == 2 && !euExists(pathFor(pipe)) && simActive() == 1 {
		_ = simLiveBrokers(false)
	}
	ready := euExists(pathFor(pipe))
	add("broker", "AT 独立通道守护", ready, pipe)
	if !ready {
		result["cpin"] = "BROKER_DOWN"
		result["summary"] = fmt.Sprintf("SIM %d 独立 AT 守护通道尚未就绪", slot)
		return result
	}
	unlock, err := simATGuard(slot, 6)
	if err != nil {
		return failure(err.Error())
	}
	at := func(cmd string) string { v, _ := simATLocked(slot, cmd, 4, 6); return v }
	cfun := simMatch(`\+CFUN:\s*(\d+)`, at("AT+CFUN?"))
	var fun any
	if cfun != "" {
		fun = num(cfun, 0)
	}
	add("cfun", "基带协议栈响应", cfun != "", "CFUN="+simFirst(cfun, "无响应"))
	pin := simPinState(at("AT+CPIN?"))
	if pin != "READY" && pin != "LOCKED" && power && simActive() == 3-slot {
		if _, err = simATLocked(slot, "AT+SFUN=2", 10, 8); err == nil {
			time.Sleep(1200 * time.Millisecond)
			cpin := at("AT+CPIN?")
			pin = simPinState(cpin)
			if !strings.Contains(cpin, "+CPIN:") {
				_, _ = simATLocked(slot, "AT+SFUN=3", 8, 6)
			}
		}
	}
	good := pin == "READY" || pin == "LOCKED"
	add("cpin", "8 脚卡槽触点 (VCC/RST/CLK/IO)", good, "+CPIN: "+pin)
	cid, maskedIMSI, imsi := "", "", ""
	aids := []any{}
	isEU := false
	if pin == "READY" {
		cid = simReadID(slot)
		imsi = simMatch(`\b([0-9]{14,15})\b`, at("AT+CIMI"))
		if imsi != "" {
			maskedIMSI = imsi[:5] + "••••••" + imsi[len(imsi)-2:]
		}
		add("identity", "卡片身份标识 (ICCID / IMSI)", cid != "", "ICCID: "+simMaskICCID(cid)+" · IMSI: "+maskedIMSI)
		seen := map[string]bool{}
		for i := 1; i <= 4; i++ {
			record := simMatch(`(?i)\+CRSM:\s*144,\s*0,\s*"?([0-9a-f]+)`, at(fmt.Sprintf("AT+CRSM=178,12032,%d,4,0", i)))
			part, identified := simAIDs(record, seen)
			aids = append(aids, part...)
			isEU = isEU || identified
		}
		if checkEU && !isEU {
			for _, a := range []string{"A0000005591010FFFFFFFF8900000100", "A0000005591010FFFFFFFF8900050500"} {
				out, e := simATLocked(slot, `AT+CCHO="`+a+`"`, 5, 6)
				if m := euOpenChannel.FindStringSubmatch(out); e == nil && m != nil {
					isEU = true
					aids = append(aids, M{"aid": a, "type": "ISD-R(eUICC)"})
					at("AT+CCHC=" + m[1])
					break
				}
			}
		}
		detail := "标准 SIM/USIM 卡"
		if isEU {
			detail = "检测到 GSMA ISD-R 通道，支持实体 eSIM 管理"
		}
		add("euicc", "USIM / eUICC 应用能力", true, detail)
	}
	unlock()
	plmn := imsi[:min(5, len(imsi))]
	carrier := simCarrier(cid, imsi)
	simSlotLock.Lock()
	cache, err := readJSONObject(pathFor(simSlotFile))
	if err != nil {
		simSlotLock.Unlock()
		return failure("SIM 槽状态读取失败，已保留原文件")
	}
	key := strconv.Itoa(slot - 1)
	prev := obj(cache[key])
	stored := cid
	if pin == "UNKNOWN" {
		stored = str(prev["iccid"])
	}
	if stored != "" && stored == prev["iccid"] {
		isEU = isEU || (!checkEU && truth(prev["is_euicc"]))
		carrier = simFirst(carrier, prev["carrier"])
		plmn = simFirst(plmn, prev["imsi_plmn"])
		maskedIMSI = simFirst(maskedIMSI, prev["imsi_masked"])
	}
	if carrier == "" && isEU {
		carrier = "eUICC 可编程白卡"
	}
	cache[key] = M{"cpin": pin, "cfun": fun, "iccid": stored, "imsi_masked": maskedIMSI, "imsi_plmn": plmn, "carrier": carrier, "is_euicc": isEU, "aids": aids, "probed_at": time.Now().Unix()}
	err = saveJSON(simSlotFile, cache)
	simSlotLock.Unlock()
	if err != nil {
		return failure("SIM 槽状态保存失败")
	}
	var ledger any
	if active && cid != "" {
		ledger = simSyncLedger(cid, slot)
	}
	contact := pin == "READY" && cid != "" || pin == "LOCKED"
	summary := fmt.Sprintf("SIM %d 未检测到卡片 (%s)", slot, pin)
	if pin == "LOCKED" {
		summary = fmt.Sprintf("SIM %d 触点导通，但开启了 PIN 锁", slot)
	} else if contact {
		summary = fmt.Sprintf("SIM %d 触点与鉴权正常 (%s · %s)", slot, carrier, simMaskICCID(cid))
	}
	return M{"ok": 1, "slot": slot, "active": active, "pin_ok": good, "contact_ok": contact, "ledger_ok": ledger, "cpin": pin, "cfun": fun,
		"iccid": cid, "iccid_masked": simMaskICCID(cid), "imsi_masked": maskedIMSI, "carrier": carrier, "is_euicc": isEU, "aids": aids, "checks": checks, "summary": summary}
}
