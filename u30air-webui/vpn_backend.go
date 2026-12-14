package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

var vpnDefault = vpnNew(pathFor, "/opt/u30air-webui")

func init() {
	registerBackend("vpn", vpnAPI, vpnStart)
	registerCLI("subscription-timer", func([]string) int {
		result := vpnDefault.autoRefresh()
		if !truth(result["ok"]) {
			fmt.Println(str(result["error"]))
			return 1
		}
		return 0
	})
	registerCLI("merge-vpn", func([]string) int {
		result := vpnAPI("vpn.merge", M{})
		fmt.Println(vpnJSON(result))
		return 1 - vpnOK(truth(result["ok"]))
	})
}
func (n *vpnNetwork) autoRefresh() vpnMap {
	if !vpnExists(n.path(vpnSubscriptions)) {
		return vpnMap{"ok": 1, "skipped": true}
	}
	// During provision the panel may start before systemd's timer is ready.
	// Do not let either automatic path switch VPN while deployment or a
	// profile write is already in progress. The next tick checks due times.
	if euControlBusy(n.path(euDeployLock)) {
		return vpnMap{"ok": 1, "skipped": true, "reason": "device_busy"}
	}
	return n.locked(true, func() vpnMap { return n.refresh("all", true, false, nil, time.Now().Unix()) })
}

// Check both units: an active timer can point to a failed service or to the
// vendor command on older images. A successful oneshot is normally inactive.
func (n *vpnNetwork) subscriptionTimerReady() bool {
	const timer = "mu300-vpn-subscriptions.timer"
	const service = "mu300-vpn-subscriptions.service"
	out, err := n.cmd(4, "systemctl", "show", "-p", "Id", "-p", "LoadState", "-p", "ActiveState", "-p", "SubState", "-p", "Result", "-p", "ExecStart", timer, service)
	if err != nil {
		return false
	}
	var scheduled, healthy bool
	for block := range strings.SplitSeq(out, "\n\n") {
		props := map[string]string{}
		for line := range strings.SplitSeq(block, "\n") {
			if key, value, ok := strings.Cut(line, "="); ok {
				props[key] = value
			}
		}
		if props["LoadState"] != "loaded" || props["Result"] != "success" {
			continue
		}
		switch props["Id"] {
		case timer:
			scheduled = props["ActiveState"] == "active" && (props["SubState"] == "waiting" || props["SubState"] == "running")
		case service:
			state := props["ActiveState"]
			healthy = (state == "inactive" || state == "activating" || state == "active") &&
				strings.Contains(props["ExecStart"], "argv[]=/opt/mu300/bin/u30air-panel subscription-timer ;")
		}
	}
	return scheduled && healthy
}

func (n *vpnNetwork) panelAutoRefresh() vpnMap {
	if vpnExists(n.path(vpnSubscriptions)) && n.subscriptionTimerReady() {
		return vpnMap{"ok": 1, "skipped": true, "reason": "systemd_timer"}
	}
	return n.autoRefresh()
}

