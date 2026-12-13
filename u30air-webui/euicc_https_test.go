package main

import (
	"net/url"
	"strings"
	"testing"
)

func TestEUHTTPSChoice(t *testing.T) {
	simSandbox(t)
	const config = `proxies:
  - name: London test
    password: 'test:#/%@'
    port: 8443
    server: proxy.example
    tls: true
    type: http
    username: sample
  - {name: DE, type: http, server: "2001:db8::1", port: 443, tls: true}
  - {name: plain, type: http, server: p.example, port: 443, tls: false}
  - {name: skip, type: http, server: p.example, port: 443, tls: true, skip-cert-verify: true}
  - {name: invalid, type: http, server: "user@server", port: 443, tls: true}
  - {name: dup, type: http, server: p.example, port: 443, tls: true}
  - {name: dup, type: http, server: p2.example, port: 443, tls: true}
`
	simTestWrite(t, vpnRuntime, config)
	c := euHTTPSChoices()
	if len(c) != 2 || c[0]["uk"] != true || c[1]["uk"] != false {
		t.Fatal("bad proxy selection")
	}
	for _, s := range []string{"sample", "proxy.example", "test:#", "test%3A", "8443"} {
		if strings.Contains(string(commJSON(c)), s) {
			t.Fatal("leaked proxy metadata")
		}
	}
	id := str(c[0]["id"])
	proxy, e := euDownloadOptions(2, M{"download_proxy": id, "install_only": true, "eid": euTestEID})
	if e != nil {
		t.Fatal(e)
	}
	u, e := url.Parse(proxy)
	if e != nil || u.Scheme != "https" || u.Host != "proxy.example:8443" || u.User.Username() != "sample" {
		t.Fatal("wrong proxy")
	}
	if pw, _ := u.User.Password(); pw != "test:#/%@" {
		t.Fatal("proxy credential encoding")
	}
	if s, e := euHTTPSProxy(str(c[1]["id"])); e != nil || s != "https://[2001:db8::1]:443" {
		t.Fatal("IPv6")
	}
	simTestWrite(t, vpnRuntime, strings.Replace(config, "proxy.example", "new.example", 1))
	for _, s := range []string{id, "vpn:", "vpn:https://bogus.invalid"} {
		if r, e := euDownloadOptions(2, M{"download_proxy": s}); e == nil || r != "" {
			t.Fatal("stale or arbitrary proxy accepted")
		}
	}
}
