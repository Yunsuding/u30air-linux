package main

import (
	"compress/gzip"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const vpnFixture = "proxies:\n- {name: 'edge,one', type: vless, server: 192.0.2.1, port: 443, ws-opts: {path: '/a,b', headers: {Host: example.org}}}\n- name: reserve\n  type: hysteria2\n  server: example.net\n  alpn:\n    - h3\n    - h2\n  port: 8443\nrules:\n- DOMAIN-SUFFIX,example.com,DIRECT\n- AND,((NETWORK,TCP),(DST-PORT,443)),PROXY\n- MATCH,PROXY\n"

func vpnFixtureNetwork(t *testing.T) *vpnNetwork {
	t.Helper()
	dir := t.TempDir()
	n := vpnNew(func(path string) string { return filepath.Join(dir, path) }, "/opt/u30air-webui")
	n.cmd = func(int, ...string) (string, error) { return "", nil }
	n.download = func(string, bool) (string, error) { return vpnSubYAML(vpnFixture), nil }
	n.controller = func(string, string, M, time.Duration) (int, M) { return 0, nil }
	n.retryDelay = 0
	return n
}
func vpnPut(t *testing.T, n *vpnNetwork, path, data string) {
	t.Helper()
	if e := os.MkdirAll(filepath.Dir(n.path(path)), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(n.path(path), []byte(data), 0600); e != nil {
		t.Fatal(e)
	}
}
func vpnSeed(t *testing.T, n *vpnNetwork, id, group string) {
	t.Helper()
	vpnPut(t, n, vpnSubscriptions+"/"+id+"/meta", "NAME='"+id+"'\nGROUP='"+group+"'\nINTERVAL='24'\n")
	vpnPut(t, n, vpnSubscriptions+"/"+id+"/url", "https://example.invalid/s?token=test-only\n")
	vpnPut(t, n, vpnProfiles+"/"+id+"/config.yaml", vpnSubYAML(vpnFixture))
}
func TestVPNPreservesNestedOptionsAndFlowSelections(t *testing.T) {
	d := vpnParseYAML(vpnFixture + "proxy-groups:\n  - {name: 'Group', type: select, proxies: ['edge,one', reserve], url: 'https://example.org'}\n")
	if len(d.proxies) != 2 || d.proxies[0].name != "edge,one" || d.proxies[1].fields["port"] != "8443" || len(d.groups) != 1 || len(d.rules) != 3 {
		t.Fatalf("bad document %+v", d)
	}
	p := d.proxies[0]
	if !p.replace("name", "\"alternative\"") || !strings.Contains(p.raw[0], "path: '/a,b'") {
		t.Fatal(p.raw)
	}
	next, e := d.selectNode("Group", "reserve")
	if e != nil || !strings.Contains(next, "url: 'https://example.org'") || vpnParseYAML(next).groups[0].nodes[0] != "reserve" {
		t.Fatal(next, e)
	}
	if len(vpnFields(d.rules[1], ',')) != 3 {
		t.Fatal(d.rules)
	}
	if vpnFingerprint("  server: 1a2b3c4d-asdf-base-xx.example.com") != vpnFingerprint("# generated\n  server: 01ab23cd-xxyy-base-xx.example.com\n") {
		t.Fatal("rotating hostname triggered refresh")
	}
}
func TestVPNOverlayAdaptiveAndPolicyOrder(t *testing.T) {
	n := vpnFixtureNetwork(t)
	for _, id := range []string{"one", "two", "three", "more"} {
		vpnSeed(t, n, id, id)
	}
	vpnPut(t, n, n.panel+"/vpn_overlay.json", vpnJSON(M{"enabled": true, "default_group": "fast", "sources": M{"home": M{"id": "one", "group": "home", "preferred_all": []string{"reserve"}}, "direct": M{"id": "two", "group": "fast", "dup_suffix": "other", "include_home_keywords": []string{"reserve"}}, "backup": M{"id": "three", "group": "spare", "prefix": "B "}}}))
	vpnPut(t, n, vpnPolicies, vpnJSON(M{"clients": []M{{"mac": "02:00:00:00:00:01", "group": "home"}, {"ip": "192.168.78.5", "group": "DIRECT"}}}))
	vpnPut(t, n, lanLeases, "0 02:00:00:00:00:01 192.168.78.5 client *\n")
	n.cmd = func(_ int, a ...string) (string, error) {
		return "2001:db8::7 lladdr 02:00:00:00:00:01 REACHABLE\nfe80::1 lladdr 02:00:00:00:00:01 STALE", nil
	}
	result := n.mergeLocked(false)
	text := n.read(vpnMerged + "/config.yaml")
	for _, needle := range []string{"  - \"B edge,one\"", "edge,one (other)", "path: '/a,b'", "      - h3", "DOMAIN-SUFFIX,tailscale.net,DIRECT", "AND,((NETWORK,TCP),(DST-PORT,443)),fast", "SRC-IP-CIDR,2001:db8::7/128,home", "MATCH,fast"} {
		if !strings.Contains(text, needle) {
			t.Fatalf("%s missing from %s (%v)", needle, text, result)
		}
	}
	parsed := vpnParseYAML(text)
	if len(parsed.groups) != 4 || parsed.groups[0].nodes[0] != "reserve" || !slices.Contains(parsed.groups[1].nodes, "spare") || parsed.rules[0] != "SRC-IP-CIDR,192.168.78.5/32,DIRECT" || strings.Contains(text, "fe80::") || strings.Contains(text, "192.168.78.5/32,home") {
		t.Fatal(text)
	}
	if resp := n.api("vpn.nodes", nil); !truth(resp["ok"]) || len(vpnRows(resp["groups"])) != 4 || strings.Contains(vpnJSON(resp), "example.invalid") {
		t.Fatal(resp)
	}
}

func TestVPNOverlayExtraProxyDomainsOverrideDirect(t *testing.T) {
	n := vpnFixtureNetwork(t)
	for _, id := range []string{"one", "two"} {
		vpnSeed(t, n, id, id)
	}
	vpnPut(t, n, vpnProfiles+"/two/config.yaml", vpnSubYAML(vpnFixture)+"- GEOSITE,cn,DIRECT\n")
	vpnPut(t, n, n.panel+"/vpn_overlay.json", vpnJSON(M{
		"enabled":              true,
		"default_group":        "fast",
		"extra_direct_domains": []string{"direct.example.org"},
		"extra_proxy_domains":  []string{"probe.example.com", "probe.example.com", "bad,domain"},
		"sources": M{
			"home":   M{"id": "one", "group": "home"},
			"direct": M{"id": "two", "group": "fast"},
		},
	}))
	vpnPut(t, n, vpnPolicies, vpnJSON(M{
		"default_group": "DIRECT",
		"clients":       []M{{"ip": "192.168.78.5", "group": "DIRECT"}},
	}))
	result := n.mergeLocked(false)
	if !truth(result["ok"]) {
		t.Fatalf("merge failed: %v", result)
	}
	text := n.read(vpnMerged + "/config.yaml")
	if strings.Contains(text, "bad,domain") {
		t.Fatalf("invalid domain leaked into config: %s", text)
	}
	rules := vpnParseYAML(text).rules
	proxyRule := "DOMAIN-SUFFIX,probe.example.com,fast"
	if count := strings.Count(text, proxyRule); count != 1 {
		t.Fatalf("expected 1 %q, got %d in %s", proxyRule, count, text)
	}
	idxClient := slices.Index(rules, "SRC-IP-CIDR,192.168.78.5/32,DIRECT")
	idxProxy := slices.Index(rules, proxyRule)
	idxSubnet := slices.Index(rules, "IP-CIDR,192.168.78.0/24,DIRECT,no-resolve")
	idxExtraDirect := slices.Index(rules, "DOMAIN-SUFFIX,direct.example.org,DIRECT")
	idxUpstreamDirect := slices.Index(rules, "DOMAIN-SUFFIX,example.com,DIRECT")
	idxGeoSiteCN := slices.Index(rules, "GEOSITE,cn,DIRECT")
	if idxClient != 0 || idxProxy <= idxClient || idxProxy >= idxSubnet || idxSubnet >= idxExtraDirect || idxExtraDirect >= idxUpstreamDirect || idxGeoSiteCN <= idxProxy {
		t.Fatalf("unexpected rule order: %v", rules)
	}
}

func TestVPNLegacyDigestAndStandaloneMigration(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "分组📡")
	const digest = "321b536251588ece1940680a9258d482fd5abbde08372e742ec5e63db0ffcef2"
	if got := n.inputDigest(); got != digest {
		t.Fatalf("legacy checksum changed: %s", got)
	}
	vpnPut(t, n, vpnMerged+"/meta", "SOURCE='merged'\nINPUT_SHA256='"+digest+"'\n")
	vpnPut(t, n, vpnMerged+"/config.yaml", "retained\n")
	if r := n.api("vpn.sub_refresh", nil); !truth(r["ok"]) || truth(r["changed"]) || n.read(vpnMerged+"/config.yaml") != "retained\n" {
		t.Fatal(r)
	}
	for _, overlay := range []bool{false, true} {
		n := vpnFixtureNetwork(t)
		vpnPut(t, n, vpnMerged+"/config.yaml", vpnFixture)
		vpnPut(t, n, vpnMerged+"/meta", "SOURCE='manual'\nTYPE='mihomo'\n")
		id := "mihomo-legacy"
		if overlay {
			id = "home"
			vpnPut(t, n, n.panel+"/vpn_overlay.json", vpnJSON(M{"enabled": true, "sources": M{"home": M{"id": "home", "group": "Group1"}, "direct": M{"id": "fast", "group": "Group2"}}}))
		}
		for i := 0; i < 2; i++ {
			if r := n.mergeLocked(false); !truth(r["ok"]) || n.read(vpnProfiles+"/"+id+"/config.yaml") != vpnFixture {
				t.Fatalf("overlay=%t, pass=%d: %v", overlay, i, r)
			}
		}
	}
}
func TestVPNAutoRefreshDuringDeployment(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	vpnPut(t, n, vpnMerged+"/config.yaml", "retained\n")
	old := euControlBusy
	t.Cleanup(func() { euControlBusy = old })
	busy := true
	euControlBusy = func(path string) bool {
		if path != n.path("/run/u30air-deploy.lock") {
			t.Fatalf("unexpected lock %s", path)
		}
		return busy
	}
	downloads := 0
	n.download = func(string, bool) (string, error) { downloads++; return vpnSubYAML(vpnFixture), nil }
	for _, run := range []func() vpnMap{n.panelAutoRefresh, n.autoRefresh} {
		if r := run(); r["reason"] != "device_busy" || !truth(r["ok"]) || downloads != 0 {
			t.Fatal(r, downloads)
		}
	}
	busy = false
	if r := n.panelAutoRefresh(); !truth(r["ok"]) || downloads != 1 {
		t.Fatal(r, downloads)
	}
}

func TestVPNPanelSubscriptionTimer(t *testing.T) {
	const timer = "Result=success\nId=mu300-vpn-subscriptions.timer\nLoadState=loaded\nActiveState=active\nSubState=waiting"
	const service = "Result=success\nExecStart={ path=/opt/mu300/bin/u30air-panel ; argv[]=/opt/mu300/bin/u30air-panel subscription-timer ; ignore_errors=no }\nId=mu300-vpn-subscriptions.service\nLoadState=loaded\nActiveState=inactive\nSubState=dead"
	const healthy = timer + "\n\n" + service
	for _, tc := range []struct {
		name, show string
		err        error
		skip       bool
	}{
		{"waiting", healthy, nil, true},
		{"running", strings.Replace(service, "inactive", "activating", 1) + "\n\n" + strings.Replace(timer, "waiting", "running", 1), nil, true},
		{"stopped", strings.Replace(healthy, "ActiveState=active", "ActiveState=inactive", 1), nil, false},
		{"elapsed", strings.Replace(healthy, "waiting", "elapsed", 1), nil, false},
		{"failed service", timer + "\n\n" + strings.Replace(service, "success", "exit-code", 1), nil, false},
		{"legacy service", strings.Replace(healthy, "/opt/mu300/bin/u30air-panel subscription-timer", "/usr/bin/vendor-refresh", 1), nil, false},
		{"missing service", timer, nil, false},
		{"query failed", healthy, errors.New("systemctl failed"), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			n := vpnFixtureNetwork(t)
			checks, downloads := 0, 0
			n.cmd = func(_ int, args ...string) (string, error) {
				if len(args) >= 2 && args[0] == "systemctl" && args[1] == "show" {
					checks++
					return tc.show, tc.err
				}
				return "", nil
			}
			n.download = func(string, bool) (string, error) {
				downloads++
				return vpnSubYAML(vpnFixture), nil
			}
			if r := n.panelAutoRefresh(); !truth(r["skipped"]) || checks != 0 {
				t.Fatal("checked timer without a subscription directory", r)
			}
			vpnSeed(t, n, "one", "A")
			vpnPut(t, n, vpnMerged+"/config.yaml", "retained\n")
			if r := n.panelAutoRefresh(); !truth(r["ok"]) || truth(r["skipped"]) != tc.skip || downloads != vpnOK(!tc.skip) || checks != 1 {
				t.Fatalf("panel result %v, checks %d, downloads %d", r, checks, downloads)
			}
			if !tc.skip {
				if r := n.panelAutoRefresh(); !truth(r["skipped"]) || downloads != 1 {
					t.Fatal("fallback ignored subscription interval", r)
				}
				return
			}
			if vpnExists(n.path(vpnBase + "/.panel-refresh.lock")) {
				t.Fatal("panel entered refresh while timer was healthy")
			}
			if r := n.autoRefresh(); !truth(r["ok"]) || checks != 1 || downloads != 1 {
				t.Fatal("timer command did not refresh", r)
			}
			if r := n.api("vpn.sub_refresh", M{"id": "one"}); !truth(r["ok"]) || checks != 1 || downloads != 2 {
				t.Fatal("manual refresh blocked", r)
			}
		})
	}
}

