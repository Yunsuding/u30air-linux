package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

const (
	voConf        = "/etc/mu300/vowifi.json"
	voPushStamp   = "/etc/mu300/vowifi-push.stamp"
	voState       = "/run/mu300/vowifi-status.json"
	voSock        = "/run/mu300/vowifi-ctl.sock"
	voMessages    = "/etc/mu300/vowifi-messages.json"
	voEvents      = "/run/mu300/vowifi-events.jsonl"
	voAudio       = "/run/mu300/voicemail"
	voEngine      = "/opt/mu300/bin/mu300-ims-go"
	voUnit        = "mu300-vowifi.service"
	voGeminiURL   = "https://generativelanguage.googleapis.com"
	voGeminiModel = "gemini-2.5-flash"
)

// The panel's Lebara template maps to the existing engine auto mode. Overrides
// are resolved by the independent IMS engine, including its MVNO rules.
const voBasePresets = `[
{"id":"vodafone_nl","name":"荷兰 Vodafone NL","flag":"🇳🇱","mcc":"204","mnc":"04","mnc_len":2,"epdg_host":"epdg.epc.mnc004.mcc204.pub.3gppnetwork.org","ims_domain":"ims.mnc004.mcc204.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19,20],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"免实名、支持外币卡；0月租每180天需余额变动（VoWiFi 发短信约 €0.07/条，漫游约 €0.6/条）。若国内直连 UDP 500/4500 超时，请改走支持 UDP 的欧洲节点或 SOCKS5 UDP 代理。"},
{"id":"voxi_uk","name":"英国 VOXI / Vodafone UK","flag":"🇬🇧","mcc":"234","mnc":"15","mnc_len":2,"epdg_host":"epdg.epc.mnc015.mcc234.pub.3gppnetwork.org","ims_domain":"ims.mnc015.mcc234.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19,20],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"tcp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"免实名、邮件发加密 PDF 二维码（密码多为生日 DDMMYY）；激活后务必暂停月租套餐转零月租，每180天需主动付费外发/充值保号（漫游发短信约 £0.08/条，最低充 £5）。国内首激活常需配合支持 UDP 的英国节点拉起 VoWiFi。"},
{"id":"clubsim_hk","name":"香港 ClubSim (HKT)","flag":"🇭🇰","mcc":"454","mnc":"00","mnc_len":2,"epdg_host":"epdg.epc.mnc000.mcc454.pub.3gppnetwork.org","ims_domain":"ims.mnc000.mcc454.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"香港 HKT / CSL 网络；需先完成实名登记。支持 VoWiFi 与内地免费漫游收短信。"},
{"id":"three_hk","name":"香港 3HK DIY","flag":"🇭🇰","mcc":"454","mnc":"03","mnc_len":2,"epdg_host":"wlan.three.com.hk","ims_domain":"ims.mnc003.mcc454.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"香港和记 3HK；需先完成实名登记与开卡激活。"},
{"id":"ctexcel_uk","name":"英国 CTExcel UK (EE)","flag":"🇬🇧","mcc":"234","mnc":"30","alt_mncs":["33"],"mnc_len":2,"epdg_host":"epdg.epc.mnc033.mcc234.pub.3gppnetwork.org","ims_domain":"ims.mnc030.mcc234.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"英国 EE 底网；适合已激活且开通保号的 CTExcel UK eSIM。"},
{"id":"giffgaff_uk","name":"英国 giffgaff / O2 UK","flag":"🇬🇧","mcc":"234","mnc":"10","mnc_len":2,"epdg_host":"epdg.epc.mnc010.mcc234.pub.3gppnetwork.org","ims_domain":"ims.mnc010.mcc234.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"tcp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"英国 O2 底网（实体 Nano SIM 插入 SIM 2 或支持 VoWiFi 的 O2 系号码）。"},
{"id":"ais_th","name":"泰国 AIS","flag":"🇹🇭","mcc":"520","mnc":"03","mnc_len":2,"epdg_host":"epdg.epc.mnc003.mcc520.pub.3gppnetwork.org","ims_domain":"ims.mnc003.mcc520.3gppnetwork.org","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"泰国 AIS 网络（2025 起强制本人护照实名后方可使用漫游与 VoWiFi）。"},
{"id":"lebara_uk","name":"英国 Lebara UK（按卡识别）","flag":"🇬🇧","mcc":"234","mnc":"87","mnc_len":2,"epdg_host":"","ims_domain":"","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19,20],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"按当前卡资料自动选择网关。英国 23487 和荷兰 20404 可能对应不同的注册结果。请勿沿用 VOXI 的短信中心。英国境外首次开通未经保证。"},
{"id":"auto","name":"自动识别 (按副卡 IMSI/PLMN 推导)","flag":"🧭","mcc":"","mnc":"","mnc_len":2,"epdg_host":"","ims_domain":"","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19,20],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"连接前自动读取副卡 IMSI 与 EF_AD，按 3GPP TS 23.003 规范自动生成 ePDG 与 IMS 域名。"},
{"id":"custom","name":"自定义运营商参数","flag":"⚙️","mcc":"","mnc":"","mnc_len":2,"epdg_host":"","ims_domain":"","apn":"ims","dh_group":14,"dh_fallbacks":[14,2,19,20],"epdg_port":500,"force_natt":true,"ip_family":"ipv4","ipsec_3gpp":"auto","sip_transport":"udp","dpd_interval":120,"nat_keepalive":25,"reg_expires":3600,"notes":"手动指定 ePDG 网关地址、IMS 域名、DH 组与传输参数。"}
]`

