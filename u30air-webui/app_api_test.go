package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func decodeJSONMap(t *testing.T, body []byte) M {
	t.Helper()
	var out M
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatalf("invalid json %q: %v", string(body), err)
	}
	return out
}

func TestPingMetadataAndDeviceID(t *testing.T) {
	p := panelFixture(t, false)
	w := panelRequest(p, "/api/ping", "", "", "")
	if w.Code != 200 {
		t.Fatalf("ping status %d", w.Code)
	}
	got := decodeJSONMap(t, w.Body.Bytes())
	if got["service"] != "u30air-webui" || got["panel_version"] != panelVersion || num(got["api_level"], 0) != panelAPILevel {
		t.Fatalf("unexpected ping metadata: %v", got)
	}
	id := str(got["device_id"])
	if !validDeviceID.MatchString(id) {
		t.Fatalf("invalid device_id: %q", id)
	}
	// Restart must reuse persisted device_id.
	p2 := newPanel(false)
	if p2.deviceID != id {
		t.Fatalf("device_id changed across restart: %q != %q", p2.deviceID, id)
	}
	// Shadow mode reads existing device_id without mutating disk.
	pShadow := newPanel(true)
	if pShadow.deviceID != id {
		t.Fatalf("shadow failed to read existing device_id: %q != %q", pShadow.deviceID, id)
	}
	// Shadow mode on fresh dir must NOT create .device-id.
	oldRoot := testRoot
	testRoot = t.TempDir()
	defer func() { testRoot = oldRoot }()
	freshShadow := newPanel(true)
	if freshShadow.deviceID != "" || filePresent(deviceIDFile) {
		t.Fatalf("shadow created device_id on fresh dir: %q exists=%v", freshShadow.deviceID, filePresent(deviceIDFile))
	}
	// Corrupt .device-id must be preserved and omitted from ping.
	if err := writeAtomic(deviceIDFile, []byte("not-hex!\n"), 0600); err != nil {
		t.Fatal(err)
	}
	corrupt := newPanel(false)
	if corrupt.deviceID != "" {
		t.Fatalf("expected empty device_id for corrupt file, got %q", corrupt.deviceID)
	}
	if readText(deviceIDFile) != "not-hex!" {
		t.Fatalf("corrupt device_id file was modified")
	}
	wCorrupt := panelRequest(corrupt, "/api/ping", "", "", "")
	if _, exists := decodeJSONMap(t, wCorrupt.Body.Bytes())["device_id"]; exists {
		t.Fatalf("corrupt device_id should be omitted from /api/ping")
	}
}

func TestReturnTokenLoginAndPasswordRotation(t *testing.T) {
	p := panelFixture(t, false)
	// Omitted, string "true", and number 1 must NOT return token.
	for _, body := range []string{
		`{"username":"test","password":"mock-pass"}`,
		`{"username":"test","password":"mock-pass","return_token":"true"}`,
		`{"username":"test","password":"mock-pass","return_token":1}`,
	} {
		w := panelRequest(p, "/api/login", body, "", "")
		if w.Code != 200 {
			t.Fatalf("login failed (%s): %d %s", body, w.Code, w.Body.String())
		}
		res := decodeJSONMap(t, w.Body.Bytes())
		if _, has := res["token"]; has {
			t.Fatalf("token leaked for non-bool return_token in %s", body)
		}
	}

	// Strict JSON boolean true returns token + matching expiry + no-store.
	w := panelRequest(p, "/api/login", `{"username":"test","password":"mock-pass","remember":false,"return_token":true}`, "", "")
	if w.Code != 200 || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("login status=%d cache=%q", w.Code, w.Header().Get("Cache-Control"))
	}
	res := decodeJSONMap(t, w.Body.Bytes())
	tok := str(res["token"])
	if len(tok) != 64 || num(res["expires_in"], 0) != 86400 {
		t.Fatalf("unexpected token response: %v", res)
	}
	stored := obj(p.auth.sessions[tok])
	if int64(num(res["expires_at"], 0)) != int64(num(stored["expire"], -1)) {
		t.Fatalf("expires_at mismatch: resp=%v stored=%v", res["expires_at"], stored["expire"])
	}

	// Bearer authenticates /api/auth/status & /api/battery.
	stW := panelRequest(p, "/api/auth/status", "", tok, "")
	if stW.Code != 200 || decodeJSONMap(t, stW.Body.Bytes())["authenticated"] != true {
		t.Fatalf("auth status failed: %d %s", stW.Code, stW.Body.String())
	}

	// Password change without return_token omits token; with return_token rotates cleanly.
	pwNoTok := panelRequest(p, "/api/auth/password", `{"old_password":"mock-pass","new_password":"mock-next"}`, tok, "")
	if pwNoTok.Code != 200 {
		t.Fatalf("password change failed: %d %s", pwNoTok.Code, pwNoTok.Body.String())
	}
	if _, has := decodeJSONMap(t, pwNoTok.Body.Bytes())["token"]; has {
		t.Fatalf("password change without return_token should omit token")
	}
	if panelRequest(p, "/api/battery", "", tok, "").Code != 401 {
		t.Fatalf("old token must be revoked after password change")
	}

	// Re-login with new password mock-pass fixture -> test return_token rotation.
	w2 := panelRequest(p, "/api/login", `{"username":"test","password":"mock-pass","return_token":true}`, "", "")
	tok2 := str(decodeJSONMap(t, w2.Body.Bytes())["token"])
	pwTok := panelRequest(p, "/api/auth/password", `{"old_password":"mock-pass","new_password":"mock-next","return_token":true}`, tok2, "")
	if pwTok.Code != 200 {
		t.Fatalf("password change (return_token) failed: %d %s", pwTok.Code, pwTok.Body.String())
	}
	pwRes := decodeJSONMap(t, pwTok.Body.Bytes())
	tok3 := str(pwRes["token"])
	if len(tok3) != 64 || tok3 == tok2 || num(pwRes["expires_in"], 0) < 86400 {
		t.Fatalf("unexpected rotated token response: %v", pwRes)
	}
	if panelRequest(p, "/api/battery", "", tok2, "").Code != 401 {
		t.Fatalf("revoked bearer still accepted")
	}
	if panelRequest(p, "/api/auth/status", "", tok3, "").Code != 200 {
		t.Fatalf("rotated bearer rejected")
	}
}

