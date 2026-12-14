package main

import (
	"bufio"
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

func voService(action string) error {
	if !slices.Contains([]string{"start", "stop", "restart", "enable", "disable", "is-active", "is-enabled"}, action) {
		return errors.New("无效操作")
	}
	_, err := runCmd(15*time.Second, "systemctl", action, voUnit)
	return err
}
func voLive() M {
	st := readJSON(voState)
	if pid := num(st["pid"], 0); pid > 0 && commFile(fmt.Sprintf("/proc/%d", pid)) {
		remaining := max(0, num(st["voice_otp_until"], 0)-int(time.Now().Unix()))
		st["voice_otp_armed"], st["voice_otp_remaining_sec"] = remaining > 0, remaining
		return st
	}
	cfg := voConfig()
	return M{"state": "stopped", "state_label": "已停止", "engine": "ims-go", "pid": 0, "voice_otp_armed": false, "voice_otp_remaining_sec": 0, "started_at": "", "updated_at": commNow(), "slot": cfg["slot"], "preset": cfg["preset"], "route_mode": cfg["route_mode"], "epdg_host": cfg["epdg_host"], "epdg_port": 0, "epdg_ip": "", "inner_ip4": "", "inner_ip6": "", "pcscf_ip": "", "registered": false, "last_error": str(st["last_error"]), "events": arr(st["events"])}
}

func voPhone(phones map[string]string, id string) string {
	// A known full or masked ICCID must never match another card by its last four digits.
	return phones[id]
}
func voStatus() M {
	st := voLive()
	voNetworkHints(st)
	raw := voConfig()
	cfg := voPublic(raw)
	candidates, known := voCandidates(raw)
	if st["state"] == "stopped" {
		st["multi_blocked"] = voPending()
	}
	_, phones := simContacts(st, false)
	for mask, cid := range voMaskedPolicies(obj(raw["card_policies"])) {
		if ph := voPhone(phones, cid); ph != "" {
			obj(obj(cfg["card_policies"])[mask])["phone"] = ph
		}
	}
	for _, row := range candidates {
		lid := str(row["line_id"])
		cid := known[lid]
		if ph := cmp.Or(voPhone(phones, cid), phones[lid]); ph != "" {
			row["phone"] = ph
		}
	}
	info, profiles := voProfiles()
	if st["state"] == "stopped" {
		st["capabilities"] = info["features"]
		for _, p := range profiles {
			if p["id"] == cfg["preset"] {
				st["carrier"] = p["name"]
			}
		}
	}
	messages, err := voRead()
	var count any = len(messages)
	if err != nil {
		count = nil
		st["message_error"] = "消息历史无法读取，请备份并检查原文件"
	}
	libcrypto := slices.ContainsFunc([]string{"/usr/lib/aarch64-linux-gnu/libcrypto.so.3", "/lib/aarch64-linux-gnu/libcrypto.so.3", "/usr/lib/libcrypto.so.3", "/lib/libcrypto.so.3", "/usr/lib/aarch64-linux-gnu/libcrypto.so.1.1"}, commFile)
	return M{"ok": 1, "sim2_standby": simStandbyStatus(), "multi_candidates": candidates, "config": cfg, "status": st, "presets": profiles, "message_count": count, "probe": voProbeState(),
		"service_enabled": voService("is-enabled") == nil, "service_active": voService("is-active") == nil,
		"env": M{"ims_go": info, "tun_available": commFile("/dev/net/tun"), "xfrm_available": commFile("/proc/net/xfrm_stat"), "ip_available": commFile("/usr/sbin/ip") || commFile("/sbin/ip"), "libcrypto": M{"ok": libcrypto, "available": libcrypto}}}
}

var voDial = func(timeout time.Duration) (net.Conn, error) {
	return net.DialTimeout("unix", pathFor(voSock), timeout)
}

func voControl(payload M, seconds int) M {
	timeout := time.Duration(seconds) * time.Second
	c, err := voDial(timeout)
	if err != nil {
		return failure("VoWiFi 守护进程未就绪")
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(timeout))
	if json.NewEncoder(c).Encode(payload) != nil {
		return failure("未返回有效响应，请检查服务状态")
	}
	var result M
	raw, err := bufio.NewReader(io.LimitReader(c, 1<<20)).ReadBytes('\n')
	if err != nil || json.Unmarshal(raw, &result) != nil || result == nil {
		return failure("未返回有效响应，请检查服务状态")
	}
	return result
}

var (
	voControlID = regexp.MustCompile(`^[0-9a-f]{32}$`)
	voPCM       = regexp.MustCompile(`^[A-Za-z0-9+/]*={0,2}$`)
	voTone      = regexp.MustCompile(`^[0-9A-Da-d*#]{1,16}$`)
	voUSSI      = regexp.MustCompile(`^[\x20-\x7e]{1,64}$`)
)

func voAPI(action string, q M) M {
	line := str(q["line_id"])
	switch action {
	case "ussd", "entitlement", "voice_arm", "call", "reregister":
		required := action != "reregister" && (action != "call" || strings.EqualFold(strings.TrimSpace(str(q["action"])), "dial"))
		if err := voLineGuard(q, required); err != nil {
			return failure(err.Error())
		}
	}
	switch action {
	case "status":
		return voStatus()
	case "multi_ack":
		return voAcknowledgeSwitch(q)
	case "probe_status":
		return M{"ok": 1, "probe": voProbeState()}
	case "probe":
		return voProbe(q, false)
	case "sim_check":
		slot := simSlot(q, simSlot(voConfig(), 0))
		if slot != 1 && slot != 2 {
			return failure("SIM 卡槽无效")
		}
		if !simChangeLock.TryLock() {
			return failure("卡片操作中，请稍后重试")
		}
		defer simChangeLock.Unlock()
		r := voInspect(M{"action": "sim_check", "slot": slot}, 27*time.Second)
		delete(r, "iccid")
		voNetworkIdentity(r)
		return r
	case "config_set", "policy_save", "policy_delete", "start", "stop", "restart":
		result := voChange(action, q)
		if !truth(result["ok"]) {
			return result
		}
		out := voStatus()
		out["msg"] = result["msg"]
		return out
	case "reregister":
		return voControl(M{"line_id": line, "cmd": "reregister"}, 6)
	case "send_sms", "sms_status":
		if action == "sms_status" {
			q = maps.Clone(obj(q))
			q["query_only"] = true
		}
		return commSMS(q, 0, true)
	case "ussd":
		a := cmp.Or(strings.ToLower(strings.TrimSpace(str(q["action"]))), "send")
		code := strings.TrimSpace(str(q["code"]))
		if !slices.Contains([]string{"send", "reply", "close"}, a) || a != "close" && !voUSSI.MatchString(code) {
			return failure("USSI 操作或指令无效")
		}
		return voControl(M{"line_id": line, "cmd": "ussd", "action": a, "code": code}, 30)
	case "entitlement":
		return voControl(M{"line_id": line, "cmd": "entitlement"}, 35)
	case "call":
		a := strings.ToLower(strings.TrimSpace(str(q["action"])))
		id, to, digits := str(q["call_id"]), strings.TrimSpace(str(q["to"])), strings.TrimSpace(str(q["digits"]))
		if !slices.Contains([]string{"dial", "answer", "reject", "hangup", "dtmf"}, a) ||
			a == "dial" && (id != "" || !commPhone.MatchString(to)) || a != "dial" && !voControlID.MatchString(id) || a == "dtmf" && !voTone.MatchString(digits) {
			return failure("通话操作、通话 ID、被叫号码或按键无效")
		}
		return voControl(M{"line_id": line, "cmd": "call", "action": a, "call_id": id, "to": to, "digits": digits}, 25)
	case "audio":
		a, id, sid := str(q["action"]), str(q["call_id"]), str(q["stream_id"])
		if !slices.Contains([]string{"open", "exchange", "close"}, a) || !voControlID.MatchString(id) || !voControlID.MatchString(sid) {
			return failure("通话或音频会话无效")
		}
		data, ok := q["pcm"].(string)
		if !ok && q["pcm"] != nil || len(data) > 8536 || !voPCM.MatchString(data) || data != "" && a != "exchange" {
			return failure("音频数据无效")
		}
		return voControl(M{"cmd": "audio", "action": a, "call_id": id, "stream_id": sid, "pcm": data}, 2)
	case "voice_arm", "voice_disarm":
		cmd := "arm_voice_otp"
		if action == "voice_disarm" {
			cmd = "disarm_voice_otp"
		}
		r := voControl(M{"cmd": cmd, "line_id": line, "seconds": max(30, min(1800, num(q["seconds"], 300)))}, 8)
		out := voStatus()
		if action == "voice_disarm" && (!truth(r["ok"]) || obj(out["status"])["voice_otp_armed"] != false) {
			out["ok"], out["error"] = 0, "未确认接听窗口已关闭，请重新检查状态。"+str(r["error"])
			return out
		}
		if !truth(r["ok"]) {
			return r
		}
		out["voice_otp_until"], out["remaining_sec"], out["msg"] = r["voice_otp_until"], r["remaining_sec"], cmp.Or(str(r["msg"]), "语音接听窗口已更新")
		return out
	case "gemini_test", "voice_retranscribe":
		return voRecognize(action, q)
	case "messages", "messages_clear", "inbox", "mark_read", "export_messages":
		return voInboxAPI(action, q)
	case "keepalive_list", "keepalive_set", "keepalive_touch":
		return voKeep(action, q)
	case "bot_status":
		return M{"ok": 1, "bot": tgStatus()}
	}
	return nil
}

var voProbeTask = struct {
	sync.Mutex
	state M
}{state: M{"running": false, "started_at": "", "finished_at": "", "error": "", "result": nil}}

func voProbeState() M {
	voProbeTask.Lock()
	defer voProbeTask.Unlock()
	return maps.Clone(voProbeTask.state)
}
func voSavedSocksEndpoint(cfg M, host string, port int) bool {
	if host == "" {
		return false
	}
	if strings.EqualFold(strings.TrimSpace(str(cfg["socks5_host"])), host) && num(cfg["socks5_port"], 1080) == port {
		return true
	}
	for _, v := range obj(cfg["card_policies"]) {
		pol := obj(v)
		if strings.EqualFold(strings.TrimSpace(str(pol["socks5_host"])), host) && num(pol["socks5_port"], 1080) == port {
			return true
		}
	}
	return false
}
func voProbe(q M, syncRun bool) M {
	cfg := voConfig()
	preset := str(q["preset"])
	if preset == voLebara && str(q["host"]) == "" {
		return failure("请先检查当前卡身份，再使用实读网关探测")
	}
	if preset != "" && preset != cfg["preset"] {
		if p := voPreset(preset); p != nil && str(p["epdg_host"]) != "" {
			maps.Copy(cfg, p)
		}
	}
	host := cmp.Or(strings.TrimSpace(str(q["host"])), str(cfg["epdg_host"]))
	if host == "" || !voHost.MatchString(host) {
		return failure("缺少有效的 ePDG 域名或 IP")
	}
	modes := commStrings(q["modes"])
	if len(modes) == 0 || slices.Contains(modes, "auto") {
		modes = []string{"default", "direct"}
	}
	ephemeralSocks := false
	socksHost := str(cfg["socks5_host"])
	socksPort := num(cfg["socks5_port"], 1080)
	socksUser := str(cfg["socks5_user"])
	if raw, ok := q["socks5_host"]; ok {
		ephemeralSocks = true
		socksHost = strings.TrimSpace(str(raw))
		if !voHost.MatchString(socksHost) {
			return failure("无效域名或地址 (socks5_host)")
		}
	}
	if raw, ok := q["socks5_port"]; ok {
		ephemeralSocks = true
		p, perr := strconv.Atoi(str(raw))
		if perr != nil || p < 1 || p > 65535 {
			return failure("socks5_port 必须在 1~65535 之间")
		}
		socksPort = p
	}
	if raw, ok := q["socks5_user"]; ok {
		ephemeralSocks = true
		socksUser = commCut(strings.TrimSpace(str(raw)), 128)
	}
	if socksHost != "" && !slices.Contains(modes, "socks5") {
		modes = append(modes, "socks5")
	}
	for _, m := range modes {
		if !slices.Contains([]string{"default", "direct", "socks5"}, m) {
			return failure("路由模式无效")
		}
	}
	if len(modes) > 3 {
		return failure("路由模式重复")
	}
	ports := []int{num(cfg["epdg_port"], 500), 4500}
	if raw, ok := q["ports"]; ok {
		ports = nil
		for _, v := range arr(raw) {
			n, err := strconv.Atoi(str(v))
			if err != nil || n < 1 || n > 65535 {
				return failure("ePDG 端口必须在 1~65535 之间")
			}
			if !slices.Contains(ports, n) {
				ports = append(ports, n)
			}
		}
	}
	if len(ports) == 0 || len(ports) > 4 {
		return failure("ePDG 端口列表无效")
	}
	dh, err := strconv.Atoi(cmp.Or(str(q["dh_group"]), str(cfg["dh_group"])))
	if err != nil || !slices.Contains([]int{2, 5, 14, 15, 16, 19, 20, 21}, dh) {
		return failure("DH 组无效")
	}
	family := cmp.Or(str(q["ip_family"]), str(cfg["ip_family"]))
	if family != "ipv4" && family != "ipv6" {
		return failure("协议族无效")
	}
	timeout, err := strconv.ParseFloat(cmp.Or(str(q["timeout"]), "2.5"), 64)
	if err != nil || !(timeout > 0 && timeout <= 30) {
		return failure("探活超时必须大于 0 且不超过 30 秒")
	}
	request := M{"action": "probe", "host": host, "modes": modes, "ports": ports, "family": family, "group": dh, "timeout": timeout}
	socksPass := str(cfg["socks5_pass"])
	run := func() M {
		dur := time.Duration(8+int(timeout*float64(len(modes)*(1+len(ports))))) * time.Second
		if ephemeralSocks {
			tmp, terr := os.CreateTemp("", "mu300-probe-*.json")
			if terr != nil {
				return failure("无法创建探活临时配置")
			}
			tmpPath := tmp.Name()
			defer os.Remove(tmpPath)
			if err := tmp.Chmod(0600); err != nil {
				_ = tmp.Close()
				return failure("无法创建探活临时配置")
			}
			tmpCfg := M{"socks5_host": socksHost, "socks5_port": socksPort, "socks5_user": socksUser, "socks5_pass": ""}
			if socksHost != "" && voSavedSocksEndpoint(cfg, socksHost, socksPort) {
				tmpCfg["socks5_pass"] = socksPass
			}
			payload := commJSON(tmpCfg)
			if _, werr := tmp.Write(payload); werr != nil {
				_ = tmp.Close()
				return failure("无法写入探活临时配置")
			}
			if cerr := tmp.Close(); cerr != nil {
				return failure("无法关闭探活临时配置")
			}
			return voInspectEnv(request, dur, []string{"MU300_VOWIFI_CONF=" + tmpPath})
		}
		return voInspect(request, dur)
	}
	if syncRun {
		return run()
	}
	voProbeTask.Lock()
	if truth(voProbeTask.state["running"]) {
		voProbeTask.Unlock()
		return failure("ePDG 探活任务正在运行中")
	}
	state := M{"running": true, "started_at": commNow(), "finished_at": "", "result": nil, "error": ""}
	voProbeTask.state = maps.Clone(state)
	voProbeTask.Unlock()
	go func() {
		result := run()
		voProbeTask.Lock()
		defer voProbeTask.Unlock()
		voProbeTask.state["finished_at"], voProbeTask.state["running"] = commNow(), false
		if truth(result["ok"]) {
			voProbeTask.state["result"] = result
		} else {
			voProbeTask.state["error"] = str(result["error"])
		}
	}()
	return M{"ok": 1, "started": true, "host": host, "probe": state}
}

func voCLI(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "mu300-vowifi status|daemon|config-get|config-set|sim-check|probe|presets|messages|send-sms|call|ussd|reregister")
		return 2
	}
	action := strings.ReplaceAll(args[0], "-", "_")
	q := M{}
	for i := 1; i < len(args); i++ {
		raw, v, ok := strings.Cut(args[i], "=")
		if !strings.HasPrefix(raw, "--") {
			return 2
		}
		if !ok {
			i++
			if i >= len(args) {
				return 2
			}
			v = args[i]
		}
		key := strings.ReplaceAll(raw[2:], "-", "_")
		switch key {
		case "json":
			if json.Unmarshal([]byte(v), &q) != nil || q == nil {
				return 2
			}
		case "ports", "modes":
			q[key] = strings.Split(v, ",")
		case "dh":
			q["dh_group"] = v
		case "family":
			q["ip_family"] = v
		default:
			q[key] = v
		}
	}
	var r M
	switch action {
	case "daemon":
		if testRoot != "" {
			return 1
		}
		if err := voExec(); err != nil {
			fmt.Fprintln(os.Stderr, "无法启动通信服务")
			return 1
		}
		return 0
	case "presets":
		_, rows := voProfiles()
		r = M{"ok": 1, "presets": rows}
	case "engine_info":
		info, _ := voProfiles()
		r = M{"ok": 1, "ims_go": info}
	case "config_get":
		r = M{"ok": 1, "config": voPublic(voConfig())}
	case "probe":
		r = voProbe(q, true)
	case "selftest":
		info, profiles := voProfiles()
		_, err := voRead()
		r = M{"ok": 1, "engine_ready": truth(info["available"]), "profiles": len(profiles), "messages_readable": err == nil}
		if err != nil || !truth(info["available"]) {
			r["ok"] = 0
		}
	default:
		if !slices.Contains(strings.Fields("config_set status sim_check send_sms reregister messages messages_clear policy_save policy_delete ussd entitlement call voice_arm voice_disarm gemini_test start stop restart"), action) {
			return 2
		}
		r = voAPI(action, q)
	}
	if r == nil {
		return 2
	}
	var output any
	_ = json.Unmarshal(commJSON(r), &output)
	if err := json.NewEncoder(os.Stdout).Encode(voRedact(output, "", false)); err != nil || !truth(r["ok"]) {
		return 1
	}
	return 0
}

var voLogNumber = regexp.MustCompile(`\+?\d{5,}`)

func voRedact(v any, key string, free bool) any {
	switch key {
	case "text", "otp_code", "transcript", "translation", "gemini_api_key", "socks5_pass", "imsi", "impi", "impu", "nai", "ki", "ck", "ik", "res", "msk":
		if str(v) != "" {
			return "****"
		}
	case "msisdn", "peer", "caller", "sender", "from", "to", "recipient", "smsc", "card_phone", "phone":
		s := str(v)
		if s != "" {
			return "****" + voTail(s)
		}
	case "msg", "message", "events", "logs", "error", "last_error", "detail", "reason":
		free = true
	}
	switch x := v.(type) {
	case M:
		for k, val := range x {
			x[k] = voRedact(val, k, free)
		}
	case []any:
		for i, val := range x {
			x[i] = voRedact(val, "", free)
		}
	case string:
		if free {
			if otp := commOTP(x); otp != "" {
				x = strings.ReplaceAll(x, otp, "****")
			}
			return voLogNumber.ReplaceAllString(x, "****")
		}
	}
	return v
}
