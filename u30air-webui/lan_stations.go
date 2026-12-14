package main

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

func (n *vpnNetwork) invalidateStations() {
	n.stationsMu.Lock()
	n.stationAt = time.Time{}
	n.countAt = time.Time{}
	n.stationsMu.Unlock()
}
func (n *vpnNetwork) scanStations(countOnly bool) map[string]vpnMap {
	stations := map[string]vpnMap{}
	ensure := func(mac, kind string) vpnMap {
		mac = strings.ToLower(mac)
		if !lanMAC(mac) {
			return nil
		}
		if countOnly {
			stations[mac] = nil
			return nil
		}
		if stations[mac] == nil {
			stations[mac] = vpnMap{"mac": mac, "signal": nil, "rx_bytes": 0, "tx_bytes": 0, "connected_time": 0, "tx_bitrate": "", "rx_bitrate": "", "ip": "", "name": "", "conn_type": kind, "online": false, "is_static": false, "static_ip": "", "active_conns": 0, "active_dl_bytes": 0, "active_ul_bytes": 0, "active_group": "", "active_node": ""}
		}
		return stations[mac]
	}
	var cur vpnMap
	output, _ := n.cmd(3, "iw", "dev", "wlan0", "station", "dump")
	for _, line := range strings.Split(output, "\n") {
		f := strings.Fields(line)
		if len(f) > 1 && f[0] == "Station" {
			cur = ensure(f[1], "Wi-Fi")
			if cur != nil {
				cur["online"] = true
			}
			continue
		}
		if cur == nil {
			continue
		}
		key, value, ok := strings.Cut(strings.TrimSpace(line), ":")
		if !ok || len(strings.Fields(value)) == 0 {
			continue
		}
		switch key {
		case "signal", "rx bytes", "tx bytes", "connected time":
			cur[strings.ReplaceAll(key, " ", "_")] = vpnInt(strings.Fields(value)[0])
		case "tx bitrate", "rx bitrate":
			cur[strings.ReplaceAll(key, " ", "_")] = strings.TrimSpace(value)
		}
	}
	now := time.Now().Unix()
	for _, line := range strings.Split(n.read(lanLeases), "\n") {
		f := strings.Fields(line)
		if len(f) < 3 || !lanLeaseValid(f[0], now) {
			continue
		}
		if s := ensure(f[1], "Wi-Fi/LAN"); s != nil {
			s["ip"] = f[2]
			if len(f) > 3 && f[3] != "*" {
				s["name"] = f[3]
			}
		}
	}
	prefix, gw := n.lanSubnet()
	for _, line := range strings.Split(n.read("/proc/net/arp"), "\n") {
		f := strings.Fields(line)
		if len(f) < 6 || f[5] != "br-lan" || !strings.HasPrefix(f[0], prefix) || f[0] == gw {
			continue
		}
		if s := ensure(f[3], "Wi-Fi/LAN"); s != nil {
			if s["ip"] == "" {
				s["ip"] = f[0]
			}
			if f[2] != "0x0" {
				s["online"] = true
				s["live_ip"] = f[0]
			}
		}
	}
	return stations
}
func (n *vpnNetwork) lanCount() int {
	n.stationsMu.Lock()
	defer n.stationsMu.Unlock()
	if time.Since(n.countAt) < 2*time.Second {
		return n.stationCount
	}
	n.stationCount = len(n.scanStations(true))
	n.countAt = time.Now()
	return n.stationCount
}

var lanVendors = map[string]string{
	"Apple":   "f0:18:98 8c:88:2b 3c:06:30 a4:83:e7 f4:0f:24 ac:bc:32 bc:d0:74 a8:66:7f 14:7d:da 28:cf:e9",
	"Xiaomi":  "64:cc:2e 74:23:44 28:6c:07 18:55:06 58:41:20 04:cf:8c",
	"Huawei":  "00:e0:fc 48:46:fb 70:72:0d 38:bc:01 dc:d2:fc 04:25:c5",
	"Samsung": "00:00:f0 50:01:d9 34:14:5f 94:65:2d",
	"Vivo":    "c0:84:7d 80:ea:96 44:78:3e", "Oppo": "2c:59:8a b0:19:c6 48:2c:a0",
}

func lanVendor(mac, name string) string {
	for brand, ouis := range lanVendors {
		if strings.Contains(ouis, mac[:8]) {
			return brand
		}
	}
	for _, keys := range [][]string{{"Huawei", "ALN-", "HUAWEI", "HONOR", "BRA-", "CET-", "NOH-", "TAS-"}, {"Apple", "IPHONE", "IPAD", "MACBOOK", "AIRPODS"}, {"Xiaomi", "XIAOMI", "REDMI", "MI-"}} {
		if slices.ContainsFunc(keys[1:], func(k string) bool { return strings.Contains(strings.ToUpper(name), k) }) {
			return keys[0]
		}
	}
	first, _ := strconv.ParseUint(mac[:2], 16, 8)
	if first&2 != 0 {
		return "随机MAC终端"
	}
	return "无线终端"
}
func lanConns(v any) []mihomoConn {
	if conns, ok := v.([]mihomoConn); ok {
		return conns
	}
	rows := vpnRows(v)
	out := make([]mihomoConn, 0, len(rows))
	for _, row := range rows {
		var c mihomoConn
		c.Upload = vpnInt(row["upload"])
		c.Download = vpnInt(row["download"])
		c.Chains = vpnStrings(row["chains"])
		c.Metadata.SourceIP = vpnStr(vpnObj(row["metadata"])["sourceIP"])
		out = append(out, c)
	}
	return out
}

