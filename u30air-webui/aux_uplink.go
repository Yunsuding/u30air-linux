package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"regexp"
	"slices"
	"strings"
	"time"
)

func init() {
	registerCLI("u30air-wait-uplink", func(args []string) int {
		fs := flag.NewFlagSet("u30air-wait-uplink", flag.ContinueOnError)
		timeout := fs.Float64("timeout", 45, "Maximum wait for the physical uplink, configured VPN and DNS")
		if e := fs.Parse(args); e != nil {
			if e == flag.ErrHelp {
				return 0
			}
			return 2
		}
		if fs.NArg() != 0 || math.IsNaN(*timeout) || *timeout < 0 || *timeout > 45 {
			return 2
		}
		start := time.Now()
		ready, reason := vpnDefault.awaitUplink(time.Duration(*timeout*float64(time.Second)), 500*time.Millisecond)
		if ready {
			fmt.Printf("u30air-uplink: ready after %.1fs (%s)\n", time.Since(start).Seconds(), reason)
		} else {
			fmt.Printf("u30air-uplink: released after %gs timeout; waiting for %s; client retries remain enabled\n", *timeout, reason)
		}
		return 0
	})
}

var auxIface = regexp.MustCompile("^[a-zA-Z0-9_.-]{1,15}$")

func (n *vpnNetwork) uplinkRoute(family, table, want string) bool {
	raw, e := n.cmd(1, "ip", "-j", family, "route", "show", "table", table, "default")
	var routes []M
	if e != nil || json.Unmarshal([]byte(raw), &routes) != nil {
		return false
	}
	for _, r := range routes {
		dev := str(r["dev"])
		if want != "" && want == dev || want == "" && !slices.Contains([]string{"", "lo", "tailscale0", "mh-mu300"}, dev) {
			return true
		}
	}
	return false
}
func (n *vpnNetwork) uplinkReason() string {
	if !n.uplinkRoute("-4", "main", "") && !n.uplinkRoute("-6", "main", "") {
		return "physical default route"
	}
	if n.meta("/etc/mu300/vpn.conf")["ENABLE"] == "1" {
		iface := strings.TrimSpace(n.read("/run/mu300-vpn/iface"))
		if !auxIface.MatchString(iface) {
			return "VPN tunnel and IPv4 policy"
		}
		if !n.uplinkRoute("-4", "2022", iface) {
			return "VPN IPv4 route"
		}
		decision := strings.Fields(n.read("/run/mu300-vpn/ipv6"))
		if len(decision) == 0 || decision[0] != "yes" && decision[0] != "no" {
			return "VPN IPv6 decision"
		}
		if decision[0] == "yes" && !n.uplinkRoute("-6", "2022", iface) {
			return "VPN IPv6 route"
		}
		active := n.activeProfile()
		if !auxProfileID.MatchString(active) {
			return "VPN profile"
		}
		if n.meta(vpnProfiles + "/" + active + "/meta")["TYPE"] == "mihomo" {
			if strings.TrimSpace(n.read("/run/mu300-vpn/mihomo-profile")) != active {
				return "mihomo controller"
			}
			if code, _ := n.controller("GET", "/version", nil, 500*time.Millisecond); code != 200 {
				return "mihomo controller"
			}
		}
	}
	result, e := n.cmd(2, "getent", "ahosts", "controlplane.tailscale.com")
	if e != nil || strings.TrimSpace(result) == "" {
		return "DNS resolution"
	}
	return ""
}

// A boot gate is read-only and releases clients after the deadline even if a
// route is still missing. Require two consecutive complete samples.
func (n *vpnNetwork) awaitUplink(timeout, interval time.Duration) (bool, string) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	stable, last := 0, "uplink"
	for ctx.Err() == nil {
		result := make(chan string, 1)
		go func() { result <- n.uplinkReason() }()
		select {
		case <-ctx.Done():
			return false, last
		case reason := <-result:
			if reason == "" {
				stable++
				if stable == 2 {
					return true, "uplink, configured VPN and DNS"
				}
			} else {
				stable = 0
				last = reason
			}
		}
		select {
		case <-ctx.Done():
			return false, last
		case <-time.After(interval):
		}
	}
	return false, last
}
