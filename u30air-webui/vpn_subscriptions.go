package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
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
	"sync/atomic"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"
)

func vpnHTTPClient(timeout time.Duration, direct, insecure bool, checkRedirect func(*http.Request, []*http.Request) error) *http.Client {
	d := &net.Dialer{Timeout: 8 * time.Second}
	if direct {
		vpnMark(d)
		servers := []string{"223.5.5.5:53", "119.29.29.29:53", "1.1.1.1:53"}
		var counter atomic.Uint32
		d.Resolver = &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			resolver := net.Dialer{Timeout: 3500 * time.Millisecond}
			vpnMark(&resolver)
			return resolver.DialContext(ctx, network, servers[int(counter.Add(1)-1)%len(servers)])
		}}
	}
	transport := &http.Transport{
		DialContext:       d.DialContext,
		DisableKeepAlives: true,
		TLSClientConfig:   &tls.Config{InsecureSkipVerify: insecure},
	}
	wrappedRedirect := func(req *http.Request, via []*http.Request) error {
		if len(via) >= 10 {
			return fmt.Errorf("%w: 重定向次数过多", errVPNDeterministic)
		}
		if checkRedirect != nil {
			if err := checkRedirect(req, via); err != nil {
				if errors.Is(err, errVPNDeterministic) {
					return err
				}
				return fmt.Errorf("%w: %w", errVPNDeterministic, err)
			}
		}
		return nil
	}
	return &http.Client{Timeout: timeout, Transport: transport, CheckRedirect: wrappedRedirect}
}

var errVPNDeterministic = errors.New("deterministic vpn error")

func vpnShouldDirectRetry(err error, statusCode int) bool {
	if statusCode != 0 && statusCode != http.StatusOK {
		return statusCode >= 500 || statusCode == http.StatusRequestTimeout || statusCode == http.StatusTooManyRequests
	}
	if err == nil {
		return false
	}
	var certErr *tls.CertificateVerificationError
	var unknownAuth x509.UnknownAuthorityError
	var certInvalid x509.CertificateInvalidError
	var hostErr x509.HostnameError
	var pathErr *os.PathError
	var syntaxErr *json.SyntaxError
	var typeErr *json.UnmarshalTypeError
	var escErr url.EscapeError
	var invHost url.InvalidHostError
	if errors.Is(err, errVPNDeterministic) ||
		errors.Is(err, context.Canceled) ||
		errors.Is(err, http.ErrUseLastResponse) ||
		errors.As(err, &certErr) ||
		errors.As(err, &unknownAuth) ||
		errors.As(err, &certInvalid) ||
		errors.As(err, &hostErr) ||
		errors.As(err, &pathErr) ||
		errors.As(err, &syntaxErr) ||
		errors.As(err, &typeErr) ||
		errors.As(err, &escErr) ||
		errors.As(err, &invHost) {
		return false
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		if urlErr.Op == "parse" {
			return false
		}
		if urlErr.Timeout() {
			return true
		}
		if urlErr.Err == nil {
			return false
		}
		if vpnShouldDirectRetry(urlErr.Err, 0) {
			return true
		}
		return false
	}
	var opErr *net.OpError
	if errors.As(err, &opErr) {
		if opErr.Timeout() || opErr.Temporary() {
			return true
		}
		if opErr.Err != nil {
			return vpnShouldDirectRetry(opErr.Err, 0)
		}
		return false
	}
	var netErr net.Error
	var dnsErr *net.DNSError
	if errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		(errors.As(err, &netErr) && netErr.Timeout()) ||
		errors.As(err, &dnsErr) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ECONNREFUSED) ||
		errors.Is(err, syscall.ECONNABORTED) ||
		errors.Is(err, syscall.ETIMEDOUT) ||
		errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.EHOSTUNREACH) {
		return true
	}
	msg := strings.ToLower(err.Error())
	for _, det := range []string{"failed to parse location header", "invalid control character", "missing protocol scheme", "unsupported protocol scheme"} {
		if strings.Contains(msg, det) {
			return false
		}
	}
	for _, kw := range []string{"i/o timeout", "dial tcp timeout", "client.timeout", "tls handshake timeout", "timed out", "connection refused", "connection reset", "broken pipe", "network is unreachable", "no such host", "proxyconnect", "proxy error", "proxy broken", "unexpected eof", "eof"} {
		if strings.Contains(msg, kw) {
			return true
		}
	}
	return false
}

