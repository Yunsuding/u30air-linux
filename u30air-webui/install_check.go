package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

// Used from the staged copy before modifying any installed file. Fail closed if
// an active daemon has not yet published its own status.
func liveStatus(pid int, st M, guard bool, requireRegistered bool) error {
	if pid <= 0 || num(st["pid"], 0) != pid || str(st["state"]) == "" || st["state"] == "stopped" {
		return fmt.Errorf("IMS 状态无法确认")
	}
	// A multi-profile bootstrap may have to switch SIM 2. The installer
	// holds the same exclusion lock until verification, so a live restart
	// could neither switch nor prove which registrations were restored.
	if guard && (len(arr(st["lines"])) > 0 || truth(st["multi_blocked"])) {
		return fmt.Errorf("多号码待机运行中或切换结果待核对，请先停止待机并核对副卡")
	}
	if guard && (truth(st["voice_call_active"]) || truth(st["active_call"]) || num(st["voice_otp_until"], 0) > int(time.Now().Unix())) {
		return fmt.Errorf("通话或自动接听窗口尚未结束")
	}
	if requireRegistered && (!truth(st["registered"]) || st["engine"] != "ims-go") {
		return fmt.Errorf("IMS 未恢复注册")
	}
	return nil
}
func deploymentCheck(args []string) int {
	if len(args) != 1 {
		return 2
	}
	if args[0] == "http" {
		c := http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{}}
		r, e := c.Get("http://127.0.0.1:8080/api/ping")
		if e != nil {
			return 1
		}
		defer r.Body.Close()
		b, _ := io.ReadAll(io.LimitReader(r.Body, 2048))
		if r.StatusCode != 200 || !strings.Contains(string(b), "u30air-webui") {
			return 1
		}
		return 0
	}
	if args[0] == "guard" && (voPending() || truth(voConfig()["multi_enabled"]) && num(voLive()["pid"], 0) > 0) {
		fmt.Fprintln(os.Stderr, "请先停止多号码待机并核对副卡状态")
		return 1
	}
	if filePresent("/run/mu300/sim-switching") || filePresent("/run/mu300/sim-flash-pending.json") {
		return 1
	}
	out, e := runCmd(4*time.Second, "systemctl", "show", "-p", "MainPID", "--value", "mu300-vowifi.service")
	if e != nil || num(out, -1) < 0 {
		return 1
	}
	pid := num(out, -1)
	if pid == 0 && args[0] == "guard" {
		fmt.Println("inactive")
		return 0
	}
	v := readJSON("/run/mu300/vowifi-status.json")
	if e = liveStatus(pid, v, args[0] == "guard", args[0] == "registered"); e != nil {
		fmt.Fprintln(os.Stderr, e)
		return 1
	}
	if truth(v["registered"]) {
		fmt.Println("registered")
	} else {
		fmt.Println("active")
	}
	return 0
}
func init() { registerCLI("install-check", deploymentCheck) }
