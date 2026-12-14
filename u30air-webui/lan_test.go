package main

import (
	"errors"
	"strings"
	"testing"
	"time"
)

func TestLANPolicyConflictLeaseAssignmentAndPreciseRemoval(t *testing.T) {
	n := vpnFixtureNetwork(t)
	const mac = "02:10:20:30:40:51"
	vpnPut(t, n, lanLeases, "0 "+mac+" 192.168.78.4 pc *\n0 02:10:20:30:40:52 192.168.78.9 pc2 *\n")
	vpnPut(t, n, lanStart, "dnsmasq --dhcp-leasefile="+lanLeases+"\n")
	added := n.api("/api/lan/bind", M{"mac": mac, "ip": "192.168.78.9", "name": "pc", "group": "A"})
	if !truth(added["ok"]) || !strings.Contains(n.read(lanHosts), mac+",192.168.78.9,infinite") || !strings.Contains(n.read(lanStart), "--dhcp-hostsfile=") || strings.Count(n.read(lanLeases), ".9 ") != 1 {
		t.Fatal(added)
	}
	live := vpnRows(added["clients"])
	if len(live) != 1 || live[0]["live_ip"] != "192.168.78.4" || !truth(live[0]["pending_rebind"]) {
		t.Fatal(live)
	}
	if result := n.api("lan.bind", M{"ip": "192.168.78.9", "group": "B"}); truth(result["ok"]) {
		t.Fatal(result)
	}
	if result := n.api("lan.unbind", M{"ip": "192.168.78.9"}); truth(result["ok"]) {
		t.Fatal("IP-only removal erased someone else's MAC binding")
	}
	key := vpnRows(vpnObj(added["policies"])["clients"])[0]["policy_id"]
	cleared := n.api("lan.bind", M{"policy_id": key, "mac": mac, "ip": "", "group": "A"})
	if !truth(cleared["ok"]) || strings.Contains(n.read(lanHosts), mac) {
		t.Fatal(cleared)
	}
	clearedRow := vpnRows(vpnObj(cleared["policies"])["clients"])[0]
	if _, hasIP := clearedRow["ip"]; hasIP {
		t.Fatalf("expected stale static ip key to be deleted, got %v", clearedRow)
	}
	if result := n.api("lan.unbind", M{"policy_id": key}); !truth(result["ok"]) || strings.Contains(n.read(lanHosts), mac) {
		t.Fatal(result)
	}
}
func TestLANRollbackOnReloadOrMergeFailure(t *testing.T) {
	for _, stage := range []string{"DHCP 同步", "VPN 分流"} {
		t.Run(stage, func(t *testing.T) {
			n := vpnFixtureNetwork(t)
			const old = "{\"default_group\":\"legacy\",\"clients\":[],\"future_option\":true}\n"
			vpnPut(t, n, vpnPolicies, old)
			vpnPut(t, n, lanHosts, "old\n")
			if stage == "VPN 分流" {
				vpnSeed(t, n, "bad", "A")
				vpnPut(t, n, vpnProfiles+"/bad/config.yaml", "invalid YAML")
			}
			reloads := 0
			n.cmd = func(_ int, args ...string) (string, error) {
				if args[0] == "killall" {
					reloads++
					if stage == "DHCP 同步" && reloads == 1 {
						return "", errors.New("reload failure")
					}
				}
				return "", nil
			}
			result := n.api("lan.bind", M{"mac": "02:10:20:30:40:52", "ip": "192.168.78.8", "group": "B"})
			if truth(result["ok"]) || result["stage"] != stage || reloads != 2 || n.read(vpnPolicies) != old || n.read(lanHosts) != "old\n" {
				t.Fatal(result, reloads, n.read(vpnPolicies))
			}
		})
	}
}
func TestLANStationCountAndLiveIPv6(t *testing.T) {
	n := vpnFixtureNetwork(t)
	const mac = "02:10:20:30:40:51"
	vpnPut(t, n, lanLeases, "0 "+mac+" 192.168.78.4 pc *\n100 02:10:20:30:40:52 192.168.78.9 expired *\n")
	vpnPut(t, n, "/proc/net/arp", "192.168.78.4 0x1 0x2 "+mac+" * br-lan\n192.168.78.6 0x1 0x2 00:e0:fc:00:00:01 * br-lan\n")
	scans, controller := 0, 0
	n.cmd = func(_ int, args ...string) (string, error) {
		if args[0] == "iw" {
			scans++
			return "Station " + mac + " (on wlan0)\n signal: -57 dBm\n tx bytes: 345\n", nil
		}
		return "192.168.78.4 lladdr 00:e0:fc:00:00:01 REACHABLE\n2001:db8::a lladdr " + mac + " REACHABLE", nil
	}
	n.controller = func(string, string, M, time.Duration) (int, M) {
		controller++
		return 200, M{"connections": []M{
			{"metadata": M{"sourceIP": "192.168.78.4"}, "chains": []string{"node", "A"}, "download": 54, "upload": 10},
			{"metadata": M{"sourceIP": "2001:0db8:0000:0000:0000:0000:0000:000a"}, "chains": []string{"node6", "A"}, "download": 100, "upload": 25},
		}}
	}
	if n.api("lan.count", nil)["count"] != 2 || n.lanCount() != 2 || scans != 1 || controller != 0 {
		t.Fatal("count leaked into controller")
	}
	result := n.lanPayload(false)
	rows := vpnRows(result["clients"])
	if len(rows) != 2 || rows[0]["active_node"] == "" || vpnInt(rows[0]["active_dl_bytes"]) != 154 || vpnInt(rows[0]["active_ul_bytes"]) != 35 || vpnInt(rows[0]["active_conns"]) != 2 || vpnInt(rows[0]["signal"]) != -57 || rows[1]["vendor"] != "Huawei" {
		t.Fatal(rows)
	}
	targets, err := n.lanTargets([]M{{"mac": mac, "group": "A"}})
	if err != nil || len(targets) != 1 || targets[0].cidr != "2001:db8::a/128" {
		t.Fatal(targets, err)
	}
}
func TestLANBlockRulesRollbackAndStartupRestoration(t *testing.T) {
	n := vpnFixtureNetwork(t)
	const mac = "02:10:20:30:40:51"
	rules := map[string]bool{}
	fail := true
	n.cmd = func(_ int, a ...string) (string, error) {
		if a[0] == "iw" {
			return "", nil
		}
		if len(a) < 5 || a[1] != "-w" || a[2] != "2" {
			t.Fatalf("missing -w 2 wait flag in iptables command: %v", a)
		}
		switch a[3] {
		case "-C":
			if !rules[a[4]] {
				return "", errors.New("absent")
			}
		case "-I":
			if fail && a[4] == "INPUT" {
				return "", errors.New("failed")
			}
			rules[a[4]] = true
		case "-D":
			delete(rules, a[4])
		}
		return "", nil
	}
	if result := n.api("/api/wifi/block", M{"mac": mac}); truth(result["ok"]) || len(rules) > 0 {
		t.Fatal(result, rules)
	}
	fail = false
	if result := n.api("/api/wifi/block", M{"mac": mac}); !truth(result["ok"]) || len(rules) != 2 {
		t.Fatal(result, rules)
	}
	clear(rules)
	n.restoreBlocks()
	if len(rules) != 2 {
		t.Fatal("startup did not restore block")
	}
	if result := n.api("/api/wifi/unblock", M{"mac": mac}); !truth(result["ok"]) || len(rules) != 0 {
		t.Fatal(result, rules)
	}
}
