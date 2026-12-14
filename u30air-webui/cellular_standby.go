package main

import (
	"context"
	"io"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
)

// The preference is for the NEXT boot only. Never lift the running boot's
// restrictions when a user schedules a return to ordinary single standby.
const (
	standbyPref    = "/etc/mu300/sim2-standby"
	standbyMode    = "/run/mu300/sim2-standby-mode"
	standbyState   = "/run/mu300/sim2-standby-state"
	standbyIMS     = "/run/mu300/sim2-standby-ims-ok"
	standbyBlocked = "双待保护中，SIM 1 固定上网，SIM 2 只驻网收短信。关闭双待并重启后才能操作"
)

func simStandbyActive() bool    { return readText(standbyMode) == "1" }
func simStandbyProtected() bool { return simStandbyActive() || readText(standbyPref) == "1" }
func standbySupported() bool {
	if !regexp.MustCompile("(?m)^ID=\"?ubuntu\"?$").MatchString(readText("/etc/os-release")) ||
		!strings.Contains(readText("/opt/mu300/bin/mu300-sim-boot-prep"), standbyMode) ||
		!strings.Contains(readText("/etc/systemd/system/mu300-vowifi.service"), "ConditionPathExists=|"+standbyIMS) {
		return false
	}
	dev, err := runCmd(2*time.Second, "/opt/mu300/bin/mu300-device")
	return err == nil && dev == "u30air"
}

var standbyAvailable = sync.OnceValue(standbySupported)

func simStandbySupported() bool {
	if testRoot != "" {
		return standbySupported()
	}
	return standbyAvailable()
}

func simStandbySet(q M) M {
	enable, ok := q["enabled"].(bool)
	if !ok {
		return failure("请明确选择是否启用双待")
	}
	if !simChangeLock.TryLock() {
		return failure("正在操作卡片，请稍后重试")
	}
	defer simChangeLock.Unlock()
	if euSwitchBusy(pathFor) || euExists(pathFor(simFlashMarker)) || voPending() || truth(euJobStatus()["running"]) || simVoiceBusy() {
		return failure("请先结束通话或处理未完成的卡片操作")
	}
	value := 0
	if enable {
		if !simStandbySupported() {
			return failure("请先安装 U30 Air Ubuntu 双待运行时")
		}
		boot := simFirst(readText("/etc/mu300/sim-slot"), readText("/etc/mu300-sim-slot"), "0")
		if simActive() != 1 || readText("/run/mu300/sim-slot") != "0" || boot != "0" {
			return failure("请确认当前和开机默认上网卡均为 SIM 1")
		}
		if euExists(pathFor("/etc/mu300/sim-radio")) && readText("/etc/mu300/sim-radio") != "1 1" {
			return failure("请先允许两张卡的射频")
		}
		if truth(voConfig()["multi_enabled"]) || len(arr(voLive()["lines"])) > 0 {
			return failure("请先关闭多号码轮换并确认已停止")
		}
		value = 1
	}
	if err := saveDurableJSON(standbyPref, value); err != nil {
		return failure("无法保存双待开机设置")
	}
	return M{"ok": 1, "sim2_standby": simStandbyStatus()}
}

type standbySample struct {
	at                  time.Time
	radio, registration string
	registered          bool
	rejectCodes         string
}

var standbyReading struct {
	sync.RWMutex
	sample standbySample
}

func simStandbyStatus() M {
	enabled, active := readText(standbyPref) == "1", simStandbyActive()
	state := "off"
	if enabled {
		state = "pending"
	}
	s := standbySample{radio: "unknown", registration: "未检测"}
	if active {
		state = readText(standbyState)
		if state == "" {
			state = "starting"
		}
		if state == "deferred" {
			s.radio = "off"
			s.registration = "等待主卡上线后启动"
		}
		if state == "ready" && !commStandbyReady() {
			state = "broker_missing"
		}
		if state == "ready" {
			standbyReading.RLock()
			if time.Since(standbyReading.sample.at) < 45*time.Second {
				s = standbyReading.sample
			}
			standbyReading.RUnlock()
		}
	}
	if s.rejectCodes != "" {
		s.registration += "（本次开机曾收到网络拒绝，原因码 " + s.rejectCodes + "）"
	}
	return M{"supported": simStandbySupported(), "enabled": enabled, "active": active, "protected": enabled || active,
		"ims_held": active && !euExists(pathFor(standbyIMS)), "state": state, "radio": s.radio, "registration": s.registration, "registered": s.registered}
}

// The modem can report limited service, then "not registered" after
// exhausting several networks. Type 1 is a PS reject, not a slot number.
// Only expose recognised numeric causes. Never keep the PLMN or raw URCs.
// Some modem versions quote the network ID. Require a complete field
// (including paired quotes), so a malformed or extended URC cannot match.
var standbyRejectRE = regexp.MustCompile(`(?m)^[ \t]*\+SPERROR:[ \t]*1[ \t]*,[ \t]*(11|14|15)[ \t]*,[ \t]*(?:"[0-9]{5,6}"|[0-9]{5,6})[ \t]*\r?$`)

