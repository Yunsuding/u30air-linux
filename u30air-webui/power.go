package main

import (
	"context"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

func init() { registerBackend("power", powerAPI, powerStart) }

const powerTool = "/opt/mu300/bin/mu300-power"
const perfFile = "/etc/mu300/perf-tuning.json"
const cpuDir = "/sys/devices/system/cpu/"
const freqDir = cpuDir + "cpufreq/policy4/"
const chargeTool = "/opt/mu300/bin/mu300-sqc-charge"
const powerDir = "/run/mu300/power/"

var powerMu sync.Mutex

func perfConfig() M {
	return perfDefaults(readJSON(perfFile))
}
func perfDefaults(saved M) M {
	v := M{"rps_enabled": true, "rps_mask": "e", "swappiness": 20, "cpu_eco_active": false}
	maps.Copy(v, saved)
	if !regexp.MustCompile("^[0-9a-fA-F]{1,2}$").MatchString(str(v["rps_mask"])) {
		v["rps_mask"] = "e"
	}
	v["swappiness"] = max(5, min(100, num(v["swappiness"], 20)))
	return v
}
func perfStatus() M {
	cfg := perfConfig()
	live := M{}
	for _, iface := range []string{"sipa_eth0", "sipa_eth8", "wlan0", "br-lan"} {
		if s := readText("/sys/class/net/" + iface + "/queues/rx-0/rps_cpus"); s != "" {
			live[iface] = s
		}
	}
	cfg["rps_live"] = live
	cfg["swappiness"] = num(readText("/proc/sys/vm/swappiness"), num(cfg["swappiness"], 20))
	cfg["cpu_eco_requested"] = truth(cfg["cpu_eco_active"])
	cfg["cpu_eco_active"] = nil
	online := readText(cpuDir + "cpu7/online")
	limit := num(readText(freqDir+"scaling_max_freq"), 0)
	if online == "0" || online == "1" {
		cfg["cpu7_online"] = online == "1"
	}
	if limit > 0 {
		cfg["big_cluster_max_mhz"] = limit / 1000
		if online == "0" && limit <= 1550000 {
			cfg["cpu_eco_active"] = true
		} else if online == "1" && limit == num(readText(freqDir+"cpuinfo_max_freq"), 0) {
			cfg["cpu_eco_active"] = false
		}
	}
	cfg["geodata_memconservative"] = true
	cfg["ok"] = 1
	cfg["mihomo_cpus"] = "4-7"
	if p, _ := runCmd(2*time.Second, "pidof", "mihomo"); p != "" {
		if ids := strings.Fields(p); len(ids) > 0 && num(ids[0], 0) > 0 {
			for _, line := range strings.Split(readText("/proc/"+ids[0]+"/status"), "\n") {
				f := strings.Fields(line)
				if len(f) < 2 {
					continue
				}
				switch f[0] {
				case "VmRSS:":
					cfg["mihomo_rss_mb"] = float64(num(f[1], 0)) / 1024
				case "Cpus_allowed_list:":
					cfg["mihomo_cpus"] = f[1]
				}
			}
		}
	}
	return cfg
}
func applyTuning(cfg M) error {
	disabled := "/etc/mu300/rps-disabled"
	mask, flows, entries := str(cfg["rps_mask"]), 4096, 16384
	if truth(cfg["rps_enabled"]) {
		if filePresent(disabled) {
			if e := os.Remove(pathFor(disabled)); e != nil {
				return e
			}
		}
	} else {
		mask, flows, entries = "0", 0, 0
		if !filePresent(disabled) {
			if e := writeAtomic(disabled, []byte("1\n"), 0644); e != nil {
				return e
			}
		}
	}
	var err error
	apply := func(p string, v any) {
		if filePresent(p) && readText(p) != str(v) {
			if e := writeKnob(p, v); e != nil {
				err = e
			}
		}
	}
	apply("/proc/sys/vm/swappiness", cfg["swappiness"])
	apply("/proc/sys/net/core/rps_sock_flow_entries", entries)
	apply("/proc/sys/net/core/netdev_max_backlog", 4096)
	for _, name := range []string{"sipa_eth0", "sipa_eth8", "wlan0", "br-lan", "usb0", "rndis0", "mh-mu300"} {
		paths, _ := filepath.Glob(pathFor("/sys/class/net/" + name + "/queues/rx-*"))
		for _, q := range paths {
			apply(filepath.Join(q, "rps_cpus"), mask)
			apply(filepath.Join(q, "rps_flow_cnt"), flows)
		}
	}
	return err
}
func perfSet(q M) M {
	saved, err := readJSONObject(pathFor(perfFile))
	if err != nil {
		return failure("性能策略读取失败，已保留原文件")
	}
	cfg := perfDefaults(saved)
	if v, ok := q["rps_enabled"]; ok {
		cfg["rps_enabled"] = truth(v)
	}
	if v, ok := q["swappiness"]; ok {
		cfg["swappiness"] = max(5, min(100, num(v, 20)))
	}
	v, change := q["cpu_eco_active"]
	eco := truth(v)
	if change {
		if filePresent("/run/mu300/thermal-alarm") {
			return failure("温控保护中，暂不调整频率")
		}
		cfg["cpu_eco_active"] = eco
	}
	if saveJSON(perfFile, cfg) != nil {
		return failure("无法保存性能策略")
	}
	bad := applyTuning(cfg) != nil
	if change {
		mode, profile := "full", "balanced"
		limit := num(readText(freqDir+"cpuinfo_max_freq"), 0)
		if eco {
			mode, profile, limit = "eco", "saving", 1500000
		}
		for _, args := range [][]string{{powerTool, "set", "plugged.CPU", mode}, {powerTool, "set", "battery.CPU", mode}, {"/opt/mu300/bin/mu300-cpu", "profile", profile}} {
			if _, e := runCmd(6*time.Second, args[0], args[1:]...); e != nil {
				bad = true
				break
			}
		}
		if !bad && (limit <= 0 || filePresent("/run/mu300/thermal-alarm") || writeKnob(cpuDir+"cpu7/online", num(!eco, 0)) != nil || writeKnob(freqDir+"scaling_max_freq", limit) != nil) {
			bad = true
		}
	}
	st := perfStatus()
	if bad || change && st["cpu_eco_active"] != eco {
		st["ok"] = 0
		st["partial"] = true
		st["error"] = "已保存，未确认所有性能参数生效"
	} else {
		st["msg"] = "系统性能调节已生效"
	}
	return st
}
func powerRead() M {
	v := muAPI("power.get", M{})
	conf := powerConfig()
	v["policy_source"] = "power.conf/defaults"
	for k, val := range obj(v["conf"]) {
		if val == nil {
			continue
		}
		v["policy_source"] = "mu300-power"
		conf[k] = val
		for field, x := range obj(val) {
			if x != nil {
				conf[k+"_"+field] = x
			}
		}
	}
	v["conf"] = conf
	for _, k := range []string{"CHARGE_TO", "RESUME_AT", "SAVER_BELOW", "CHARGE_PAUSE", "FULL_ONCE", "POWER_ON_CHARGER", "plugged_WIFI_IDLE", "battery_WIFI_IDLE", "saver_WIFI_IDLE"} {
		v[strings.ToLower(k)] = conf[k]
	}
	v["auto_drain_enabled"] = !filePresent(drainDisabled)
	v["hiz_active"] = battery(false)["hiz_active"]
	v["hiz_stop_pending"] = filePresent(powerDir + "hiz-stop-pending")
	v["perf"] = perfStatus()
	return v
}
func drainPolicy(action string) M {
	enable := action == "auto_drain_on" || action == "hiz_drain_now"
	force, pending, drain := powerDir+"hiz-force", powerDir+"hiz-stop-pending", powerDir+"hiz-drain"
	saved := false
	fail := func(s string) M { return M{"ok": 0, "partial": saved, "error": s, "battery": battery(true)} }
	marker := func(path string) error { return writeAtomic(path, []byte("1\n"), 0644) }
	if enable {
		if filePresent(pending) {
			return fail("请先确认上次停止放电已生效")
		}
		if action == "hiz_drain_now" {
			b := battery(true)
			lim := num(powerConfig()["CHARGE_TO"], 0)
			if !truth(b["plugged"]) || lim < 25 || lim > 95 || num(b["capacity"], 0) <= lim || truth(b["full_once"]) || truth(b["manual_pause"]) || !filePresent(chargeTool) {
				return fail("当前供电、电量或策略不满足放电条件")
			}
			if marker(force) != nil {
				return fail("无法保存请求")
			}
			saved = true
		}
		if filePresent(drainDisabled) && os.Remove(pathFor(drainDisabled)) != nil {
			if saved {
				os.Remove(pathFor(force))
			}
			return fail("无法开启自动回落")
		}
	} else {
		if marker(drainDisabled) != nil {
			return fail("无法保存设置")
		}
		saved = true
		if marker(pending) != nil {
			return fail("无法保存停止标记")
		}
	}
	saved = true
	_, err := runCmd(5*time.Second, "systemctl", "start", "mu300-power.service")
	if !enable {
		if _, e := runCmd(5*time.Second, chargeTool, "hiz-off"); e != nil {
			return fail("停止 HIZ 失败，保留待重试标记")
		}
	}
	if err != nil {
		return fail("电源守护启动失败")
	}
	if action == "auto_drain_on" {
		return M{"ok": 1, "msg": "已开启自动回落"}
	}
	rounds := 5
	if enable {
		rounds = 24
	}
	for range rounds {
		time.Sleep(500 * time.Millisecond)
		b := battery(true)
		if b["hiz_active"] == enable && (!enable || filePresent(drain)) {
			if !enable {
				for _, f := range []string{drain, force, pending} {
					if filePresent(f) && os.Remove(pathFor(f)) != nil {
						return fail("清理标记失败")
					}
				}
			}
			return M{"ok": 1, "battery": b, "msg": "已确认 HIZ 状态"}
		}
	}
	return fail("未确认 HIZ 状态，请检查电源守护")
}
func powerChange(method string, q M) M {
	defer home.clear()
	defer batteryCache.clear()
	steps := [][]string{}
	set := func(key string, v any) { steps = append(steps, []string{"set", key, str(v)}) }
	if method == "power.set" {
		key := str(q["key"])
		if !regexp.MustCompile(`^(CHARGE_TO|RESUME_AT|SAVER_BELOW|CHARGE_PAUSE|FULL_ONCE|POWER_ON_CHARGER|(plugged|battery|saver)\.(WIFI_IDLE|LEDS_IDLE|CPU))$`).MatchString(key) {
			return muAPI(method, q)
		}
		if key == "CHARGE_TO" || key == "RESUME_AT" {
			conf := powerConfig()
			chargeTo := num(conf["CHARGE_TO"], 80)
			resume := num(conf["RESUME_AT"], 75)
			n := num(q["value"], -1)
			if key == "CHARGE_TO" {
				if n < 50 || n > 100 {
					return failure("无效的电源设置")
				}
				chargeTo = n
			} else {
				if n < 0 || n > 99 {
					return failure("无效的电源设置")
				}
				resume = n
			}
			if resume >= chargeTo {
				return failure("恢复充电阈值必须小于充电上限")
			}
		}
		set(key, q["value"])
	} else {
		action := str(q["action"])
		switch action {
		case "preset_server_60", "preset_portable_80":
			limit := 60
			if action == "preset_portable_80" {
				limit = 80
			}
			set("CHARGE_TO", limit)
			set("RESUME_AT", limit-10)
			set("CHARGE_PAUSE", 0)
			set("FULL_ONCE", 0)
		case "full_once":
			steps = append(steps, []string{"charge", "full"})
		case "cancel_full_once":
			set("FULL_ONCE", 0)
		case "pause", "resume":
			steps = append(steps, []string{"charge", action})
		case "power_on_charger_on", "power_on_charger_off":
			set("POWER_ON_CHARGER", num(action == "power_on_charger_on", 0))
		case "auto_drain_on", "auto_drain_off", "hiz_drain_now", "hiz_drain_stop":
			return drainPolicy(action)
		case "cpu_eco_on", "cpu_eco_off":
			perf := perfSet(M{"cpu_eco_active": action == "cpu_eco_on"})
			return M{"ok": perf["ok"], "partial": perf["partial"], "error": perf["error"], "msg": perf["msg"], "conf": powerConfig(), "perf": perf}
		default:
			conf := powerConfig()
			chargeTo := num(conf["CHARGE_TO"], 80)
			resume := num(conf["RESUME_AT"], 75)
			hasThreshold := false
			for _, spec := range []struct {
				key    string
				lo, hi int
			}{{"CHARGE_TO", 50, 100}, {"RESUME_AT", 0, 99}, {"SAVER_BELOW", 5, 50}, {"POWER_ON_CHARGER", 0, 1}, {"battery.WIFI_IDLE", 0, 9999}, {"plugged.WIFI_IDLE", 0, 9999}, {"saver.WIFI_IDLE", 0, 9999}} {
				k := strings.ToLower(strings.ReplaceAll(spec.key, ".", "_"))
				val, ok := q[k]
				if !ok {
					continue
				}
				n := num(val, -1)
				if n < spec.lo || n > spec.hi {
					return failure("无效的电源设置")
				}
				switch k {
				case "charge_to":
					chargeTo = n
					hasThreshold = true
				case "resume_at":
					resume = n
					hasThreshold = true
				}
				set(spec.key, n)
			}
			if hasThreshold && resume >= chargeTo {
				return failure("恢复充电阈值必须小于充电上限")
			}
		}
	}
	if len(steps) == 0 {
		return failure("缺少电源设置")
	}
	for i, args := range steps {
		if _, e := runCmd(6*time.Second, powerTool, args...); e != nil {
			return M{"ok": 0, "partial": i > 0, "error": fmt.Sprintf("电源策略第 %d 步失败", i+1)}
		}
	}
	if method != "power.set" || q["reload"] == nil || truth(q["reload"]) {
		if _, e := runCmd(8*time.Second, "systemctl", "restart", "mu300-power.service"); e != nil {
			return M{"ok": 0, "partial": true, "error": "已保存，电源服务重启失败"}
		}
	}
	res := M{"ok": 1, "conf": powerConfig(), "msg": "已更新电源策略"}
	if method == "power.control" {
		res["battery"] = battery(true)
		res["perf"] = perfStatus()
	}
	return res
}
func powerAPI(method string, q M) M {
	switch method {
	case "/api/battery":
		return M{"ok": 1, "data": battery(false)}
	case "power.get":
		return powerRead()
	case "perf.get":
		return perfStatus()
	case "perf.set", "power.control", "power.set":
		powerMu.Lock()
		defer powerMu.Unlock()
		if method == "perf.set" {
			return perfSet(q)
		}
		return powerChange(method, q)
	}
	return serviceAPI(method, q)
}
func powerStart(ctx context.Context) {
	go func() {
		powerMu.Lock()
		applyTuning(perfConfig())
		powerMu.Unlock()
		tick := time.NewTicker(15 * time.Minute)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				if truth(logPolicy()["auto_clean"]) {
					cleanLogs("all", false)
				}
				powerMu.Lock()
				applyTuning(perfConfig())
				powerMu.Unlock()
			}
		}
	}()
}
