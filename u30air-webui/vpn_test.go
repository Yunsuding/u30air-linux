package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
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
	if idxClient != 0 || idxSubnet <= idxClient || idxExtraDirect <= idxSubnet || idxProxy <= idxExtraDirect || idxUpstreamDirect <= idxProxy || idxGeoSiteCN <= idxProxy {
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
func TestVPNStrictJSONUpdates(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	vpnPut(t, n, vpnBase+"/active", "mihomo")
	vpnPut(t, n, "/etc/mu300/vpn.conf", "ENABLE=0")
	if result := n.mergeLocked(false); !truth(result["ok"]) {
		t.Fatal(result)
	}
	const selection = vpnMerged + "/panel-selection.json"
	for _, op := range []string{"refresh", "merge", "select"} {
		path := selection
		if op == "refresh" {
			path = vpnRefreshFile
		}
		vpnPut(t, n, path, "{")
		var result M
		switch op {
		case "refresh":
			result = n.api("vpn.sub_refresh", nil)
		case "merge":
			result = n.mergeLocked(false)
		case "select":
			result = n.selectNode("mihomo", "A", "reserve")
		}
		if truth(result["ok"]) || n.read(path) != "{" {
			t.Error("invalid JSON replaced", op)
		}
	}
}

func TestVPNRemoveActiveSource(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	vpnSeed(t, n, "two", "B")
	vpnPut(t, n, vpnBase+"/active", "one\n")
	vpnPut(t, n, "/etc/mu300/vpn.conf", "ENABLE=1\n")
	url, config := vpnSubscriptions+"/one/url", vpnProfiles+"/one/config.yaml"
	beforeURL, beforeConfig := n.read(url), n.read(config)
	remove := func() M { return n.api("vpn.sub_remove", M{"id": "one"}) }
	if r := remove(); truth(r["ok"]) || !strings.Contains(str(r["error"]), "切换") ||
		n.activeProfile() != "one" || n.read(url) != beforeURL || n.read(config) != beforeConfig {
		t.Fatal("active subscription not protected", r)
	}
	vpnPut(t, n, "/etc/mu300/vpn.conf", "ENABLE=0\n")
	if r := remove(); !truth(r["ok"]) || n.activeProfile() != "mihomo" || vpnExists(n.path(url)) {
		t.Fatal("offline removal failed", r)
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
	if res := n.exitIPs(); truth(res["ok"]) || res["vpn_enabled"] != false {
		t.Fatalf("exitIPs should short-circuit when VPN disabled: %v", res)
	}

	// Same-dir .mihomo.new-* fast link path keeps rollback & avoids extra copy.
	stagedDir := filepath.Dir(n.path(target))
	staged, err := os.CreateTemp(stagedDir, ".mihomo.new-")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = staged.WriteString("fast-kernel")
	staged.Close()
	t.Cleanup(func() { os.Remove(staged.Name()) })
	if res := n.installUpdate([]vpnStaged{{staged.Name(), target, 0755}}); !truth(res["ok"]) || n.read(target) != "fast-kernel" {
		t.Fatalf("same-dir staged install failed: %v", res)
	}
}

func TestVPNMultilineFlowCommentsRuleMappingAndSiblingBridge(t *testing.T) {
	yamlText := `proxies:
  - {name: "HK #1", # primary edge
     type: vless, # protocol
     server: 192.0.2.9, port: 443} # end
rules:
  - DOMAIN-SUFFIX,ads.example,🛑 全球拦截
  - DOMAIN-SUFFIX,cn.example,🎯 全球直连
  - DOMAIN-SUFFIX,cdn.example,国内代理
  - DOMAIN-SUFFIX,yt.example,🚀 节点选择
  - DOMAIN-SUFFIX,ai.example,🤖 ChatGPT
  - IP-CIDR,203.0.113.0/24,REJECT
  - IP-CIDR6,2001:db8:bad::/48,REJECT-DROP
  - IP-CIDR,8.8.8.0/24,DIRECT
  - IP-CIDR6,2001:db8::/32,PROXY,no-resolve
  - GEOIP,CN,直连
`
	doc := vpnParseYAML(yamlText)
	if len(doc.proxies) != 1 || doc.proxies[0].name != "HK #1" || doc.proxies[0].fields["port"] != "443" {
		t.Fatalf("multi-line flow comments broke parsing: %+v", doc.proxies)
	}

	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "home")
	vpnPut(t, n, vpnProfiles+"/one/config.yaml", yamlText)
	vpnPut(t, n, n.panel+"/vpn_overlay.json", vpnJSON(M{
		"enabled":       true,
		"default_group": "fast",
		"sources": M{
			"home":   M{"id": "one", "group": "home"},
			"direct": M{"id": "two", "group": "fast"},
		},
	}))
	vpnPut(t, n, vpnPolicies, vpnJSON(M{"default_group": "home", "clients": []M{}}))
	res := n.mergeLocked(false)
	if !truth(res["ok"]) {
		t.Fatalf("merge failed: %v", res)
	}
	parsed := vpnParseYAML(n.read(vpnMerged + "/config.yaml"))
	if len(parsed.groups) < 2 || parsed.groups[1].nodes[0] != "home" {
		t.Fatalf("empty group did not bridge to sibling proxy group: %+v", parsed.groups)
	}
	for _, want := range []string{
		"DOMAIN,checkip.amazonaws.com,home",
		"DOMAIN-SUFFIX,ads.example,REJECT",
		"IP-CIDR,203.0.113.0/24,REJECT",
		"IP-CIDR6,2001:db8:bad::/48,REJECT-DROP",
		"DOMAIN-SUFFIX,cn.example,DIRECT",
		"DOMAIN-SUFFIX,cdn.example,home",
		"DOMAIN-SUFFIX,yt.example,home",
		"IP-CIDR,8.8.8.0/24,DIRECT,no-resolve",
		"IP-CIDR6,2001:db8::/32,home,no-resolve",
		"GEOIP,CN,DIRECT,no-resolve",
		"MATCH,home",
	} {
		if !slices.Contains(parsed.rules, want) {
			t.Fatalf("missing expected rule %q in %v", want, parsed.rules)
		}
	}
	if strings.Contains(n.read(vpnMerged+"/config.yaml"), "ai.example") ||
		strings.Contains(n.read(vpnMerged+"/config.yaml"), "no-resolve,no-resolve") ||
		strings.Contains(n.read(vpnMerged+"/config.yaml"), "203.0.113.0/24,REJECT,no-resolve") ||
		strings.Contains(n.read(vpnMerged+"/config.yaml"), "2001:db8:bad::/48,REJECT-DROP,no-resolve") {
		t.Fatalf("unexpected custom rule or no-resolve on reject: %s", n.read(vpnMerged+"/config.yaml"))
	}
	idxSys := slices.Index(parsed.rules, "IP-CIDR,192.168.78.0/24,DIRECT,no-resolve")
	idxReject := slices.Index(parsed.rules, "DOMAIN-SUFFIX,ads.example,REJECT")
	idxRejectIP := slices.Index(parsed.rules, "IP-CIDR,203.0.113.0/24,REJECT")
	idxProbe := slices.Index(parsed.rules, "DOMAIN,checkip.amazonaws.com,home")
	idxBaseDirect := slices.Index(parsed.rules, "GEOIP,CN,DIRECT,no-resolve")
	idxProxy := slices.Index(parsed.rules, "DOMAIN-SUFFIX,yt.example,home")
	if idxSys < 0 || idxReject <= idxSys || idxRejectIP <= idxSys || idxProbe <= idxReject || idxProbe <= idxRejectIP || idxBaseDirect <= idxProbe || idxProxy <= idxBaseDirect {
		t.Fatalf("unexpected rule order: %v", parsed.rules)
	}
}

func TestVPNDownloadFallbackAndSubIDValidation(t *testing.T) {
	if vpnSubID.MatchString("-bad") || vpnSubID.MatchString("_bad") || !vpnSubID.MatchString("a_b-1") {
		t.Fatal("vpnSubID allowed invalid leading punctuation")
	}
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch hits.Add(1) {
		case 1:
			w.WriteHeader(502)
		case 2:
			io.WriteString(w, vpnFixture)
		default:
			w.WriteHeader(403)
		}
	}))
	defer srv.Close()

	got, err := vpnDownload(srv.URL, false)
	if err != nil || !strings.Contains(got, "edge,one") || hits.Load() != 2 {
		t.Fatalf("expected direct retry after HTTP 502, got err=%v hits=%d", err, hits.Load())
	}
	if _, err := vpnDownload(srv.URL, false); err == nil || !strings.Contains(err.Error(), "403") || hits.Load() != 3 {
		t.Fatalf("expected immediate 403 error without direct retry, got err=%v hits=%d", err, hits.Load())
	}

	var tlsConns atomic.Int32
	tlsSrv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, vpnFixture)
	}))
	tlsSrv.Config.ConnState = func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			tlsConns.Add(1)
		}
	}
	tlsSrv.StartTLS()
	defer tlsSrv.Close()
	if _, err := vpnDownload(tlsSrv.URL, false); err == nil || !strings.Contains(err.Error(), "TLS") || tlsConns.Load() != 1 {
		t.Fatalf("expected immediate TLS verification failure without direct retry, got err=%v conns=%d", err, tlsConns.Load())
	}

	var badRedirHits atomic.Int32
	badRedirSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		badRedirHits.Add(1)
		w.Header().Set("Location", "http://proxy\x7f/timeout")
		w.WriteHeader(http.StatusFound)
	}))
	defer badRedirSrv.Close()
	if _, err := vpnDownload(badRedirSrv.URL, false); err == nil || badRedirHits.Load() != 1 {
		t.Fatalf("expected malformed redirect containing proxy/timeout not to retry direct, got err=%v hits=%d", err, badRedirHits.Load())
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestVPNUpdateDirectFallback(t *testing.T) {
	oldClient := vpnUpdateClient
	t.Cleanup(func() { vpnUpdateClient = oldClient })

	var directs []bool
	payload := []byte("mihomo-binary-payload")
	sum := sha256.Sum256(payload)
	hexSum := hex.EncodeToString(sum[:])

	vpnUpdateClient = func(timeout time.Duration, direct, insecure bool, checkRedirect func(*http.Request, []*http.Request) error) *http.Client {
		directs = append(directs, direct)
		return &http.Client{
			Timeout:       timeout,
			CheckRedirect: checkRedirect,
			Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				if !direct {
					return nil, errors.New("proxy broken")
				}
				body := `{"tag_name":"v1.9.0"}`
				if strings.Contains(r.URL.Host, "github.com") && strings.Contains(r.URL.Path, "download") {
					body = string(payload)
				}
				return &http.Response{
					StatusCode: 200,
					Body:       io.NopCloser(strings.NewReader(body)),
					Header:     make(http.Header),
				}, nil
			}),
		}
	}
	rel, err := vpnRelease("mihomo")
	if err != nil || rel["tag_name"] != "v1.9.0" || !slices.Equal(directs, []bool{false, true}) {
		t.Fatalf("vpnRelease fallback failed: rel=%v err=%v directs=%v", rel, err, directs)
	}
	directs = nil
	outPath := filepath.Join(t.TempDir(), "asset.bin")
	if err := vpnFetchAsset("https://github.com/MetaCubeX/mihomo/releases/download/v1.9.0/asset.gz", hexSum, outPath); err != nil {
		t.Fatalf("vpnFetchAsset fallback failed: %v", err)
	}
	if !slices.Equal(directs, []bool{false, true}) {
		t.Fatalf("expected false then true direct attempts, got %v", directs)
	}
	data, _ := os.ReadFile(outPath)
	if !bytes.Equal(data, payload) {
		t.Fatalf("unexpected asset content: %q", data)
	}

	// Non-transient and unrecognized failures (including nested *url.Error -> *net.OpError -> syscall.EACCES/EINVAL) must NOT retry direct via 0x2d0.
	if vpnShouldDirectRetry(&tls.CertificateVerificationError{}, 0) ||
		vpnShouldDirectRetry(x509.UnknownAuthorityError{}, 0) ||
		vpnShouldDirectRetry(errors.New("unsupported protocol scheme"), 0) ||
		vpnShouldDirectRetry(errors.New("invalid redirect target"), 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "ftp://example.invalid", Err: errors.New(`unsupported protocol scheme "ftp"`)}, 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://example.invalid", Err: syscall.EINVAL}, 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://example.invalid", Err: &net.OpError{Op: "dial", Err: syscall.EINVAL}}, 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://example.invalid", Err: &net.OpError{Op: "dial", Err: os.NewSyscallError("connect", syscall.EACCES)}}, 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://example.invalid", Err: errors.New("stopped after 10 redirects")}, 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "parse", URL: "http://proxy\x7f/timeout", Err: errors.New("invalid control character in URL")}, 0) ||
		vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://example.invalid", Err: errors.New(`failed to parse Location header "http://proxy\x7f/timeout"`)}, 0) ||
		vpnShouldDirectRetry(&net.OpError{Op: "dial"}, 0) ||
		vpnShouldDirectRetry(syscall.EACCES, 0) ||
		vpnShouldDirectRetry(nil, 403) ||
		!vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://redirect.example.com", Err: &net.DNSError{Name: "redirect.example.com", Err: "no such host"}}, 0) ||
		!vpnShouldDirectRetry(&url.Error{Op: "Get", URL: "https://example.invalid", Err: &net.OpError{Op: "dial", Err: os.NewSyscallError("connect", syscall.ECONNREFUSED)}}, 0) ||
		!vpnShouldDirectRetry(nil, 502) ||
		!vpnShouldDirectRetry(errors.New("dial tcp timeout"), 0) {
		t.Fatal("vpnShouldDirectRetry classification mismatch")
	}
	for _, tc := range []struct {
		name string
		rt   roundTripFunc
		fn   func() error
	}{
		{
			name: "release_403",
			rt: func(*http.Request) (*http.Response, error) {
				return &http.Response{StatusCode: 403, Body: io.NopCloser(strings.NewReader("")), Header: make(http.Header)}, nil
			},
			fn: func() error { _, err := vpnRelease("mihomo"); return err },
		},
		{
			name: "release_tls_cert",
			rt: func(*http.Request) (*http.Response, error) {
				return nil, &tls.CertificateVerificationError{Err: x509.UnknownAuthorityError{}}
			},
			fn: func() error { _, err := vpnRelease("mihomo"); return err },
		},
		{
			name: "release_bad_json",
			rt: func(*http.Request) (*http.Response, error) {
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader("{bad")), Header: make(http.Header)}, nil
			},
			fn: func() error { _, err := vpnRelease("mihomo"); return err },
		},
		{
			name: "asset_403",
			rt: func(*http.Request) (*http.Response, error) {
				return &http.Response{StatusCode: 403, Body: io.NopCloser(strings.NewReader("")), Header: make(http.Header)}, nil
			},
			fn: func() error {
				return vpnFetchAsset("https://github.com/MetaCubeX/mihomo/releases/download/v1.9.0/a.gz", hexSum, filepath.Join(t.TempDir(), "a.bin"))
			},
		},
		{
			name: "asset_tls_cert",
			rt: func(*http.Request) (*http.Response, error) {
				return nil, &tls.CertificateVerificationError{Err: x509.HostnameError{}}
			},
			fn: func() error {
				return vpnFetchAsset("https://github.com/MetaCubeX/mihomo/releases/download/v1.9.0/a.gz", hexSum, filepath.Join(t.TempDir(), "b.bin"))
			},
		},
		{
			name: "asset_sha_mismatch",
			rt: func(*http.Request) (*http.Response, error) {
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader("wrong-bytes")), Header: make(http.Header)}, nil
			},
			fn: func() error {
				return vpnFetchAsset("https://github.com/MetaCubeX/mihomo/releases/download/v1.9.0/a.gz", hexSum, filepath.Join(t.TempDir(), "c.bin"))
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			directs = nil
			vpnUpdateClient = func(timeout time.Duration, direct, insecure bool, checkRedirect func(*http.Request, []*http.Request) error) *http.Client {
				directs = append(directs, direct)
				return &http.Client{Timeout: timeout, CheckRedirect: checkRedirect, Transport: tc.rt}
			}
			if err := tc.fn(); err == nil {
				t.Fatalf("%s unexpectedly succeeded", tc.name)
			}
			if !slices.Equal(directs, []bool{false}) {
				t.Fatalf("%s must not retry direct, got directs=%v", tc.name, directs)
			}
		})
	}
}

