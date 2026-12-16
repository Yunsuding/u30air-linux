package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"
	"unicode/utf16"
)

type vpnSource struct{ id, name, group, url, interval, updated string }

func (n *vpnNetwork) sources() []vpnSource {
	return n.sourcesWith(nil)
}

// A refresh must plan against the proposed subscriptions before replacing any
// files. Keep the same directory order and legacy fallback as a disk-only merge.
func (n *vpnNetwork) sourcesWith(pending map[string]vpnPending) []vpnSource {
	var out []vpnSource
	for _, root := range []string{vpnSubscriptions, vpnProfiles} {
		entries, _ := os.ReadDir(n.path(root))
		for _, e := range entries {
			id := e.Name()
			if _, replaced := pending[id]; replaced {
				continue
			}
			if !e.IsDir() || !vpnIDPattern.MatchString(id) && !(root == vpnSubscriptions && vpnSubID.MatchString(id)) {
				continue
			}
			path := root + "/" + id
			meta := n.meta(path + "/meta")
			name := vpnOr(meta["NAME"], id)
			source := vpnSource{id, name, vpnOr(meta["GROUP"], name), "", vpnOr(meta["INTERVAL"], "24"), meta["UPDATED"]}
			if root == vpnSubscriptions {
				source.url = strings.TrimSpace(n.read(path + "/url"))
			} else {
				if (id == "mihomo" && meta["SOURCE"] == "merged") || !vpnExists(n.path(path+"/config.yaml")) {
					continue
				}
				source.interval = "0"
				if id == "mihomo" {
					source.group = vpnOr(meta["GROUP"], "PROXY")
				}
			}
			out = append(out, source)
		}
		if len(pending) > 0 {
			for _, p := range pending {
				out = append(out, p.s)
			}
			slices.SortFunc(out, func(a, b vpnSource) int { return strings.Compare(a.id, b.id) })
		}
		if len(out) > 0 {
			break
		}
	}
	return out
}
func (n *vpnNetwork) inputDigest() string {
	ids := [][3]string{}
	for _, s := range n.sources() {
		ids = append(ids, [3]string{s.id, s.name, s.group})
	}
	// Keep the existing INPUT_SHA256 across upgrades and downgrades. The
	// original writer sorted keys, escaped non-ASCII, and spaced separators.
	inputs := M{"sources": ids, "overlay": vpnReadMap(n.path(n.panel + "/vpn_overlay.json")), "policies": vpnReadMap(n.path(vpnPolicies))}
	var raw, canonical bytes.Buffer
	encoder := json.NewEncoder(&raw)
	encoder.SetEscapeHTML(false)
	_ = encoder.Encode(inputs)
	quoted, escape := false, false
	for _, c := range strings.TrimSpace(raw.String()) {
		if c >= 127 {
			if c <= 0xffff {
				fmt.Fprintf(&canonical, "\\u%04x", c)
			} else {
				hi, lo := utf16.EncodeRune(c)
				fmt.Fprintf(&canonical, "\\u%04x\\u%04x", hi, lo)
			}
			continue
		}
		canonical.WriteRune(c)
		switch {
		case escape:
			escape = false
		case c == '\\':
			escape = true
		case c == '"':
			quoted = !quoted
		case !quoted && (c == ',' || c == ':'):
			canonical.WriteByte(' ')
		}
	}
	return vpnSHA(canonical.Bytes())
}
func (n *vpnNetwork) hasOverlay(ov vpnMap) bool {
	return n.hasOverlayWith(ov, nil)
}

