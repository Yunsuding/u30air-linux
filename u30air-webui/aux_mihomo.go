package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
)

var auxProfileID = regexp.MustCompile("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$")

const auxUnavailable = "mihomo is not ready; refresh and try again"

type auxMihomo struct {
	network *vpnNetwork
	request func(profile, method, path string, body M) (M, error)
}

func init() {
	registerCLI("mu300-mihomo", func(args []string) int {
		a := auxMihomo{network: vpnDefault}
		a.request = a.controller
		result := failure("failed")
		if os.Geteuid() != 0 {
			result["detail"] = "Administrative access is required"
		} else {
			result = a.execute(args, os.Stdin)
		}
		_ = json.NewEncoder(os.Stdout).Encode(result)
		return 1 - vpnOK(truth(result["ok"]))
	})
}
func (a *auxMihomo) current(profile string) error {
	if !auxProfileID.MatchString(profile) {
		return errors.New("Invalid profile")
	}
	active, running := a.network.activeProfile(), strings.TrimSpace(a.network.read("/run/mu300-vpn/mihomo-profile"))
	if active == "" || running == "" {
		return errors.New(auxUnavailable)
	}
	if active != profile || running != profile {
		return errors.New("The active subscription changed; refresh the node list")
	}
	return nil
}
func (a *auxMihomo) controller(profile, method, path string, body M) (M, error) {
	var payload io.Reader
	if body != nil {
		payload = bytes.NewBufferString(vpnJSON(body))
	}
	req, err := http.NewRequest(method, "http://localhost"+path, payload)
	if err != nil {
		return nil, errors.New(auxUnavailable)
	}
	req.Header.Set("Content-Type", "application/json")
	// Connect first, then check both profile markers. The request can never be
	// redirected to an instance created after checking the active profile.
	transport := &http.Transport{DisableKeepAlives: true, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		conn, e := (&net.Dialer{}).DialContext(ctx, "unix", a.network.path("/run/mu300-vpn/mihomo-control.sock"))
		if e != nil {
			return nil, e
		}
		if e = a.current(profile); e != nil {
			conn.Close()
			return nil, e
		}
		return conn, nil
	}}
	client := http.Client{Timeout: 7 * time.Second, Transport: transport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return nil, errors.New(auxUnavailable)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 && resp.StatusCode != 204 {
		if strings.Contains(path, "/delay?") {
			return nil, errors.New("Node did not answer the HTTPS latency test")
		}
		return nil, errors.New("mihomo refused the operation; refresh and try again")
	}
	data, e := io.ReadAll(io.LimitReader(resp.Body, 1048577))
	value := M{}
	if e != nil || len(data) > 1048576 || len(data) > 0 && json.Unmarshal(data, &value) != nil {
		return nil, errors.New("Unexpected controller response")
	}
	return value, nil
}
func (a *auxMihomo) proxies(profile string) (M, error) {
	data, e := a.request(profile, "GET", "/proxies", nil)
	if e != nil {
		return nil, e
	}
	if value := vpnObj(data["proxies"]); value != nil {
		return value, nil
	}
	return nil, errors.New(auxUnavailable)
}
func auxMember(data M, group, node string) bool {
	for _, s := range []string{group, node} {
		if s == "" || len(s) > 512 || strings.IndexFunc(s, unicode.IsControl) >= 0 {
			return false
		}
	}
	g := vpnObj(data[group])
	return g["type"] == "Selector" && slices.Contains(arr(g["all"]), any(node))
}
func (a *auxMihomo) snapshot(profile string, data M) (M, error) {
	groups := []M{}
	for _, group := range slices.Sorted(maps.Keys(data)) {
		item := vpnObj(data[group])
		if item["type"] != "Selector" || group == "GLOBAL" {
			continue
		}
		nodes := []M{}
		for _, entry := range arr(item["all"]) {
			node, ok := entry.(string)
			if !ok {
				continue
			}
			info := vpnObj(data[node])
			history := vpnRows(info["history"])
			var delay, ts any
			if len(history) > 0 {
				last := history[len(history)-1]
				ts = last["time"]
				if vpnInt(last["delay"]) > 0 {
					delay = last["delay"]
				}
			}
			nodes = append(nodes, M{"name": node, "type": str(info["type"]), "delay": delay, "tested": len(history) > 0, "time": ts})
		}
		groups = append(groups, M{"name": group, "selected": item["now"], "nodes": nodes})
	}
	if e := a.current(profile); e != nil {
		return nil, e
	}
	return M{"ok": 1, "id": profile, "groups": groups}, nil
}
func auxFailure(reason any) M { return M{"ok": 0, "error": "failed", "detail": fmt.Sprint(reason)} }
func (a *auxMihomo) restore(profile string) M {
	if !auxProfileID.MatchString(profile) {
		return auxFailure("Invalid profile")
	}
	var data M
	for i := 0; i < 20; i++ {
		var err error
		data, err = a.proxies(profile)
		if err == nil {
			break
		}
		if i == 19 {
			return auxFailure("mihomo controller did not become ready")
		}
		time.Sleep(a.network.retryDelay / 4)
	}
	// Called synchronously by the VPN driver during a locked profile update.
	// Read the atomically published selection, never acquire the writer lock.
	saved := vpnReadMap(a.network.path(vpnProfiles + "/" + profile + "/panel-selection.json"))
	for _, group := range slices.Sorted(maps.Keys(saved)) {
		node, ok := saved[group].(string)
		if !ok || !auxMember(data, group, node) {
			continue
		}
		if _, e := a.request(profile, "PUT", "/proxies/"+url.PathEscape(group), M{"name": node}); e != nil {
			return auxFailure(e)
		}
	}
	return M{"ok": 1}
}
func (a *auxMihomo) execute(args []string, input io.Reader) M {
	if len(args) == 2 && args[0] == "restore" {
		return a.restore(args[1])
	}
	if len(args) != 1 {
		return auxFailure("Invalid operation")
	}
	raw, err := io.ReadAll(io.LimitReader(input, 4097))
	q := M{}
	if err != nil || len(raw) > 4096 || json.Unmarshal(raw, &q) != nil || q == nil {
		return auxFailure("Invalid request")
	}
	id, _ := q["id"].(string)
	if e := a.current(id); e != nil {
		return auxFailure(e)
	}
	op := args[0]
	switch op {
	case "get":
		if len(q) != 1 {
			return auxFailure("Invalid request")
		}
	case "select", "delay":
		if len(q) != 3 || q["group"] == nil || q["node"] == nil {
			return auxFailure("Invalid request")
		}
	default:
		return auxFailure("Invalid operation")
	}
	execute := func() M {
		data, e := a.proxies(id)
		if e != nil {
			return auxFailure(e)
		}
		group, _ := q["group"].(string)
		node, _ := q["node"].(string)
		if op != "get" && !auxMember(data, group, node) {
			return auxFailure("Choose a node from this subscription and group")
		}
		switch op {
		case "select":
			dir := a.network.path(vpnProfiles + "/" + id)
			info, e := os.Stat(dir)
			if e != nil || !info.IsDir() {
				return auxFailure("Profile no longer exists")
			}
			path := dir + "/panel-selection.json"
			saved, e := readJSONObject(path)
			if e != nil {
				return auxFailure("Could not read saved node selection")
			}
			if _, e = a.request(id, "PUT", "/proxies/"+url.PathEscape(group), M{"name": node}); e != nil {
				return auxFailure(e)
			}
			if e = a.current(id); e != nil {
				return auxFailure(e)
			}
			saved[group] = node
			if e = vpnSave(path, vpnJSON(saved), 0600); e != nil {
				return auxFailure("Could not save node selection")
			}
			data, e = a.proxies(id)
			if e != nil {
				return auxFailure(e)
			}
		case "delay":
			path := "/proxies/" + url.PathEscape(node) + "/delay?timeout=4000&expected=204&url=" + url.QueryEscape("https://www.gstatic.com/generate_204")
			delay, err := a.request(id, "GET", path, nil)
			if e = a.current(id); e != nil {
				return auxFailure(e)
			}
			out := M{"ok": 1, "id": id, "name": node, "delay": nil}
			if err != nil {
				out["error"] = err.Error()
			} else if vpnInt(delay["delay"]) > 0 {
				out["delay"] = delay["delay"]
			}
			return out
		}
		out, e := a.snapshot(id, data)
		if e != nil {
			return auxFailure(e)
		}
		return out
	}
	if op == "select" {
		return a.network.locked(false, execute)
	}
	return execute()
}