func vpnDownload(raw string, insecure bool) (string, error) {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Hostname() == "" || (parsed.Scheme != "https" && parsed.Scheme != "http") {
		return "", fmt.Errorf("请提供有效的 HTTP/HTTPS 订阅链接")
	}
	var firstErr error
	for _, direct := range []bool{false, true} {
		timeout := 10 * time.Second
		if direct {
			timeout = 15 * time.Second
		}
		client := vpnHTTPClient(timeout, direct, insecure, nil)
		req, e := http.NewRequest("GET", raw, nil)
		if e != nil {
			return "", fmt.Errorf("订阅地址无效")
		}
		req.Header.Set("User-Agent", "mihomo/1.19.34")
		resp, e := client.Do(req)
		var roundErr error
		if e != nil {
			var cert *tls.CertificateVerificationError
			var unknownAuth x509.UnknownAuthorityError
			var certInvalid x509.CertificateInvalidError
			var hostErr x509.HostnameError
			if errors.As(e, &cert) || errors.As(e, &unknownAuth) || errors.As(e, &certInvalid) || errors.As(e, &hostErr) {
				roundErr = fmt.Errorf("订阅服务器 TLS 证书校验失败")
			} else {
				roundErr = fmt.Errorf("订阅下载失败，请检查地址或网络连接")
			}
			if !direct && vpnShouldDirectRetry(e, 0) {
				firstErr = roundErr
				continue
			}
			return "", roundErr
		}
		const limit = 4 << 20
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, limit+1))
		resp.Body.Close()
		if resp.StatusCode != 200 {
			roundErr = fmt.Errorf("订阅服务器返回 HTTP %d", resp.StatusCode)
			if !direct && vpnShouldDirectRetry(nil, resp.StatusCode) {
				firstErr = roundErr
				continue
			}
			return "", roundErr
		}
		if readErr != nil {
			roundErr = fmt.Errorf("订阅下载失败，请检查地址或网络连接")
			if !direct && vpnShouldDirectRetry(readErr, 0) {
				firstErr = roundErr
				continue
			}
			return "", roundErr
		}
		if len(body) > limit || !utf8.Valid(body) {
			return "", fmt.Errorf("订阅超过 4 MiB 或不是有效的 UTF-8")
		}
		return vpnSubYAML(string(body)), nil
	}
	if firstErr != nil {
		return "", firstErr
	}
	return "", fmt.Errorf("订阅下载失败，请检查地址或网络连接")
}

var (
	vpnSubID = regexp.MustCompile("^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$")
	vpnSlug  = regexp.MustCompile("[^a-z0-9]+")
	vpnHours = regexp.MustCompile("^[0-9]{1,3}$")
)