func (n *vpnNetwork) hasOverlayWith(ov vpnMap, pending map[string]vpnPending) bool {
	for _, role := range []string{"home", "direct", "backup"} {
		id := vpnStr(vpnObj(vpnObj(ov["sources"])[role])["id"])
		if vpnIDPattern.MatchString(id) && (pending[id].text != "" || vpnExists(n.path(vpnProfiles+"/"+id+"/config.yaml"))) {
			return true
		}
	}
	return false
}
func vpnBackupRank(p vpnItem) int {
	region := 6
	name := strings.ToUpper(p.name)
	for i, words := range [][]string{{"香港", "HK"}, {"日本", "JP"}, {"新加坡", "SG"}, {"台湾", "TW"}, {"美国", "洛杉矶", "硅谷", "西雅图", "圣何塞"}, {"泰国"}} {
		if slices.ContainsFunc(words, func(w string) bool { return strings.Contains(name, w) }) {
			region = i
			break
		}
	}
	typ := strings.ToLower(p.fields["type"])
	modern := map[string]int{"vless": 0, "hysteria2": 1, "hy2": 1, "tuic": 2}
	if tie, ok := modern[typ]; ok {
		return 10*region + tie
	}
	tls := p.fields["port"] == "443"
	tier := 5
	switch {
	case strings.Contains(name, "[CM]"):
		tier = 1
	case tls && typ == "socks5":
		tier = 2
	case tls && region <= 3:
		tier = 3
	case tls && region == 4:
		tier = 4
	}
	return 100*tier + 10*region + vpnOK(tier == 5 && typ != "socks5")
}

type vpnGroup struct {
	name  string
	nodes []string
	count int
}
type vpnPlan struct {
	groups                []vpnGroup
	proxyLines, baseRules []string
	used                  map[string]bool
	selections            vpnMap
	overlay               vpnMap
	legacySource          string
}