var (
	voHost       = regexp.MustCompile(`^[A-Za-z0-9.\-:\[\]]{0,253}$`)
	voAPN        = regexp.MustCompile(`^[A-Za-z0-9](?:[A-Za-z0-9._-]{0,98}[A-Za-z0-9])?$`)
	voModel      = regexp.MustCompile(`^[A-Za-z0-9._-]{2,80}$`)
	voID         = regexp.MustCompile(`^[0-9A-F]{15,22}$`)
	voPresetKeys = strings.Fields("epdg_host ims_domain apn epdg_port force_natt ip_family pdn_type dh_group ipsec_3gpp sip_transport dpd_interval nat_keepalive reg_expires")
	voPolicyKeys = append(slices.Clone(voPresetKeys), strings.Fields("engine preset route_mode smsc socks5_host socks5_port socks5_user auto_start_on_switch")...)
	voCatalog    = struct {
		sync.Mutex
		at       time.Time
		info     M
		profiles []M
	}{}
)

func voInspect(q M, timeout time.Duration) M {
	return voInspectEnv(q, timeout, nil)
}

func voInspectEnv(q M, timeout time.Duration, env []string) M {
	text, err := runEnv(timeout, env, commJSON(q), voEngine, "inspect")
	// runEnv captures stderr too. SIM initialization may emit diagnostic
	// lines before the one JSON response written on stdout.
	text = strings.TrimSpace(text)
	text = text[strings.LastIndexByte(text, '\n')+1:]
	var out M
	if err != nil || json.Unmarshal([]byte(text), &out) != nil || out == nil {
		return failure("通信服务诊断失败，请检查组件版本和卡槽状态")
	}
	return out
}

func voProfiles() (M, []M) {
	voCatalog.Lock()
	defer voCatalog.Unlock()
	if testRoot == "" && time.Since(voCatalog.at) < 15*time.Second {
		return voCatalog.info, voCatalog.profiles
	}
	var profiles []M
	_ = json.Unmarshal([]byte(voBasePresets), &profiles)
	info := voInspect(M{"action": "describe"}, 3*time.Second)
	if !truth(info["ok"]) {
		raw, _ := runCmd(3*time.Second, voEngine, "version")
		info = M{}
		_ = json.Unmarshal([]byte(raw), &info)
		if info == nil {
			info = M{}
		}
	}
	for _, p := range commListOf(info["presets"]) {
		n := slices.IndexFunc(profiles, func(b M) bool { return b["id"] == p["id"] })
		if n >= 0 {
			if truth(p["external"]) {
				maps.Copy(profiles[n], p)
			}
		} else {
			profiles = append(profiles, p)
		}
	}
	delete(info, "presets")
	info["available"], info["path"], info["carrier_dir"] = truth(info["ok"]), voEngine, "/etc/mu300/ims-go"
	for _, k := range []string{"ims", "wfc"} {
		info["has_"+k+"_json"] = commFile("/etc/mu300/ims-go/" + k + ".json")
	}
	if st, e := os.Stat(pathFor(voEngine)); e == nil {
		info["size_mb"] = float64(st.Size()*100/(1024*1024)) / 100
	}
	voCatalog.info, voCatalog.profiles, voCatalog.at = info, profiles, time.Now()
	return info, profiles
}
func voPreset(id string) M {
	_, profiles := voProfiles()
	for _, p := range profiles {
		if p["id"] == id {
			return p
		}
	}
	return nil
}

