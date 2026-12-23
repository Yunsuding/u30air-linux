package main

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	sessionsFile = "/opt/u30air-webui/.sessions.json"
	deviceIDFile = "/opt/u30air-webui/.device-id"
	maxSessions  = 64
)

var (
	validUser     = regexp.MustCompile("^[a-z_][a-z0-9_-]{0,31}$")
	validDeviceID = regexp.MustCompile("^[0-9a-f]{32}$")
)

// loadOrCreateDeviceID returns a stable, non-sensitive 32-hex instance ID used
// only to detect accidental misrouting across endpoints (never as authentication).
func loadOrCreateDeviceID(shadow bool) string {
	target := pathFor(deviceIDFile)
	st, err := os.Lstat(target)
	if err == nil {
		if !st.Mode().IsRegular() {
			return ""
		}
		raw, rErr := os.ReadFile(target)
		if rErr != nil {
			return ""
		}
		id := strings.TrimSpace(string(raw))
		if validDeviceID.MatchString(id) {
			return id
		}
		return ""
	}
	if !os.IsNotExist(err) || shadow {
		return ""
	}
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return ""
	}
	id := hex.EncodeToString(buf[:])
	if writeAtomic(deviceIDFile, []byte(id+"\n"), 0600) != nil {
		return ""
	}
	return id
}

// Delegate the distribution's shadow format to libcrypt through perl-base.
// No passwords or salts appear in arguments, the environment, or logs.
func systemAuth(user, pass string) bool {
	if !validUser.MatchString(user) || len(pass) == 0 || len(pass) > 4096 || strings.ContainsAny(pass, "\r\n\x00") {
		return false
	}
	allowed := false
	for _, l := range strings.Split(readText("/etc/passwd"), "\n") {
		f := strings.Split(l, ":")
		if len(f) < 3 || f[0] != user {
			continue
		}
		uid := num(f[2], -1)
		allowed = (uid >= 1000 && uid != 65534 && user != "root") || (uid == 0 && os.Getenv("U30_ALLOW_ROOT_LOGIN") == "1")
		break
	}
	if !allowed {
		return false
	}
	for _, l := range strings.Split(readText("/etc/shadow"), "\n") {
		f := strings.Split(l, ":")
		if len(f) < 2 || f[0] != user {
			continue
		}
		hash := f[1]
		if len(hash) < 10 || strings.HasPrefix(hash, "!") || strings.HasPrefix(hash, "*") {
			return false
		}
		result, err := runInput(8*time.Second, []byte(pass+"\x00"+hash), "/usr/bin/perl", "-e", `local $/; my ($p,$s)=split(/\0/,<STDIN>,2); print crypt($p,$s)`)
		return err == nil && subtle.ConstantTimeCompare([]byte(result), []byte(hash)) == 1
	}
	return false
}

type attempts struct {
	count int
	last  int64
}
type authStore struct {
	mu       sync.Mutex
	changes  sync.Mutex
	sessions M
	fails    map[string]attempts
	shadow   bool
}