func vpnSubReserved(s string) bool {
	return strings.EqualFold(s, "mihomo") || strings.EqualFold(s, "all")
}
func (n *vpnNetwork) subscriptions() vpnMap {
	items := []vpnMap{}
	for _, s := range n.sources() {
		if s.url == "" {
			continue
		}
		host := ""
		if u, err := url.Parse(s.url); err == nil {
			host = u.Hostname()
		}
		doc := vpnParseYAML(n.read(vpnProfiles + "/" + s.id + "/config.yaml"))
		items = append(items, vpnMap{"id": s.id, "name": s.name, "group": s.group, "host": host, "interval": s.interval, "updated": s.updated, "count": len(doc.proxies)})
	}
	return vpnMap{"ok": 1, "subscriptions": items}
}
func (n *vpnNetwork) addSub(q vpnMap) vpnMap {
	name, raw, id := vpnStr(q["name"]), vpnStr(q["url"]), vpnStr(q["id"])
	group := vpnOr(vpnStr(q["group"]), name)
	interval := vpnOr(vpnStr(q["interval"]), "24")
	if name == "" || !vpnValidGroup(group) || strings.Contains(name+group, "'") || strings.IndexFunc(name+group+raw, unicode.IsControl) >= 0 {
		return vpnError("请检查订阅名称和策略组名称，避免控制字符、单引号和策略组逗号")
	}
	if !vpnHours.MatchString(interval) || vpnInt(interval) > 720 {
		return vpnError("刷新间隔必须是 0 至 720 的整数小时")
	}
	if id != "" && (!vpnSubID.MatchString(id) || vpnSubReserved(id)) {
		return vpnError("无效或保留的订阅 ID")
	}
	found := false
	for _, s := range n.sources() {
		if s.id == id && s.url != "" {
			found = true
			raw = vpnOr(raw, s.url)
		}
		if s.id != id && strings.EqualFold(s.name, name) {
			return vpnError("订阅名称已存在，请编辑原订阅或更换名称")
		}
	}
	if vpnTruthy(q["edit"]) && !found {
		return vpnError("原订阅不存在，请刷新列表")
	}
	if id == "" {
		id = strings.Trim(vpnSlug.ReplaceAllString(strings.ToLower(name), "-"), "-")
		id = id[:min(len(id), 24)]
		if vpnSubReserved(id) {
			id += "-sub"
		}
		if id == "" || len(name) != utf8.RuneCountInString(name) {
			id = vpnOr(id, "sub")
			id = id[:min(len(id), 18)] + "-" + vpnSHA([]byte(name))[:12]
		}
	}
	if !found && (vpnExists(n.path(vpnSubscriptions+"/"+id)) || vpnExists(n.path(vpnProfiles+"/"+id))) {
		return vpnError("订阅标识已被占用，请更换名称或编辑原订阅")
	}
	s := vpnSource{id, name, group, raw, fmt.Sprint(vpnInt(interval)), ""}
	result := n.refresh(id, false, false, &s, time.Now().Unix())
	if !vpnTruthy(result["ok"]) {
		return result
	}
	return vpnMap{"ok": 1, "id": id, "name": name, "group": group, "refresh": result}
}
func (n *vpnNetwork) removeSub(id string) vpnMap {
	if !vpnSubID.MatchString(id) || vpnSubReserved(id) {
		return vpnError("无效的订阅 ID")
	}
	if !vpnExists(n.path(vpnSubscriptions + "/" + id)) {
		return vpnError("未找到指定订阅")
	}
	active, err := os.ReadFile(n.path(vpnBase + "/active"))
	if err != nil && !os.IsNotExist(err) {
		return vpnError("无法确认活动配置，已取消删除")
	}
	if strings.TrimSpace(string(active)) == id && n.enabled() {
		return vpnError("当前 VPN 正在使用此订阅，请先切换到其他配置再删除")
	}
	if len(n.sources()) < 2 {
		return vpnError("为避免代理中断，已保留最后一个订阅，请先添加替代订阅")
	}
	tmp, err := os.MkdirTemp(n.path(vpnBase), ".sub-remove-")
	if err != nil {
		return vpnError(err)
	}
	var moved [][2]string
	for _, kind := range []string{"subscriptions", "profiles"} {
		src, dst := n.path(vpnBase+"/"+kind+"/"+id), tmp+"/"+kind
		if !vpnExists(src) {
			continue
		}
		if err = os.Rename(src, dst); err != nil {
			break
		}
		moved = append(moved, [2]string{src, dst})
	}
	var merged vpnMap
	if err == nil {
		merged = n.mergeLocked(n.activeProfile() == "mihomo" || !n.enabled())
		if !vpnTruthy(merged["ok"]) {
			err = errors.New(vpnStr(merged["error"]))
		}
	}
	if err != nil {
		var restore error
		for _, pair := range moved {
			restore = errors.Join(restore, os.Rename(pair[1], pair[0]))
		}
		if restore == nil {
			_ = os.Remove(tmp)
		}
		return vpnMap{"ok": 0, "id": id, "merged": merged, "error": errors.Join(err, restore).Error()}
	}
	if err = os.RemoveAll(tmp); err != nil {
		return vpnError(err)
	}
	return vpnMap{"ok": 1, "id": id}
}
func (n *vpnNetwork) refreshState() vpnMap {
	state, _ := n.loadRefreshState()
	return state
}
func (n *vpnNetwork) loadRefreshState() (vpnMap, error) {
	state := vpnMap{"enabled": true, "checks": vpnMap{}, "last_source": "", "changed_ids": []string{}, "unchanged_ids": []string{}, "failed_ids": []string{}}
	for _, key := range []string{"last_check", "last_change", "next_check"} {
		state[key+"_ts"] = 0
		state[key+"_at"] = ""
	}
	saved, err := readJSONObject(n.path(vpnRefreshFile))
	maps.Copy(state, saved)
	if vpnObj(state["checks"]) == nil {
		state["checks"] = vpnMap{}
	}
	return state, err
}
func vpnDue(s vpnSource, state vpnMap) int64 {
	hours := vpnInt(s.interval)
	if !vpnHours.MatchString(s.interval) {
		hours = 24
	}
	if hours <= 0 {
		return -1
	}
	checks := vpnObj(state["checks"])
	check := vpnObj(checks[s.id])
	last := vpnInt(check["ts"])
	if vpnTruthy(check["failed"]) {
		return last + 900
	}
	if last == 0 {
		last = vpnInt(s.updated)
		if len(checks) == 0 {
			last = max(last, vpnInt(state["last_check_ts"]))
		}
	}
	if last == 0 {
		return 0
	}
	return last + hours*3600
}
func vpnDate(ts int64) string {
	if ts == 0 {
		return ""
	}
	return time.Unix(ts, 0).Format("2006-01-02 15:04:05")
}