func TestVPNRejectsIncompleteCandidates(t *testing.T) {
	for _, node := range []string{
		"name: broken",
		"name: broken, type: http, port: 443",
		"name: broken, server: example.org, port: 443",
		"name: broken, type: http, server: example.org",
		"name: broken, type: http, server: null, port: 443",
		"name: broken, type: http, server: example.org, port: 0",
		"name: broken, type: http, server: example.org, port: 65536",
		"name: broken, type: http, server: example.org, port: abc",
	} {
		t.Run(node, func(t *testing.T) {
			n := vpnFixtureNetwork(t)
			vpnSeed(t, n, "one", "A")
			vpnPut(t, n, vpnBase+"/active", "wireguard")
			vpnPut(t, n, vpnMerged+"/config.yaml", "old")
			const raw = vpnProfiles + "/one/config.yaml"
			old := n.read(raw)
			bad := "proxies:\n  - {" + node + "}\n"
			n.download = func(string, bool) (string, error) { return bad, nil }
			if r := n.api("vpn.sub_refresh", nil); truth(r["ok"]) || !strings.Contains(str(r["error"]), "节点") || n.read(raw) != old || n.read(vpnMerged+"/config.yaml") != "old" {
				t.Error("invalid subscription replaced working files")
			}
			vpnPut(t, n, raw, bad+"  - {name: ok, type: http, server: example.org, port: 80}\n")
			if r := n.mergeLocked(false); truth(r["ok"]) || n.read(vpnMerged+"/config.yaml") != "old" {
				t.Error("invalid cached node survived manual merge")
			}
		})
	}
}

