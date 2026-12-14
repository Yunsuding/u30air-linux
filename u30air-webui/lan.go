package main

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	lanLeases = "/run/mu300-lan.leases"
	lanHosts  = "/etc/mu300/dhcp-hosts.conf"
	lanStart  = "/opt/mu300/bin/lan-start"
)

type lanIP struct {
	ip string
	at time.Time
}
type lanTarget struct{ cidr, group string }

var lanMACPattern = regexp.MustCompile("^([0-9a-f]{2}:){5}[0-9a-f]{2}$")

func lanMAC(mac string) bool { return mac != "00:00:00:00:00:00" && lanMACPattern.MatchString(mac) }
func lanKey(c vpnMap) string {
	if m := strings.ToLower(vpnStr(c["mac"])); m != "" {
		return "mac:" + m
	}
	return "ip:" + vpnStr(c["ip"])
}
func (n *vpnNetwork) lanSubnet() (string, string) {
	gw := n.meta("/etc/mu300/lan.conf")["LAN_IP"]
	if ip, err := netip.ParseAddr(gw); err != nil || !ip.Is4() {
		gw = "192.168.78.1"
	}
	return gw[:strings.LastIndex(gw, ".")+1], gw
}
func (n *vpnNetwork) lanPolicies() (vpnMap, error) {
	data := vpnMap{}
	raw, e := os.ReadFile(n.path(vpnPolicies))
	if e == nil {
		if json.Unmarshal(raw, &data) != nil || data == nil {
			return nil, fmt.Errorf("终端策略文件无效，已保留原文件")
		}
	} else if !os.IsNotExist(e) {
		return nil, e
	}
	clients := vpnRows(data["clients"])
	if data["clients"] != nil {
		list, ok := data["clients"].([]any)
		if !ok || len(clients) != len(list) {
			return nil, fmt.Errorf("终端策略列表格式无效")
		}
	}
	ids := map[string]bool{}
	for i, c := range clients {
		id := vpnOr(vpnStr(c["policy_id"]), lanKey(c))
		if ids[id] {
			id = fmt.Sprintf("%s:%d", id, i)
		}
		ids[id] = true
		c["policy_id"] = id
	}
	data["clients"] = clients
	meta := n.uiMeta(nil)
	data["ui_meta"] = meta
	if vpnStr(data["default_group"]) == "" {
		data["default_group"] = meta["default_group"]
	}
	return data, nil
}
func lanOwners(clients []vpnMap) (map[string]string, error) {
	keys := map[string]bool{}
	owner := map[string]string{}
	for _, c := range clients {
		key, ip := lanKey(c), vpnStr(c["ip"])
		if keys[key] || owner[ip] != "" {
			return nil, fmt.Errorf("终端策略冲突：%s 已被绑定，请先编辑或删除重复项", vpnOr(ip, key))
		}
		keys[key] = true
		if ip != "" {
			owner[ip] = key
		}
	}
	return owner, nil
}

func lanLeaseValid(token string, now int64) bool {
	ts, e := strconv.ParseInt(token, 10, 64)
	return e == nil && (ts == 0 || ts > now)
}