func newAuth(shadow bool) *authStore {
	a := &authStore{sessions: readJSON(sessionsFile), fails: map[string]attempts{}, shadow: shadow}
	if !shadow {
		_ = os.Chmod(pathFor(sessionsFile), 0600)
	}
	changed := a.expire(time.Now().Unix())
	if a.capSessions(maxSessions) {
		changed = true
	}
	if !shadow && changed {
		_ = a.save()
	}
	return a
}
func (a *authStore) capSessions(limit int) bool {
	evicted := false
	for len(a.sessions) > limit {
		oldestTok := ""
		var oldestExp int64
		for k, v := range a.sessions {
			exp := int64(num(obj(v)["expire"], 0))
			if oldestTok == "" || exp < oldestExp || (exp == oldestExp && k < oldestTok) {
				oldestTok, oldestExp = k, exp
			}
		}
		if oldestTok == "" {
			break
		}
		delete(a.sessions, oldestTok)
		evicted = true
	}
	return evicted
}
func clientKey(remoteAddr string) string {
	host := strings.TrimSpace(remoteAddr)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	host = strings.Trim(host, "[]")
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return host
	}
	addr = addr.WithZone("").Unmap()
	if addr.Is6() {
		p, _ := addr.Prefix(64)
		return p.Masked().String()
	}
	return addr.String()
}
func (a *authStore) expire(now int64) bool {
	removed := false
	for tok, v := range a.sessions {
		if int64(num(obj(v)["expire"], 0)) <= now {
			delete(a.sessions, tok)
			removed = true
		}
	}
	return removed
}
func (a *authStore) save() error {
	if a.shadow {
		return nil
	}
	return saveJSON(sessionsFile, a.sessions)
}
func (a *authStore) user(tok string) string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if tok == "" {
		return ""
	}
	rec := obj(a.sessions[tok])
	if int64(num(rec["expire"], 0)) <= time.Now().Unix() {
		delete(a.sessions, tok)
		return ""
	}
	return str(rec["user"])
}
func requestToken(r *http.Request) string {
	if token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer "); ok {
		return strings.TrimSpace(token)
	}
	if c, err := r.Cookie("u30_session"); err == nil {
		return c.Value
	}
	return ""
}
func setSession(w http.ResponseWriter, r *http.Request, token string, age int) {
	http.SetCookie(w, &http.Cookie{Name: "u30_session", Value: token, Path: "/", MaxAge: age, HttpOnly: true, SameSite: http.SameSiteLaxMode, Secure: r.TLS != nil})
}
func (a *authStore) record(ip string, now int64) {
	for key, r := range a.fails {
		if now-r.last >= 900 || (r.count >= 5 && now-r.last >= 60) {
			delete(a.fails, key)
		}
	}
	if _, ok := a.fails[ip]; !ok && len(a.fails) >= 256 {
		oldest := ""
		var first int64
		for k, f := range a.fails {
			ts := f.last
			if f.count >= 5 {
				ts += 900
			}
			if oldest == "" || ts < first {
				oldest, first = k, ts
			}
		}
		delete(a.fails, oldest)
	}
	a.fails[ip] = attempts{a.fails[ip].count + 1, now}
}
func (a *authStore) auth(w http.ResponseWriter, r *http.Request, q M) (int, M) {
	// Serialize password verification with changes so a stale login cannot race revocation.
	a.changes.Lock()
	defer a.changes.Unlock()
	tok := requestToken(r)
	ip := clientKey(r.RemoteAddr)
	if r.URL.Path == "/api/logout" {
		a.mu.Lock()
		defer a.mu.Unlock()
		setSession(w, r, "", -1)
		if _, ok := a.sessions[tok]; ok {
			delete(a.sessions, tok)
			if a.save() != nil {
				return 500, failure("会话已注销，保存失败")
			}
		}
		return 200, M{"ok": 1}
	}
	change := r.URL.Path == "/api/auth/password"
	user := strings.TrimSpace(str(q["username"]))
	password := str(q["password"])
	if change {
		user = a.user(tok)
		if user == "" {
			return 401, failure("unauthorized")
		}
		password = str(q["old_password"])
	}
	now := time.Now().Unix()
	f := a.fails[ip]
	if f.count >= 5 && now-f.last < 60 {
		return 429, failure("密码错误次数过多，请稍后再试")
	}
	newPass := str(q["new_password"])
	if change {
		n := utf8.RuneCountInString(newPass)
		if password == "" || n < 6 || n > 128 || strings.ContainsAny(newPass, "\r\n\x00") || newPass == password {
			return 400, failure("请输入当前密码和不同的 6 到 128 位新密码")
		}
		if confirm, ok := q["confirm_password"]; ok && str(confirm) != newPass {
			return 400, failure("两次输入的新密码不一致")
		}
	}
	if !systemAuth(user, password) {
		a.record(ip, now)
		if change || user == "root" {
			return 403, failure("账号被禁用或密码错误")
		}
		return 401, failure("用户名或密码错误")
	}
	if change {
		if a.shadow {
			return 403, failure("read_only")
		}
		if _, e := runInput(10*time.Second, []byte(user+":"+newPass+"\n"), "/usr/sbin/chpasswd"); e != nil {
			return 500, failure("系统改密失败")
		}
	}
	delete(a.fails, ip)
	a.mu.Lock()
	defer a.mu.Unlock()
	a.expire(now)
	age := 30 * 86400
	if remember, ok := q["remember"]; ok && !truth(remember) {
		age = 86400
	}
	res := M{"ok": 1, "username": user}
	if change {
		age = max(86400, min(30*86400, num(obj(a.sessions[tok])["expire"], 0)-int(now)))
		revoked := 0
		for k, v := range a.sessions {
			if str(obj(v)["user"]) == user {
				if k != tok {
					revoked++
				}
				delete(a.sessions, k)
			}
		}
		res["revoked_sessions"] = revoked
		res["msg"] = "系统与面板密码已同步更新"
	}
	wantToken, _ := q["return_token"].(bool)
	a.capSessions(maxSessions - 1)
	var raw [32]byte
	rand.Read(raw[:])
	next := hex.EncodeToString(raw[:])
	expire := now + int64(age)
	a.sessions[next] = M{"user": user, "expire": expire}
	if a.save() != nil {
		delete(a.sessions, next)
		if change {
			_ = os.Remove(pathFor(sessionsFile))
			return 500, failure("密码已更新，会话保存失败，请重新登录")
		}
		return 500, failure("会话保存失败")
	}
	setSession(w, r, next, age)
	if wantToken {
		res["token"] = next
		res["expires_at"] = expire
		res["expires_in"] = age
	}
	return 200, res
}

