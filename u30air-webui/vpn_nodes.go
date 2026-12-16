package main

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
)

func (n *vpnNetwork) profileID(id string) string {
	if id == "" {
		return "mihomo"
	}
	for _, spec := range vpnObj(n.overlay()["sources"]) {
		if vpnObj(spec)["id"] == id {
			return "mihomo"
		}
	}
	if sources := n.sources(); len(sources) > 1 || !vpnIDPattern.MatchString(id) {
		for _, s := range sources {
			if s.id == id {
				return "mihomo"
			}
		}
	}
	return id
}
func (n *vpnNetwork) profileText(id string) string {
	if !vpnIDPattern.MatchString(id) {
		return ""
	}
	if n.live(id) {
		if data := n.read(vpnRuntime); data != "" {
			return data
		}
	}
	return n.read(vpnProfiles + "/" + id + "/config.yaml")
}
func (n *vpnNetwork) live(id string) bool {
	active := n.activeProfile()
	return n.enabled() && (id == active || active == "" && id == "mihomo")
}
func (n *vpnNetwork) overlayPending() bool {
	ov := n.overlay()
	specs := vpnObj(ov["sources"])
	if len(specs) == 0 || !n.hasOverlay(ov) {
		return false
	}
	data := n.read(vpnMerged + "/config.yaml")
	for _, key := range []string{"home", "direct", "backup"} {
		spec := vpnObj(specs[key])
		id := vpnStr(spec["id"])
		if key == "backup" && (!vpnIDPattern.MatchString(id) || !vpnExists(n.path(vpnProfiles+"/"+id+"/config.yaml"))) {
			continue
		}
		if name := vpnStr(spec["group"]); name != "" && !strings.Contains(data, name) {
			return true
		}
	}
	return false
}
func (n *vpnNetwork) uiMeta(groups []string) vpnMap {
	ov := n.overlay()
	ui := vpnObj(ov["ui"])
	if len(groups) == 0 {
		for _, g := range vpnParseYAML(n.profileText("mihomo")).groups {
			groups = append(groups, g.name)
		}
	}
	def := vpnStr(ov["default_group"])
	if def == "" {
		def = "PROXY"
		if len(groups) > 0 {
			def = groups[0]
		}
		for _, g := range groups {
			if slices.Contains([]string{"PROXY", "节点选择", "默认代理"}, g) {
				def = g
				break
			}
		}
	}
	quick := vpnStrings(ov["allowed_groups"])
	if len(groups) == 0 && len(quick) == 0 && def != "DIRECT" {
		quick = append(quick, def)
	}
	for _, name := range groups {
		if !slices.Contains(quick, name) {
			idx := slices.Index(quick, "DIRECT")
			if idx < 0 {
				idx = len(quick)
			}
			quick = slices.Insert(quick, idx, name)
		}
	}
	if !slices.Contains(quick, "DIRECT") {
		quick = append(quick, "DIRECT")
	}
	m := vpnMap{"overlay_active": ov != nil, "default_group": def, "quick_groups": quick, "group_icons": obj(ov["group_icons"]), "group_subtitles": obj(ov["group_subtitles"])}
	for _, k := range []string{"lan_title", "lan_default_badge", "vpn_subtitle", "profile_label"} {
		m[k] = vpnStr(ui[k])
	}
	return m
}

var vpnProtocolLabels = map[string]string{"hysteria2": "hy2", "hysteria": "hy", "shadowsocks": "ss", "shadowsocksr": "ssr", "wireguard": "wg", "rejectdrop": "reject", "selector": "select", "url-test": "urltest", "loadbalance": "lb", "load-balance": "lb"}