func TestVPNSubscriptionIdentityIsolationAndIntervals(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnPut(t, n, vpnBase+"/active", "wireguard\n")
	vpnPut(t, n, vpnBase+".conf", "ENABLE=1\n")
	n.cmd = func(_ int, a ...string) (string, error) { t.Fatalf("unexpected command %v", a); return "", nil }
	for _, name := range []string{"中文一", "中文二", "mihomo"} {
		response := n.api("vpn.sub_add", M{"name": name, "interval": 0, "url": "https://example.invalid/a?q=secret"})
		if !truth(response["ok"]) || vpnSubReserved(vpnStr(response["id"])) {
			t.Fatal(response)
		}
	}
	list := n.subscriptions()
	if len(vpnRows(list["subscriptions"])) != 3 || strings.Contains(vpnJSON(list), "secret") {
		t.Fatal(list)
	}
	if !truth(n.autoRefresh()["skipped"]) {
		t.Fatal("manual-only subscription auto-refreshed")
	}
	id := vpnStr(vpnRows(list["subscriptions"])[0]["id"])
	path := vpnSubscriptions + "/" + id
	original := n.read(path + "/url")
	n.download = func(string, bool) (string, error) { return "", errors.New("unavailable") }
	if result := n.api("vpn.sub_add", M{"id": id, "name": "edit", "edit": true, "url": "https://example.invalid/b"}); truth(result["ok"]) || n.read(path+"/url") != original {
		t.Fatal(result)
	}
	if n.activeProfile() != "wireguard" {
		t.Fatal("profile switched")
	}
}
func TestVPNAutoRetryOnceUnderConcurrentCheck(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	var hits atomic.Int32
	n.download = func(string, bool) (string, error) {
		if hits.Add(1) == 1 {
			return "", errors.New("offline")
		}
		return vpnSubYAML(vpnFixture), nil
	}
	now := int64(1800000000)
	check := func(ts int64) M { return n.locked(true, func() M { return n.refresh("all", true, false, nil, ts) }) }
	if truth(check(now)["ok"]) || !truth(check(now + 899)["skipped"]) {
		t.Fatal(n.refreshState())
	}
	var wg sync.WaitGroup
	for i := 0; i < 5; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); check(now + 900) }()
	}
	wg.Wait()
	if hits.Load() != 2 || vpnInt(n.refreshState()["next_check_ts"]) != now+900+24*3600 {
		t.Fatal(hits.Load(), n.refreshState())
	}
}
func TestVPNMergeRestoreRetriesAndNeverRecyclesGeneratedProfile(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	vpnPut(t, n, vpnBase+"/active", "mihomo\n")
	vpnPut(t, n, vpnMerged+"/config.yaml", "original")
	vpnPut(t, n, vpnMerged+"/meta", "SOURCE='merged'\n")
	before := n.read(vpnProfiles + "/one/config.yaml")
	n.download = func(string, bool) (string, error) { return strings.ReplaceAll(vpnFixture, "reserve", "new node"), nil }
	pid, starts := 10, 0
	n.cmd = func(_ int, a ...string) (string, error) {
		if a[0] == "pidof" {
			return fmt.Sprint(pid), nil
		}
		starts++
		if starts > 1 {
			pid++
		}
		return "", nil
	}
	n.controller = func(string, string, M, time.Duration) (int, M) {
		if starts == 1 {
			t.Error("old PID confirmed")
		}
		return 200, M{"proxies": M{}}
	}
	result := n.api("vpn.sub_refresh", nil)
	if truth(result["ok"]) || starts != 2 || n.read(vpnMerged+"/config.yaml") != "original" || n.read(vpnProfiles+"/one/config.yaml") != before || !truth(n.refreshState()["merge_pending"]) {
		t.Fatal(result)
	}
	if result = n.api("vpn.sub_refresh", nil); !truth(result["ok"]) || !strings.Contains(n.read(vpnMerged+"/config.yaml"), "new node") {
		t.Fatal(result)
	}
	if truth(n.api("vpn.sub_remove", M{"id": "one"})["ok"]) {
		t.Fatal("removed last subscription")
	}
	if e := os.RemoveAll(n.path(vpnProfiles + "/one")); e != nil {
		t.Fatal(e)
	}
	if e := os.RemoveAll(n.path(vpnSubscriptions)); e != nil {
		t.Fatal(e)
	}
	if truth(n.mergeLocked(false)["ok"]) {
		t.Fatal("merged profile reused as source")
	}
}
func TestVPNSelectionAndLogsDoNotModifyRawSubscriptions(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	raw := n.read(vpnProfiles + "/one/config.yaml")
	vpnPut(t, n, vpnBase+"/active", "mihomo")
	if result := n.mergeLocked(false); !truth(result["ok"]) {
		t.Fatal(result)
	}
	n.controller = func(method, path string, _ M, _ time.Duration) (int, M) {
		if method == "PUT" {
			return 400, nil
		}
		return 200, M{"proxies": M{"A": M{"now": "edge,one"}}}
	}
	selection := n.api("vpn.node_select", M{"group": "A", "node": "reserve"})
	if truth(selection["ok"]) || !truth(selection["saved"]) || selection["actual"] != "edge,one" {
		t.Fatal(selection)
	}
	if vpnParseYAML(n.read(vpnMerged + "/config.yaml")).groups[0].nodes[0] != "reserve" {
		t.Fatal("order not persisted")
	}
	if !truth(n.api("_set_logs", M{"level": "silent"})["ok"]) || !strings.Contains(n.read(vpnMerged+"/config.yaml"), "log-level: silent") || raw != n.read(vpnProfiles+"/one/config.yaml") {
		t.Fatal("log policy")
	}
}
func TestVPNUpdaterPreflightRollbackAndOffline(t *testing.T) {
	n := vpnFixtureNetwork(t)
	n.cmd = func(_ int, a ...string) (string, error) {
		if a[0] == "pidof" {
			return "7", nil
		}
		if a[0] == "systemctl" {
			return "", errors.New("unavailable")
		}
		return "Mihomo Meta v1.2.3", nil
	}
	if result := n.api("vpn.mihomo_check", nil); !truth(result["local_only"]) {
		t.Fatal(result)
	}
	check := M{"ok": 1, "local": M{}, "upstream": M{"geo_upstream": M{}}}
	if _, e := n.performUpdate("geo", false, check); e == nil {
		t.Fatal("accepted missing Geo digests")
	}
	dir := t.TempDir()
	gz, err := os.Create(filepath.Join(dir, "mihomo.gz"))
	if err != nil {
		t.Fatal(err)
	}
	w := gzip.NewWriter(gz)
	_, _ = w.Write([]byte("test"))
	w.Close()
	gz.Close()
	target := vpnExtra + "/bin/mihomo"
	if _, e := n.stageKernel(dir, target, "1.2.4"); e == nil {
		t.Fatal("wrong version installed")
	}
	vpnPut(t, n, target, "old")
	vpnPut(t, n, vpnCache+"/Country.mmdb", "oldgeo")
	vpnPut(t, n, "/tmp/new", "new")
	files := []vpnStaged{{n.path("/tmp/new"), target, 0755}, {n.path("/tmp/new"), vpnCache + "/Country.mmdb", 0600}}
	if result := n.installUpdate(files); truth(result["ok"]) || n.read(target) != "old" || n.read(vpnCache+"/Country.mmdb") != "oldgeo" {
		t.Fatal(result)
	}
	vpnPut(t, n, vpnBase+".conf", "ENABLE=1\nENABLE='0' # stopped\n")
	if result := n.installUpdate(files); !truth(result["ok"]) || truth(result["restarted"]) || n.read(target) != "new" {
		t.Fatal(result)
	}
}
