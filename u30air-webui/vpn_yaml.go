package main

import (
	"encoding/json"
	"fmt"
	"net"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// Keep the original proxy mapping (including unknown protocol options, quoted
// credentials and nested ALPN lists). Only read the fields needed by the panel.
type vpnItem struct {
	name       string
	fields     map[string]string
	raw        []string
	nodes      []string
	start, end int
}
type vpnDocument struct {
	lines           []string
	proxies, groups []vpnItem
	rules           []string
	unnamedProxy    bool
}

var vpnProtocol = regexp.MustCompile("^[a-zA-Z][a-zA-Z0-9_-]*$")
var vpnServerName = regexp.MustCompile(`^[[:alnum:]_-]+(\.[[:alnum:]_-]+)*\.?$`)

// Check the common endpoint fields even when no Mihomo executable is installed.
// Protocol-specific options remain intact for Mihomo's full configuration test.
func (d vpnDocument) validateProxies() error {
	if d.unnamedProxy {
		return fmt.Errorf("订阅节点缺少名称")
	}
	for i, p := range d.proxies {
		server, protocol := p.fields["server"], p.fields["type"]
		port, err := strconv.ParseUint(p.fields["port"], 10, 16)
		if strings.TrimSpace(p.name) == "" || !vpnProtocol.MatchString(protocol) || strings.EqualFold(protocol, "null") ||
			strings.EqualFold(server, "null") || len(server) > 253 || (net.ParseIP(server) == nil && !vpnServerName.MatchString(server)) ||
			err != nil || port == 0 {
			return fmt.Errorf("第 %d 个节点的 name、type、server 或 port 缺失或无效", i+1)
		}
	}
	return nil
}

func vpnQuote(s string) string { b, _ := json.Marshal(s); return string(b) }
func vpnScalar(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && s[0] == '\'' && s[len(s)-1] == '\'' {
		return strings.ReplaceAll(s[1:len(s)-1], "''", "'")
	}
	if strings.HasPrefix(s, "\"") {
		var v string
		if json.Unmarshal([]byte(s), &v) == nil {
			return v
		}
	}
	return s
}

// Split only outside quoted strings, flow sequences, maps and compound rules.
func vpnFields(s string, delimiter byte) []string {
	var quote byte
	var parts []string
	start, depth := 0, 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if quote != 0 {
			if c == '\\' && quote == '"' {
				i++
				continue
			}
			if c == quote {
				if c == '\'' && i+1 < len(s) && s[i+1] == '\'' {
					i++
					continue
				}
				quote = 0
			}
			continue
		}
		switch c {
		case '\'', '"':
			if i == 0 || strings.ContainsRune(" \t:[,{", rune(s[i-1])) {
				quote = c
			}
		case '[', '{', '(':
			depth++
		case ']', '}', ')':
			if depth > 0 {
				depth--
			}
		case '#':
			if i == 0 || s[i-1] == ' ' || s[i-1] == '\t' {
				return append(parts, strings.TrimSpace(s[start:i]))
			}
		default:
			if c == delimiter && depth == 0 {
				parts = append(parts, strings.TrimSpace(s[start:i]))
				start = i + 1
			}
		}
	}
	return append(parts, strings.TrimSpace(s[start:]))
}

func vpnIndent(s string) int { return len(s) - len(strings.TrimLeft(s, " \t")) }
func vpnSeq(s string) bool   { return s == "-" || strings.HasPrefix(s, "- ") }
func vpnSubYAML(text string) string {
	text = strings.TrimPrefix(strings.ReplaceAll(text, "\r\n", "\n"), "\ufeff")
	lines := strings.Split(strings.TrimSuffix(text, "\n"), "\n")
	shift, first := false, false
	for i, line := range lines {
		s := strings.TrimSpace(line)
		if s == "" || s[0] == '#' {
			continue
		}
		if vpnIndent(line) == 0 && !vpnSeq(s) && strings.Contains(s, ":") {
			first = true
			shift = false
			continue
		}
		if first {
			shift = vpnIndent(line) == 0 && vpnSeq(s)
			first = false
		}
		if shift {
			lines[i] = "  " + line
		}
	}
	return strings.Join(lines, "\n") + "\n"
}

func vpnParseYAML(text string) vpnDocument {
	d := vpnDocument{lines: strings.Split(vpnSubYAML(text), "\n")}
	section := ""
	for i := 0; i < len(d.lines); {
		line := d.lines[i]
		s := strings.TrimSpace(line)
		if s == "" || s[0] == '#' {
			i++
			continue
		}
		indent := vpnIndent(line)
		if indent == 0 && !vpnSeq(s) {
			key, _, _ := strings.Cut(s, ":")
			section = vpnScalar(key)
			i++
			continue
		}
		if !vpnSeq(s) {
			i++
			continue
		}
		if section == "rules" {
			rule := vpnScalar(vpnFields(s[1:], 0)[0])
			if rule != "" {
				d.rules = append(d.rules, rule)
			}
			i++
			continue
		}
		if section != "proxies" && section != "proxy-groups" {
			i++
			continue
		}
		item := vpnItem{start: i, fields: map[string]string{}}
		first := strings.TrimSpace(s[1:])
		item.raw = append(item.raw, strings.TrimRight("  - "+first, " "))
		i++
		subIndent := -1
		for i < len(d.lines) {
			line = d.lines[i]
			s = strings.TrimSpace(line)
			if s == "" || s[0] == '#' {
				i++
				continue
			}
			n := vpnIndent(line)
			if n <= indent {
				break
			}
			if subIndent < 0 {
				subIndent = n
			}
			extra := max(0, n-subIndent)
			if extra == 0 && vpnSeq(s) {
				extra = 2
			}
			item.raw = append(item.raw, strings.Repeat(" ", 4+extra)+s)
			i++
		}
		item.end = i
		item.readFields()
		if item.name == "" {
			if section == "proxies" {
				d.unnamedProxy = true
			}
			continue
		}
		if section == "proxies" {
			d.proxies = append(d.proxies, item)
		} else {
			d.groups = append(d.groups, item)
		}
	}
	return d
}