func voDefaults() M {
	return M{"multi_enabled": false, "multi_profiles": []string{}, "busy_call_mode": "reject", "engine": "ims-go", "slot": 2, "preset": "vodafone_nl", "route_mode": "auto", "epdg_host": "epdg.epc.mnc004.mcc204.pub.3gppnetwork.org", "ims_domain": "ims.mnc004.mcc204.3gppnetwork.org", "apn": "ims", "smsc": "", "epdg_port": 500, "force_natt": true, "ip_family": "ipv4", "pdn_type": "auto", "dh_group": 14, "ipsec_3gpp": "auto", "sip_transport": "udp", "dpd_interval": 120, "nat_keepalive": 25, "reg_expires": 3600, "subscribe_reg": true, "reject_calls": true, "reject_code": 486, "call_mode": "reject", "voice_max_duration": 35, "voice_silence_hangup": 5, "voice_auto_dtmf": "", "voice_auto_dtmf_delay": 3, "voice_whitelist": "", "voice_auto_disarm": true, "gemini_enabled": false, "gemini_api_key": "", "gemini_model": voGeminiModel, "gemini_api_base": voGeminiURL, "gemini_target_lang": "简体中文", "push_sms": true, "push_calls": true, "socks5_host": "", "socks5_port": 1080, "socks5_user": "", "socks5_pass": "", "auto_start_on_switch": false, "card_policies": M{}}
}

func voConfig() M {
	return voConfigFrom(readJSON(voConf))
}

func voConfigFrom(raw M) M {
	cfg, _ := voCheckedConfig(raw)
	return cfg
}

func voPolicyCID(raw string) string {
	return strings.TrimRight(simCleanCID(raw), "F")
}