func TestVPNPreflightBeforePublish(t *testing.T) {
	n := vpnFixtureNetwork(t)
	vpnSeed(t, n, "one", "A")
	const bin = "/opt/mu300/bin/mihomo"
	const raw = vpnProfiles + "/one/config.yaml"
	mock := bin
	if runtime.GOOS == "windows" {
		mock += ".exe"
	}
	vpnPut(t, n, mock, "mock")
	if err := os.Chmod(n.path(mock), 0755); err != nil {
		t.Fatal(err)
	}
	vpnPut(t, n, vpnBase+"/active", "wireguard")
	vpnPut(t, n, vpnMerged+"/config.yaml", "old")
	old := n.read(raw)
	merged := n.read(vpnMerged + "/config.yaml")
	n.download = func(string, bool) (string, error) { return strings.ReplaceAll(old, "reserve", "candidate"), nil }
	var tmp string
	reject := true
	n.cmd = func(_ int, a ...string) (string, error) {
		if len(a) != 6 || a[0] != n.path(bin) || a[1] != "-t" || a[2] != "-d" || a[3] != n.path(vpnCache) || a[4] != "-f" {
			t.Fatalf("unexpected command %v", a)
		}
		tmp = a[5]
		doc := vpnParseYAML(vpnRead(tmp))
		if len(doc.groups) != 1 || !slices.Contains(doc.groups[0].nodes, "candidate") || !slices.Contains(doc.rules, "MATCH,A") {
			t.Fatal("preflight did not inspect complete merged YAML")
		}
		if n.read(raw) != old || n.read(vpnMerged+"/config.yaml") != merged || n.activeProfile() != "wireguard" {
			t.Fatal("published before preflight")
		}
		if reject {
			return "", errors.New("private diagnostic")
		}
		return "", nil
	}
	r := n.api("vpn.sub_refresh", nil)
	if truth(r["ok"]) || !strings.Contains(str(r["error"]), "预检") || strings.Contains(vpnJSON(r), "private diagnostic") || tmp == "" || vpnExists(tmp) ||
		n.read(raw) != old || n.read(vpnMerged+"/config.yaml") != "old" || n.activeProfile() != "wireguard" {
		t.Fatal("failed preflight did not protect configuration", r["ok"], r["error"])
	}
	reject, tmp = false, ""
	if r = n.api("vpn.sub_refresh", nil); !truth(r["ok"]) || tmp == "" || vpnExists(tmp) || !strings.Contains(n.read(vpnMerged+"/config.yaml"), "candidate") {
		t.Fatal("valid candidate not published", r)
	}
	old, merged = n.read(raw), n.read(vpnMerged+"/config.yaml")
	reject, tmp = true, ""
	if r = n.api("vpn.merge", nil); truth(r["ok"]) || r["stage"] != "preflight" || tmp == "" || vpnExists(tmp) ||
		n.activeProfile() != "wireguard" || n.read(vpnMerged+"/config.yaml") != merged {
		t.Fatal("live switch bypassed preflight", r)
	}
}

