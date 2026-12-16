package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/damonto/ims-go/swu/tunnel"
)

func startupFile(t *testing.T, dir, name, data string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	return p
}

func startupManager(t *testing.T, data string, opts RunOptions) *DaemonManager {
	t.Helper()
	opts.ConfigPath = startupFile(t, t.TempDir(), "config.json", data)
	m, err := newDaemonManager(opts)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func TestDirectStartupCarrierDefaults(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	m, err := newDaemonManager(RunOptions{ConfigPath: filepath.Join(t.TempDir(), "missing")})
	if err != nil || m.cfg.Preset != "vodafone_nl" || m.cfg.Slot != 2 || m.cfg.SIPTransport != "udp" || !m.cfg.RejectCalls || m.cfg.VoiceMaxDuration != 35 || m.cfg.EPDGHost != "epdg.epc.mnc004.mcc204.pub.3gppnetwork.org" {
		t.Fatal("missing config did not use the legacy defaults", err)
	}
	m = startupManager(t, `{"preset":"auto","engine":"python","sip_transport":"udp","epdg_host":"old.example","ims_domain":"old.example"}`, RunOptions{})
	for _, tc := range []struct{ mcc, mnc, name, host, domain, transport string }{
		{"234", "15", "VOXI", "epdg.epc.mnc015.mcc234.pub.3gppnetwork.org", "ims.mnc015.mcc234.3gppnetwork.org", "tcp"},
		{"234", "10", "giffgaff", "epdg.epc.mnc010.mcc234.pub.3gppnetwork.org", "ims.mnc010.mcc234.3gppnetwork.org", "tcp"},
		{"234", "33", "CTExcel", "epdg.epc.mnc033.mcc234.pub.3gppnetwork.org", "ims.mnc030.mcc234.3gppnetwork.org", "udp"},
		{"454", "003", "3HK", "wlan.three.com.hk", "ims.mnc003.mcc454.3gppnetwork.org", "udp"},
		{"999", "123", "自动", "epdg.epc.mnc123.mcc999.pub.3gppnetwork.org", "domain.example", "udp"},
	} {
		if err := m.applySessionIdentity(simIdentity{mcc: tc.mcc, mnc: tc.mnc, homeDomain: "domain.example"}); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(m.carrier, tc.name) || m.cfg.EPDGHost != tc.host || m.cfg.IMSDomain != tc.domain || m.cfg.SIPTransport != tc.transport || m.cfg.Engine != "ims-go" || m.cfg.Preset != "auto" {
			t.Errorf("wrong auto selection for %s %s", tc.mcc, tc.mnc)
		}
	}
}

func TestExternalCarrierPresets(t *testing.T) {
	d := t.TempDir()
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", d)
	startupFile(t, d, "01.json", `{"profiles":[{"id":"legacy","mcc":234,"mnc":"15","spn":"demo*","priority":999},{"id":"auto","mcc":"234","mnc":"15","name":"bad"}]}`)
	startupFile(t, d, "02.json", `[{"id":"voxi_uk","reg_expires":7200},{"id":"custom","name":"bad"}]`)
	startupFile(t, d, "demo.json", `{"mcc":"234","mnc":"15","spn":"Test;Demo*","iccid_prefixes":["89441099"],"gid1":"b1","name":"Demo","epdg_host":"demo.example","epdg_port":"4500","dh_group":15,"dpd_interval":90,"ip_family":"ipv6","nat_keepalive":30,"reg_expires":86401,"smsc":"ignore"}`)
	startupFile(t, d, "99.json", `{"presets":[{"id":"tie","mcc":"234","mnc":"15","match_spn":"Demo*","match_gid1":"B1","match_iccid_prefix":"89441099","priority":-1}]}`)
	startupFile(t, d, ".hidden.json", `{"id":"voxi_uk","name":"bad"}`)
	startupFile(t, d, "corrupt.json", "{")
	startupFile(t, d, "oversize.json", `{"id":"voxi_uk","name":"bad"}`+strings.Repeat(" ", 262144))
	m := startupManager(t, `{"preset":"auto","nat_keepalive":50}`, RunOptions{})
	if err := m.applySessionIdentity(simIdentity{mcc: "234", mnc: "15", iccid: "8944109900001234", spn: "demomobile", gid1: "B100"}); err != nil {
		t.Fatal(err)
	}
	cfg := m.buildIMSConfig("", nil, nil, false)
	tunnel := cfg.Access.VoWiFi.Tunnel
	if m.carrier != "Demo" || cfg.Access.VoWiFi.EPDG != "demo.example" || cfg.IMS.HomeDomain != "ims.mnc015.mcc234.3gppnetwork.org" || cfg.IMS.ServiceCenter != "" || tunnel.InitialPort != 4500 || tunnel.LivenessTimeout != 90*time.Second || tunnel.NATKeepaliveInterval != 50*time.Second || !slices.Equal(tunnel.DHGroups, []uint16{15}) || cfg.IMS.RegisterExpires != 3600*time.Second || m.underlay.epdgNetwork != "ip6" {
		t.Fatal("MVNO settings did not reach IMS")
	}
	if err := m.applySessionIdentity(simIdentity{mcc: "234", mnc: "15", spn: "VOXI"}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(m.carrier, "VOXI") || m.cfg.RegExpires != 7200 || m.underlay.epdgNetwork != "ip4" {
		t.Fatal("host carrier override was lost")
	}
	if tun := m.cfg.tunnelConfig(true); len(tun.DHGroups) > 0 || tun.LivenessTimeout != 0 {
		t.Fatal("template defaults overrode ims.json")
	}
}

func TestPresetPDNRoundTrip(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", dir)
	startupFile(t, dir, "pdn.json", `[{"id":"v6","mcc":"999","mnc":"12","pdn_type":"ipv6"},{"id":"both","pdn_type":" DUAL "}]`)
	want := map[string]string{"auto": "auto", "v6": "ipv6", "both": "ipv4v6"}
	for _, p := range describeEngine()["presets"].([]map[string]any) {
		id := p["id"].(string)
		if expected, ok := want[id]; ok {
			delete(want, id)
			if p["pdn_type"] != expected {
				t.Errorf("%s exported pdn_type=%v, want %s", id, p["pdn_type"], expected)
				continue
			}
			raw, _ := json.Marshal(map[string]any{"preset": id, "pdn_type": p["pdn_type"]})
			m := startupManager(t, string(raw), RunOptions{})
			if m.cfg.PDNType != expected {
				t.Errorf("%s saved pdn_type=%q", id, m.cfg.PDNType)
			}
		}
	}
	if len(want) != 0 {
		t.Fatal("missing presets", want)
	}
	for _, raw := range []string{`{"preset":"both"}`, `{"pdn_type":"dual"}`, `{"pdn_type":"ipv4v6"}`} {
		m := startupManager(t, raw, RunOptions{})
		if m.cfg.PDNType != "ipv4v6" || m.cfg.tunnelConfig(false).PDNType != tunnel.PDNTypeIPv4v6 {
			t.Errorf("%s resolved to %q", raw, m.cfg.PDNType)
		}
	}
	m := startupManager(t, `{"preset":"auto","pdn_type":"auto"}`, RunOptions{})
	if err := m.applySessionIdentity(simIdentity{mcc: "999", mnc: "12"}); err != nil || m.cfg.tunnelConfig(false).PDNType != tunnel.PDNTypeIPv6 {
		t.Errorf("auto template lost carrier PDN: %q, %v", m.cfg.PDNType, err)
	}
}

func TestCardPolicyNormalizedKeys(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	m := startupManager(t, `{"card_policies":{"89-0100ab00001234ff":{"smsc":"legacy"},"8901000000005678F":{"smsc":"padded"},"FFF":{"smsc":"empty"}}}`, RunOptions{})
	for id, want := range map[string]string{"890100AB00001234": "legacy", "89 0100ab00001234f": "legacy", "8901000000005678": "padded", "FFF": "", "": ""} {
		if err := m.applySessionIdentity(simIdentity{iccid: id}); err != nil || m.cfg.SMSC != want {
			t.Errorf("want SMSC %q, got %q, err=%v", want, m.cfg.SMSC, err)
		}
	}
}

func TestCardPolicyKeyConflict(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	m := startupManager(t, `{"card_policies":{"8901000000001234":{"smsc":"first"},"8901000000001234F":{"smsc":"second"},"89-01000000001234ff":{"smsc":"third"},"8901000000005678":{"smsc":"other"}}}`, RunOptions{})
	err := m.applySessionIdentity(simIdentity{iccid: "8901000000001234"})
	if err == nil || !strings.Contains(err.Error(), "冲突") || strings.Contains(err.Error(), "8901") {
		t.Errorf("expected redacted conflict, got %v", err)
	}
	if err := m.applySessionIdentity(simIdentity{iccid: "8901000000005678"}); err != nil || m.cfg.SMSC != "other" {
		t.Fatal("unrelated policy was blocked", err)
	}
}

func TestCardPolicyIsolationAndArguments(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	const cfg = `{"slot":2,"preset":"custom","epdg_host":"global.example","route_mode":"direct","call_mode":"reject","socks5_pass":"global-secret","card_policies":{"8944109900001234":{"slot":1,"route_mode":"auto","socks5_host":"proxy.example","socks5_port":1234,"socks5_pass":"forbidden","call_mode":"auto_answer","epdg_host":"card.example","smsc":"+123","auto_start_on_switch":true}}}`
	m := startupManager(t, cfg, RunOptions{})
	a := simIdentity{iccid: "8944109900001234"}
	b := simIdentity{iccid: "8944109900005678"}
	if err := m.applySessionIdentity(a); err != nil {
		t.Fatal(err)
	}
	if m.cfg.Slot != 2 || m.cfg.CallMode != "reject" || !m.cfg.AutoStartOnSwitch || m.underlay.socks5Pass != "global-secret" || m.routeMode != "socks5" || m.underlay.socks5Port != 1234 || m.cfg.SMSC != "+123" || m.epdgHost != "card.example" {
		t.Fatal("card override or field isolation failure")
	}
	status, _ := json.Marshal(m.statusSnapshot())
	if strings.Contains(string(status), a.iccid) || strings.Contains(string(status), "global-secret") {
		t.Fatal("status leaked card identity or password")
	}
	if err := m.applySessionIdentity(b); err != nil {
		t.Fatal(err)
	}
	if m.routeMode != "direct" || m.underlay.socks5Host != "" || m.cfg.SMSC != "" || m.cfg.AutoStartOnSwitch || m.epdgHost != "global.example" {
		t.Fatal("previous card settings leaked")
	}
	opts := RunOptions{EPDGHost: "cli.example", IMSDomain: "domain.example", APN: "test", SIPTransport: "tcp", EPDGPort: 4500, NATKeepalive: 44, RegExpires: 900, SMSC: "+555", CarrierName: "CLI"}
	m = startupManager(t, cfg, opts)
	if err := m.applySessionIdentity(a); err != nil {
		t.Fatal(err)
	}
	if m.cfg.EPDGHost != opts.EPDGHost || m.cfg.IMSDomain != opts.IMSDomain || m.cfg.APN != opts.APN || m.cfg.SIPTransport != opts.SIPTransport || m.cfg.EPDGPort != opts.EPDGPort || m.cfg.RegExpires != opts.RegExpires || m.cfg.NATKeepalive != opts.NATKeepalive || m.cfg.SMSC != opts.SMSC || m.carrier != "CLI" {
		t.Fatal("CLI compatibility lost")
	}
}

func TestConcurrentSessionSnapshot(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	m := startupManager(t, `{"preset":"custom","epdg_host":"a.example","route_mode":"direct","card_policies":{"8944109900001234":{"route_mode":"default","epdg_host":"b.example"}}}`, RunOptions{})
	var wg sync.WaitGroup
	for i := range 3 {
		wg.Go(func() {
			for n := range 35 {
				if i == 0 {
					if err := m.applySessionIdentity(simIdentity{iccid: []string{"8944109900001234", "8944109900005678"}[n%2]}); err != nil {
						t.Error(err)
					}
				} else {
					st := m.statusSnapshot()
					if (st.RouteMode == "direct") != (st.EPDGHost == "a.example") {
						t.Error("mixed session status")
					}
					wifi := m.buildIMSConfig("", nil, nil, false).Access.VoWiFi
					if (wifi.Underlay.(*u30Underlay).routeMode == "direct") != (wifi.EPDG == "a.example") {
						t.Error("mixed session tunnel")
					}
				}
			}
		})
	}
	wg.Wait()
}

func TestInvalidCardAndConfig(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	for _, raw := range []string{"{", "null", `{"slot":"bad"}`, `{"card_policies":[]}`} {
		if _, err := newDaemonManager(RunOptions{ConfigPath: startupFile(t, t.TempDir(), "config.json", raw)}); err == nil {
			t.Errorf("accepted invalid config %q", raw)
		}
	}
	if !blankSIM("89111111111111111111", "234151234567890") || !blankSIM("8944109900001234", "001010123456063") || blankSIM("8944109900001234", "234151234567890") {
		t.Fatal("seed detection")
	}
	if validIMEI("000000000000000") || validIMEI("123") || !validIMEI("867328000000011") {
		t.Fatal("IMEI validation")
	}
	pm := startupManager(t, `{"preset":"auto","pdn_type":"ipv6"}`, RunOptions{})
	if tun := pm.cfg.tunnelConfig(false); tun.PDNType != 2 { // handshake.PDNTypeIPv6 == 2
		t.Fatalf("unexpected PDNType: %d", tun.PDNType)
	}
	raw := []byte{0x98, 0x44, 0x01, 0x99, 0x00, 0x00, 0x21, 0x43}
	if !matchesICCID("8944109900001234", raw) || matchesICCID("8944109900005678", raw) || matchesICCID("8944109900001234", nil) {
		t.Fatal("SIM change guard")
	}
}

func TestTunnelEllipticDHGroupsAndSOCKS5PassIsolation(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	for _, g := range []int{19, 20, 21} {
		m := startupManager(t, fmt.Sprintf(`{"preset":"custom","epdg_host":"epdg.example","dh_group":%d}`, g), RunOptions{})
		if got := m.cfg.tunnelConfig(true).DHGroups; !slices.Equal(got, []uint16{uint16(g)}) {
			t.Fatalf("DH group %d not mapped to tunnel config: got %v", g, got)
		}
	}

	const cfg = `{"preset":"custom","epdg_host":"epdg.example","route_mode":"socks5","socks5_host":"global.socks.invalid","socks5_port":1080,"socks5_pass":"global-secret","card_policies":{"8944109900001234":{"socks5_host":"card.socks.invalid","socks5_port":1081},"8944109900005678":{"socks5_host":"global.socks.invalid","socks5_port":1080}}}`
	m := startupManager(t, cfg, RunOptions{})
	if err := m.applySessionIdentity(simIdentity{iccid: "8944109900001234"}); err != nil {
		t.Fatal(err)
	}
	if m.underlay.socks5Host != "card.socks.invalid" || m.underlay.socks5Pass != "" {
		t.Fatalf("global socks5_pass leaked to overridden proxy host: %+v", m.underlay)
	}
	if err := m.applySessionIdentity(simIdentity{iccid: "8944109900005678"}); err != nil {
		t.Fatal(err)
	}
	if m.underlay.socks5Pass != "global-secret" {
		t.Fatalf("matching host lost global socks5_pass: %+v", m.underlay)
	}
}