// Read unambiguous legacy keys, but never pick a winner for a collision.
// All writes require a lossless migration of the entire policy map.
func voCheckedConfig(raw M) (M, error) {
	cfg := voDefaults()
	for key := range cfg {
		if value, ok := raw[key]; ok {
			cfg[key] = value
		}
	}
	if raw["preset_template"] == voLebara && raw["preset"] == "auto" {
		cfg["preset_template"] = voLebara
	}
	policies := M{}
	var invalid error
	if _, ok := cfg["card_policies"].(M); !ok && cfg["card_policies"] != nil {
		invalid = errors.New("卡片策略格式无效，请检查原配置")
	}
	for key, policy := range obj(cfg["card_policies"]) {
		cid := voPolicyCID(key)
		if _, ok := policy.(M); !ok || !voID.MatchString(cid) || strings.Contains(key, "•") {
			invalid = errors.New("卡片策略标识无效，请检查原配置")
			continue
		}
		if _, exists := policies[cid]; exists {
			invalid = errors.New("卡片策略标识规范化后冲突，请检查原配置")
			policies[cid] = nil
			continue
		}
		policies[cid] = policy
	}
	maps.DeleteFunc(policies, func(_ string, p any) bool { return p == nil })
	cfg["card_policies"] = policies
	cfg["engine"] = "ims-go"
	if _, ok := raw["call_mode"]; !ok {
		_, cfg["call_mode_migrated"] = raw["reject_calls"]
		cfg["call_mode"] = "reject"
		// Keep the Go daemon's legacy manual ringing behavior. A false
		// reject flag has never granted permission to answer or record.
		if raw["reject_calls"] == false {
			cfg["call_mode"] = "manual"
		}
	}
	cfg["reject_calls"] = cfg["call_mode"] == "reject"
	return cfg, invalid
}
func voTail(s string) string {
	if r := []rune(s); len(r) > 4 {
		return string(r[len(r)-4:])
	}
	return s
}
func voMaskedPolicies(policies M) map[string]string {
	result := map[string]string{}
	for key := range policies {
		// Even the first owner of a mask needs a stable key. Older clients
		// send this exact map key back for deletion.
		result[simMaskICCID(key)+"#"+commRouteID(key)] = key
	}
	return result
}
func voPublic(cfg M) M {
	out := maps.Clone(cfg)
	voShowTemplate(out)
	out["multi_profiles"] = voPublicLines(cfg)
	for _, k := range []string{"socks5_pass", "gemini_api_key"} {
		out[k+"_set"] = str(out[k]) != ""
		delete(out, k)
	}
	key := str(cfg["gemini_api_key"])
	out["gemini_api_key_preview"] = ""
	if key != "" {
		out["gemini_api_key_preview"] = "****"
		if len(key) > 4 {
			out["gemini_api_key_preview"] = "****" + voTail(key)
		}
	}
	src := obj(cfg["card_policies"])
	dest := M{}
	for masked, k := range voMaskedPolicies(src) {
		p := maps.Clone(obj(src[k]))
		voShowTemplate(p)
		delete(p, "multi_profiles")
		delete(p, "socks5_pass")
		delete(p, "gemini_api_key")
		p["iccid_suffix"] = voTail(k)
		p["iccid_masked"] = simMaskICCID(k)
		p["line_id"] = commRouteID(k)
		dest[masked] = p
	}
	out["card_policies"], out["card_policy_count"] = dest, len(dest)
	return out
}
func commURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && (u.Scheme == "https" || u.Scheme == "http") && u.Hostname() != "" && u.User == nil && u.Fragment == ""
}
func commSecret(v string) bool {
	return v != "" && !strings.Contains(v, "••••") && !strings.HasPrefix(v, "****")
}
func voPatchFields(cfg, q M) error {
	if raw, ok := q["engine"]; ok && raw != "ims-go" && raw != "python" {
		return errors.New("不支持的通信服务")
	}
	if pID := strings.ToLower(strings.TrimSpace(str(q["preset"]))); pID != "" {
		p := voPreset(pID)
		if p == nil {
			return errors.New("运营商预设不存在")
		}
		cfg["preset"] = pID
		delete(cfg, "preset_template")
		// Never send an unknown ID to IMS 0.3.0. It would select the first
		// built-in preset. Resolve the actual SIM identity on each authentication.
		if pID == voLebara && !truth(p["external"]) {
			cfg["preset"], cfg["preset_template"] = "auto", voLebara
			cfg["smsc"] = ""
		}
		if pID != "auto" && pID != "custom" {
			for _, k := range voPresetKeys {
				if _, set := q[k]; !set && p[k] != nil {
					cfg[k] = p[k]
				}
			}
		}
	}
	for k, r := range map[string][2]int{"slot": {1, 2}, "epdg_port": {1, 65535}, "socks5_port": {1, 65535}, "dpd_interval": {30, 600}, "nat_keepalive": {10, 120}, "reg_expires": {120, 86400}, "voice_max_duration": {10, 90}, "voice_silence_hangup": {0, 15}, "voice_auto_dtmf_delay": {1, 15}} {
		if v, ok := q[k]; ok {
			n, err := strconv.Atoi(str(v))
			if err != nil || n < r[0] || n > r[1] {
				return fmt.Errorf("%s 必须在 %d~%d 之间", k, r[0], r[1])
			}
			cfg[k] = n
		}
	}
	for k, options := range map[string]string{"route_mode": "auto default direct socks5", "ip_family": "ipv4 ipv6", "pdn_type": "auto ipv4 ipv6 ipv4v6", "ipsec_3gpp": "auto on off", "sip_transport": "udp tcp", "dh_group": "2 5 14 15 16 19 20 21", "reject_code": "486 603 480", "call_mode": "reject otp_window auto_answer manual"} {
		if raw, ok := q[k]; ok {
			v := strings.ToLower(strings.TrimSpace(str(raw)))
			if k == "pdn_type" && v == "" {
				v = "auto"
			}
			if !slices.Contains(strings.Fields(options), v) {
				return fmt.Errorf("%s 的设置无效", k)
			}
			if k == "reject_code" || k == "dh_group" {
				cfg[k] = num(v, 0)
			} else {
				cfg[k] = v
			}
		}
	}
	for _, k := range []string{"epdg_host", "ims_domain", "socks5_host"} {
		if raw, ok := q[k]; ok {
			host := strings.TrimSpace(str(raw))
			if !voHost.MatchString(host) {
				return fmt.Errorf("无效域名或地址 (%s)", k)
			}
			cfg[k] = host
		}
	}
	for _, k := range strings.Fields("force_natt subscribe_reg push_sms push_calls auto_start_on_switch voice_auto_disarm gemini_enabled") {
		if v, ok := q[k]; ok {
			cfg[k] = truth(v)
		}
	}
	if _, ok := q["reject_calls"]; ok && q["call_mode"] == nil {
		cfg["call_mode"] = "reject"
		if q["reject_calls"] == false {
			cfg["call_mode"] = "manual"
		}
	}
	cfg["reject_calls"] = cfg["call_mode"] == "reject"
	delete(cfg, "call_mode_migrated")
	if v, ok := q["apn"]; ok {
		apn := cmp.Or(strings.TrimSpace(str(v)), "ims")
		if !voAPN.MatchString(apn) {
			return errors.New("IMS APN 格式无效")
		}
		cfg["apn"] = apn
	}
	if v, ok := q["smsc"]; ok {
		cfg["smsc"] = commCut(regexp.MustCompile(`[^0-9+]`).ReplaceAllString(str(v), ""), 24)
	}
	if v, ok := q["voice_auto_dtmf"]; ok {
		d := strings.ToUpper(strings.TrimSpace(str(v)))
		if d != "" && !commDigit.MatchString(d) {
			return errors.New("自动 DTMF 按键无效，最多 8 位")
		}
		cfg["voice_auto_dtmf"] = d
	}
	if v, ok := q["voice_whitelist"]; ok {
		raw, valid := v.(string)
		if !valid || len([]rune(raw)) > 240 {
			return errors.New("来电白名单应为不超过 240 个字符的号码列表")
		}
		// Keep the same entry boundaries as IMS, even after reloading the
		// single-line input. Never silently truncate a number.
		var numbers []string
		for _, part := range strings.FieldsFunc(raw, func(r rune) bool { return strings.ContainsRune(",;，；\r\n", r) }) {
			if strings.TrimSpace(part) == "" {
				continue
			}
			number := strings.Map(func(r rune) rune {
				if unicode.IsSpace(r) || r == '(' || r == ')' || r == '-' {
					return -1
				}
				return r
			}, part)
			digits := strings.TrimPrefix(number, "+")
			if digits == number {
				digits = strings.TrimPrefix(number, "00")
			}
			if len(digits) < 5 || strings.Trim(digits, "0123456789") != "" || digits != number && digits[0] == '0' {
				return errors.New("来电白名单按完整号码匹配，请用逗号、分号或换行分隔，每个号码除 + 或 00 前缀外至少 5 位数字")
			}
			numbers = append(numbers, number)
		}
		if len(numbers) == 0 && strings.TrimSpace(raw) != "" {
			return errors.New("来电白名单缺少有效号码，留空才表示不限制来电")
		}
		cfg["voice_whitelist"] = strings.Join(numbers, ",")
	}
	for k, n := range map[string]int{"gemini_target_lang": 40, "socks5_user": 128} {
		if v, ok := q[k]; ok {
			cfg[k] = commCut(strings.TrimSpace(str(v)), n)
		}
	}
	if cfg["gemini_target_lang"] == "" {
		cfg["gemini_target_lang"] = "简体中文"
	}
	if v, ok := q["gemini_api_base"]; ok {
		u := cmp.Or(strings.TrimRight(strings.TrimSpace(str(v)), "/"), voGeminiURL)
		if !commURL(u) || strings.Contains(u, "?") {
			return errors.New("Gemini API 地址无效")
		}
		cfg["gemini_api_base"] = u
	}
	if v, ok := q["gemini_model"]; ok {
		model := cmp.Or(strings.TrimPrefix(strings.TrimSpace(str(v)), "models/"), voGeminiModel)
		if !voModel.MatchString(model) {
			return errors.New("Gemini 模型名称无效")
		}
		cfg["gemini_model"] = model
	}
	for k, n := range map[string]int{"socks5_pass": 128, "gemini_api_key": 256} {
		v := str(q[k])
		if k == "gemini_api_key" {
			v = strings.TrimSpace(v)
		}
		if truth(q["clear_"+k]) {
			cfg[k] = ""
		} else if commSecret(v) {
			cfg[k] = commCut(v, n)
		}
	}
	if cfg["preset_template"] == voLebara {
		cfg["epdg_host"], cfg["ims_domain"] = "", ""
	}
	return nil
}