func (p *vpnPlan) addSource(doc vpnDocument, group, role string, spec vpnMap) {
	var first, rest []string
	if role == "backup" {
		slices.SortStableFunc(doc.proxies, func(a, b vpnItem) int { return vpnBackupRank(a) - vpnBackupRank(b) })
	} else {
		p.baseRules = append(p.baseRules, doc.rules...)
	}
	for _, item := range doc.proxies {
		name := item.name
		if role == "backup" {
			if prefix, _ := spec["prefix"].(string); prefix != "" && !strings.HasPrefix(name, prefix) {
				name = prefix + name
			}
		} else if p.used[name] {
			name += " (" + vpnOr(vpnStr(spec["dup_suffix"]), group) + ")"
		}
		base := name
		for i := 2; p.used[name]; i++ {
			name = fmt.Sprintf("%s (%d)", base, i)
		}
		if item.name != name {
			item.replace("name", vpnQuote(name))
		}
		p.used[name] = true
		p.proxyLines = append(p.proxyLines, item.raw...)
		if role != "home" && role != "backup" && item.fields["port"] == "443" && item.fields["ip-version"] != "ipv6" && !strings.Contains(item.fields["server"], ":") {
			first = append(first, name)
		} else {
			rest = append(rest, name)
		}
	}
	if role == "direct" && len(p.groups) > 0 {
		keys := vpnStrings(spec["include_home_keywords"])
		for _, name := range p.groups[0].nodes {
			if name != "DIRECT" && slices.ContainsFunc(keys, func(k string) bool { return strings.Contains(name, k) }) {
				first = append(first, name)
			}
		}
	}
	nodes := append(first, rest...)
	p.groups = append(p.groups, vpnGroup{group, nodes, len(nodes)})
}
func (p *vpnPlan) order() {
	for i := range p.groups {
		g := &p.groups[i]
		if g.count == 0 {
			for _, other := range p.groups {
				if other.count > 0 && other.name != g.name && !slices.Contains(g.nodes, other.name) {
					g.nodes = slices.Insert(g.nodes, 0, other.name)
					break
				}
			}
		}
		g.nodes = append(g.nodes, "DIRECT")
		selected := vpnStr(p.selections[g.name])
		var prefer [][]string
		if p.overlay != nil && i <= 1 {
			role := []string{"home", "direct"}[i]
			spec := vpnObj(vpnObj(p.overlay["sources"])[role])
			if slices.Contains(vpnStrings(spec["avoid_exact"]), selected) {
				selected = ""
			}
			if keys := vpnStrings(spec["preferred_all"]); len(keys) > 0 {
				prefer = append(prefer, keys)
			}
			chains, _ := spec["preferred_chains"].([]any)
			for _, c := range chains {
				if keys := vpnStrings(c); len(keys) > 0 {
					prefer = append(prefer, keys)
				}
			}
		}
		if !slices.Contains(g.nodes, selected) {
			selected = g.nodes[0]
			for _, keys := range prefer {
				idx := slices.IndexFunc(g.nodes, func(name string) bool {
					return !slices.ContainsFunc(keys, func(key string) bool { return !strings.Contains(name, key) })
				})
				if idx >= 0 {
					selected = g.nodes[idx]
					break
				}
			}
		}
		p.selections[g.name] = selected
		g.nodes = vpnNodeFirst(g.nodes, selected)
	}
}
func (n *vpnNetwork) plan(pending map[string]vpnPending) (vpnPlan, error) {
	saved, err := readJSONObject(n.path(vpnMerged + "/panel-selection.json"))
	if err != nil {
		return vpnPlan{}, fmt.Errorf("节点选择记录读取失败，已保留原文件")
	}
	p := vpnPlan{used: map[string]bool{"DIRECT": true, "REJECT": true}, selections: saved}
	ov := n.overlay()
	specs := vpnObj(ov["sources"])
	sources := n.sourcesWith(pending)
	sourceText := func(id string) string {
		if text := pending[id].text; text != "" {
			return text
		}
		return n.read(vpnProfiles + "/" + id + "/config.yaml")
	}
	exclude := map[string]bool{}
	if len(specs) > 0 && (n.hasOverlayWith(ov, pending) || len(sources) == 0 || vpnExists(n.path(vpnMerged+"/config.yaml"))) {
		p.overlay = ov
		for i, role := range []string{"home", "direct", "backup"} {
			spec := vpnObj(specs[role])
			id := vpnOr(vpnStr(spec["id"]), []string{"sub", "att", ""}[i])
			if id == "" {
				continue
			}
			if !vpnIDPattern.MatchString(id) || id == "mihomo" {
				return p, fmt.Errorf("无效的叠加配置标识")
			}
			exclude[id] = true
			group := vpnOr(vpnStr(spec["group"]), id)
			text := sourceText(id)
			if role == "home" && text == "" && !vpnExists(n.path(vpnProfiles+"/"+id+"/config.yaml")) && n.meta(vpnMerged + "/meta")["SOURCE"] != "merged" {
				old := n.read(vpnMerged + "/config.yaml")
				if old != "" && !strings.Contains(old, group) {
					text = old
					p.legacySource = id
				}
			}
			doc := vpnParseYAML(text)
			if err := doc.validateProxies(); err != nil {
				return p, err
			}
			if role == "backup" && len(doc.proxies) == 0 {
				delete(p.selections, group)
				continue
			}
			if !vpnValidGroup(group) || p.used[group] {
				return p, fmt.Errorf("重复或无效的策略组 %s", group)
			}
			p.used[group] = true
			p.addSource(doc, group, role, spec)
			if role == "backup" && vpnObj(specs["direct"])["include_backup_group"] != false {
				p.groups[1].nodes = append(p.groups[1].nodes, group)
			}
		}
		exclude["mihomo"] = true
	}
	for _, s := range sources {
		if exclude[s.id] {
			continue
		}
		doc := vpnParseYAML(sourceText(s.id))
		if err := doc.validateProxies(); err != nil {
			return p, err
		}
		if len(doc.proxies) == 0 {
			continue
		}
		group := s.group
		if s.id == "mihomo" && s.url == "" {
			p.legacySource = "mihomo-legacy"
			for i := 2; vpnExists(n.path(vpnProfiles + "/" + p.legacySource)); i++ {
				p.legacySource = fmt.Sprintf("mihomo-legacy-%d", i)
			}
		}
		for p.used[group] {
			group += "-" + s.id
		}
		if !vpnValidGroup(group) {
			return p, fmt.Errorf("无效的策略组 %s", group)
		}
		p.used[group] = true
		p.addSource(doc, group, "", nil)
	}
	if len(p.proxyLines) == 0 {
		return p, fmt.Errorf("未找到可用的订阅节点数据，请先添加订阅")
	}
	p.order()
	return p, nil
}
func vpnValidGroup(name string) bool { return name != "" && !strings.ContainsAny(name, ",\n\r\x00") }

var vpnProbeHosts = [][]string{{"checkip.amazonaws.com", "api64.ipify.org"}, {"ipv4.icanhazip.com", "ident.me"}, {"v4.ident.me", "ifconfig.me"}}

