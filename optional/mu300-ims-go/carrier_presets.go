package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// Keep the operator IDs, endpoint exceptions and MVNO precedence in sync with
// the WebUI's vowifi/presets.py. ims.json and wfc.json are separate ims-go inputs.
type carrierPreset struct {
	id, name, mcc, mnc                string
	alternate, spn, iccidPrefix, gid1 []string
	external                          bool
	priority                          int
	defaults                          RuntimeConfig
}

type simIdentity struct {
	iccid, mcc, mnc, spn, gid1, homeDomain string
}

func plmnDomains(mcc, mnc string) (string, string) {
	if len(mcc) != 3 || len(mnc) < 1 || len(mnc) > 3 {
		return "", ""
	}
	labels := fmt.Sprintf("mnc%03s.mcc%s", mnc, mcc)
	return "epdg.epc." + labels + ".pub.3gppnetwork.org", "ims." + labels + ".3gppnetwork.org"
}

func builtinPresets() []carrierPreset {
	profiles := []carrierPreset{
		{id: "vodafone_nl", name: "荷兰 Vodafone NL", mcc: "204", mnc: "04"},
		{id: "voxi_uk", name: "英国 VOXI / Vodafone UK", mcc: "234", mnc: "15"},
		{id: "clubsim_hk", name: "香港 ClubSim (HKT)", mcc: "454", mnc: "00"},
		{id: "three_hk", name: "香港 3HK DIY", mcc: "454", mnc: "03"},
		{id: "ctexcel_uk", name: "英国 CTExcel UK (EE)", mcc: "234", mnc: "30", alternate: []string{"33"}},
		{id: "giffgaff_uk", name: "英国 giffgaff / O2 UK", mcc: "234", mnc: "10"},
		{id: "ais_th", name: "泰国 AIS", mcc: "520", mnc: "03"},
		{id: "auto", name: "自动识别 (按副卡 IMSI/PLMN 推导)"},
		{id: "custom", name: "自定义运营商参数"},
	}
	for i := range profiles {
		p := &profiles[i]
		p.defaults = defaultRuntimeConfig()
		p.defaults.Preset = p.id
		p.defaults.EPDGHost, p.defaults.IMSDomain = plmnDomains(p.mcc, p.mnc)
		switch p.id {
		case "voxi_uk", "giffgaff_uk":
			p.defaults.SIPTransport = "tcp"
		case "three_hk":
			p.defaults.EPDGHost = "wlan.three.com.hk"
		case "ctexcel_uk":
			p.defaults.EPDGHost, _ = plmnDomains(p.mcc, "33")
		}
	}
	return profiles
}

var presetIDPattern = regexp.MustCompile("^[a-z0-9][a-z0-9_-]{0,47}$")

func profileString(value any) string {
	switch v := value.(type) {
	case string:
		return strings.TrimSpace(v)
	case float64:
		return strconv.FormatFloat(v, 'f', -1, 64)
	}
	return ""
}

func profileList(row map[string]any, clean *regexp.Regexp, keys ...string) []string {
	var values []any
	for _, key := range keys {
		raw, ok := row[key]
		if !ok {
			continue
		}
		switch v := raw.(type) {
		case []any:
			values = v
		case string:
			for _, token := range strings.FieldsFunc(v, func(r rune) bool { return r == ',' || r == ';' || r == '\n' }) {
				values = append(values, token)
			}
		}
		break
	}
	var out []string
	for _, value := range values {
		token := profileString(value)
		if clean != nil {
			token = strings.ToUpper(clean.ReplaceAllString(token, ""))
		}
		if token != "" {
			out = append(out, token)
		}
		if len(out) >= 16 {
			break
		}
	}
	return out
}

func normalizePDNType(value string) string {
	switch v := strings.ToLower(strings.TrimSpace(value)); v {
	case "ipv4", "ipv6", "ipv4v6":
		return v
	case "dual":
		return "ipv4v6"
	default:
		return "auto"
	}
}