func normalizeHost(h string) (string, string) {
	u, err := url.Parse("http://" + h)
	if err != nil || u.User != nil || u.Host != h || strings.HasSuffix(h, ":") {
		return "", ""
	}
	port := u.Port()
	if port != "" {
		n, e := strconv.Atoi(port)
		if e != nil || n < 1 || n > 65535 {
			return "", ""
		}
	}
	return strings.TrimSuffix(strings.ToLower(u.Hostname()), "."), port
}
func allowedHost(raw string) bool {
	h, _ := normalizeHost(raw)
	if h == "" {
		return false
	}
	if h == "localhost" {
		return true
	}
	for _, a := range strings.Split(os.Getenv("U30_ALLOWED_HOSTS"), ",") {
		if h == strings.TrimSuffix(strings.ToLower(strings.TrimSpace(a)), ".") {
			return true
		}
	}
	ip, e := netip.ParseAddr(h)
	if e != nil {
		return false
	}
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.Is6() || netip.MustParsePrefix("100.64.0.0/10").Contains(ip) {
		return true
	}
	addrs, _ := net.InterfaceAddrs()
	for _, addr := range addrs {
		if p, e := netip.ParsePrefix(addr.String()); e == nil && p.Addr() == ip {
			return true
		}
	}
	return false
}
func sameOrigin(r *http.Request) bool {
	if sfs := strings.TrimSpace(strings.ToLower(r.Header.Get("Sec-Fetch-Site"))); sfs != "" {
		if sfs != "same-origin" && sfs != "none" {
			return false
		}
	}
	host, port := normalizeHost(r.Host)
	if host == "" {
		return false
	}
	for _, k := range []string{"Origin", "Referer"} {
		values := r.Header.Values(k)
		if len(values) == 0 {
			continue
		}
		if len(values) != 1 {
			return false
		}
		u, e := url.Parse(values[0])
		if e != nil || u.User != nil || (u.Scheme != "http" && u.Scheme != "https") {
			return false
		}
		h, p := normalizeHost(u.Host)
		if h != host {
			return false
		}
		def := "80"
		if u.Scheme == "https" {
			def = "443"
		}
		if p == "" {
			p = def
		}
		reqPort := port
		if reqPort == "" {
			reqPort = def
		}
		if p != reqPort {
			return false
		}
	}
	return true
}