func voPatch(cfg, q M) error {
	if err := voPatchFields(cfg, q); err != nil {
		return err
	}
	if err := voPatchLines(cfg, q); err != nil {
		return err
	}
	if simStandbyProtected() && truth(cfg["multi_enabled"]) {
		return errors.New("双待期间不能启用多号码轮换")
	}
	if v := str(q["save_for_iccid"]); v != "" {
		return voPolicy(cfg, v, str(q["policy_label"]), false)
	}
	return nil
}

func voPolicy(cfg M, id, label string, remove bool) error {
	policies := obj(cfg["card_policies"])
	cfg["card_policies"] = policies
	if strings.Contains(id, "•") {
		return errors.New("请使用完整 ICCID")
	}
	id = voPolicyCID(id)
	if !voID.MatchString(id) {
		return errors.New("无效的 ICCID 格式（需为 15~22 位数字或 HEX 字符）")
	}
	if remove {
		if _, ok := policies[id]; !ok {
			return errors.New("指定的卡片策略不存在，请刷新")
		}
		delete(policies, id)
		return nil
	}
	label = cmp.Or(strings.TrimSpace(label), str(obj(policies[id])["label"]))
	p := M{"label": commCut(label, 40), "updated_at": commNow()}
	for _, k := range voPolicyKeys {
		p[k] = cfg[k]
	}
	if cfg["preset_template"] == voLebara {
		p["preset_template"] = voLebara
	}
	policies[id] = p
	return nil
}