func (n *vpnNetwork) rules(p vpnPlan) ([]string, string, int, error) {
	policies, err := n.lanPolicies()
	if err != nil {
		return nil, "", 0, err
	}
	groupNames := []string{}
	for _, g := range p.groups {
		groupNames = append(groupNames, g.name)
	}
	def := vpnStr(policies["default_group"])
	fallback := groupNames[0]
	if p.overlay != nil {
		fallback = vpnOr(vpnStr(p.overlay["default_group"]), groupNames[min(1, len(groupNames)-1)])
		if !slices.Contains(groupNames, fallback) {
			fallback = groupNames[0]
		}
	}
	if def != "DIRECT" && !slices.Contains(groupNames, def) {
		def = fallback
	}
	target := def
	if def == "DIRECT" {
		target = fallback
	}
	var extraProxy []string
	for _, dom := range vpnStrings(p.overlay["extra_proxy_domains"]) {
		if vpnValidGroup(dom) && vpnValidGroup(target) {
			rule := "DOMAIN-SUFFIX," + dom + "," + target
			if !slices.Contains(extraProxy, rule) {
				extraProxy = append(extraProxy, rule)
			}
		}
	}
	subnet, _ := n.lanSubnet()
	sysDirect := []string{"IP-CIDR," + subnet + "0/24,DIRECT,no-resolve"}
	if p.overlay != nil || n.tailscaleInstalled() {
		sysDirect = append(sysDirect, "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve", "PROCESS-NAME,tailscaled,DIRECT", "PROCESS-NAME,tailscale,DIRECT", "DST-PORT,3478,DIRECT", "DOMAIN-SUFFIX,tailscale.com,DIRECT", "DOMAIN-SUFFIX,tailscale.io,DIRECT", "DOMAIN-SUFFIX,tailscale.net,DIRECT")
	}
	for _, dom := range vpnStrings(p.overlay["extra_direct_domains"]) {
		if vpnValidGroup(dom) {
			sysDirect = append(sysDirect, "DOMAIN-SUFFIX,"+dom+",DIRECT")
		}
	}
	var probeRules, baseDirect, proxy, reject, clientDirect, clientProxy []string
	for i, group := range groupNames[:min(len(groupNames), 3)] {
		for _, host := range vpnProbeHosts[i] {
			probeRules = append(probeRules, "DOMAIN,"+host+","+group)
		}
	}
	seen := map[string]bool{}
	for _, r := range p.baseRules {
		parts := vpnFields(r, ',')
		if len(parts) < 3 || slices.Contains([]string{"MATCH", "RULE-SET", "SUB-RULE"}, strings.ToUpper(parts[0])) {
			continue
		}
		action := strings.ToUpper(parts[2])
		switch action {
		case "DIRECT", "REJECT", "REJECT-DROP":
		case "PROXY":
			parts[2] = target
		default:
			if p.overlay != nil {
				rawAction := parts[2]
				switch {
				case strings.Contains(rawAction, "广告拦截") || strings.Contains(rawAction, "全球拦截"):
					action = "REJECT"
					parts[2] = "REJECT"
				case rawAction == "直连" || ((strings.Contains(rawAction, "全球直连") || strings.Contains(rawAction, "国内")) && !strings.Contains(rawAction, "代理")):
					action = "DIRECT"
					parts[2] = "DIRECT"
				case strings.Contains(rawAction, "节点选择") || strings.Contains(rawAction, "国外") || strings.Contains(rawAction, "代理") || strings.Contains(rawAction, "手动") || strings.Contains(rawAction, "自动") || strings.Contains(rawAction, "选择"):
					action = "PROXY"
					parts[2] = target
				default:
					continue
				}
			} else {
				parts[2] = target
			}
		}
		switch strings.ToUpper(parts[0]) {
		case "GEOIP", "IP-CIDR", "IP-CIDR6":
			if action != "REJECT" && action != "REJECT-DROP" && !slices.ContainsFunc(parts[3:], func(opt string) bool { return strings.EqualFold(opt, "no-resolve") }) {
				parts = append(parts, "no-resolve")
			}
		}
		r = strings.Join(parts, ",")
		if seen[r] {
			continue
		}
		seen[r] = true
		switch action {
		case "DIRECT":
			baseDirect = append(baseDirect, r)
		case "REJECT", "REJECT-DROP":
			reject = append(reject, r)
		default:
			proxy = append(proxy, r)
		}
	}
	targets, err := n.lanTargets(vpnRows(policies["clients"]))
	if err != nil {
		return nil, "", 0, err
	}
	for _, t := range targets {
		group := vpnOr(t.group, def)
		if group != "DIRECT" && !slices.Contains(groupNames, group) {
			if p.overlay != nil {
				continue
			}
			group = def
		}
		rule := "SRC-IP-CIDR," + t.cidr + "," + group
		if group == "DIRECT" {
			clientDirect = append(clientDirect, rule)
		} else {
			clientProxy = append(clientProxy, rule)
		}
	}
	return slices.Concat(clientDirect, sysDirect, reject, extraProxy, probeRules, baseDirect, clientProxy, proxy, []string{"MATCH," + def}), def, len(clientDirect) + len(clientProxy), nil
}