func TestAuthPriorityOriginHostRateLimitAndShadow(t *testing.T) {
	t.Setenv("U30_ALLOWED_HOSTS", "u30.example.com")
	if !allowedHost("u30.example.com:8443") || allowedHost("evil.example.com:8443") {
		t.Fatalf("U30_ALLOWED_HOSTS check failed")
	}

	p := panelFixture(t, false)
	// Unauthenticated /api/auth/status returns HTTP 200 with authenticated=false.
	anonSt := panelRequest(p, "/api/auth/status", "", "", "")
	if anonSt.Code != 200 || decodeJSONMap(t, anonSt.Body.Bytes())["authenticated"] != false {
		t.Fatalf("unauthenticated status unexpected: %d %s", anonSt.Code, anonSt.Body.String())
	}

	// Login and verify invalid Bearer does NOT fall back to a valid Cookie.
	w := panelRequest(p, "/api/login", `{"username":"test","password":"mock-pass","return_token":true}`, "", "")
	tok := str(decodeJSONMap(t, w.Body.Bytes())["token"])
	cookie := w.Result().Cookies()[0]

	reqMixed := httptest.NewRequest("GET", "http://127.0.0.1:8080/api/battery", nil)
	reqMixed.AddCookie(cookie)
	reqMixed.Header.Set("Authorization", "Bearer invalid-token")
	wMixed := httptest.NewRecorder()
	p.ServeHTTP(wMixed, reqMixed)
	if wMixed.Code != 401 {
		t.Fatalf("invalid Bearer must not fall back to Cookie, got %d", wMixed.Code)
	}

	// Cross-site Referer/Origin blocked on POST.
	reqRef := httptest.NewRequest("POST", "http://127.0.0.1:8080/api/call", strings.NewReader(`{"method":"vowifi.status"}`))
	reqRef.Header.Set("Authorization", "Bearer "+tok)
	reqRef.Header.Set("Referer", "https://attacker.example/page")
	wRef := httptest.NewRecorder()
	p.ServeHTTP(wRef, reqRef)
	if wRef.Code != 403 {
		t.Fatalf("cross-site Referer should be blocked with 403, got %d", wRef.Code)
	}

	// Shadow contract: login & logout succeed in-memory; password change & business POSTs return 403 read_only.
	sp := newPanel(true)
	_ = os.Remove(pathFor(sessionsFile))
	sw := panelRequest(sp, "/api/login", `{"username":"test","password":"mock-pass","return_token":true}`, "", "")
	if sw.Code != 200 || filePresent(sessionsFile) {
		t.Fatalf("shadow login unexpected: code=%d persisted=%v", sw.Code, filePresent(sessionsFile))
	}
	sTok := str(decodeJSONMap(t, sw.Body.Bytes())["token"])
	if code := panelRequest(sp, "/api/auth/password", `{"old_password":"mock-pass","new_password":"mock-next","return_token":true}`, sTok, "").Code; code != 403 {
		t.Fatalf("shadow password change must return 403, got %d", code)
	}
	if code := panelRequest(sp, "/api/call", `{"method":"vowifi.status"}`, sTok, "").Code; code != 403 {
		t.Fatalf("shadow POST /api/call must return 403, got %d", code)
	}
	if code := panelRequest(sp, "/api/battery", "", sTok, "").Code; code != 200 {
		t.Fatalf("shadow allowlisted GET /api/battery must return 200, got %d", code)
	}
	if code := panelRequest(sp, "/api/wifi/clients", "", sTok, "").Code; code != 403 {
		t.Fatalf("shadow non-allowlisted GET must return 403, got %d", code)
	}
	if code := panelRequest(sp, "/api/logout", "{}", sTok, "").Code; code != 200 {
		t.Fatalf("shadow logout must return 200, got %d", code)
	}
}