// Prefer reachable neighbours, then valid leases, then stale neighbour/ARP,
// then an address retained briefly during a static lease change.
func (n *vpnNetwork) liveIPs() map[string][]string {
	prefix, gw := n.lanSubnet()
	type entry struct {
		mac      string
		priority int
	}
	owner := map[string]entry{}
	var order []string
	add := func(mac, ip string, tier int) {
		mac = strings.ToLower(mac)
		addr, e := netip.ParseAddr(ip)
		if e != nil || !lanMAC(mac) || !addr.IsGlobalUnicast() || addr.Zone() != "" {
			return
		}
		if addr.Is4() && (!strings.HasPrefix(ip, prefix) || ip == gw) {
			return
		}
		ip = addr.String()
		if prev, ok := owner[ip]; ok {
			if prev.priority >= tier {
				return
			}
		} else {
			order = append(order, ip)
		}
		owner[ip] = entry{mac, tier}
	}
	output, _ := n.cmd(1, "ip", "-br", "neigh", "show", "dev", "br-lan")
	for _, line := range strings.Split(output, "\n") {
		f := strings.Fields(line)
		if len(f) < 2 {
			continue
		}
		idx := slices.Index(f, "lladdr") + 1
		if idx == 0 {
			idx = 1
		}
		if idx >= len(f) {
			continue
		}
		tier := 1
		switch f[len(f)-1] {
		case "FAILED", "INCOMPLETE", "NOARP":
			continue
		case "REACHABLE", "DELAY", "PROBE", "PERMANENT":
			tier = 3
		}
		add(f[idx], f[0], tier)
	}
	now := time.Now()
	for _, line := range strings.Split(n.read(lanLeases), "\n") {
		f := strings.Fields(line)
		if len(f) >= 3 && lanLeaseValid(f[0], now.Unix()) {
			add(f[1], f[2], 2)
		}
	}
	for _, line := range strings.Split(n.read("/proc/net/arp"), "\n") {
		f := strings.Fields(line)
		if len(f) >= 6 && f[5] == "br-lan" && f[2] != "0x0" {
			add(f[3], f[0], 1)
		}
	}
	n.ipMu.Lock()
	for mac, prev := range n.lastIP {
		if now.Sub(prev.at) > 30*time.Minute || (owner[prev.ip].mac != "" && owner[prev.ip].mac != mac) {
			delete(n.lastIP, mac)
			continue
		}
		add(mac, prev.ip, 0)
	}
	n.ipMu.Unlock()
	out := map[string][]string{}
	for _, ip := range order {
		mac := owner[ip].mac
		out[mac] = append(out[mac], ip)
	}
	return out
}
func (n *vpnNetwork) lanTargets(clients []vpnMap) ([]lanTarget, error) {
	owners, err := lanOwners(clients)
	if err != nil {
		return nil, err
	}
	if len(clients) == 0 {
		return nil, nil
	}
	live := n.liveIPs()
	seen := map[string]bool{}
	var out []lanTarget
	for _, c := range clients {
		key := lanKey(c)
		for _, ip := range append([]string{vpnStr(c["ip"])}, live[strings.ToLower(vpnStr(c["mac"]))]...) {
			addr, err := netip.ParseAddr(ip)
			if err != nil || addr.IsLinkLocalUnicast() || seen[ip] || owners[ip] != "" && owners[ip] != key {
				continue
			}
			seen[ip] = true
			out = append(out, lanTarget{netip.PrefixFrom(addr, addr.BitLen()).String(), vpnStr(c["group"])})
		}
	}
	return out, nil
}
func (n *vpnNetwork) reloadDHCP(restart bool) error {
	if restart {
		_, e := n.cmd(8, "systemctl", "restart", "mu300-lan.service")
		return e
	}
	_, e := n.cmd(8, "killall", "-HUP", "dnsmasq")
	return e
}
func (n *vpnNetwork) syncDHCP(t *vpnTxn, clients []vpnMap) (bool, error) {
	byMAC, byIP := map[string]string{}, map[string]string{}
	var hosts strings.Builder
	hosts.WriteString("# Auto-generated by u30air-webui static DHCP manager\n")
	for _, c := range clients {
		mac, ip := strings.ToLower(vpnStr(c["mac"])), vpnStr(c["ip"])
		if c["static_dhcp"] != nil && !vpnTruthy(c["static_dhcp"]) {
			continue
		}
		if addr, err := netip.ParseAddr(ip); err == nil && addr.Is4() && lanMAC(mac) {
			fmt.Fprintf(&hosts, "%s,%s,infinite\n", mac, ip)
			byMAC[mac] = ip
			byIP[ip] = mac
		}
	}
	if err := t.write(n.path(lanHosts), hosts.String(), 0644); err != nil {
		return false, err
	}
	restart := false
	const flag = "--dhcp-leasefile=" + lanLeases
	script := n.read(lanStart)
	if strings.Contains(script, flag) && !strings.Contains(script, "--dhcp-hostsfile=") {
		if err := t.write(n.path(lanStart), strings.ReplaceAll(script, flag, flag+" --dhcp-hostsfile="+lanHosts), 0755); err != nil {
			return false, err
		}
		restart = true
	}
	old := n.read(lanLeases)
	var b strings.Builder
	for _, line := range strings.SplitAfter(old, "\n") {
		f := strings.Fields(line)
		if len(f) >= 3 {
			mac, ip := strings.ToLower(f[1]), f[2]
			if bound := byMAC[mac]; bound != "" && bound != ip {
				if lanLeaseValid(f[0], time.Now().Unix()) {
					n.ipMu.Lock()
					n.lastIP[mac] = lanIP{ip, time.Now()}
					n.ipMu.Unlock()
				}
				f[2] = bound
				line = strings.Join(f, " ") + "\n"
			} else if other := byIP[ip]; other != "" && other != mac {
				continue
			}
		}
		b.WriteString(line)
	}
	if b.String() != old {
		mode := os.FileMode(0644)
		if st, e := os.Stat(n.path(lanLeases)); e == nil {
			mode = st.Mode().Perm()
		}
		if err := t.write(n.path(lanLeases), b.String(), mode); err != nil {
			return restart, err
		}
		restart = true
	}
	return restart, n.reloadDHCP(restart)
}
func (n *vpnNetwork) savePolicies(p vpnMap, kick string) vpnMap {
	clients := vpnRows(p["clients"])
	if _, err := lanOwners(clients); err != nil {
		return vpnError(err)
	}
	disk := maps.Clone(p)
	delete(disk, "ui_meta")
	var t vpnTxn
	if err := t.write(n.path(vpnPolicies), vpnJSON(disk), 0600); err != nil {
		return vpnError(err)
	}
	n.ipMu.Lock()
	oldIPs := maps.Clone(n.lastIP)
	n.ipMu.Unlock()
	restart, err := n.syncDHCP(&t, clients)
	stage := "DHCP 同步"
	notice := ""
	if err == nil {
		stage = "VPN 分流"
		if len(n.sources()) > 0 || n.hasOverlay(n.overlay()) {
			live := n.activeProfile() == "mihomo"
			result := n.mergeLocked(live)
			if !vpnTruthy(result["ok"]) {
				err = errors.New(vpnStr(result["error"]))
			}
			notice = vpnStr(result["msg"])
			if !live {
				notice = "当前使用其他配置，切换到融合配置后生效"
			}
		} else {
			notice = "暂无订阅，添加后应用分流"
		}
	}
	if err != nil {
		rollback := t.finish(true)
		n.ipMu.Lock()
		n.lastIP = oldIPs
		n.ipMu.Unlock()
		if len(t.files) > 1 {
			rollback = errors.Join(rollback, n.reloadDHCP(restart))
		}
		msg := stage + "失败：" + err.Error()
		if rollback != nil {
			msg += "，回退未完成：" + rollback.Error()
		}
		old, _ := n.lanPolicies()
		n.invalidateStations()
		return vpnMap{"ok": 0, "stage": stage, "error": msg, "policies": old}
	}
	_ = t.finish(false)
	if kick != "" {
		if _, e := n.cmd(3, "iw", "dev", "wlan0", "station", "del", kick); e != nil {
			notice += " 请手动重新连接终端以更新租约"
		}
	}
	return vpnMap{"ok": 1, "notice": strings.TrimSpace(notice)}
}