func (n *vpnNetwork) render(p vpnPlan, rules []string) string {
	level := vpnStr(vpnReadMap(n.path(n.panel + "/log_policy.json"))["mihomo_log_level"])
	if !slices.Contains([]string{"silent", "error", "warning", "info"}, level) {
		level = "warning"
	}
	var b strings.Builder
	fmt.Fprintf(&b, "mixed-port: 7890\nredir-port: 7892\ntproxy-port: 7893\nallow-lan: true\nbind-address: '*'\nmode: rule\nlog-level: %s\nipv6: true\nunified-delay: true\ntcp-concurrent: true\ngeodata-mode: true\ngeodata-loader: memconservative\nproxies:\n", level)
	b.WriteString(strings.Join(p.proxyLines, "\n") + "\nproxy-groups:\n")
	for _, g := range p.groups {
		fmt.Fprintf(&b, "  - name: %s\n    type: select\n    proxies:\n", vpnQuote(g.name))
		for _, node := range g.nodes {
			fmt.Fprintf(&b, "    - %s\n", vpnQuote(node))
		}
	}
	b.WriteString("rules:\n")
	for _, rule := range rules {
		if strings.ContainsAny(rule, "#\r\n") || strings.Contains(rule, ": ") {
			rule = vpnQuote(rule)
		}
		b.WriteString("  - " + rule + "\n")
	}
	b.WriteString("sniffer:\n  enable: true\n  parse-pure-ip: true\n  override-destination: false\n  sniff:\n    HTTP:\n      ports: [80]\n      override-destination: false\n    TLS:\n      ports: [443, 8443]\n    QUIC:\n      ports: [443, 8443]\n")
	return b.String()
}
func (n *vpnNetwork) preflightMerged(yaml string) error {
	binary, _ := n.mihomoBinary()
	if binary == "" {
		return nil
	}
	f, err := os.CreateTemp(n.path(vpnBase), ".panel-check-*.yaml")
	if err != nil {
		return errors.New("无法创建融合配置预检文件")
	}
	defer os.Remove(f.Name())
	_, err = f.WriteString(yaml)
	if errors.Join(err, f.Close()) != nil {
		return errors.New("无法写入融合配置预检文件")
	}
	if n.testMihomoConfig(n.path(binary), f.Name()) != nil {
		// The engine's diagnostics can contain subscription credentials.
		return errors.New("Mihomo 融合配置预检失败，已保留原配置")
	}
	return nil
}

func (n *vpnNetwork) mergeLocked(live bool) vpnMap {
	return n.mergePending(live, nil, nil)
}

