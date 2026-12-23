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
	"regexp"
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

func TestPanelStaticCacheAndGzip(t *testing.T) {
	p := panelFixture(t, false)
	cssAsset, ok := p.files["/app.css"]
	if !ok || len(cssAsset.ver) != 8 {
		t.Fatalf("missing /app.css or ver: %+v", ok)
	}
	for _, path := range []string{"/", "/index.html"} {
		r := httptest.NewRequest("GET", "http://localhost"+path, nil)
		w := httptest.NewRecorder()
		p.ServeHTTP(w, r)
		if cc := w.Header().Get("Cache-Control"); cc != "no-cache, must-revalidate" {
			t.Fatalf("%s Cache-Control = %q", path, cc)
		}
	}
	rMatch := httptest.NewRequest("GET", "http://localhost/app.css?v="+cssAsset.ver, nil)
	wMatch := httptest.NewRecorder()
	p.ServeHTTP(wMatch, rMatch)
	if cc := wMatch.Header().Get("Cache-Control"); !strings.Contains(cc, "immutable") {
		t.Fatalf("matched ?v Cache-Control = %q", cc)
	}
	rMismatch := httptest.NewRequest("GET", "http://localhost/app.css?v=deadbeef", nil)
	wMismatch := httptest.NewRecorder()
	p.ServeHTTP(wMismatch, rMismatch)
	if cc := wMismatch.Header().Get("Cache-Control"); strings.Contains(cc, "immutable") || !strings.Contains(cc, "must-revalidate") {
		t.Fatalf("mismatched ?v Cache-Control = %q", cc)
	}
	for _, tc := range []struct {
		headers  []string
		wantCode int
		wantEnc  string
	}{
		{[]string{"gzip;q=0.5"}, http.StatusOK, "gzip"},
		{[]string{"br, gzip;q=0.8"}, http.StatusOK, "gzip"},
		{[]string{"gzip;q=1.000"}, http.StatusOK, "gzip"},
		{[]string{"gzip;q=0.001"}, http.StatusOK, "gzip"},
		{[]string{"gzip;q=0"}, http.StatusOK, ""},
		{[]string{"gzip;q=0.000"}, http.StatusOK, ""},
		{[]string{"gzip;q=invalid"}, http.StatusOK, ""},
		{[]string{"gzip;q=2"}, http.StatusOK, ""},
		{[]string{"gzip;q=1.001"}, http.StatusOK, ""},
		{[]string{"gzip;q=-0.5"}, http.StatusOK, ""},
		{[]string{"gzip;q=NaN"}, http.StatusOK, ""},
		{[]string{"gzip;q=0.1234"}, http.StatusOK, ""},
		{[]string{"gzip;q"}, http.StatusOK, ""},
		{[]string{"gzip;q="}, http.StatusOK, ""},
		{[]string{"gzip;q=0.5;q=0.8"}, http.StatusOK, ""},
		{[]string{"*;q=1, identity;q=0"}, http.StatusOK, "gzip"},
		{[]string{"gzip;q=0, *;q=1"}, http.StatusOK, ""},
		{[]string{"*;q=2"}, http.StatusOK, ""},
		{[]string{"gzip;q=0.2, identity;q=0.9"}, http.StatusOK, ""},
		{[]string{"br", "gzip;q=0.8"}, http.StatusOK, "gzip"},
		{[]string{"gzip;q=0, identity;q=0"}, http.StatusNotAcceptable, ""},
		{[]string{"*;q=0"}, http.StatusNotAcceptable, ""},
	} {
		r := httptest.NewRequest("GET", "http://localhost/app.css", nil)
		for _, hv := range tc.headers {
			r.Header.Add("Accept-Encoding", hv)
		}
		w := httptest.NewRecorder()
		p.ServeHTTP(w, r)
		if w.Code != tc.wantCode || w.Header().Get("Content-Encoding") != tc.wantEnc || w.Header().Get("Vary") != "Accept-Encoding" {
			t.Fatalf("Accept-Encoding=%v code=%d Content-Encoding=%q Vary=%q, want (%d, %q, %q)", tc.headers, w.Code, w.Header().Get("Content-Encoding"), w.Header().Get("Vary"), tc.wantCode, tc.wantEnc, "Accept-Encoding")
		}
	}

	rIdx := httptest.NewRequest("GET", "http://localhost/", nil)
	rIdx.Header.Set("Accept-Encoding", "gzip")
	wIdx := httptest.NewRecorder()
	p.ServeHTTP(wIdx, rIdx)
	if wIdx.Code != http.StatusOK {
		t.Fatalf("GET / status = %d", wIdx.Code)
	}
	idxETag := wIdx.Header().Get("ETag")
	if idxETag == "" || wIdx.Header().Get("Vary") != "Accept-Encoding" {
		t.Fatalf("GET / headers ETag=%q Vary=%q", idxETag, wIdx.Header().Get("Vary"))
	}
	var idxHTML string
	if wIdx.Header().Get("Content-Encoding") == "gzip" {
		gr, err := gzip.NewReader(bytes.NewReader(wIdx.Body.Bytes()))
		if err != nil {
			t.Fatal(err)
		}
		raw, err := io.ReadAll(gr)
		if err != nil {
			t.Fatal(err)
		}
		idxHTML = string(raw)
	} else {
		idxHTML = wIdx.Body.String()
	}
	cssRe := regexp.MustCompile(`href="(/app\.css\?v=[0-9a-f]{8})"`)
	jsRe := regexp.MustCompile(`src="(/app\.js\?v=[0-9a-f]{8})"`)
	cssMatches := cssRe.FindAllStringSubmatch(idxHTML, -1)
	jsMatches := jsRe.FindAllStringSubmatch(idxHTML, -1)
	if len(cssMatches) != 1 || len(jsMatches) != 1 {
		t.Fatalf("expected 1 app.css and 1 app.js versioned ref in index.html, got css=%v js=%v", cssMatches, jsMatches)
	}
	refs := []string{cssMatches[0][1], jsMatches[0][1]}
	for _, ref := range refs {
		rAsset := httptest.NewRequest("GET", "http://localhost"+ref, nil)
		wAsset := httptest.NewRecorder()
		p.ServeHTTP(wAsset, rAsset)
		if wAsset.Code != http.StatusOK || !strings.Contains(wAsset.Header().Get("Cache-Control"), "immutable") || wAsset.Header().Get("ETag") == "" || wAsset.Header().Get("Vary") != "Accept-Encoding" {
			t.Fatalf("%s invalid response code=%d cc=%q etag=%q vary=%q", ref, wAsset.Code, wAsset.Header().Get("Cache-Control"), wAsset.Header().Get("ETag"), wAsset.Header().Get("Vary"))
		}
		rCond := httptest.NewRequest("GET", "http://localhost"+ref, nil)
		rCond.Header.Set("If-None-Match", wAsset.Header().Get("ETag"))
		wCond := httptest.NewRecorder()
		p.ServeHTTP(wCond, rCond)
		if wCond.Code != http.StatusNotModified || wCond.Header().Get("ETag") != wAsset.Header().Get("ETag") || !strings.Contains(wCond.Header().Get("Cache-Control"), "immutable") || wCond.Header().Get("Vary") != "Accept-Encoding" {
			t.Fatalf("%s conditional 304 failed code=%d cc=%q etag=%q vary=%q", ref, wCond.Code, wCond.Header().Get("Cache-Control"), wCond.Header().Get("ETag"), wCond.Header().Get("Vary"))
		}
	}
	rIdxCond := httptest.NewRequest("GET", "http://localhost/", nil)
	rIdxCond.Header.Set("If-None-Match", idxETag)
	wIdxCond := httptest.NewRecorder()
	p.ServeHTTP(wIdxCond, rIdxCond)
	if wIdxCond.Code != http.StatusNotModified || wIdxCond.Header().Get("Cache-Control") != "no-cache, must-revalidate" || wIdxCond.Header().Get("ETag") != idxETag || wIdxCond.Header().Get("Vary") != "Accept-Encoding" {
		t.Fatalf("/ conditional 304 failed code=%d cc=%q etag=%q vary=%q", wIdxCond.Code, wIdxCond.Header().Get("Cache-Control"), wIdxCond.Header().Get("ETag"), wIdxCond.Header().Get("Vary"))
	}
}

