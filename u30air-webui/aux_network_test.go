package main

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestAuxMihomoProfileAndMembership(t *testing.T) {
	n := vpnFixtureNetwork(t)
	a := auxMihomo{network: n}
	vpnPut(t, n, vpnBase+"/active", "mihomo\n")
	vpnPut(t, n, "/run/mu300-vpn/mihomo-profile", "mihomo\n")
	vpnPut(t, n, vpnMerged+"/panel-selection.json", vpnJSON(M{"unavailable": "gone"}))
	state := M{"type": "Selector", "all": []string{"node/one", "DIRECT"}, "now": "DIRECT"}
	prox := M{"GLOBAL": state, "A": state, "node/one": M{"type": "Vless", "history": []M{{"delay": 100, "time": "t"}}, "password": "sentinel"}}
	puts := 0
	a.request = func(profile, op, path string, body M) (M, error) {
		switch {
		case path == "/proxies":
			return M{"proxies": prox}, nil
		case op == "PUT" && path == "/proxies/A":
			puts++
			state["now"] = body["name"]
			return M{}, nil
		case strings.Contains(path, "node%2Fone/delay?") && strings.Contains(path, "expected=204"):
			return M{"delay": 35}, nil
		}
		return nil, errors.New("unexpected command")
	}
	req := func(op string, q M) M { return a.execute([]string{op}, strings.NewReader(vpnJSON(q))) }
	q := M{"id": "mihomo", "group": "A", "node": "node/one"}
	if result := req("get", M{"id": "mihomo"}); !truth(result["ok"]) || len(vpnRows(result["groups"])) != 1 || strings.Contains(vpnJSON(result), "sentinel") {
		t.Fatal(result)
	}
	if result := req("delay", q); result["delay"] != 35 {
		t.Fatal(result)
	}
	if result := req("select", q); !truth(result["ok"]) || puts != 1 {
		t.Fatal(result)
	}
	if result := a.restore("mihomo"); !truth(result["ok"]) || puts != 2 {
		t.Fatal(result, puts)
	}
	vpnPut(t, n, vpnMerged+"/panel-selection.json", "{")
	if result := req("select", q); truth(result["ok"]) || puts != 2 || n.read(vpnMerged+"/panel-selection.json") != "{" {
		t.Fatal("corrupt selections applied or replaced", result, puts)
	}
	q["node"] = "invalid"
	if result := req("select", q); truth(result["ok"]) || puts != 2 {
		t.Fatal(result)
	}
	vpnPut(t, n, "/run/mu300-vpn/mihomo-profile", "another")
	if result := req("get", M{"id": "mihomo"}); truth(result["ok"]) {
		t.Fatal(result)
	}
	if result := a.restore("../invalid"); truth(result["ok"]) {
		t.Fatal(result)
	}
	for _, valid := range []string{"Sub_One.2", "A", strings.Repeat("a", 64)} {
		if !auxProfileID.MatchString(valid) {
			t.Fatalf("auxProfileID rejected valid id %q", valid)
		}
	}
	for _, invalid := range []string{"", "-bad", "_bad", ".bad", strings.Repeat("a", 65), "a/b"} {
		if auxProfileID.MatchString(invalid) {
			t.Fatalf("auxProfileID accepted invalid id %q", invalid)
		}
	}
}
func TestAuxUplinkRequiresPublishedIPv6AndStableDNS(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnPut(t, n, vpnBase+".conf", "ENABLE='1'\n")
	vpnPut(t, n, vpnBase+"/active", "mihomo\n")
	vpnPut(t, n, vpnMerged+"/meta", "TYPE='mihomo'\n")
	vpnPut(t, n, "/run/mu300-vpn/iface", "mh-mu300")
	vpnPut(t, n, "/run/mu300-vpn/mihomo-profile", "mihomo\n")
	v6, controller, dns := false, false, 0
	n.controller = func(_ string, path string, _ M, _ time.Duration) (int, M) {
		if controller && path == "/version" {
			return 200, nil
		}
		return 503, nil
	}
	n.cmd = func(_ int, args ...string) (string, error) {
		if args[0] == "getent" {
			dns++
			if dns == 2 {
				return "", errors.New("DNS not ready")
			}
			return "192.0.2.1", nil
		}
		if args[0] != "ip" {
			t.Errorf("unexpected command %v", args)
			return "", nil
		}
		if args[6] == "main" {
			return vpnJSON([]M{{"dev": "sipa_eth0"}}), nil
		}
		if args[2] == "-6" && !v6 {
			return "[]", nil
		}
		return vpnJSON([]M{{"dev": "mh-mu300"}}), nil
	}
	if reason := n.uplinkReason(); reason != "VPN IPv6 decision" {
		t.Fatal(reason)
	}
	vpnPut(t, n, "/run/mu300-vpn/ipv6", "yes enabled")
	if reason := n.uplinkReason(); reason != "VPN IPv6 route" {
		t.Fatal(reason)
	}
	v6 = true
	if reason := n.uplinkReason(); reason != "mihomo controller" {
		t.Fatal(reason)
	}
	controller = true
	if ok, msg := n.awaitUplink(time.Second, time.Millisecond); !ok || dns != 4 {
		t.Fatal(ok, msg, dns)
	}
	if ok, _ := n.awaitUplink(0, time.Millisecond); ok {
		t.Fatal("zero timeout returned ready")
	}
	if code := commands["u30air-wait-uplink"]([]string{"--timeout", "0"}); code != 0 {
		t.Fatal(fmt.Sprint(code))
	}
}
