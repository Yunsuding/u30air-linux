package main

import (
	"errors"
	"net"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

// Check under the SIM change lock, then again after the potentially slow
// eUICC preflight. No AT command here: the caller may already own the lease.
func euDownloadReady(slot int, only bool) error {
	// With two slots the only safe data slot is the other one.
	if (slot != 1 && slot != 2) || simActive() != 3-slot || euSwitchBusy(pathFor) || euExists(pathFor(simFlashMarker)) {
		return errors.New("目标卡正在上网或数据卡状态不确定，请核对卡槽，未提交激活码")
	}
	if slot == 2 && (voPending() || len(arr(voLive()["lines"])) > 0) {
		return errors.New("请先停止多号码待机并核实副卡状态")
	}
	if only && (slot != 2 || simVoiceBusy()) {
		return errors.New("仅安装需 SIM 1 提供数据，SIM 2 空闲，未提交激活码")
	}
	return nil
}

// The client can select only a named transport. Keep its credentials out of
// the request, journal, responses and command line, even on malformed input.
func euDownloadOptions(slot int, q M) (string, error) {
	if v, ok := q["install_only"]; ok {
		only, valid := v.(bool)
		if !valid {
			return "", errors.New("仅安装选项须为布尔值")
		}
		if only {
			eid, valid := q["eid"].(string)
			if !valid || !euIDRE.MatchString(eid) {
				return "", errors.New("仅安装需先刷新并核实 SIM 2 芯片 EID，未提交激活码")
			}
			for _, key := range []string{"auto_enable", "attach_imei"} {
				if val, found := q[key]; found && val != false {
					return "", errors.New("仅安装模式禁止自动启用或附带 IMEI")
				}
			}
			if slot != 2 || str(q["imei"]) != "" {
				return "", errors.New("仅安装需使用 SIM 2 且不填写 IMEI")
			}
		}
	}
	for k := range q {
		key := strings.ToLower(k)
		if k != "download_proxy" && (strings.Contains(key, "proxy") || strings.Contains(key, "socks")) {
			return "", errors.New("写卡仅允许选择已保存的代理")
		}
	}
	mode, ok := q["download_proxy"]
	if !ok || mode == "" || mode == "default" {
		if q["install_only"] == true {
			return "", errors.New("仅安装需明确选择已配置的代理，未提交激活码")
		}
		return "", nil
	}
	if id, valid := mode.(string); valid && strings.HasPrefix(id, "vpn:") {
		return euHTTPSProxy(id)
	}
	if mode != "vowifi" {
		return "", errors.New("无效的写卡代理选项")
	}
	return euSOCKSURL(voConfig())
}

var euProxyDomain = regexp.MustCompile("^[A-Za-z0-9_-]+([.][A-Za-z0-9_-]+)*[.]?$")

func euSOCKSURL(cfg M) (string, error) {
	host, _ := cfg["socks5_host"].(string)
	port, err := strconv.Atoi(str(cfg["socks5_port"]))
	user, uok := cfg["socks5_user"].(string)
	pass, pok := cfg["socks5_pass"].(string)
	if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") && strings.Contains(host, ":") {
		host = host[1 : len(host)-1]
	}
	if err != nil || port < 1 || port > 65535 || len(host) > 253 ||
		net.ParseIP(host) == nil && !euProxyDomain.MatchString(host) ||
		!uok || !pok || len(user) > 255 || len(pass) > 255 || user == "" && pass != "" ||
		strings.ContainsAny(user+pass, "\r\n\x00") {
		return "", errors.New("请先在通话设置中配置有效的 SOCKS5 代理，未提交激活码")
	}
	u := url.URL{Scheme: "socks5h", Host: net.JoinHostPort(host, strconv.Itoa(port))}
	if user != "" {
		u.User = url.UserPassword(user, pass)
	}
	return u.String(), nil
}