// Resolve against the locked document, including for deletes. A stale key
// must never fall through to the slot or a different owner of the mask.
func voPolicyTarget(cfg, q M) (string, string, error) {
	_, hasCID := q["iccid"]
	_, hasLine := q["line_id"]
	_, hasKey := q["key"]
	if hasCID && (hasLine || hasKey) || hasLine && hasKey {
		return "", "", errors.New("请只指定一个卡片标识")
	}
	if hasCID {
		cid := voPolicyCID(str(q["iccid"]))
		if !voID.MatchString(cid) || strings.Contains(str(q["iccid"]), "•") {
			return "", "", errors.New("无效的 ICCID 格式")
		}
		return cid, "", nil
	}
	policies := obj(cfg["card_policies"])
	key := strings.TrimSpace(str(q["key"]))
	lid := strings.TrimSpace(str(q["line_id"]))
	if hasKey && voLinePattern.MatchString(key) {
		lid = key
	}
	if voLinePattern.MatchString(lid) {
		for cid, raw := range policies {
			if commRouteID(cid) == lid {
				return cid, str(obj(raw)["label"]), nil
			}
		}
		rows, known := voCandidates(cfg)
		for _, row := range rows {
			if row["line_id"] == lid && known[lid] != "" {
				return known[lid], str(row["label"]), nil
			}
		}
		for _, cid := range commStrings(cfg["multi_profiles"]) {
			if voLineID(cid) == lid {
				return voPolicyCID(cid), "", nil
			}
		}
	} else if hasKey && key != "" {
		if cid := voMaskedPolicies(policies)[key]; cid != "" {
			return cid, str(obj(policies[cid])["label"]), nil
		}
		// Legacy keys were either a mask or mask#shortDigest.
		mask, suffix, qualified := strings.Cut(key, "#")
		var match string
		for cid := range policies {
			if simMaskICCID(cid) != mask || qualified && suffix != commDigest(cid)[:8] {
				continue
			}
			if match != "" {
				return "", "", errors.New("卡片掩码冲突，请刷新后使用唯一卡片标识")
			}
			match = cid
		}
		if match != "" && !qualified {
			_, _, owners := commCardCatalog(commConfig())
			if owners[mask] != match {
				return "", "", errors.New("无法唯一确认卡片，请刷新后重试")
			}
		}
		if match != "" {
			return match, str(obj(policies[match])["label"]), nil
		}
	}
	return "", "", errors.New("未找到指定卡片，请刷新后重试")
}

