package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const logFile = "/opt/u30air-webui/log_policy.json"

var logMu sync.Mutex
var cleanStats sync.Map

func logPolicy() M {
	return logDefaults(readJSON(logFile))
}
func logDefaults(saved M) M {
	p := M{"auto_clean": true, "max_journal_mb": 8, "retention_days": 3, "max_logcat_kb": 512, "min_free_disk_mb": 500, "mihomo_log_level": "warning", "last_clean_time": "--", "last_freed_kb": 0}
	maps.Copy(p, saved)
	cleanStats.Range(func(k, v any) bool { p[str(k)] = v; return true })
	p["max_journal_mb"] = max(2, min(64, num(p["max_journal_mb"], 8)))
	p["max_logcat_kb"] = max(128, min(4096, num(p["max_logcat_kb"], 512)))
	p["retention_days"] = max(1, min(30, num(p["retention_days"], 3)))
	return p
}
func fileBytes(path string) int64 {
	var n int64
	filepath.WalkDir(pathFor(path), func(_ string, entry fs.DirEntry, e error) error {
		if e == nil && entry.Type().IsRegular() {
			if info, e := entry.Info(); e == nil {
				n += info.Size()
			}
		}
		return nil
	})
	return n
}
func diskInfo() M {
	out, _ := runCmd(4*time.Second, "df", "-PB1", "/")
	rows := strings.Split(out, "\n")
	f := strings.Fields(rows[len(rows)-1])
	total, used, avail := 0, 0, 0
	if len(f) >= 6 {
		total, used, avail = num(f[1], 0), num(f[2], 0), num(f[3], 0)
	}
	pct := float64(used) * 100 / float64(max(1, total))
	return M{"total_bytes": total, "used_bytes": used, "avail_bytes": avail, "pct": pct, "used_pct": pct}
}
func logInfo() M {
	j := fileBytes("/var/log/journal") + fileBytes("/run/log/journal")
	l := fileBytes("/var/log/android-logcat.txt")
	apt := fileBytes("/var/lib/apt/lists") + fileBytes("/var/cache/apt/archives")
	return M{"ok": 1, "disk": diskInfo(), "policy": logPolicy(), "logs": M{"journal_bytes": j, "logcat_bytes": l, "var_log_bytes": fileBytes("/var/log"), "apt_cache_bytes": apt, "total_cleanable_bytes": j + l + apt}}
}
func trimLog(path string, threshold int64) error {
	path = pathFor(path)
	info, e := os.Lstat(path)
	if e != nil || !info.Mode().IsRegular() || info.Size() <= threshold {
		return nil
	}
	f, e := os.OpenFile(path, os.O_RDWR, 0)
	if e != nil {
		return e
	}
	defer f.Close()
	actual, e := f.Stat()
	if e != nil || !os.SameFile(actual, info) {
		return fmt.Errorf("log changed")
	}
	size := actual.Size()
	if size <= threshold {
		return nil
	}
	keep := min(threshold/2, size)
	if keep <= 0 {
		return f.Truncate(0)
	}
	b := make([]byte, keep)
	n, e := f.ReadAt(b, size-keep)
	if e != nil && !errors.Is(e, io.EOF) {
		return e
	}
	b = b[:n]
	if size > keep {
		if idx := bytes.IndexByte(b, '\n'); idx >= 0 && idx+1 < len(b) {
			b = b[idx+1:]
		} else {
			for len(b) > 0 && !utf8.RuneStart(b[0]) {
				b = b[1:]
			}
		}
	}
	if len(b) > 0 {
		if _, e = f.WriteAt(b, 0); e != nil {
			return e
		}
	}
	return f.Truncate(int64(len(b)))
}
func cleanLogs(target string, force bool) M {
	logMu.Lock()
	defer logMu.Unlock()
	p := logPolicy()
	before := logInfo()
	disk := obj(before["disk"])
	low := num(disk["total_bytes"], 0) > 0 && num(disk["avail_bytes"], 0) < num(p["min_free_disk_mb"], 500)<<20
	var failed bool
	if target == "all" || target == "logcat" {
		for _, n := range []string{"android-logcat.txt", "dpkg.log", "alternatives.log", "bootstrap.log"} {
			maxKB := 512
			if n == "android-logcat.txt" {
				maxKB = num(p["max_logcat_kb"], 512)
			}
			if force || low {
				maxKB = 64
			}
			if trimLog("/var/log/"+n, int64(maxKB)<<10) != nil {
				failed = true
			}
		}
	}
	if target == "journal" || target == "all" {
		limit := num(p["max_journal_mb"], 8)
		if force || low {
			limit = 2
		}
		if force || num(obj(before["logs"])["journal_bytes"], 0) > limit<<20 {
			if _, e := runCmd(8*time.Second, "journalctl", "--rotate"); e != nil {
				failed = true
			}
		}
		if _, e := runCmd(10*time.Second, "journalctl", "--vacuum-size="+str(limit)+"M", "--vacuum-time="+str(p["retention_days"])+"d"); e != nil {
			failed = true
		}
	}
	if target == "apt" || target == "all" && (force || low) {
		if _, e := runCmd(12*time.Second, "apt-get", "clean"); e != nil {
			failed = true
		}
	}
	after := logInfo()
	freed := max(0, num(obj(before["logs"])["total_cleanable_bytes"], 0)-num(obj(after["logs"])["total_cleanable_bytes"], 0))
	kb := float64(freed) / 1024
	stamp := time.Now().Format(time.DateTime)
	cleanStats.Store("last_clean_time", stamp)
	cleanStats.Store("last_freed_kb", kb)
	after["policy"] = logPolicy()
	res := M{"ok": 1, "freed_bytes": freed, "freed_kb": kb, "freed_str": fmt.Sprintf("%.1f KB", kb), "last_clean_time": stamp, "status": after}
	if failed {
		res["ok"] = 0
		res["error"] = "部分日志未清理"
	}
	return res
}
func updateLogs(q M) M {
	logMu.Lock()
	defer logMu.Unlock()
	saved, e := readJSONObject(pathFor(logFile))
	if e != nil {
		return M{"ok": 0, "saved": false, "error": "日志策略读取失败，已保留原文件"}
	}
	p := logDefaults(saved)
	for _, k := range []string{"max_journal_mb", "retention_days", "max_logcat_kb"} {
		if val, ok := q[k]; ok {
			p[k] = num(val, num(p[k], 0))
		}
	}
	p["max_journal_mb"] = max(2, min(64, num(p["max_journal_mb"], 8)))
	p["retention_days"] = max(1, min(30, num(p["retention_days"], 3)))
	p["max_logcat_kb"] = max(128, min(4096, num(p["max_logcat_kb"], 512)))
	if v, ok := q["auto_clean"]; ok {
		p["auto_clean"] = truth(v)
	}
	switch str(q["mihomo_log_level"]) {
	case "silent", "error", "warning", "info":
		p["mihomo_log_level"] = q["mihomo_log_level"]
	}
	if e := saveJSON(logFile, p); e != nil {
		return M{"ok": 0, "saved": false, "error": "无法保存策略"}
	}
	size := num(p["max_journal_mb"], 8)
	fileMax := max(1, size/4)
	body := fmt.Sprintf("[Journal]\nSyncIntervalSec=5min\nReadKMsg=no\nRuntimeMaxUse=%dM\nRuntimeMaxFileSize=%dM\nSystemMaxUse=%dM\nSystemMaxFileSize=%dM\nMaxRetentionSec=%dday\n", size, fileMax, size, fileMax, p["retention_days"])
	path := "/etc/systemd/journald.conf.d/10-mu300.conf"
	var err error
	if strings.TrimSpace(body) != readText(path) {
		if err = writeAtomic(path, []byte(body), 0644); err == nil {
			_, err = runCmd(6*time.Second, "systemctl", "restart", "systemd-journald.service")
		}
	}
	v := callBackend("vpn", "_set_logs", M{"level": p["mihomo_log_level"]})
	if err != nil || !truth(v["ok"]) {
		return M{"ok": 0, "saved": true, "error": "日志策略已保存，部分服务未能应用"}
	}
	return M{"ok": 1, "msg": "日志策略已生效", "status": logInfo()}
}
func serviceState(name string) bool {
	v, _ := runCmd(4*time.Second, "systemctl", "is-active", name)
	return v == "active"
}
func bluetooth() M {
	v, _ := runCmd(4*time.Second, "systemctl", "is-enabled", "mu300-bluetooth.service")
	return M{"ok": 1, "running": serviceState("bluetooth.service") || serviceState("mu300-bluetooth.service"), "enabled": v == "enabled"}
}
func memoryKB() (int, int) {
	total, avail := -1, -1
	for _, line := range strings.Split(readText("/proc/meminfo"), "\n") {
		if f := strings.Fields(line); len(f) >= 2 {
			switch f[0] {
			case "MemTotal:":
				total = num(f[1], -1)
			case "MemAvailable:":
				avail = num(f[1], -1)
			}
		}
	}
	return total, avail
}
func freeMem() float64 {
	_, avail := memoryKB()
	return float64(max(0, avail)) / 1024
}
func serviceAPI(method string, q M) M {
	switch method {
	case "/api/cockpit/status":
		return M{"ok": 1, "running": serviceState("cockpit.socket")}
	case "/api/cockpit/toggle":
		runCmd(15*time.Second, "systemctl", "disable", "--now", "cockpit.socket")
		runCmd(15*time.Second, "systemctl", "stop", "cockpit.service")
		on := serviceState("cockpit.socket")
		return M{"ok": num(!on, 0), "running": on, "msg": "旧面板保持停用"}
	case "/api/bluetooth/status":
		return bluetooth()
	case "/api/bluetooth/toggle":
		on := truth(q["enable"])
		if q["enable"] == nil {
			on = !truth(bluetooth()["running"])
		}
		action := "disable"
		if on {
			action = "enable"
		}
		_, e := runCmd(18*time.Second, "systemctl", action, "--now", "mu300-bluetooth.service", "bluetooth.service")
		res := bluetooth()
		if e != nil || res["running"] != on {
			res["ok"] = 0
			res["error"] = "未确认蓝牙状态"
		}
		return res
	case "/api/logs/status":
		return logInfo()
	case "/api/logs/clean":
		return cleanLogs(firstNonempty(q["target"], "all"), true)
	case "/api/logs/policy":
		return updateLogs(q)
	case "system.drop_caches":
		before := freeMem()
		if _, e := runCmd(10*time.Second, "sync"); e != nil || writeKnob("/proc/sys/vm/drop_caches", 3) != nil {
			return failure("缓存释放失败")
		}
		home.clear()
		after := freeMem()
		return M{"ok": 1, "before_avail_mb": before, "after_avail_mb": after, "freed_mb": max(0., after-before), "msg": fmt.Sprintf("当前可用内存 %.1f MB", after)}
	}
	return nil
}