func normalizeProfile(row map[string]any, fallback string, builtins map[string]carrierPreset) (carrierPreset, bool) {
	id := strings.ToLower(profileString(row["id"]))
	if id == "" {
		id = strings.ToLower(fallback)
	}
	if !presetIDPattern.MatchString(id) || id == "auto" || id == "custom" {
		return carrierPreset{}, false
	}
	p, ok := builtins[id]
	if !ok {
		p = builtins["custom"]
		p.id, p.name, p.defaults.Preset = id, id, id
	}
	p.external = true
	for key, dst := range map[string]*string{
		"name": &p.name, "epdg_host": &p.defaults.EPDGHost, "ims_domain": &p.defaults.IMSDomain, "apn": &p.defaults.APN,
	} {
		if v := profileString(row[key]); v != "" {
			chars := []rune(v)
			*dst = string(chars[:min(len(chars), 300)])
		}
	}
	if v := reNonDigits.ReplaceAllString(profileString(row["mcc"]), ""); len(v) >= 3 {
		p.mcc = v[:3]
	}
	if v := reNonDigits.ReplaceAllString(profileString(row["mnc"]), ""); v != "" {
		p.mnc = v[:min(len(v), 3)]
	}
	if alt := profileList(row, reNonDigits, "alt_mncs"); len(alt) > 0 {
		p.alternate = alt
	}
	p.spn = profileList(row, nil, "match_spn", "spn")
	p.iccidPrefix = profileList(row, reNonDigits, "match_iccid_prefix", "iccid_prefix", "iccid_prefixes")
	p.gid1 = profileList(row, reNonHex, "match_gid1", "gid1")
	if v := profileString(row["ip_family"]); v == "ipv4" || v == "ipv6" || v == "dual" {
		p.defaults.IPFamily = v
	}
	p.defaults.PDNType = normalizePDNType(profileString(row["pdn_type"]))
	if v := profileString(row["ipsec_3gpp"]); v == "auto" || v == "on" || v == "off" {
		p.defaults.IPSec3GPP = v
	}
	if v := profileString(row["sip_transport"]); v == "tcp" || v == "udp" {
		p.defaults.SIPTransport = v
	}
	if v, ok := row["force_natt"].(bool); ok {
		p.defaults.ForceNATT = v
	}
	if v, err := strconv.Atoi(profileString(row["dh_group"])); err == nil && slices.Contains([]int{2, 5, 14, 15, 16, 19, 20, 21}, v) {
		p.defaults.DHGroup = v
	}
	bounded := func(key string, dst *int, lo, hi int) {
		if n, err := strconv.Atoi(profileString(row[key])); err == nil && n >= lo && n <= hi {
			*dst = n
		}
	}
	bounded("epdg_port", &p.defaults.EPDGPort, 1, 65535)
	bounded("dpd_interval", &p.defaults.DPDInterval, 15, 3600)
	bounded("nat_keepalive", &p.defaults.NATKeepalive, 5, 300)
	bounded("reg_expires", &p.defaults.RegExpires, 120, 86400)
	bounded("priority", &p.priority, -1000, 1000)
	return p, true
}

// Files and added profile IDs use stable lexical order. Each override inherits
// its built-in defaults, never fields left over by an earlier file.
func loadPresets(dir string) []carrierPreset {
	profiles := builtinPresets()
	entries, err := os.ReadDir(dir)
	if err != nil {
		return profiles
	}
	builtins := make(map[string]carrierPreset)
	for _, p := range profiles {
		builtins[p.id] = p
	}
	external := make(map[string]carrierPreset)
	var extras []string
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".") || !strings.HasSuffix(name, ".json") {
			continue
		}
		info, err := entry.Info()
		if err != nil || !info.Mode().IsRegular() || info.Size() > 262144 {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, name))
		var document any
		if err != nil || json.Unmarshal(data, &document) != nil {
			continue
		}
		var rows []any
		fallback := ""
		switch doc := document.(type) {
		case []any:
			rows = doc
		case map[string]any:
			_, hasProfiles := doc["profiles"]
			_, hasPresets := doc["presets"]
			if hasProfiles || hasPresets {
				rows, _ = doc["profiles"].([]any)
				if rows == nil {
					rows, _ = doc["presets"].([]any)
				}
			} else {
				rows = []any{doc}
				fallback = strings.TrimSuffix(name, ".json")
			}
		}
		for _, r := range rows {
			row, ok := r.(map[string]any)
			if !ok {
				continue
			}
			p, ok := normalizeProfile(row, fallback, builtins)
			if !ok {
				continue
			}
			if _, exists := external[p.id]; !exists {
				if _, builtin := builtins[p.id]; !builtin {
					extras = append(extras, p.id)
				}
			}
			external[p.id] = p
		}
	}
	for i, p := range profiles {
		if override, ok := external[p.id]; ok {
			profiles[i] = override
		}
	}
	slices.Sort(extras)
	for _, key := range extras {
		profiles = append(profiles, external[key])
	}
	return profiles
}

func longestPrefix(value string, prefixes []string) int {
	longest := 0
	for _, p := range prefixes {
		if strings.HasPrefix(value, p) {
			longest = max(longest, len(p))
		}
	}
	return longest
}

func matchPreset(profiles []carrierPreset, sim simIdentity) (carrierPreset, bool) {
	if len(sim.mcc) != 3 || sim.mnc == "" {
		return carrierPreset{}, false
	}
	mnc := fmt.Sprintf("%03s", sim.mnc)
	matches := func(v string) bool { return v != "" && fmt.Sprintf("%03s", v) == mnc }
	spn := strings.ToLower(strings.TrimSpace(sim.spn))
	spnMatches := func(pattern string) bool {
		pattern = strings.ToLower(pattern)
		if !strings.ContainsAny(pattern, "*?") {
			return spn == pattern
		}
		ok, _ := path.Match(pattern, spn)
		return ok
	}
	var best carrierPreset
	bestScore := -1
	for _, p := range profiles {
		if p.mcc != sim.mcc || (!matches(p.mnc) && !slices.ContainsFunc(p.alternate, matches)) {
			continue
		}
		score := 10
		if len(p.iccidPrefix) > 0 {
			n := longestPrefix(reNonDigits.ReplaceAllString(sim.iccid, ""), p.iccidPrefix)
			if n == 0 {
				continue
			}
			score += 40 + min(n, 15)
		}
		if len(p.gid1) > 0 {
			n := longestPrefix(strings.ToUpper(sim.gid1), p.gid1)
			if n == 0 {
				continue
			}
			score += 30 + min(n, 10)
		}
		if len(p.spn) > 0 {
			if spn == "" || !slices.ContainsFunc(p.spn, spnMatches) {
				continue
			}
			score += 20
		}
		if score > bestScore || (score == bestScore && ((p.external && !best.external) || (p.external == best.external && p.priority > best.priority))) {
			best, bestScore = p, score
		}
	}
	return best, bestScore >= 0
}