func TestSecFetchSiteCSRF(t *testing.T) {
	p := &panel{auth: newAuth(true), workers: make(chan struct{}, 2)}
	for _, tc := range []struct {
		name     string
		sfs      string
		wantCode int
	}{
		{"cross-site blocked", "cross-site", http.StatusForbidden},
		{"same-site blocked", "same-site", http.StatusForbidden},
		{"same-origin allowed", "same-origin", http.StatusUnauthorized},
		{"none allowed", "none", http.StatusUnauthorized},
		{"absent allowed", "", http.StatusUnauthorized},
	} {
		r := httptest.NewRequest("POST", "http://localhost/api/call", strings.NewReader(`{"method":"system.status"}`))
		if tc.sfs != "" {
			r.Header.Set("Sec-Fetch-Site", tc.sfs)
		}
		w := httptest.NewRecorder()
		p.ServeHTTP(w, r)
		if w.Code != tc.wantCode {
			t.Fatalf("%s: Sec-Fetch-Site=%q code=%d want %d body=%s", tc.name, tc.sfs, w.Code, tc.wantCode, w.Body.String())
		}
		if tc.wantCode == http.StatusForbidden && !strings.Contains(w.Body.String(), "csrf_blocked") {
			t.Fatalf("%s: expected csrf_blocked, got %s", tc.name, w.Body.String())
		}
	}
}