func (p *vpnItem) parts() ([]string, bool) {
	s := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(p.raw[0]), "-"))
	if strings.HasPrefix(s, "{") {
		lines := make([]string, 0, len(p.raw))
		for i, line := range append([]string{s}, p.raw[1:]...) {
			cleaned := vpnFields(line, 0)[0]
			if cleaned != "" || i == 0 {
				lines = append(lines, cleaned)
			}
		}
		joined := strings.TrimSpace(strings.Join(lines, " "))
		if strings.HasSuffix(joined, "}") {
			return vpnFields(joined[1:len(joined)-1], ','), true
		}
	}
	return append([]string{s}, p.raw[1:]...), false
}
func (p *vpnItem) readFields() {
	parts, flow := p.parts()
	inNodes := false
	for i, part := range parts {
		s := vpnFields(part, 0)[0]
		if !flow && i > 0 && vpnIndent(part) > 4 {
			if inNodes && vpnSeq(s) {
				p.nodes = append(p.nodes, vpnScalar(s[1:]))
			}
			continue
		}
		key, value, ok := strings.Cut(s, ":")
		if !ok {
			continue
		}
		key = vpnScalar(key)
		value = strings.TrimSpace(value)
		p.fields[key] = vpnScalar(value)
		inNodes = key == "proxies"
		if inNodes && strings.HasPrefix(value, "[") && strings.HasSuffix(value, "]") {
			for _, node := range vpnFields(value[1:len(value)-1], ',') {
				if node != "" {
					p.nodes = append(p.nodes, vpnScalar(node))
				}
			}
		}
	}
	p.name = p.fields["name"]
}

func (p *vpnItem) replace(key, value string) bool {
	parts, flow := p.parts()
	for i, part := range parts {
		if !flow && i > 0 && vpnIndent(part) > 4 {
			continue
		}
		k, _, ok := strings.Cut(part, ":")
		if !ok || vpnScalar(k) != key {
			continue
		}
		if flow {
			parts[i] = key + ": " + value
			p.raw = []string{"  - {" + strings.Join(parts, ", ") + "}"}
		} else {
			prefix := "    "
			if i == 0 {
				prefix = "  - "
			}
			end := i + 1
			for end < len(p.raw) && vpnIndent(p.raw[end]) > 4 {
				end++
			}
			p.raw = append(append(slices.Clone(p.raw[:i]), prefix+key+": "+value), p.raw[end:]...)
		}
		p.fields[key] = vpnScalar(value)
		if key == "name" {
			p.name = p.fields[key]
		}
		return true
	}
	return false
}
func vpnNodeFirst(nodes []string, target string) []string {
	out := slices.Clone(nodes)
	if i := slices.Index(out, target); i > 0 {
		copy(out[1:i+1], nodes[:i])
		out[0] = target
	}
	return out
}
func (d vpnDocument) selectNode(group, node string) (string, error) {
	for _, g := range d.groups {
		if g.name != group {
			continue
		}
		if !slices.Contains(g.nodes, node) {
			return "", fmt.Errorf("节点不属于策略组 %s", group)
		}
		nodes := vpnNodeFirst(g.nodes, node)
		for i := range nodes {
			nodes[i] = vpnQuote(nodes[i])
		}
		if !g.replace("proxies", "["+strings.Join(nodes, ", ")+"]") {
			return "", fmt.Errorf("未找到策略组节点列表")
		}
		lines := append(append(slices.Clone(d.lines[:g.start]), g.raw...), d.lines[g.end:]...)
		return strings.TrimRight(strings.Join(lines, "\n"), "\n") + "\n", nil
	}
	return "", fmt.Errorf("策略组不存在: %s", group)
}

var vpnDynamicHost = regexp.MustCompile("(?i)^(\\s*(?:-\\s*)?(?:server|sni)\\s*:\\s*['\"]?)[0-9a-f]{8}-[0-9a-z]{4,10}(-[0-9a-z]{4,10}-[0-9a-z]{2,12}\\.)")

func vpnFingerprint(text string) string {
	lines := []string{}
	for _, l := range strings.Split(text, "\n") {
		line := strings.TrimRight(l, " \t\r")
		if s := strings.TrimSpace(line); s != "" && !strings.HasPrefix(s, "#") {
			lines = append(lines, vpnDynamicHost.ReplaceAllString(line, "$1<DYN>-<TS>$2"))
		}
	}
	return vpnSHA([]byte(strings.Join(lines, "\n")))
}