func voChange(action string, q M) M {
	if !simChangeLock.TryLock() {
		return failure("正在切换卡片，请稍后重试")
	}
	defer simChangeLock.Unlock()
	simVoiceLock.Lock()
	defer simVoiceLock.Unlock()
	if action == "start" || action == "stop" || action == "restart" {
		if action != "start" && simVoiceBusy() {
			return failure("请先结束通话并关闭接听窗口")
		}
		allowIMS := false
		if action != "stop" && simStandbyProtected() {
			cfg := voConfig()
			if truth(cfg["multi_enabled"]) || voPending() || simActive() != 1 || num(cfg["slot"], 2) != 2 {
				return failure(standbyBlocked)
			}
			if !simStandbyActive() {
				return failure("已预约双待，请在重启并确认号码激活后再启动 Wi-Fi Calling")
			}
			if !commStandbyReady() || q["confirm_standby_activation"] != true {
				return failure("请先确认副卡射频就绪且运营商已激活号码")
			}
			allowIMS = !euExists(pathFor(standbyIMS))
		}
		if action != "stop" && truth(voConfig()["multi_enabled"]) {
			if voPending() {
				return failure("上次切换结果待核实，请先核对副卡并解除锁定")
			}
			info, _ := voProfiles()
			if !slices.Contains(commStrings(info["features"]), "multi_standby") {
				return failure("当前通信引擎尚未支持多号码待机，请先更新")
			}
		}
		if action != "stop" && truth(obj(callBackend("sim", "euicc.download_status", M{})["download"])["running"]) {
			return failure("正在写入 eSIM，请稍后重试")
		}
		if allowIMS && saveJSON(standbyIMS, 1) != nil {
			return failure("无法保存本次开机的激活确认")
		}
		multiRelated := truth(voConfig()["multi_enabled"]) || len(arr(voLive()["lines"])) > 0
		simVoiceVersion++
		if err := voService(action); err != nil {
			if allowIMS {
				_ = simRemove(standbyIMS)
			}
			return failure("VoWiFi 服务操作失败，请检查服务状态")
		}
		if multiRelated {
			euCachePut(2, nil)
		}
		if testRoot == "" {
			time.Sleep(600 * time.Millisecond)
		}
		return M{"ok": 1, "msg": map[string]string{"start": "已启动 VoWiFi 服务", "restart": "已重启 VoWiFi 服务", "stop": "已停止 VoWiFi 服务"}[action]}
	}
	patch := q
	if action != "config_set" {
		patch = obj(q["config"])
	}
	msg := "VoWiFi 配置已保存"
	var id string
	label := str(q["label"])
	if action == "policy_delete" {
		msg = "已移除卡片专属策略"
	} else if action == "policy_save" {
		_, iccid := q["iccid"]
		_, line := q["line_id"]
		_, key := q["key"]
		if !iccid && !line && !key {
			slot := simSlot(q, 0)
			if slot == 0 {
				return failure("请指定目标卡片标识或有效 SIM 卡槽")
			}
			if len(arr(voLive()["lines"])) > 0 {
				return failure("多号码正在调度副卡，请停止服务后再保存当前卡策略")
			}
			// The cache supplies a label, never authority to select a card.
			p := voInspect(M{"action": "sim_check", "slot": slot, "ForPolicy": true}, 27*time.Second)
			id = voPolicyCID(str(p["iccid"]))
			if !truth(p["ok"]) || !voID.MatchString(id) || num(p["slot"], slot) != slot {
				return failure("未能识别当前卡片 ICCID")
			}
			for _, cached := range commListOf(euCacheGet(slot)["profiles"]) {
				if truth(cached["enabled"]) {
					if voPolicyCID(str(cached["iccid"])) != id {
						return failure("当前卡片已变化，请刷新后重试")
					}
					label = cmp.Or(label, str(cached["nickname"]), str(cached["provider"]), str(cached["profile_name"]))
				}
			}
		}
		msg = "已保存卡片专属 VoWiFi 策略，全局设置和密码保持不变"
	}
	prevRaw, prevReadErr := os.ReadFile(pathFor(voConf))
	prevInfo, prevStatErr := os.Stat(pathFor(voConf))
	prior, wasPending, stampBroken := commInspectStamp(voPushStamp, voPushPending, prevInfo, prevStatErr, "push_sms_at_ms")
	priorPushAt := int64(num(prior["push_sms_at_ms"], 0))
	priorBlocked := commStrings(prior["blocked_ids"])
	if err := writeAtomic(voPushPending, []byte("1"), 0600); err != nil {
		voConfGuardBroken.Store(true)
		return failure("无法写入通信提交标记，请检查存储空间")
	}
	var prevPushSMS, newPushSMS bool
	var invalid error
	if err := commEdit(voConf, func(old M) error {
		cfg, err := voCheckedConfig(old)
		if err != nil {
			invalid = err
			return err
		}
		prevPushSMS = truth(cfg["push_sms"])
		if action != "config_set" {
			if id == "" {
				var suggested string
				id, suggested, invalid = voPolicyTarget(cfg, q)
				if invalid != nil {
					return invalid
				}
				label = cmp.Or(label, suggested)
			}
			// The panel sends the whole form. Use it only as a template for
			// this card; only config_set may change defaults or save_for_iccid.
			if action == "policy_save" {
				if name := strings.TrimSpace(label); name != "" {
					msg = fmt.Sprintf("已保存「%s」专属 VoWiFi 配置", name)
				}
				if existing := obj(obj(cfg["card_policies"])[id]); len(existing) > 0 {
					for _, k := range voPolicyKeys {
						if v, ok := existing[k]; ok {
							cfg[k] = v
						}
					}
					delete(cfg, "preset_template")
					if existing["preset_template"] == voLebara && existing["preset"] == "auto" {
						cfg["preset_template"] = voLebara
					}
				}
				fields := M{}
				for _, k := range voPolicyKeys {
					if v, ok := patch[k]; ok {
						fields[k] = v
					}
				}
				if invalid = voPatchFields(cfg, fields); invalid != nil {
					return invalid
				}
			}
			invalid = voPolicy(cfg, id, label, action == "policy_delete")
			if invalid == nil {
				old["card_policies"] = cfg["card_policies"]
				newPushSMS = prevPushSMS
			}
			return invalid
		}
		if invalid = voPatch(cfg, patch); invalid != nil {
			return invalid
		}
		delete(old, "preset_template")
		maps.Copy(old, cfg)
		delete(old, "call_mode_migrated")
		newPushSMS = truth(cfg["push_sms"])
		return nil
	}); err != nil {
		if !wasPending {
			_ = os.Remove(pathFor(voPushPending))
		}
		if invalid != nil {
			return failure(invalid.Error())
		}
		return failure("无法更新通信配置，请备份并检查原文件")
	}
	rollbackVo := func() {
		var rerr error
		if prevReadErr == nil {
			rerr = writeAtomic(voConf, prevRaw, 0600)
			if rerr == nil && prevStatErr == nil {
				rerr = os.Chtimes(pathFor(voConf), prevInfo.ModTime(), prevInfo.ModTime())
			}
		} else if errors.Is(prevReadErr, os.ErrNotExist) {
			rerr = os.Remove(pathFor(voConf))
		} else {
			rerr = prevReadErr
		}
		if rerr != nil {
			voConfGuardBroken.Store(true)
		} else if !wasPending {
			if rmErr := os.Remove(pathFor(voPushPending)); rmErr != nil && !os.IsNotExist(rmErr) {
				voConfGuardBroken.Store(true)
			}
		}
	}
	newInfo, statErr := os.Stat(pathFor(voConf))
	if statErr != nil {
		rollbackVo()
		return failure("无法读取通信配置水位，已回滚修改")
	}
	pushAt := priorPushAt
	blocked := priorBlocked
	if stampBroken || pushAt == 0 || newPushSMS != prevPushSMS || voConfGuardBroken.Load() {
		pushAt = newInfo.ModTime().UnixMilli()
		var snapErr error
		blocked, snapErr = commSnapshotFutureIMS(pushAt, priorBlocked)
		if snapErr != nil {
			rollbackVo()
			return failure("校验通信推送水位失败，已回滚修改")
		}
	}
	stamp := M{"push_sms_at_ms": pushAt, "conf_mtime_ms": newInfo.ModTime().UnixMilli()}
	if len(blocked) > 0 {
		stamp["blocked_ids"] = blocked
	}
	if err := saveJSON(voPushStamp, stamp); err != nil {
		rollbackVo()
		return failure("保存通信推送水位失败，已回滚修改")
	}
	if rmErr := os.Remove(pathFor(voPushPending)); rmErr != nil && !os.IsNotExist(rmErr) {
		voConfGuardBroken.Store(true)
		return failure("清理通信提交标记失败，请重试保存")
	}
	voConfGuardBroken.Store(false)
	simVoiceVersion++
	if autostart, ok := q["autostart"].(bool); action == "config_set" && ok {
		act := "disable"
		if autostart {
			act = "enable"
		}
		if err := voService(act); err != nil {
			return failure("配置文件已保存，但开机启动设置失败，请重试")
		}
	}
	return M{"ok": 1, "msg": msg}
}