type vpnPending struct {
	s     vpnSource
	text  string
	count int
}

func (n *vpnNetwork) persistSub(p vpnPending, candidate bool, now int64, t *vpnTxn) error {
	dir := vpnSubscriptions + "/" + p.s.id
	m := n.meta(dir + "/meta")
	if candidate {
		if err := t.write(n.path(dir+"/url"), p.s.url+"\n", 0600); err != nil {
			return err
		}
		m["NAME"] = p.s.name
		m["GROUP"] = p.s.group
		m["INTERVAL"] = p.s.interval
		m["ADDED"] = vpnOr(m["ADDED"], fmt.Sprint(now))
	}
	if p.text != "" {
		if err := t.write(n.path(vpnProfiles+"/"+p.s.id+"/config.yaml"), p.text, 0600); err != nil {
			return err
		}
		m["UPDATED"] = fmt.Sprint(now)
		m["COUNT"] = fmt.Sprint(p.count)
	}
	return t.write(n.path(dir+"/meta"), vpnKV(m), 0600)
}

// Caller holds the refresh lock. Downloads happen outside the config lock,
// so an unreachable provider cannot block node selection or local DHCP edits.
func (n *vpnNetwork) refresh(id string, auto, force bool, candidate *vpnSource, now int64) vpnMap {
	state, err := n.loadRefreshState()
	if err != nil {
		return vpnError("订阅刷新记录读取失败，已保留原文件")
	}
	skip := vpnMap{"ok": 1, "skipped": true, "changed": false}
	if auto && !vpnTruthy(state["enabled"]) {
		return skip
	}
	if id != "" && !vpnSubID.MatchString(id) {
		return vpnError("订阅标识无效")
	}
	byID := map[string]vpnSource{}
	for _, s := range n.sources() {
		if s.url != "" && vpnSubID.MatchString(s.id) && !vpnSubReserved(s.id) {
			byID[s.id] = s
		}
	}
	original := byID[id]
	if candidate != nil {
		byID[id] = *candidate
	}
	targets := []string{}
	for _, key := range slices.Sorted(maps.Keys(byID)) {
		if auto {
			due := vpnDue(byID[key], state)
			if due < 0 || due > now {
				continue
			}
		} else if id != "" && !vpnSubReserved(id) && key != id {
			continue
		}
		targets = append(targets, key)
	}
	if len(targets) == 0 {
		if auto {
			return skip
		}
		return vpnError("未找到匹配的订阅")
	}
	changed, unchanged, failed := []string{}, []string{}, []string{}
	results := []vpnMap{}
	pending := map[string]vpnPending{}
	firstError := ""
	for _, key := range targets {
		s := byID[key]
		text, err := n.download(s.url, vpnExists(n.path(vpnSubscriptions+"/"+key+"/insecure")))
		doc := vpnParseYAML(text)
		count := len(doc.proxies)
		if err == nil {
			err = doc.validateProxies()
		}
		if err == nil && count == 0 {
			err = fmt.Errorf("订阅内容无效或无可用节点")
		}
		if err != nil {
			failed = append(failed, key)
			firstError = vpnOr(firstError, err.Error())
			results = append(results, vpnMap{"id": key, "ok": 0, "changed": false, "error": err.Error()})
			continue
		}
		old := n.read(vpnProfiles + "/" + key + "/config.yaml")
		different := force || vpnFingerprint(old) != vpnFingerprint(text)
		update := different || candidate != nil && (s.name != original.name || s.group != original.group)
		if !different {
			text = ""
		}
		if different || candidate != nil {
			pending[key] = vpnPending{s, text, count}
		}
		if update {
			changed = append(changed, key)
		} else {
			unchanged = append(unchanged, key)
		}
		results = append(results, vpnMap{"id": key, "ok": 1, "changed": update, "skipped": !update, "count": count})
	}
	if candidate != nil && len(failed) > 0 {
		return vpnMap{"ok": 0, "error": firstError, "failed_ids": failed, "results": results}
	}
	merged := n.locked(false, func() vpnMap {
		var t vpnTxn
		persist := func() error {
			for _, p := range pending {
				if err := n.persistSub(p, candidate != nil, now, &t); err != nil {
					return err
				}
			}
			return nil
		}
		result := vpnMap{"ok": 1, "skipped": true, "reason": "no_changes"}
		digest := n.meta(vpnMerged + "/meta")["INPUT_SHA256"]
		stale := !vpnExists(n.path(vpnMerged+"/config.yaml")) || (digest != "" && digest != n.inputDigest()) || n.overlayPending()
		if len(changed)+len(unchanged) > 0 && (len(changed) > 0 || stale || vpnTruthy(state["merge_pending"])) {
			current := n.activeProfile()
			live := current == "mihomo" || !auto && (current == "" || !n.enabled())
			result = n.mergePending(live, pending, persist)
		} else if err := persist(); err != nil {
			result = vpnError(err)
		}
		if err := t.finish(!vpnTruthy(result["ok"])); err != nil {
			result["error"] = vpnStr(result["error"]) + "，恢复失败：" + err.Error()
			result["ok"] = 0
		}
		return result
	})
	success := vpnTruthy(merged["ok"])
	if !success && candidate != nil {
		return vpnMap{"ok": 0, "error": merged["error"], "merged": merged}
	}
	if len(changed)+len(unchanged) > 0 {
		state["merge_pending"] = !success
	}
	checks := vpnObj(state["checks"])
	for key := range checks {
		if _, ok := byID[key]; !ok {
			delete(checks, key)
		}
	}
	for _, key := range targets {
		checks[key] = vpnMap{"ts": now, "failed": !success || slices.Contains(failed, key)}
	}
	next := int64(-1)
	for _, source := range byID {
		if d := vpnDue(source, state); d >= 0 && (next < 0 || d < next) {
			next = d
		}
	}
	next = max(next, 0)
	applied := success && !vpnTruthy(merged["skipped"])
	state["changed_ids"] = changed
	state["unchanged_ids"] = unchanged
	state["failed_ids"] = failed
	state["last_check_ts"] = now
	state["last_check_at"] = vpnDate(now)
	state["next_check_ts"] = next
	state["next_check_at"] = vpnDate(next)
	state["last_source"] = "manual"
	if auto {
		state["last_source"] = "auto"
	}
	if applied {
		state["last_change_ts"] = now
		state["last_change_at"] = vpnDate(now)
	}
	out := vpnMap{"ok": vpnOK(success && len(failed) == 0), "changed": applied, "changed_ids": changed, "unchanged_ids": unchanged, "failed_ids": failed, "results": results, "merged": merged, "auto_refresh": state}
	if !success || len(failed) > 0 {
		out["error"] = vpnOr(vpnStr(merged["error"]), firstError)
	}
	if err := vpnSave(n.path(vpnRefreshFile), vpnJSON(state), 0600); err != nil {
		out["warning"] = "订阅检查时间未保存：" + err.Error()
	}
	return out
}