func standbyRejections() string {
	f, err := os.Open(pathFor("/run/mu300-at4/urc/stty_nr3.log"))
	if err != nil {
		return ""
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, 65536))
	if err != nil {
		return ""
	}
	// Ignore a partial final line while the broker is appending to the log.
	text := string(data)
	text = text[:strings.LastIndexByte(text, '\n')+1]
	seen := map[string]bool{}
	for _, fields := range standbyRejectRE.FindAllStringSubmatch(text, -1) {
		seen[fields[1]] = true
	}
	var result []string
	for _, cause := range []string{"11", "14", "15"} {
		if seen[cause] {
			result = append(result, cause)
		}
	}
	return strings.Join(result, "、")
}

// Accept solicited <n>,<stat> replies only. Do not retain location, cell ID,
// IMSI or any raw modem output. RF on and CPIN READY alone prove no service.
var standbyRegRE = regexp.MustCompile("(?m)^\\+(CEREG|C5GREG|CREG):[ \\t]*[0-5],[ \\t]*([0-9]+)[ \\t]*(?:,|$)")

// TS 27.007 §7.2 restricts these +CREG states to E-UTRAN. Never infer
// service from a bare status, a URC, or another registration domain.
var standbyLTECS = regexp.MustCompile("(?m)^\\+CREG:[ \\t]*[0-5],[ \\t]*(?:6|7|9|10),[ \\t]*(?:\"[[:xdigit:]]*\"|),[ \\t]*(?:\"[[:xdigit:]]*\"|),[ \\t]*(?:7|9|13)[ \\t]*(?:,|$)")
var standbyCFUNRE = regexp.MustCompile("(?m)^\\+CFUN:[ \\t]*([0124])[ \\t]*$")

func standbyReply(raw, prefix string) bool {
	return strings.HasSuffix(raw, "\nOK") && strings.Count(raw, prefix) == 1 &&
		!strings.Contains(raw, "ERROR") && strings.Count("\n"+raw, "\nOK") == 1
}

func standbyRead(query func(string) string) standbySample {
	s := standbySample{radio: "unknown", registration: "未检测"}
	out := query("AT+CFUN?")
	f := standbyCFUNRE.FindStringSubmatch(out)
	if len(f) == 0 || !standbyReply(out, "+CFUN:") {
		return s
	}
	if f[1] != "1" {
		s.radio = "off"
		return s
	}
	s.radio = "on"
	// Preserve the most informative non-service state across domains.
	// A limited circuit-switched network can coexist with working LTE.
	best := 0
	note := func(rank int, label string) {
		if rank > best {
			best, s.registration = rank, label
		}
	}
	for _, domain := range []string{"CEREG", "C5GREG", "CREG"} {
		out = query("AT+" + domain + "?")
		if !standbyReply(out, "+"+domain+":") {
			continue
		}
		m := standbyRegRE.FindStringSubmatch(out)
		if len(m) == 0 || m[1] != domain {
			continue
		}
		switch m[2] {
		case "1", "5", "6", "7", "9", "10":
			if m[2] != "1" && m[2] != "5" && (domain != "CREG" || !standbyLTECS.MatchString(out)) {
				continue
			}
			s.registered = true
			s.registration = map[string]string{
				"1": "已驻网（本地）", "5": "已驻网（漫游）",
				"6": "已驻网（仅短信）", "7": "已驻网（漫游，仅短信）",
				"9": "已驻网（本地）", "10": "已驻网（漫游）",
			}[m[2]]
			return s
		case "3":
			note(5, "注册被拒绝")
		case "2":
			note(4, "正在搜网")
		case "8":
			note(3, "仅限紧急服务")
		case "0":
			note(2, "未驻网")
		case "4":
			note(1, "注册状态未知")
		}
	}
	return s
}
func standbyPoll() {
	if !commStandbyReady() {
		return
	}
	release, err := simATGuard(2, 1)
	if err != nil {
		return
	}
	defer release()
	s := standbyRead(func(cmd string) string {
		raw, e := simATLocked(2, cmd, 2, 1)
		if e != nil {
			return ""
		}
		return raw
	})
	if s.radio == "on" && !s.registered {
		switch s.registration {
		case "未驻网", "注册被拒绝", "仅限紧急服务":
			s.rejectCodes = standbyRejections()
		}
	}
	s.at = time.Now()
	standbyReading.Lock()
	standbyReading.sample = s
	standbyReading.Unlock()
}
func standbyWatch(ctx context.Context) {
	ticker := time.NewTicker(20 * time.Second)
	defer ticker.Stop()
	for {
		standbyPoll()
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