func TestVPNMihomoKeepAliveAndTypedConnections(t *testing.T) {
	sockDir, err := os.MkdirTemp("", "u30sock")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(sockDir) })
	sockDir2, err := os.MkdirTemp("", "u30sock2")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(sockDir2) })

	startController := func(root, sourceIP string) (*vpnNetwork, *atomic.Int32) {
		sockPath := filepath.Join(root, "run", "mu300-vpn", "mihomo-control.sock")
		network, address := "unix", sockPath
		if runtime.GOOS == "windows" {
			// Windows may accept AF_UNIX listen but reject connect with WSAEINVAL.
			network, address = "tcp", "127.0.0.1:0"
		} else if err := os.MkdirAll(filepath.Dir(sockPath), 0700); err != nil {
			t.Fatal(err)
		}
		ln, err := net.Listen(network, address)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ln.Close() })
		var accepts atomic.Int32
		srv := &http.Server{
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/connections" {
					fmt.Fprintf(w, `{"connections":[{"upload":10,"download":20,"chains":["n1","g1"],"metadata":{"sourceIP":%q,"extra":"ignored"}}]}`, sourceIP)
					return
				}
				io.WriteString(w, `{"proxies":{}}`)
			}),
			ConnState: func(_ net.Conn, s http.ConnState) {
				if s == http.StateNew {
					accepts.Add(1)
				}
			},
		}
		go srv.Serve(ln)
		t.Cleanup(func() { srv.Close() })
		n := vpnNew(func(p string) string { return filepath.Join(root, p) }, "/opt/u30air-webui")
		if runtime.GOOS == "windows" {
			n.mihomoTransport(sockPath).DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, ln.Addr().String())
			}
		}
		t.Cleanup(n.closeMihomoIdle)
		return n, &accepts
	}

	n1, accepts1 := startController(sockDir, "192.168.78.10")
	n2, accepts2 := startController(sockDir2, "192.168.78.20")
	for range 3 {
		code, data := n1.mihomoRequest("GET", "/connections", nil, 2*time.Second)
		conns, ok := data["connections"].([]mihomoConn)
		if code != 200 || !ok || len(conns) != 1 || conns[0].Metadata.SourceIP != "192.168.78.10" {
			t.Fatalf("unexpected typed /connections result: code=%d data=%#v", code, data)
		}
	}
	if accepts1.Load() != 1 {
		t.Fatalf("expected 1 reused controller connection, got %d", accepts1.Load())
	}
	code, data2 := n2.mihomoRequest("GET", "/connections", nil, 2*time.Second)
	conns2, _ := data2["connections"].([]mihomoConn)
	if code != 200 || len(conns2) != 1 || conns2[0].Metadata.SourceIP != "192.168.78.20" || accepts2.Load() != 1 {
		t.Fatalf("socket transport leaked across sandboxes: %#v (accepts2=%d)", data2, accepts2.Load())
	}
}