func (n *vpnNetwork) mergePending(live bool, pending map[string]vpnPending, persist func() error) vpnMap {
	p, err := n.plan(pending)
	if err != nil {
		return vpnMap{"ok": 0, "stage": "generate", "error": err.Error(), "applied": false}
	}
	rules, def, count, err := n.rules(p)
	if err != nil {
		return vpnMap{"ok": 0, "stage": "generate", "error": err.Error(), "applied": false}
	}
	yaml := n.render(p, rules)
	if err := n.preflightMerged(yaml); err != nil {
		return vpnMap{"ok": 0, "stage": "preflight", "error": err.Error(), "applied": false}
	}
	if persist != nil {
		if err := persist(); err != nil {
			return vpnError(err)
		}
	}
	groups := []vpnMap{}
	names := []string{}
	for _, g := range p.groups {
		groups = append(groups, vpnMap{"name": g.name, "count": g.count})
		names = append(names, g.name)
	}
	title := names[0]
	if len(names) > 1 {
		title = "自适应分流 (" + strings.Join(names, " + ") + ")"
	}
	if p.overlay != nil {
		title = "融合分流 (" + strings.Join(names, " + ") + ")"
		if len(names) == 3 {
			title = vpnOr(vpnStr(vpnObj(p.overlay["ui"])["profile_label"]), title)
		}
	}
	var migration vpnTxn
	if p.legacySource != "" {
		path := vpnProfiles + "/" + p.legacySource
		old, err := os.ReadFile(n.path(vpnMerged + "/config.yaml"))
		if err == nil {
			err = migration.replace(n.path(path+"/config.yaml"), 0600, bytes.NewReader(old))
		}
		if err == nil && p.overlay == nil {
			meta := n.meta(vpnMerged + "/meta")
			meta["GROUP"] = vpnOr(meta["GROUP"], "PROXY")
			meta["TYPE"] = "mihomo"
			err = migration.write(n.path(path+"/meta"), vpnKV(meta), 0600)
		}
		if err != nil {
			return vpnError(errors.Join(err, migration.finish(true)))
		}
	}
	result := n.saveMerged(yaml, title, p.selections, live)
	if err := migration.finish(!truth(result["ok"])); err != nil {
		return vpnError(err)
	}
	result["groups"] = groups
	result["default_group"] = def
	result["client_rules_count"] = count
	if p.overlay != nil {
		for i, key := range []string{"home_count", "direct_count", "backup_count"} {
			result[key] = 0
			if i < len(p.groups) {
				result[key] = p.groups[i].count
			}
		}
	}
	return result
}
func (n *vpnNetwork) saveMerged(yaml, title string, selection vpnMap, live bool) vpnMap {
	old := n.activeProfile()
	if live && old != "" && !vpnIDPattern.MatchString(old) {
		return vpnError("原活动配置标识无效")
	}
	enabled := live && n.enabled()
	meta := n.meta(vpnMerged + "/meta")
	meta["ADDED"] = vpnOr(meta["ADDED"], fmt.Sprint(time.Now().Unix()))
	meta["TYPE"] = "mihomo"
	meta["SOURCE"] = "merged"
	meta["NAME"] = title
	meta["INPUT_SHA256"] = n.inputDigest()
	var t vpnTxn
	files := [][2]string{{vpnMerged + "/config.yaml", yaml}, {vpnMerged + "/panel-selection.json", vpnJSON(selection)}, {vpnMerged + "/meta", vpnKV(meta)}}
	if live && old != "mihomo" {
		files = append(files, [2]string{vpnBase + "/active", "mihomo\n"})
	}
	for _, file := range files {
		if err := t.write(n.path(file[0]), file[1], 0600); err != nil {
			return vpnMap{"ok": 0, "stage": "persist", "applied": false, "error": "配置写盘失败：" + errors.Join(err, t.finish(true)).Error()}
		}
	}
	method := "offline"
	if live {
		method = "restart"
		if err := n.restart("mihomo", enabled); err != nil {
			rollback := t.finish(true)
			if rollback == nil && enabled {
				if (old == "" || old == "mihomo") && !vpnExists(n.path(vpnMerged+"/config.yaml")) {
					rollback = fmt.Errorf("无旧活动配置可重启")
				} else {
					rollback = n.restart(vpnOr(old, "mihomo"), n.isMihomo())
				}
			}
			msg := "配置应用失败：" + err.Error()
			if rollback != nil {
				msg += "，回退也失败：" + rollback.Error()
			} else {
				msg += "，已回退到旧配置"
			}
			return vpnMap{"ok": 0, "stage": "apply", "applied": false, "error": msg}
		}
	}
	_ = t.finish(false)
	result := vpnMap{"ok": 1, "applied": enabled, "apply_method": method}
	if live && !enabled {
		result["msg"] = "VPN 当前已关闭，新配置已保存，开启 VPN 后生效"
	}
	return result
}