func vpnNode(name string, fields map[string]string, live vpnMap) vpnMap {
	cur := vpnObj(live[name])
	kind := "select"
	if fields != nil {
		kind = vpnOr(fields["type"], "vless")
	} else if name == "DIRECT" || name == "REJECT" {
		kind = name
	}
	key := strings.ToLower(vpnOr(vpnStr(cur["type"]), kind))
	proto := vpnOr(vpnProtocolLabels[key], key)
	history := vpnRows(cur["history"])
	var delay any
	if len(history) > 0 {
		if v := vpnInt(history[len(history)-1]["delay"]); v > 0 {
			delay = v
		}
	}
	udp, xudp := vpnTruthy(cur["udp"]), vpnTruthy(cur["xudp"])
	if len(cur) == 0 {
		udp = vpnTruthy(fields["udp"]) || slices.Contains([]string{"tuic", "hy2", "hy", "wg", "direct"}, proto)
	} else {
		for i := 0; i < 3 && !udp && !xudp && cur["now"] != nil; i++ {
			cur = vpnObj(live[vpnStr(cur["now"])])
			udp = vpnTruthy(cur["udp"])
			xudp = vpnTruthy(cur["xudp"])
		}
	}
	cap, label := "", proto
	if xudp {
		cap = "xudp"
	} else if udp {
		cap = "udp"
	}
	if cap != "" {
		label += " / " + cap
	}
	return vpnMap{"name": name, "type": proto, "udp": udp, "xudp": xudp, "udp_cap": cap, "type_label": label, "delay": delay, "tested": len(history) > 0}
}
func (n *vpnNetwork) liveProxies() vpnMap {
	if code, data := n.controller("GET", "/proxies", nil, 1500*time.Millisecond); code == 200 {
		return vpnObj(data["proxies"])
	}
	return nil
}
func (n *vpnNetwork) nodes(id string) vpnMap {
	id = n.profileID(id)
	if !vpnIDPattern.MatchString(id) {
		return vpnError("无效的 profile 标识")
	}
	raw := n.profileText(id)
	pending := id == "mihomo" && (n.overlayPending() || !vpnExists(n.path(vpnMerged+"/config.yaml")) && len(n.sources()) > 0)
	if raw == "" {
		msg := "当前配置没有可显示的 Mihomo 节点"
		if pending {
			msg = "请在订阅管理中刷新并生成融合配置"
		}
		return vpnMap{"ok": 0, "merge_pending": pending, "error": msg, "groups": []vpnMap{}, "ui_meta": n.uiMeta(nil)}
	}
	d := vpnParseYAML(raw)
	saved := vpnReadMap(n.path(vpnProfiles + "/" + id + "/panel-selection.json"))
	var live vpnMap
	if n.live(id) {
		live = n.liveProxies()
	}
	proxies := map[string]map[string]string{}
	all := []string{}
	for _, item := range d.proxies {
		all = append(all, item.name)
		proxies[item.name] = item.fields
	}
	if len(d.groups) == 0 && len(all) > 0 {
		d.groups = []vpnItem{{name: "PROXY", nodes: all}}
	}
	groups := []vpnMap{}
	names := []string{}
	for _, g := range d.groups {
		nodes := []vpnMap{}
		if len(g.nodes) == 0 {
			g.nodes = vpnStrings(vpnObj(live[g.name])["all"])
		}
		for _, name := range g.nodes {
			nodes = append(nodes, vpnNode(name, proxies[name], live))
		}
		actual := vpnObj(live[g.name])["now"]
		selected := vpnOr(vpnStr(actual), vpnStr(saved[g.name]))
		if selected == "" && len(g.nodes) > 0 {
			selected = g.nodes[0]
		}
		groups = append(groups, vpnMap{"name": g.name, "nodes": nodes, "actual": actual, "selected": selected})
		names = append(names, g.name)
	}
	meta := n.uiMeta(names)
	policies, err := n.lanPolicies()
	if err != nil {
		return vpnError(err)
	}
	policies["ui_meta"] = meta
	return vpnMap{"ok": 1, "id": id, "merge_pending": pending, "groups": groups, "policies": policies, "ui_meta": meta}
}
func (n *vpnNetwork) selectNode(id, group, node string) vpnMap {
	id = n.profileID(id)
	if !vpnIDPattern.MatchString(id) || group == "" || node == "" || strings.ContainsAny(group+node, "\r\n\x00") {
		return vpnError("无效的配置、策略组或节点名称")
	}
	dir := vpnProfiles + "/" + id
	saved, err := readJSONObject(n.path(dir + "/panel-selection.json"))
	if err != nil {
		return vpnError("节点选择记录读取失败，已保留原文件")
	}
	saved[group] = node
	live := n.live(id)
	paths := []string{dir + "/config.yaml"}
	if live {
		paths = append(paths, vpnRuntime)
	}
	files := map[string]string{dir + "/panel-selection.json": vpnJSON(saved)}
	matched := false
	for _, path := range paths {
		raw := n.read(path)
		if raw == "" {
			continue
		}
		d := vpnParseYAML(raw)
		if len(d.groups) == 0 {
			continue
		}
		text, err := d.selectNode(group, node)
		if err != nil {
			return vpnError(err)
		}
		files[path] = text
		matched = true
	}
	if !matched {
		if !live || !slices.Contains(vpnStrings(vpnObj(n.liveProxies()[group])["all"]), node) {
			return vpnError("未能确认节点归属")
		}
	}
	var t vpnTxn
	for path, data := range files {
		if err := t.write(n.path(path), data, 0600); err != nil {
			return vpnMap{"ok": 0, "saved": false, "applied": false, "error": "保存节点失败：" + errors.Join(err, t.finish(true)).Error()}
		}
	}
	_ = t.finish(false)
	msg := ""
	if live {
		code, _ := n.controller("PUT", "/proxies/"+url.PathEscape(group), vpnMap{"name": node}, 2500*time.Millisecond)
		if code >= 400 && code < 500 {
			msg = fmt.Sprintf("Mihomo 拒绝切换 (HTTP %d)", code)
		} else if code != 200 && code != 204 {
			if err := n.restart("", true); err != nil {
				msg = err.Error()
			}
		}
	} else if !n.enabled() {
		msg = "VPN 已关闭，开启后生效"
	} else {
		msg = "切换到此配置后生效"
	}
	out := n.nodes(id)
	actual := ""
	for _, g := range vpnRows(out["groups"]) {
		if g["name"] == group {
			actual = vpnStr(g["actual"])
			break
		}
	}
	applied := msg == "" && actual == node
	if !applied {
		msg = vpnOr(msg, "未确认切换成功")
		if actual != "" {
			msg += "，实际节点：" + actual
		}
		out["error"] = "已保存选择，" + msg
	}
	out["ok"] = vpnOK(applied)
	out["applied"] = applied
	out["actual"] = actual
	out["saved"] = true
	return out
}
func (n *vpnNetwork) delay(id, node string) vpnMap {
	id = n.profileID(id)
	if node == "" || !vpnIDPattern.MatchString(id) {
		return vpnError("无效的节点或配置标识")
	}
	if node == "DIRECT" {
		return vpnMap{"ok": 1, "delay": 1}
	}
	if node == "REJECT" {
		return vpnMap{"ok": 1, "delay": nil}
	}
	if n.live(id) {
		for _, target := range []string{"http://cp.cloudflare.com/generate_204", "https://www.gstatic.com/generate_204"} {
			path := "/proxies/" + url.PathEscape(node) + "/delay?timeout=3000&url=" + url.QueryEscape(target)
			code, data := n.controller("GET", path, nil, 3500*time.Millisecond)
			if code == 200 && vpnInt(data["delay"]) > 0 {
				return vpnMap{"ok": 1, "delay": data["delay"]}
			}
		}
	}
	for _, p := range vpnParseYAML(n.profileText(id)).proxies {
		if p.name != node || p.fields["server"] == "" {
			continue
		}
		start := time.Now()
		d := &net.Dialer{Timeout: 2500 * time.Millisecond}
		vpnMark(d)
		conn, e := d.Dial("tcp", net.JoinHostPort(p.fields["server"], vpnOr(p.fields["port"], "443")))
		if e == nil {
			conn.Close()
			return vpnMap{"ok": 1, "delay": max(1, time.Since(start).Milliseconds())}
		}
		break
	}
	return vpnMap{"ok": 1, "delay": nil, "error": "节点连接超时"}
}
func (n *vpnNetwork) tailscaleInstalled() bool {
	for _, path := range []string{"/usr/bin/tailscale", "/usr/sbin/tailscaled", "/bin/tailscale"} {
		if vpnExists(n.path(path)) {
			return true
		}
	}
	return false
}
func (n *vpnNetwork) tailscale() vpnMap {
	result := vpnMap{"ok": 1, "installed": n.tailscaleInstalled(), "running": false, "ip": ""}
	if result["installed"] == true {
		state, _ := n.cmd(2, "systemctl", "is-active", "tailscaled.service")
		if state == "active" {
			result["running"] = true
			addrs, _ := n.cmd(2, "ip", "-4", "addr", "show", "tailscale0")
			for _, f := range strings.Fields(addrs) {
				if ip, _, e := net.ParseCIDR(f); e == nil && ip.To4() != nil {
					result["ip"] = ip.String()
					break
				}
			}
		}
	}
	return result
}
func (n *vpnNetwork) setLogs(level string) vpnMap {
	if !slices.Contains([]string{"silent", "error", "warning", "info", "debug"}, level) {
		level = "warning"
	}
	paths := []string{vpnRuntime}
	entries, err := os.ReadDir(n.path(vpnProfiles))
	if err != nil && !os.IsNotExist(err) {
		return vpnError(err)
	}
	for _, entry := range entries {
		if entry.IsDir() && !vpnExists(n.path(vpnSubscriptions+"/"+entry.Name()+"/url")) {
			paths = append(paths, vpnProfiles+"/"+entry.Name()+"/config.yaml")
		}
	}
	rx := regexp.MustCompile("(?m)^log-level:[ \\t]*[^\\r\\n]*")
	var t vpnTxn
	for _, path := range paths {
		raw, e := os.ReadFile(n.path(path))
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return vpnError(errors.Join(e, t.finish(true)))
		}
		updated := "log-level: " + level + "\n" + string(raw)
		if rx.Match(raw) {
			updated = rx.ReplaceAllString(string(raw), "log-level: "+level)
		}
		if updated != string(raw) {
			if e = t.write(n.path(path), updated, 0600); e != nil {
				return vpnError(errors.Join(e, t.finish(true)))
			}
		}
	}
	_ = t.finish(false)
	return vpnMap{"ok": 1}
}