func vpnStart(ctx context.Context) {
	go vpnDefault.restoreBlocks()
	go func() {
		ticker := time.NewTicker(15 * time.Minute)
		defer ticker.Stop()
		for {
			if ctx.Err() != nil {
				return
			}
			result := vpnDefault.panelAutoRefresh()
			if !truth(result["ok"]) {
				fmt.Printf("[VPN AutoRefresh] %s\n", str(result["error"]))
			}
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	}()
}
func vpnAPI(method string, q M) M { return vpnDefault.api(method, q) }
func (n *vpnNetwork) api(method string, q M) M {
	id, group, node := vpnStr(q["id"]), vpnStr(q["group"]), vpnStr(q["node"])
	force := vpnTruthy(q["force"])
	switch method {
	case "_set_logs":
		return n.locked(false, func() M { return n.setLogs(vpnStr(q["level"])) })
	case "lan.count":
		return M{"ok": 1, "count": n.lanCount()}
	case "lan.policies", "/api/lan/policies", "/api/wifi/clients":
		return n.lanPayload(force)
	case "lan.bind", "lan.unbind", "/api/lan/bind", "/api/lan/unbind":
		return n.locked(false, func() M { return n.editPolicy(q, strings.HasSuffix(method, "unbind")) })
	case "/api/wifi/kick", "/api/wifi/block", "/api/wifi/unblock":
		return n.stationAction(method, q)
	case "tailscale.status":
		return n.tailscale()
	case "vpn.merge":
		return n.locked(false, func() M { return n.mergeLocked(true) })
	case "vpn.subs":
		return n.subscriptions()
	case "vpn.sub_add":
		return n.locked(true, func() M { return n.addSub(q) })
	case "vpn.sub_remove":
		return n.locked(true, func() M { return n.locked(false, func() M { return n.removeSub(id) }) })
	case "vpn.sub_refresh", "vpn.refresh_sub", "vpn.subscription.refresh":
		return n.locked(true, func() M { return n.refresh(id, false, force, nil, time.Now().Unix()) })
	case "vpn.sub_auto_status":
		return M{"ok": 1, "state": n.refreshState()}
	case "vpn.nodes":
		return n.nodes(id)
	case "vpn.node_select":
		return n.locked(false, func() M { return n.selectNode(id, group, node) })
	case "vpn.node_delay":
		return n.delay(id, node)
	case "vpn.group_exit_ips", "vpn.exit_ip", "/api/vpn/exit_ip":
		return n.exitIPs()
	case "vpn.mihomo_check":
		return n.checkUpdates(force)
	case "vpn.mihomo_update":
		return n.startUpdate(vpnStr(q["mode"]), force)
	case "vpn.mihomo_update_status":
		return n.updateStatus()
	case "vpn.engines":
		return n.engines(muAPI(method, q))
	case "vpn.service", "vpn.use", "vpn.setting", "vpn.killswitch", "vpn.add", "vpn.add_url", "vpn.rename", "vpn.remove", "vpn.install", "vpn.engine_install":
		return n.locked(false, func() M { return muAPI(method, q) })
	}
	return nil
}

// Only user-initiated diagnostics contact the IP/ISP endpoints.
func vpnProbeURL(raw string, timeout time.Duration) []byte {
	req, err := http.NewRequest(http.MethodGet, raw, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "curl/8.5.0")
	resp, err := (&http.Client{Timeout: timeout}).Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil
	}
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	return data
}
func vpnProbeGroup(group, node string, hosts []string) vpnMap {
	result := vpnMap{"group": group, "node": node, "ip": "", "country": "", "city": "", "isp": "", "org": "", "asn": "", "hosting": nil, "is_residential": nil, "ok": false}
	for _, host := range hosts {
		if host == "ifconfig.me" {
			host += "/ip"
		}
		ip := net.ParseIP(strings.TrimSpace(string(vpnProbeURL("https://"+host, 4500*time.Millisecond))))
		if ip == nil {
			continue
		}
		result["ip"] = ip.String()
		result["ok"] = true
		meta := vpnMap{}
		raw := "http://ip-api.com/json/" + url.PathEscape(ip.String()) + "?fields=status,country,regionName,city,isp,org,as,hosting,mobile,proxy&lang=zh-CN"
		if json.Unmarshal(vpnProbeURL(raw, 3500*time.Millisecond), &meta) == nil && meta["status"] == "success" {
			for _, k := range []string{"country", "isp", "org", "hosting"} {
				result[k] = meta[k]
			}
			result["asn"] = meta["as"]
			result["city"] = vpnOr(vpnStr(meta["city"]), vpnStr(meta["regionName"]))
			org := strings.ToUpper(vpnStr(meta["isp"]) + " " + vpnStr(meta["org"]))
			result["is_residential"] = !vpnTruthy(meta["hosting"]) || slicesAny(org, []string{"AT&T", "ATT", "VERIZON", "COMCAST", "CHARTER", "COX", "FRONTIER", "T-MOBILE"})
		}
		break
	}
	return result
}
func slicesAny(s string, keys []string) bool {
	for _, k := range keys {
		if strings.Contains(s, k) {
			return true
		}
	}
	return false
}
func (n *vpnNetwork) exitIPs() vpnMap {
	if !n.enabled() {
		return M{"ok": 0, "vpn_enabled": false, "error": "VPN 未启用"}
	}
	names := []string{}
	for _, g := range vpnParseYAML(n.profileText("mihomo")).groups {
		names = append(names, g.name)
		if len(names) == 3 {
			break
		}
	}
	if len(names) == 0 {
		names = append(names, "PROXY")
	}
	live := n.liveProxies()
	groups := make([]vpnMap, len(names))
	var wg sync.WaitGroup
	for i, group := range names {
		wg.Add(1)
		go func() {
			defer wg.Done()
			node := vpnOr(vpnStr(vpnObj(live[group])["now"]), "--")
			groups[i] = vpnProbeGroup(group, node, vpnProbeHosts[i])
		}()
	}
	wg.Wait()
	result := vpnMap{"ok": 1, "groups": groups, "home": groups[0], "direct": groups[min(1, len(groups)-1)], "exit_ip": ""}
	if len(groups) > 2 {
		result["backup"] = groups[2]
	}
	for _, item := range groups {
		if item["ip"] != "" {
			result["exit_ip"] = item["ip"]
			break
		}
	}
	return result
}
