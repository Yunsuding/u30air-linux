package main

import (
	"crypto/sha256"
	"regexp"
	"strings"
	"sync"
	"time"
)

const nfcBin = "/opt/mu300/bin/mu300-nfc"

var nfc struct {
	sync.Mutex
	confirmed [32]byte
}

func hotspotInfo() (string, bool, [32]byte) {
	s := readText("/etc/mu300/hotspot.conf")
	var ssid string
	var secured bool
	for _, line := range strings.Split(s, "\n") {
		k, v, _ := strings.Cut(line, "=")
		switch k {
		case "SSID":
			ssid = v
		case "PSK":
			secured = v != ""
		}
	}
	return ssid, secured, sha256.Sum256([]byte(s))
}
func nfcRead() M {
	out, e := runCmd(8*time.Second, nfcBin, "status")
	if e != nil {
		return failure("无法读取 NFC 状态")
	}
	first, _, _ := strings.Cut(out, "\n")
	mode, val, ok := strings.Cut(first, ": ")
	if !ok {
		mode = "empty"
		if first != "" && first != "empty" && first != "no NDEF message" {
			mode = "other"
		}
	}
	wifi := ""
	encrypted := false
	ssid, secured, gen := hotspotInfo()
	if mode == "wifi" {
		wifi, encrypted = strings.CutSuffix(val, " (with its password)")
		wifi = strings.TrimSuffix(wifi, " (open)")
		val = ""
	}
	same := ssid != "" && ssid == wifi
	return M{"ok": 1, "supported": true, "enabled": !strings.Contains(out, "NFC is off"), "mode": mode, "value": val, "raw": first, "summary": first, "wifi_ssid": wifi, "wifi_encrypted": encrypted, "hotspot_ssid": ssid, "ssid_matches": same, "in_sync": same && encrypted == secured && gen == nfc.confirmed}
}
func nfcAPI(method string, q M) M {
	nfc.Lock()
	defer nfc.Unlock()
	if method == "_sync_wifi" {
		nfc.confirmed = [32]byte{}
		home.clear()
		time.AfterFunc(3*time.Second, func() { nfcAPI("nfc.write", M{"mode": "sync"}) })
		return M{"ok": 1}
	}
	if _, err := runCmd(5*time.Second, nfcBin, "supported"); err != nil {
		if method == "nfc.status" {
			return M{"ok": 1, "supported": false, "mode": "unsupported", "enabled": false}
		}
		return failure("当前设备不支持可编程 NFC")
	}
	if method == "nfc.status" {
		return nfcRead()
	}
	_, _, before := hotspotInfo()
	mode := firstNonempty(q["mode"], "wifi")
	val := strings.TrimSpace(str(q["value"]))
	var args []string
	if method == "nfc.toggle" {
		enable, ok := q["enable"]
		if !ok {
			status := nfcRead()
			if !truth(status["ok"]) {
				return status
			}
			enable = !truth(status["enabled"])
		}
		args = []string{map[bool]string{true: "on", false: "off"}[truth(enable)]}
	} else {
		switch mode {
		case "wifi", "sync", "clear":
			args = []string{mode}
		case "url", "text":
			if len(val) == 0 || len(val) > 512 || strings.ContainsRune(val, 0) || (mode == "url" && (strings.ContainsAny(val, "\r\n") || !regexp.MustCompile(`(?i)^(https?://|tel:|mailto:)`).MatchString(val))) {
				return failure("无效的 NFC 内容")
			}
			args = []string{mode, val}
		default:
			return failure("不支持的 NFC 写入模式")
		}
		nfc.confirmed = [32]byte{}
	}
	out, e := runCmd(12*time.Second, nfcBin, args...)
	if e != nil {
		return failure("NFC 操作失败")
	}
	status := nfcRead()
	if !truth(status["ok"]) {
		return status
	}
	if method == "nfc.write" && (mode == "wifi" || mode == "sync") {
		if mode == "sync" && status["mode"] != "wifi" && strings.Contains(out, "left as it is") {
			return M{"ok": 1, "msg": "保留自定义标签", "status": status}
		}
		_, secured, after := hotspotInfo()
		if !truth(status["ssid_matches"]) || status["wifi_encrypted"] != secured || before != after {
			return M{"ok": 0, "error": "未确认当前热点配置", "status": status}
		}
		nfc.confirmed = before
		status["in_sync"] = true
	}
	return M{"ok": 1, "msg": "NFC 操作成功", "status": status}
}
