package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func panelFixture(t *testing.T, shadow bool) *panel {
	t.Helper()
	old, prev := testRoot, commandMock
	testRoot = t.TempDir()
	commandMock = nil
	t.Cleanup(func() {
		testRoot = old
		commandMock = prev
		batteryCache.clear()
		home.clear()
		rate.dev = ""
		overviewRate.dev = ""
	})
	for name, data := range map[string]string{"/run/mu300/sim-slot": "0", "/etc/passwd": "test:x:1001:1001::/:/bin/sh\nsys:x:7:7::/:/bin/sh", "/etc/shadow": "test:$z$test-hash-placeholder:::::::\n"} {
		if err := writeAtomic(name, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	commandMock = func(_ time.Duration, data []byte, name string, args ...string) (string, error) {
		if name == "/usr/bin/perl" && strings.HasPrefix(string(data), "mock-pass\x00") {
			return "$z$test-hash-placeholder", nil
		}
		if name == "/usr/sbin/chpasswd" && string(data) == "test:mock-next\n" {
			return "", nil
		}
		return "", errors.New("test reject")
	}
	return newPanel(shadow)
}
func panelRequest(p *panel, path, body, tok, origin string) *httptest.ResponseRecorder {
	method := "GET"
	if body != "" {
		method = "POST"
	}
	r := httptest.NewRequest(method, "http://127.0.0.1:8080"+path, strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer "+tok)
	if origin != "" {
		r.Header.Set("Origin", origin)
	}
	w := httptest.NewRecorder()
	p.ServeHTTP(w, r)
	return w
}
func panelLogin(t *testing.T, p *panel) string {
	w := panelRequest(p, "/api/login", `{"username":"test","password":"mock-pass"}`, "", "")
	if w.Code != 200 {
		t.Fatal(w.Code, w.Body)
	}
	c := w.Result().Cookies()[0]
	if c.MaxAge != 2592000 || !c.HttpOnly || c.SameSite != http.SameSiteLaxMode {
		t.Fatal("cookie flags")
	}
	return c.Value
}
func TestPanelSessions(t *testing.T) {
	p := panelFixture(t, false)
	first := panelLogin(t, p)
	second := panelLogin(t, p)
	if newAuth(false).user(first) != "test" {
		t.Fatal("missing persisted login")
	}
	r := panelRequest(p, "/api/auth/password", `{"old_password":"mock-pass","new_password":"mock-next"}`, first, "http://127.0.0.1:8080")
	if r.Code != 200 || p.auth.user(first) != "" || newAuth(false).user(second) != "" {
		t.Fatal("revocation", r.Code)
	}
	tok := r.Result().Cookies()[0].Value
	if r = panelRequest(p, "/api/logout", "{}", tok, ""); r.Code != 200 || newAuth(false).user(tok) != "" {
		t.Fatal("logout")
	}
	for i := 0; i < 5; i++ {
		if r = panelRequest(p, "/api/login", `{"username":"test","password":"wrong"}`, "", ""); r.Code != 401 {
			t.Fatal(r.Code)
		}
	}
	if r = panelRequest(p, "/api/login", `{}`, "", ""); r.Code != 429 {
		t.Fatal("missing cooldown")
	}
}
func TestPanelReadonlyAndHeaders(t *testing.T) {
	p := panelFixture(t, true)
	tok := panelLogin(t, p)
	if filePresent(sessionsFile) {
		t.Fatal("shadow modified persistent sessions")
	}
	for _, tc := range []struct {
		path, body, token, origin string
		want                      int
	}{
		{"/api/call", `{"method":"sim.switch"}`, tok, "", 403}, {"/api/battery", "", "", "", 401}, {"/api/auth/password", "{}", tok, "null", 403},
		{"/api/login", "{}", "", "http://localhost:8080", 403}, {"/api/login", "[]", "", "", 400}, {"/api/login", strings.Repeat("a", 2<<20+1), "", "", 413}, {"/vpn_overlay.json", "", "", "", 404}, {"/api/ping", "", "", "", 200},
	} {
		if r := panelRequest(p, tc.path, tc.body, tc.token, tc.origin); r.Code != tc.want {
			t.Errorf("%s %d", tc.path, r.Code)
		}
	}
	if allowedHost("example.org:8080") || allowedHost("127.0.0.1:91000") || !allowedHost("100.66.1.1:8080") {
		t.Fatal("host guard")
	}
	for path, a := range p.files {
		r := httptest.NewRequest("GET", "http://localhost"+path, nil)
		r.Header.Set("Accept-Encoding", "gzip")
		w := httptest.NewRecorder()
		p.ServeHTTP(w, r)
		z, e := gzip.NewReader(w.Body)
		if e != nil {
			t.Fatal(e)
		}
		raw, e := io.ReadAll(z)
		z.Close()
		if e != nil || !bytes.Equal(a.raw, raw) || !strings.Contains(w.Header().Get("Content-Security-Policy"), "script-src 'self';") {
			t.Fatal(path)
		}
		r.Header.Set("If-None-Match", a.tag)
		w = httptest.NewRecorder()
		p.ServeHTTP(w, r)
		if w.Code != 304 {
			t.Fatal(path, "ETag")
		}
	}
}
func TestPanelBackupJSON(t *testing.T) {
	p := panelFixture(t, false)
	token := panelLogin(t, p)
	commandMock = func(_ time.Duration, _ []byte, n string, args ...string) (string, error) {
		return `{"ok":1,"file":"{\"schema\":1}","name":"mu300-out.json"}`, nil
	}
	w := panelRequest(p, "/api/backup/download", "", token, "")
	if w.Code != 200 || !json.Valid(w.Body.Bytes()) || !strings.Contains(w.Header().Get("Content-Disposition"), "u30air-out.json") {
		t.Fatal(w.Code)
	}
}
func TestPanelDevices(t *testing.T) {
	panelFixture(t, false)
	for path, v := range map[string]string{"/proc/net/dev": "sipa_eth0: 100 0 0 0 0 0 0 0 50\nsipa_eth8: 999 0 0 0 0 0 0 0 200\n", supplyDir + "battery/temp": "283", supplyDir + "battery/current_now": "-150000", supplyDir + "usb/online": "0", "/sys/class/thermal/thermal_zone0/type": "pa-thmzone", "/sys/class/thermal/thermal_zone0/temp": "45200", "/etc/mu300/power.conf": "CHARGE_TO=60\nRESUME_AT=98\nSAVER_BELOW=9000\n"} {
		if e := writeAtomic(path, []byte(v), 0600); e != nil {
			t.Fatal(e)
		}
	}
	if rate.sample()["rx_bytes"] != 100 {
		t.Fatal("SIM1")
	}
	writeAtomic("/run/mu300/sim-slot", []byte("1"), 0600)
	if v := rate.sample(); v["rx_bytes"] != 999 || v["rx_rate"] != float64(0) {
		t.Fatal("SIM2")
	}
	b := battery(true)
	if b["resume_below"] != 55 || b["saver_below"] != 20 || b["state"] != "discharging" || b["temperature_c"] != 28.3 || obj(b["thermal"])["pa"] != 45.2 {
		t.Fatal(b)
	}
	if truth(drainPolicy("hiz_drain_now")["ok"]) || filePresent(powerDir+"hiz-force") {
		t.Fatal("invalid drain")
	}
	if _, e := checkedRegs(); e == nil {
		t.Fatal("unverified charger")
	}
	os.WriteFile(pathFor("/run/mu300/sim-active-unknown"), nil, 0600)
	if activeSlot() != 0 {
		t.Fatal("unknown slot")
	}
}

func TestMaintenanceGuards(t *testing.T) {
	panelFixture(t, false)
	st := M{"pid": 81, "state": "registered", "registered": true, "engine": "ims-go"}
	if liveStatus(81, st, true, true) != nil {
		t.Fatal("idle service refused")
	}
	if liveStatus(83, st, true, true) == nil {
		t.Fatal("wrong writer accepted")
	}
	st["active_call"] = M{"state": "ringing"}
	if liveStatus(81, st, true, false) == nil {
		t.Fatal("active call")
	}
	delete(st, "active_call")
	st["voice_otp_until"] = time.Now().Unix() + 60
	if liveStatus(81, st, true, false) == nil {
		t.Fatal("armed window")
	}
	if err := saveJSON(voState, st); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(pathFor("/proc/81"), 0700); err != nil {
		t.Fatal(err)
	}
	if !simVoiceBusy() || truth(redial()["ok"]) {
		t.Fatal("redial during timed answer")
	}
	if err := writeAtomic("/run/mu300-at/cmd", nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := saveJSON(voState, M{}); err != nil {
		t.Fatal(err)
	}
	if !simCallsBusy(1) {
		t.Fatal("unconfirmed call status should block SIM change")
	}
}
