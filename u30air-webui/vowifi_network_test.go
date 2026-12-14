package main

import (
	"maps"
	"strings"
	"testing"
	"time"
)

func TestLebaraTemplateCompatibility(t *testing.T) {
	commSandbox(t)
	commandMock = func(_ time.Duration, _ []byte, _ string, _ ...string) (string, error) { return `{"ok":1}`, nil }
	commFixture(t, voConf, M{"preset": "voxi_uk", "epdg_host": "legacy.invalid", "ims_domain": "legacy.invalid", "smsc": "777", "socks5_host": "proxy.invalid", "socks5_pass": "secret", "card_policies": M{euTestA: M{"preset": "voxi_uk", "smsc": "777"}}})
	if r := voChange("config_set", M{"preset": voLebara, "save_for_iccid": euTestB, "epdg_host": "previous.invalid"}); !truth(r["ok"]) {
		t.Fatal("save template failed")
	}
	saved := readJSON(voConf)
	policies := obj(saved["card_policies"])
	for _, p := range []M{saved, obj(policies[euTestB])} {
		if p["preset"] != "auto" || p["preset_template"] != voLebara || p["epdg_host"] != "" || p["ims_domain"] != "" || p["smsc"] != "" || p["socks5_host"] != "proxy.invalid" {
			t.Fatal("stale UK overrides or proxy lost")
		}
	}
	if obj(policies[euTestA])["preset"] != "voxi_uk" || obj(policies[euTestA])["smsc"] != "777" {
		t.Fatal("existing policy modified")
	}
	pub := voPublic(voConfig())
	if pub["preset"] != voLebara || pub["socks5_pass"] != nil || pub["preset_template"] != nil {
		t.Fatal("template failed to round-trip")
	}
	if out := voChange("config_set", M{"preset": "auto"}); !truth(out["ok"]) || readJSON(voConf)["preset_template"] != nil || voPublic(voConfig())["preset"] != "auto" {
		t.Fatal("stale UI hint")
	}
}
func TestVoGatewayAndIdentityEvidence(t *testing.T) {
	a := M{"pid": 9, "preset": "auto", "epdg_host": "epdg.epc.mnc087.mcc234.pub.3gppnetwork.org", "state": "registered"}
	b := maps.Clone(a)
	b["epdg_host"] = "epdg.epc.mnc004.mcc204.pub.3gppnetwork.org"
	st := maps.Clone(a)
	st["lines"] = []any{a, b}
	voNetworkHints(st)
	if a["network_hint"] != "23487" || b["network_hint"] != "20404" || st["network_hint"] != nil || a["network_identity"] != nil {
		t.Fatal("wrong evidence scope")
	}
	for k, v := range (M{"pid": 0, "state": "stopped", "preset": "custom", "epdg_host": "epdg.epc.mnc087.mcc234.pub.3gppnetwork.org.invalid"}) {
		r := maps.Clone(a)
		r[k] = v
		voNetworkHints(r)
		if r["network_hint"] != nil {
			t.Fatal(k)
		}
	}
	for _, tc := range []struct{ mcc, mnc, want string }{{"234", "87", "23487"}, {"204", "04", "20404"}, {"234", "15", ""}, {"234", "087", ""}, {"", "23487", ""}} {
		r := M{"ok": 1, "mcc": tc.mcc, "mnc": tc.mnc}
		voNetworkIdentity(r)
		if str(r["network_identity"]) != tc.want {
			t.Fatal(tc)
		}
		r["blank_seed"] = true
		voNetworkIdentity(r)
		if r["network_identity"] != nil {
			t.Fatal("blank")
		}
	}
}

func TestVoPrivateAuthorizationNotify(t *testing.T) {
	const raw = "connecting swu session: opening final ike_auth response: opening response: parsing payload chain: invalid syntax: parsing notify: notify payload with spi requires existing child sa notify type, got 9003"
	row := func(msg string) M { return M{"last_error": msg, "registration": M{"failure_kind": "tunnel"}} }
	for _, msg := range []string{raw + "0", "timeout 9003", "parsing notify: notify payload with spi requires existing child sa notify type, got 9003"} {
		st := row(msg)
		voNetworkHints(st)
		if st["last_error"] != msg {
			t.Fatal("unrelated failure misclassified")
		}
	}
	a, b := row(raw), row(raw)
	b["registered"] = true
	st := M{"lines": []any{a, b}}
	voNetworkHints(st)
	if obj(a["registration"])["failure_kind"] != "authorization" || a["last_error"] == raw || b["last_error"] != raw || st["last_error"] != nil {
		t.Fatal("line-specific rejection missing or attributed to another line")
	}
	single := row(raw)
	voNetworkHints(single)
	if single["last_error"] != a["last_error"] {
		t.Fatal("single line missing")
	}

	const raw8192 = "connecting swu session: opening final ike_auth response: opening response: parsing payload chain: invalid syntax: parsing notify: notify payload with spi requires existing child sa notify type, got 8192"
	for _, msg := range []string{raw8192 + "0", "timeout 8192"} {
		st := row(msg)
		voNetworkHints(st)
		if st["last_error"] != msg || obj(st["registration"])["failure_kind"] != "tunnel" {
			t.Fatal("unrelated 8192 failure misclassified:", msg)
		}
	}
	s8192 := row(raw8192)
	voNetworkHints(s8192)
	if obj(s8192["registration"])["failure_kind"] != "pdn_rejected" || !strings.Contains(str(s8192["last_error"]), "8192") {
		t.Fatal("8192 rejection not classified:", s8192)
	}
}