func makeTestCertPEM(t *testing.T, cn string) ([]byte, []byte, string) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 64))
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: cn},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		DNSNames:     []string{"localhost"},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(der)
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}),
		hex.EncodeToString(sum[:])
}

func TestNativeTLSStoreAndHotReload(t *testing.T) {
	p := panelFixture(t, false)
	// Shadow on fresh dir must NOT generate cert files.
	sStore, err := newTLSCertStore(true)
	if err != nil || sStore != nil || filePresent(autoTLSCert) || filePresent(autoTLSKey) {
		t.Fatalf("shadow must not generate TLS files: err=%v store=%v", err, sStore)
	}

	// Normal mode generates persistent ECDSA self-signed cert.
	store, err := newTLSCertStore(false)
	if err != nil || store == nil || store.Source() != "self_signed" || len(store.Fingerprint()) != 64 {
		t.Fatalf("failed to generate self-signed TLS cert: %v", err)
	}
	fp1 := store.Fingerprint()
	if st, err := os.Stat(pathFor(autoTLSKey)); err != nil || st.Mode().Perm()&0077 != 0 {
		if st == nil {
			t.Fatalf("autoTLSKey missing: %v", err)
		}
		// Windows does not enforce POSIX 0600 bits; only verify on Linux/POSIX.
		if os.PathSeparator == '/' {
			t.Fatalf("autoTLSKey permissions too broad: %v", st.Mode().Perm())
		}
	}

	// Serve real loopback HTTPS and verify Secure cookie + TLS metadata in /api/ping.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p.tlsStore = store
	p.tlsPort = ln.Addr().(*net.TCPAddr).Port
	tlsLn := tls.NewListener(ln, store.TLSConfig())
	srv := &http.Server{Handler: p, TLSConfig: store.TLSConfig()}
	go func() { _ = srv.Serve(tlsLn) }()
	defer srv.Close()

	client := &http.Client{
		Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}},
		Timeout:   5 * time.Second,
	}
	base := "https://" + ln.Addr().String()
	resp, err := client.Get(base + "/api/ping")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || resp.TLS == nil || resp.TLS.Version < tls.VersionTLS12 {
		t.Fatalf("unexpected HTTPS ping response: status=%d tls=%v", resp.StatusCode, resp.TLS)
	}
	var ping M
	if err := json.NewDecoder(resp.Body).Decode(&ping); err != nil {
		t.Fatal(err)
	}
	if ping["tls_enabled"] != true || ping["tls_sha256"] != fp1 || num(ping["tls_port"], 0) != p.tlsPort {
		t.Fatalf("unexpected ping TLS fields: %v", ping)
	}
	loginResp, err := client.Post(base+"/api/login", "application/json", strings.NewReader(`{"username":"test","password":"mock-pass","return_token":true}`))
	if err != nil {
		t.Fatal(err)
	}
	defer loginResp.Body.Close()
	if loginResp.StatusCode != 200 || len(loginResp.Cookies()) == 0 || !loginResp.Cookies()[0].Secure {
		t.Fatalf("HTTPS login must set Secure cookie: status=%d cookies=%v", loginResp.StatusCode, loginResp.Cookies())
	}

	// External cert takes priority and hot-reloads on mtime update without restart.
	extCert, extKey, extFP := makeTestCertPEM(t, "u30.example.com")
	if err := os.MkdirAll(filepath.Dir(pathFor(externalTLSCert)), 0755); err != nil {
		t.Fatal(err)
	}
	if err := writeAtomic(externalTLSCert, extCert, 0644); err != nil {
		t.Fatal(err)
	}
	if err := writeAtomic(externalTLSKey, extKey, 0600); err != nil {
		t.Fatal(err)
	}
	if store.Source() != "external" || store.Fingerprint() != extFP {
		t.Fatalf("external cert hot-reload failed: src=%s fp=%s want=%s", store.Source(), store.Fingerprint(), extFP)
	}
	// Rotate external cert with bumped mtime.
	extCert2, extKey2, extFP2 := makeTestCertPEM(t, "u30-rotated.example.com")
	if err := writeAtomic(externalTLSCert, extCert2, 0644); err != nil {
		t.Fatal(err)
	}
	if err := writeAtomic(externalTLSKey, extKey2, 0600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(pathFor(externalTLSCert), future, future)
	_ = os.Chtimes(pathFor(externalTLSKey), future, future)
	if store.Fingerprint() != extFP2 {
		t.Fatalf("external cert rotation hot-reload failed: got=%s want=%s", store.Fingerprint(), extFP2)
	}
	if resolveTLSListen(true, "127.0.0.1:18081", "") != "" ||
		resolveTLSListen(false, "0.0.0.0:8080", "off") != "" ||
		resolveTLSListen(false, "0.0.0.0:8080", "") != "0.0.0.0:8443" ||
		resolveTLSListen(false, "127.0.0.1:8080", "") != "127.0.0.1:8443" ||
		resolveTLSListen(false, "[::1]:8080", "") != "[::1]:8443" {
		t.Fatalf("resolveTLSListen rules mismatch")
	}
}
