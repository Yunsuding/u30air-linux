package main

import (
	"errors"
	"net"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

// Only simple TLS HTTP CONNECT entries from the running configuration are
// usable by lpac. A name is a suggestion, never proof of exit geography.
var euUKName = regexp.MustCompile(`(?i)英国|英國|伦敦|倫敦|🇬🇧|\b(uk|gb|gbr|london|united kingdom)\b`)

type euHTTPSNode struct{ id, name, proxy string }

func euHTTPSNodes() []euHTTPSNode {
	doc := vpnParseYAML(readText(vpnRuntime))
	counts := map[string]int{}
	for _, p := range doc.proxies {
		counts[p.name]++
	}
	var nodes []euHTTPSNode
	for _, p := range doc.proxies {
		f := p.fields
		if counts[p.name] != 1 || f["type"] != "http" || f["tls"] != "true" {
			continue
		}
		// Do not silently ignore a required upstream dialer, nonstandard TLS
		// settings or custom headers when converting a Mihomo entry to a URL.
		simple := true
		for k := range f {
			switch k {
			case "name", "type", "tls", "server", "port", "username", "password", "udp":
			default:
				simple = false
			}
		}
		host, user, pass := f["server"], f["username"], f["password"]
		port, err := strconv.Atoi(f["port"])
		if !simple || err != nil || port < 1 || port > 65535 || len(host) > 253 ||
			(net.ParseIP(host) == nil && !euProxyDomain.MatchString(host)) ||
			(user == "" && pass != "") || strings.ContainsAny(user, ":") ||
			strings.ContainsAny(user+pass+p.name, "\r\n\x00") {
			continue
		}
		endpoint := net.JoinHostPort(host, strconv.Itoa(port))
		u := url.URL{Scheme: "https", Host: endpoint}
		if user != "" {
			u.User = url.UserPassword(user, pass)
		}
		id := "vpn:" + commDigest("euicc/https/v1\x00" + p.name + "\x00" + endpoint)[:32]
		nodes = append(nodes, euHTTPSNode{id, p.name, u.String()})
	}
	return nodes
}

func euHTTPSChoices() []M {
	choices := []M{}
	for _, p := range euHTTPSNodes() {
		choices = append(choices, M{"id": p.id, "name": p.name, "uk": euUKName.MatchString(p.name)})
	}
	return choices
}

func euHTTPSProxy(id string) (string, error) {
	for _, p := range euHTTPSNodes() {
		if p.id == id {
			return p.proxy, nil
		}
	}
	return "", errors.New("所选 HTTPS 节点已改变或不可用，请刷新后重新确认，未提交激活码")
}
