package main

import (
	"encoding/json"
	"errors"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const simTrafficBin = "/opt/mu300/bin/mu300-traffic"

var simCIDRE = regexp.MustCompile(`^[0-9A-F]{15,22}$`)
var simTrafficCache snapshot

func simTrafficStore() string {
	for _, dir := range []string{"/mnt/mu300-disk/.mu300", "/.mu300"} {
		if st, err := os.Stat(pathFor(dir)); err == nil && st.IsDir() {
			return filepath.Join(dir, "traffic")
		}
	}
	return "/etc/mu300/traffic"
}
func simConf(path string) map[string]string {
	c := map[string]string{}
	for _, row := range strings.Split(readText(path), "\n") {
		row = strings.TrimSpace(row)
		if row == "" || strings.HasPrefix(row, "#") {
			continue
		}
		if k, v, ok := strings.Cut(row, "="); ok {
			c[strings.TrimSpace(k)] = strings.Trim(strings.TrimSpace(v), "'\"")
		}
	}
	return c
}

// mu300-traffic takes the last exact KEY= line and validates its raw value.
// APN configuration accepts shell quoting, but quota fields do not.
func simTrafficConf(path string) map[string]string {
	raw, err := os.ReadFile(pathFor(path))
	if err != nil {
		return nil
	}
	return simTrafficValues(raw)
}

func simTrafficValues(raw []byte) map[string]string {
	c := map[string]string{}
	for row := range strings.SplitSeq(string(raw), "\n") {
		if k, v, ok := strings.Cut(row, "="); ok && k != "" && strings.TrimSpace(k) == k && !strings.HasPrefix(k, "#") {
			c[k] = v
		}
	}
	return c
}

func simCycleStart(now time.Time, reset int) string {
	y, m, d := now.Date()
	day := func(month time.Month) int {
		return min(max(1, reset), time.Date(y, month+1, 0, 0, 0, 0, 0, now.Location()).Day())
	}
	if d < day(m) {
		m--
	}
	return time.Date(y, m, day(m), 0, 0, 0, 0, now.Location()).Format(time.DateOnly)
}
func simTrafficMode(v string) bool { return v == "total" || v == "rx" || v == "tx" }
func simDate(v string) bool        { _, err := time.Parse(time.DateOnly, v); return err == nil }

var simAmountRE = regexp.MustCompile(`^(0|[1-9][0-9]{0,15})$`)

// Keep readable rows from old/damaged ledgers for display. Only native
// archive-json can resolve pending records against the boot/timezone correctly.
func simLedgerTotals(path, start, today, mode string) (cycle, daily int, warning string) {
	body, err := os.ReadFile(pathFor(path))
	if err != nil || !utf8.Valid(body) {
		return 0, 0, "账本缺失或不可读"
	}
	lines := strings.Split(string(body), "\n")
	header := strings.TrimSpace(lines[0])
	switch header {
	case "v 1":
		warning = "旧版账本尚未迁移"
		lines = lines[1:]
	case "mu300-traffic 1":
		lines = lines[1:]
	default:
		warning = "账本版本未知"
	}
	adjust := 0
	for _, s := range lines {
		p := strings.Fields(s)
		if len(p) == 0 {
			continue
		}
		day := ""
		valid := true
		switch p[0] {
		case "since":
			valid = len(p) == 2 && num(p[1], -1) >= 0
		case "base":
			valid = len(p) == 7 && num(p[4], -1) >= 0 && num(p[5], -1) >= 0 && num(p[6], -1) >= 0
		case "dcut", "ycut", "cut":
			valid = len(p) == 4 && simDate(p[1]) && (p[3] == "0" || p[3] == "1")
		case "alert", "dalert", "yalert":
			valid = len(p) == 3 && simDate(p[1]) && (p[2] == "warn" || p[2] == "over")
		case "adj", "yadj":
			valid = (len(p) == 3 || len(p) == 4) && simDate(p[1])
			if valid {
				key := "total"
				if len(p) == 4 {
					key = p[3]
				}
				amount, err := strconv.Atoi(p[2])
				valid = err == nil && simTrafficMode(key)
				if valid && p[0] == "adj" {
					adjust = 0
					if p[1] == start && key == mode {
						adjust = amount
					}
				}
			}
		case "p":
			valid = len(p) == 5 && num(p[2], -1) >= 0
			day = today
		case "day", "d", "pending":
			valid = len(p) == 4
			if valid {
				day = p[1]
				if p[0] == "pending" {
					day = today
				}
				if p[0] != "d" && header == "mu300-traffic 1" && warning == "" {
					warning = "账本存在旧版记录"
				}
				valid = simDate(day)
			}
		default:
			valid = false
		}
		if valid && day != "" {
			rx, tx := num(p[len(p)-2], -1), num(p[len(p)-1], -1)
			valid = rx >= 0 && tx >= 0 && tx <= math.MaxInt-rx
			if valid {
				used := rx + tx
				if mode == "tx" {
					used = tx
				} else if mode == "rx" {
					used = rx
				}
				if used > math.MaxInt-cycle {
					valid = false
				} else {
					if day >= start && day <= today {
						cycle += used
					}
					if day == today {
						daily += used
					}
				}
			}
		}
		if !valid && warning == "" {
			warning = "存在无效流量记录"
		}
	}
	if adjust > math.MaxInt-cycle {
		return cycle, daily, "账本数值越界"
	}
	return max(0, cycle+adjust), daily, warning
}

func simTrafficNumber(v any) int {
	switch n := v.(type) {
	case int:
		return n
	case json.Number:
		return num(n, -1)
	case float64:
		if math.Trunc(n) == n {
			return int(n)
		}
	}
	return -1
}

func simTrafficJSON(text string) (M, error) {
	var row M
	dec := json.NewDecoder(strings.NewReader(text))
	dec.UseNumber()
	if !json.Valid([]byte(text)) || dec.Decode(&row) != nil || simTrafficNumber(obj(row["cycle"])["used"]) < 0 || simTrafficNumber(obj(row["daily"])["used"]) < 0 {
		return nil, errors.New("流量摘要格式或读数无效")
	}
	return row, nil
}
func simTrafficPct(used, limit int) float64 {
	if limit <= 0 {
		return 0
	}
	return math.RoundToEven(float64(used)*1000/float64(limit)) / 10
}

func simHasArchiveHistory(dir string) bool {
	entries, err := os.ReadDir(pathFor(dir))
	if err != nil {
		return !errors.Is(err, os.ErrNotExist)
	}
	for _, entry := range entries {
		if entry.Name() != "conf" {
			return true
		}
	}
	return false
}

var simReadArchive = func(dir string) (string, error) {
	return runEnv(16*time.Second, []string{"MU300_TRAFFIC_STORE=" + dir}, nil, simTrafficBin, "archive-json")
}

func simArchiveSummary(cid string, now time.Time) M {
	if !simCIDRE.MatchString(cid) {
		return M{"active": false, "trusted": false, "warning": "未确认卡片身份", "today_bytes": 0, "cycle_bytes": 0, "cap_bytes": 0, "daily_cap_bytes": 0, "pct": 0, "used_pct": 0, "warn_pct": 90, "reset_day": 1, "plan": ""}
	}
	dir := filepath.Join(simTrafficStore(), "by-iccid", cid)
	confPath := filepath.Join(dir, "conf")
	ledgerPath := filepath.Join(dir, "ledger")
	conf := simTrafficConf(confPath)
	_, ledgerErr := os.Stat(pathFor(ledgerPath))
	_, confErr := os.Stat(pathFor(confPath))
	_, hasCard := obj(simCardDB()["cards"])[cid].(M)
	if errors.Is(ledgerErr, os.ErrNotExist) && errors.Is(confErr, os.ErrNotExist) && hasCard {
		conf = simTrafficValues([]byte(simInitialConf(obj(obj(simCardDB()["cards"])[cid]), "")))
	}
	reset := min(31, max(1, num(conf["RESET_DAY"], 1)))
	warn := num(conf["WARN"], 90)
	if warn == 0 {
		warn = 90
	}
	capB, daily, yearly := max(0, num(conf["CAP"], 0)), max(0, num(conf["DAILY"], 0)), max(0, num(conf["YEARLY"], 0))
	mode := conf["COUNT"]
	if _, present := conf["COUNT"]; !present {
		mode = "total"
	}
	valid := len(conf) > 0 && simTrafficMode(mode)
	if val, ok := conf["RESET_DAY"]; ok && val != strconv.Itoa(reset) {
		valid = false
	}
	for _, key := range []string{"CAP", "DAILY", "YEARLY"} {
		if v, ok := conf[key]; ok && !simAmountRE.MatchString(v) {
			valid = false
		}
	}
	if errors.Is(ledgerErr, os.ErrNotExist) && valid && !simHasArchiveHistory(dir) && (confErr == nil || (errors.Is(confErr, os.ErrNotExist) && hasCard)) {
		return M{"active": false, "trusted": true, "warning": "", "yearly_cap_bytes": yearly, "yearly_bytes": 0,
			"today_bytes": 0, "cycle_bytes": 0, "cap_bytes": capB, "daily_cap_bytes": daily, "pct": 0.0, "used_pct": 0.0,
			"warn_pct": min(100, max(1, warn)), "reset_day": reset, "plan": conf["PLAN"], "device": conf["DEVICE"], "cut_active": false}
	}
	cyc, tdy, warning := simLedgerTotals(ledgerPath, simCycleStart(now, reset), now.Format(time.DateOnly), mode)
	if warning == "" && !valid {
		warning = "套餐配置不可用"
	}
	var yearUsed any
	if warning == "" {
		raw, err := simReadArchive(pathFor(dir))
		row, decodeErr := simTrafficJSON(raw)
		year := obj(row["yearly"])
		switch {
		case err != nil || decodeErr != nil:
			warning = "未能核实原生账本"
		default:
			if n := simTrafficNumber(year["used"]); n >= 0 {
				yearUsed = n
			}
			if yearly > 0 && (simTrafficNumber(year["bytes"]) != yearly || yearUsed == nil) {
				warning = "年度套餐未确认"
			}
			if row["count"] != mode || simTrafficNumber(row["reset_day"]) != reset || simTrafficNumber(obj(row["daily"])["bytes"]) != daily ||
				simTrafficNumber(obj(row["cap"])["bytes"]) != capB || simTrafficNumber(row["clock"]) != 1 {
				if warning == "" {
					warning = "套餐口径或时间未确认"
				}
			} else {
				cyc, tdy = simTrafficNumber(obj(row["cycle"])["used"]), simTrafficNumber(obj(row["daily"])["used"])
			}
		}
	}
	pct := simTrafficPct(cyc, capB)
	return M{"active": false, "trusted": warning == "", "warning": warning, "yearly_cap_bytes": yearly, "yearly_bytes": yearUsed,
		"today_bytes": tdy, "cycle_bytes": cyc, "cap_bytes": capB, "daily_cap_bytes": daily, "pct": pct, "used_pct": pct,
		"warn_pct": min(100, max(1, warn)), "reset_day": reset, "plan": conf["PLAN"], "device": conf["DEVICE"], "cut_active": false}
}

func simClearTraffic() { simTrafficCache.clear() }

func simLiveTraffic(force bool) M {
	ttl := 4 * time.Second
	if force {
		ttl = 0
	}
	return simTrafficCache.get(ttl, func(int) M { return muAPI("traffic.get", nil) })
}

func simActiveSummary(force bool) M {
	raw := simLiveTraffic(force)
	return simSlotSummary(simActive(), raw)
}

func simSlotSummary(slot int, raw M) M {
	row := obj(raw["traffic"])
	if slot < 1 || slot > 2 || row["device"] != simInterface(slot) {
		return M{"active": true, "trusted": false, "warning": "实时流量网卡与当前卡槽不符", "device": str(row["device"])}
	}
	cycle, day, today := obj(row["cycle"]), obj(row["daily"]), obj(row["today"])
	year, cap := obj(row["yearly"]), obj(row["cap"])
	c := num(cycle["used"], num(cycle["counted"], num(cycle["total"], num(cycle["rx"], 0)+num(cycle["tx"], 0))))
	t := num(day["used"], num(today["total"], num(today["rx"], 0)+num(today["tx"], 0)))
	capB := num(cap["bytes"], 0)
	pct := simTrafficPct(c, capB)
	warning := ""
	if !truth(raw["ok"]) || simTrafficNumber(row["clock"]) != 1 || simTrafficNumber(row["available"]) != 1 ||
		simTrafficNumber(cycle["used"]) < 0 || simTrafficNumber(day["used"]) < 0 {
		warning = "实时流量或时钟尚未确认"
	}
	if num(year["bytes"], 0) > 0 && (simTrafficNumber(year["used"]) < 0 || !simDate(str(year["start"]))) {
		warning = "年度套餐未确认"
	}
	return M{"active": true, "trusted": warning == "", "warning": warning, "yearly_bytes": num(year["used"], 0),
		"yearly_cap_bytes": num(year["bytes"], 0), "yearly_start": year["start"], "today_bytes": t, "cycle_bytes": c, "cap_bytes": capB,
		"daily_cap_bytes": num(day["bytes"], 0), "pct": pct, "used_pct": pct, "warn_pct": num(cap["warn"], num(cap["warn_pct"], 90)),
		"reset_day": num(row["reset_day"], 1), "plan": str(row["plan"]), "device": str(row["device"]),
		"cut_active": truth(cap["cut_active"]) || truth(day["cut_active"]) || truth(year["cut_active"])}
}