func (n *vpnNetwork) editPolicy(q vpnMap, remove bool) vpnMap {
	p, err := n.lanPolicies()
	if err != nil {
		return vpnError(err)
	}
	clients := vpnRows(p["clients"])
	mac, ip, name, id := strings.ToLower(vpnStr(q["mac"])), vpnStr(q["ip"]), vpnStr(q["name"]), vpnStr(q["policy_id"])
	key := lanKey(q)
	idx := -1
	for i, c := range clients {
		if id != "" && id == vpnStr(c["policy_id"]) || id == "" && key == lanKey(c) {
			if idx >= 0 {
				return vpnError("未找到唯一匹配的终端策略，请刷新后重试")
			}
			idx = i
		}
	}
	if (id != "" || remove) && idx < 0 {
		return vpnError("原策略不存在，请刷新列表")
	}
	msg, kick := "", ""
	if remove {
		clients = slices.Delete(clients, idx, idx+1)
		msg = fmt.Sprintf("已移除该设备的固定 IP 与分流绑定（恢复默认策略组：%s）", p["default_group"])
	} else {
		if mac == "" && ip == "" {
			return vpnError("MAC 地址与 IP 地址不能同时为空")
		}
		if mac != "" && !lanMAC(mac) {
			return vpnError("MAC 地址格式无效")
		}
		if ip != "" {
			prefix, gw := n.lanSubnet()
			addr, err := netip.ParseAddr(ip)
			if err != nil || !addr.Is4() || !strings.HasPrefix(ip, prefix) || ip == gw || addr.As4()[3] == 0 || addr.As4()[3] == 255 {
				return vpnError("请输入本地网段内的有效终端 IPv4 地址")
			}
		}
		allowed := vpnStrings(n.overlay()["allowed_groups"])
		group := vpnOr(vpnStr(q["group"]), vpnStr(p["default_group"]))
		if vpnStr(q["group"]) == "" && len(allowed) > 0 {
			group = allowed[0]
		}
		valid := func(g string) bool {
			return vpnValidGroup(g) && utf8.RuneCountInString(g) <= 64 && strings.IndexFunc(g, unicode.IsControl) < 0 && (len(allowed) == 0 || slices.Contains(allowed, g))
		}
		if !valid(group) {
			return vpnError("无效的策略组名称")
		}
		if def := vpnStr(q["default_group"]); def != "" {
			if !valid(def) {
				return vpnError("无效的默认策略组")
			}
			p["default_group"] = def
		}
		if idx < 0 {
			var token [12]byte
			rand.Read(token[:])
			suffix := strings.ReplaceAll(mac, ":", "")
			if ip != "" {
				suffix = ip[strings.LastIndex(ip, ".")+1:]
			} else {
				suffix = suffix[len(suffix)-4:]
			}
			idx = len(clients)
			clients = append(clients, vpnMap{"policy_id": fmt.Sprintf("%x", token), "name": "终端-" + suffix})
		}
		c := clients[idx]
		c["mac"] = mac
		c["group"] = group
		c["updated"] = vpnDate(time.Now().Unix())
		if name != "" {
			c["name"] = name
		}
		_, hasIP := q["ip"]
		if ip != "" {
			c["ip"] = ip
		} else if hasIP || id != "" {
			delete(c, "ip")
		}
		c["static_dhcp"] = mac != "" && ip != "" && (q["static_dhcp"] == nil || vpnTruthy(q["static_dhcp"]))
		if vpnTruthy(q["reconnect"]) {
			kick = mac
		}
		msg = fmt.Sprintf("已保存：%s -> %s [%s] ", vpnOr(name, mac, ip), vpnOr(ip, "动态IP"), group)
	}
	p["clients"] = clients
	result := n.savePolicies(p, kick)
	if !vpnTruthy(result["ok"]) {
		return result
	}
	out := n.lanPayload(true)
	out["msg"] = strings.TrimSpace(msg + vpnStr(result["notice"]))
	if remove {
		out["removed"] = 1
	}
	return out
}