func (n *vpnNetwork) stationList(p vpnMap, force bool) []vpnMap {
	n.stationsMu.Lock()
	defer n.stationsMu.Unlock()
	if !force && time.Since(n.stationAt) < 2*time.Second {
		return n.stations
	}
	stations := n.scanStations(false)
	def := vpnStr(p["default_group"])
	byMAC, byIP := map[string]vpnMap{}, map[string]vpnMap{}
	for _, c := range vpnRows(p["clients"]) {
		if mac := strings.ToLower(vpnStr(c["mac"])); mac != "" {
			byMAC[mac] = c
		}
		if ip := vpnStr(c["ip"]); ip != "" {
			byIP[ip] = c
		}
	}
	result := make([]vpnMap, 0, len(stations))
	stats := map[string]vpnMap{}
	n.ipMu.Lock()
	for mac, s := range stations {
		policy := byMAC[mac]
		if policy == nil {
			policy = byIP[vpnStr(s["ip"])]
		}
		s["policy_group"] = vpnOr(vpnStr(policy["group"]), def)
		if ip := vpnStr(policy["ip"]); ip != "" && (policy["static_dhcp"] == nil || vpnTruthy(policy["static_dhcp"])) {
			s["is_static"] = true
			s["static_ip"] = ip
			if s["ip"] == "" {
				s["ip"] = ip
			}
		}
		old := ""
		if cached := n.lastIP[mac]; time.Since(cached.at) < 30*time.Minute {
			old = cached.ip
		}
		live := vpnOr(vpnStr(s["live_ip"]), old, vpnStr(s["ip"]))
		s["live_ip"] = live
		s["pending_rebind"] = s["is_static"] == true && live != "" && s["static_ip"] != live
		name := vpnOr(vpnStr(policy["name"]), vpnStr(s["name"]))
		brand := lanVendor(mac, name)
		s["vendor"] = brand
		s["name"] = vpnOr(name, brand+" ("+strings.ReplaceAll(mac[len(mac)-5:], ":", "")+")")
		if ip := vpnStr(s["ip"]); ip != "" {
			stats[ip] = s
		}
		result = append(result, s)
	}
	n.ipMu.Unlock()
	if len(result) > 0 {
		for _, s := range result {
			if ip := vpnStr(s["live_ip"]); ip != "" {
				stats[ip] = s
			}
		}
		for mac, ips := range n.liveIPs() {
			if s := stations[mac]; s != nil {
				for _, ip := range ips {
					if addr, err := netip.ParseAddr(ip); err == nil && addr.Is6() && addr.IsGlobalUnicast() {
						stats[addr.String()] = s
					}
				}
			}
		}
	}
	if len(stats) > 0 {
		code, data := n.controller("GET", "/connections", nil, 1500*time.Millisecond)
		if code == 200 {
			counts := map[string]map[string]int{}
			for _, conn := range lanConns(data["connections"]) {
				src := strings.TrimSpace(conn.Metadata.SourceIP)
				if addr, err := netip.ParseAddr(src); err == nil {
					src = addr.String()
				}
				s := stats[src]
				if s == nil {
					continue
				}
				s["active_conns"] = vpnInt(s["active_conns"]) + 1
				s["active_dl_bytes"] = vpnInt(s["active_dl_bytes"]) + conn.Download
				s["active_ul_bytes"] = vpnInt(s["active_ul_bytes"]) + conn.Upload
				chains := conn.Chains
				if len(chains) == 0 {
					continue
				}
				group := chains[len(chains)-1]
				mac := vpnStr(s["mac"])
				if group == "DIRECT" || group == "REJECT" {
					if s["active_group"] == "" {
						s["active_group"] = group
					}
					continue
				}
				if counts[mac] == nil {
					counts[mac] = map[string]int{}
				}
				counts[mac][group]++
				if counts[mac][group] >= counts[mac][vpnStr(s["active_group"])] {
					s["active_group"] = group
					if !slices.Contains([]string{group, "DIRECT", "REJECT"}, chains[0]) {
						s["active_node"] = chains[0]
					}
				}
			}
		}
	}
	rank := func(s vpnMap) int {
		return vpnOK(!vpnTruthy(s["online"]))*2 + vpnOK(!vpnTruthy(s["is_static"]) && s["policy_group"] == def)
	}
	sort.Slice(result, func(i, j int) bool {
		a, b := result[i], result[j]
		if rank(a) != rank(b) {
			return rank(a) < rank(b)
		}
		if a["ip"] == b["ip"] {
			return vpnStr(a["mac"]) < vpnStr(b["mac"])
		}
		return vpnOr(vpnStr(a["ip"]), "255.255.255.255") < vpnOr(vpnStr(b["ip"]), "255.255.255.255")
	})
	n.stationAt = time.Now()
	n.countAt = n.stationAt
	n.stationCount = len(result)
	n.stations = result
	return result
}
func (n *vpnNetwork) lanPayload(force bool) vpnMap {
	p, err := n.lanPolicies()
	if err != nil {
		return vpnError(err)
	}
	prefix, gw := n.lanSubnet()
	clients := n.stationList(p, force)
	blocked, err := n.blockList()
	if err != nil {
		return vpnError(err)
	}
	return vpnMap{"ok": 1, "clients": clients, "count": len(clients), "blocklist": blocked, "policies": p, "ui_meta": p["ui_meta"], "lan_subnet": prefix, "gateway": gw}
}
func (n *vpnNetwork) blockList() ([]vpnMap, error) {
	items := []vpnMap{}
	raw, e := os.ReadFile(n.path(n.panel + "/blocklist.json"))
	if os.IsNotExist(e) {
		return items, nil
	}
	if e != nil {
		return nil, e
	}
	if json.Unmarshal(raw, &items) != nil || items == nil {
		return nil, fmt.Errorf("终端黑名单文件无效，已保留原配置")
	}
	return items, nil
}
func (n *vpnNetwork) setBlocked(mac string, block bool) error {
	if !lanMAC(mac) {
		return fmt.Errorf("无效的 MAC 地址")
	}
	var updated [][]string
	for _, driver := range []string{"iptables", "ip6tables"} {
		if driver == "ip6tables" && !vpnExists(n.path("/proc/net/if_inet6")) {
			continue
		}
		for _, chain := range []string{"FORWARD", "INPUT"} {
			args := []string{driver, "-w", "2", "-C", chain, "-m", "mac", "--mac-source", mac, "-j", "DROP"}
			_, e := n.cmd(5, args...)
			if (e == nil) == block {
				continue
			}
			args[3] = "-D"
			if block {
				args[3] = "-I"
			}
			if _, e = n.cmd(5, args...); e != nil {
				for _, undo := range updated {
					_, _ = n.cmd(5, undo...)
				}
				return fmt.Errorf("终端过滤规则应用失败：%w", e)
			}
			args[3] = "-I"
			if block {
				args[3] = "-D"
			}
			updated = append(updated, args)
		}
	}
	return nil
}
func (n *vpnNetwork) restoreBlocks() {
	n.blockMu.Lock()
	defer n.blockMu.Unlock()
	items, _ := n.blockList()
	for _, b := range items {
		_ = n.setBlocked(strings.ToLower(vpnStr(b["mac"])), true)
	}
}
func (n *vpnNetwork) stationAction(method string, q vpnMap) vpnMap {
	fail := func(e any) vpnMap { return vpnMap{"ok": 0, "error": fmt.Sprint(e), "msg": fmt.Sprint(e)} }
	mac := strings.ToLower(vpnStr(q["mac"]))
	if !lanMAC(mac) {
		return fail("无效的 MAC 地址")
	}
	defer n.invalidateStations()
	kick := func() error { _, e := n.cmd(4, "iw", "dev", "wlan0", "station", "del", mac); return e }
	if strings.HasSuffix(method, "kick") {
		if err := kick(); err != nil {
			return fail(err)
		}
		return vpnMap{"ok": 1, "msg": "设备 " + mac + " 已断开"}
	}
	n.blockMu.Lock()
	defer n.blockMu.Unlock()
	items, e := n.blockList()
	if e != nil {
		return fail(e)
	}
	matches := func(item vpnMap) bool { return strings.EqualFold(vpnStr(item["mac"]), mac) }
	blocked := !strings.HasSuffix(method, "unblock")
	prior := slices.ContainsFunc(items, matches)
	if e = n.setBlocked(mac, blocked); e != nil {
		return fail(e)
	}
	if blocked && !prior {
		items = append(items, vpnMap{"mac": mac, "ip": vpnOr(vpnStr(q["ip"]), "--"), "name": vpnOr(vpnStr(q["name"]), "黑名单设备"), "time": vpnDate(time.Now().Unix())})
	} else if !blocked {
		items = slices.DeleteFunc(items, matches)
	}
	if e = vpnSave(n.path(n.panel+"/blocklist.json"), vpnJSON(items), 0600); e != nil {
		_ = n.setBlocked(mac, prior)
		return fail(e)
	}
	if blocked {
		_ = kick()
		return vpnMap{"ok": 1, "msg": "设备 " + mac + " 已被拉黑"}
	}
	return vpnMap{"ok": 1, "msg": "设备 " + mac + " 已解除封禁"}
}
