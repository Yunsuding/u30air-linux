package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"maps"
	"mime"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

//go:embed web/index.html web/app.js web/app.css web/jsqr.min.js web/modules/*.js web/panels/*.html
var assets embed.FS

const policy = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self'; connect-src 'self'; font-src 'self' data:; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'"

type asset struct {
	raw, compressed []byte
	tag, ver        string
}
type panel struct {
	auth        *authStore
	files       map[string]asset
	workers     chan struct{}
	largeUpload sync.Mutex
	deviceID    string
	tlsPort     int
	tlsStore    *tlsCertStore
}

func newPanel(shadow bool) *panel {
	p := &panel{auth: newAuth(shadow), files: map[string]asset{}, workers: make(chan struct{}, 32), deviceID: loadOrCreateDeviceID(shadow)}
	err := fs.WalkDir(assets, "web", func(name string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		data, err := assets.ReadFile(name)
		if err != nil {
			return err
		}
		var b bytes.Buffer
		gz, _ := gzip.NewWriterLevel(&b, gzip.BestSpeed)
		gz.Write(data)
		gz.Close()
		sum := sha256.Sum256(data)
		verSum := sha256.Sum256(bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n")))
		p.files[strings.TrimPrefix(name, "web")] = asset{data, b.Bytes(), fmt.Sprintf(`W/"%x"`, sum), fmt.Sprintf("%x", verSum)[:8]}
		return nil
	})
	if err != nil {
		panic(err)
	}
	return p
}
func response(w http.ResponseWriter, status int, v M) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}
func parseHTTPQValue(s string) (float64, bool) {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0, false
	}
	if strings.HasPrefix(s, "0") {
		if len(s) > 1 {
			if s[1] != '.' || len(s) > 5 {
				return 0, false
			}
			for i := 2; i < len(s); i++ {
				if s[i] < '0' || s[i] > '9' {
					return 0, false
				}
			}
		}
	} else if strings.HasPrefix(s, "1") {
		if len(s) > 1 {
			if s[1] != '.' || len(s) > 5 {
				return 0, false
			}
			for i := 2; i < len(s); i++ {
				if s[i] != '0' {
					return 0, false
				}
			}
		}
	} else {
		return 0, false
	}
	q, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return 0, false
	}
	return q, true
}
func negotiateEncoding(values []string) string {
	joined := strings.TrimSpace(strings.Join(values, ","))
	if joined == "" {
		return "identity"
	}
	hasGzip, gzipQ := false, 0.0
	hasIdentity, identityQ := false, 0.0
	hasStar, starQ := false, 0.0
	for _, entry := range strings.Split(joined, ",") {
		parts := strings.Split(entry, ";")
		coding := strings.TrimSpace(parts[0])
		if coding == "" {
			continue
		}
		isGzip := strings.EqualFold(coding, "gzip")
		isIdentity := strings.EqualFold(coding, "identity")
		isStar := coding == "*"
		if !isGzip && !isIdentity && !isStar {
			continue
		}
		q := 1.0
		validQ := true
		seenQ := false
		for _, p := range parts[1:] {
			param := strings.TrimSpace(p)
			if param == "" {
				continue
			}
			k, v, ok := strings.Cut(param, "=")
			if !strings.EqualFold(strings.TrimSpace(k), "q") {
				continue
			}
			if !ok || seenQ {
				validQ = false
				break
			}
			seenQ = true
			parsed, ok := parseHTTPQValue(v)
			if !ok {
				validQ = false
				break
			}
			q = parsed
		}
		if !validQ {
			continue
		}
		if isGzip {
			if !hasGzip || q > gzipQ {
				hasGzip, gzipQ = true, q
			}
		} else if isIdentity {
			if !hasIdentity || q > identityQ {
				hasIdentity, identityQ = true, q
			}
		} else if isStar {
			if !hasStar || q > starQ {
				hasStar, starQ = true, q
			}
		}
	}
	effGzipQ := 0.0
	if hasGzip {
		effGzipQ = gzipQ
	} else if hasStar {
		effGzipQ = starQ
	}
	effIdentityQ := 1.0
	if hasIdentity {
		effIdentityQ = identityQ
	} else if hasStar {
		effIdentityQ = starQ
	}
	if effGzipQ == 0 && effIdentityQ == 0 {
		return ""
	}
	if effGzipQ > 0 && (!hasIdentity || effGzipQ >= effIdentityQ) {
		return "gzip"
	}
	return "identity"
}
func (p *panel) static(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	if path == "/" {
		path = "/index.html"
	}
	f, ok := p.files[path]
	if !ok {
		if path == "/favicon.ico" {
			w.WriteHeader(204)
			return
		}
		http.NotFound(w, r)
		return
	}
	h := w.Header()
	h.Set("Vary", "Accept-Encoding")
	enc := negotiateEncoding(r.Header.Values("Accept-Encoding"))
	if enc == "" {
		http.Error(w, "Not Acceptable", http.StatusNotAcceptable)
		return
	}
	h.Set("ETag", f.tag)
	h.Set("Content-Type", map[string]string{".js": "application/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".html": "text/html; charset=utf-8"}[filepath.Ext(path)])
	if path == "/index.html" {
		h.Set("Cache-Control", "no-cache, must-revalidate")
	} else {
		h.Set("Cache-Control", "public, max-age=0, must-revalidate")
		if v := r.URL.Query().Get("v"); v != "" && v == f.ver {
			h.Set("Cache-Control", "public, max-age=31536000, immutable")
		}
	}
	data := f.raw
	if enc == "gzip" {
		data = f.compressed
		h.Set("Content-Encoding", "gzip")
	}
	http.ServeContent(w, r, path, time.Time{}, bytes.NewReader(data))
}

var recID = regexp.MustCompile(`^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb)$`)

func sendFile(w http.ResponseWriter, r *http.Request, recording bool) {
	var base, key, ctype, disposition, name string
	if recording {
		base = os.Getenv("MU300_VOWIFI_VOICEMAIL_DIR")
		if base == "" {
			base = "/run/mu300/voicemail"
		}
		key = r.URL.Query().Get("id")
		if !recID.MatchString(key) {
			response(w, 400, failure("invalid_recording_id"))
			return
		}
		name = key
		disposition = "inline"
		ctype = map[string]string{".wav": "audio/wav", ".amr": "audio/amr", ".awb": "audio/amr-wb"}[filepath.Ext(key)]
	} else {
		res := muAPI("backup.export", M{})
		if payload := str(res["file"]); truth(res["ok"]) && json.Valid([]byte(payload)) {
			name := strings.Replace(filepath.Base(str(res["name"])), "mu300-", "u30air-", 1)
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
			http.ServeContent(w, r, name, time.Time{}, strings.NewReader(payload))
			return
		}
		base = "/tmp"
		var err error
		key, err = filepath.Rel(base, str(res["file"]))
		if err != nil || !filepath.IsLocal(key) || !strings.HasSuffix(key, ".tar.gz") {
			response(w, 500, failure("backup_failed"))
			return
		}
		name = filepath.Base(key)
		if n := str(res["name"]); n != "" {
			name = filepath.Base(n)
		}
		name = strings.Replace(name, "mu300-", "u30air-", 1)
		disposition = "attachment"
		ctype = "application/gzip"
	}
	root, e := os.OpenRoot(pathFor(base))
	if e != nil {
		response(w, 404, failure("not_found"))
		return
	}
	defer root.Close()
	f, e := root.Open(key)
	if e != nil {
		response(w, 404, failure("not_found"))
		return
	}
	if !recording {
		defer root.Remove(key)
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil || !st.Mode().IsRegular() {
		response(w, 404, failure("not_found"))
		return
	}
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("Content-Disposition", mime.FormatMediaType(disposition, map[string]string{"filename": name}))
	http.ServeContent(w, r, name, time.Time{}, f)
}
func (p *panel) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Content-Security-Policy", policy)
	h.Set("Referrer-Policy", "same-origin")
	h.Set("X-Frame-Options", "DENY")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Cache-Control", "no-store")
	if !allowedHost(r.Host) {
		response(w, 403, failure("invalid_host"))
		return
	}
	select {
	case p.workers <- struct{}{}:
		defer func() { <-p.workers }()
	default:
		response(w, 503, failure("busy"))
		return
	}
	defer func() {
		if e := recover(); e != nil {
			log.Printf("panel request failed (%T)", e)
			response(w, 500, failure("internal_error"))
		}
	}()
	path := r.URL.Path
	switch r.Method {
	case "OPTIONS":
		h.Set("Allow", "GET, HEAD, OPTIONS, POST")
		w.WriteHeader(204)
		return
	case "HEAD", "GET":
		if !strings.HasPrefix(path, "/api/") {
			p.static(w, r)
			return
		}
		if path == "/api/ping" {
			res := M{"ok": 1, "service": "u30air-webui", "status": "online", "panel_version": panelVersion, "api_level": panelAPILevel}
			if p.deviceID != "" {
				res["device_id"] = p.deviceID
			}
			if p.tlsStore != nil && p.tlsPort > 0 {
				res["tls_enabled"] = true
				res["tls_port"] = p.tlsPort
				if fp := p.tlsStore.Fingerprint(); fp != "" {
					res["tls_sha256"] = fp
				}
			}
			response(w, 200, res)
			return
		}
		user := p.auth.user(requestToken(r))
		if path == "/api/auth/status" {
			var name any
			if user != "" {
				name = user
			}
			response(w, 200, M{"ok": 1, "authenticated": user != "", "username": name})
			return
		}
		if user == "" {
			response(w, 401, failure("unauthorized"))
			return
		}
		q := M{}
		for k := range r.URL.Query() {
			q[k] = r.URL.Query().Get(k)
		}
		if p.auth.shadow {
			switch path {
			case "/api/realtime_net", "/api/overview", "/api/cellular_ip", "/api/cellular/ip", "/api/cellular_qos", "/api/battery", "/api/cockpit/status", "/api/bluetooth/status", "/api/logs/status", "/api/lan/policies", "/api/vowifi/recording":
			default:
				response(w, 403, failure("read_only"))
				return
			}
		}
		switch path {
		case "/api/backup/download", "/api/vowifi/recording":
			sendFile(w, r, path == "/api/vowifi/recording")
			return
		case "/api/wifi/clients", "/api/lan/policies", "/api/vpn/exit_ip", "/api/realtime_net", "/api/overview", "/api/cellular_ip", "/api/cellular/ip", "/api/cellular_qos", "/api/battery", "/api/cockpit/status", "/api/bluetooth/status", "/api/logs/status":
			response(w, 200, dispatch(path, q))
			return
		}
	case "POST":
		if !sameOrigin(r) {
			response(w, 403, failure("csrf_blocked"))
			return
		}
		const maxBody = 2 << 20
		limit := int64(maxBody)
		if path == "/api/call" && (r.ContentLength > maxBody || r.ContentLength < 0) && !p.auth.shadow && p.auth.user(requestToken(r)) != "" {
			// Only authenticated backup imports can carry a 4 MiB file escaped as JSON.
			if !p.largeUpload.TryLock() {
				response(w, 503, failure("busy"))
				return
			}
			defer p.largeUpload.Unlock()
			limit = maxBackupRequest
		}
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			response(w, 413, failure("payload_too_large"))
			return
		}
		if len(body) > maxBody {
			var header map[string]json.RawMessage
			if json.Unmarshal(body, &header) != nil || string(header["method"]) != `"backup.import"` {
				response(w, 413, failure("payload_too_large"))
				return
			}
		}
		q := M{}
		if err != nil || !utf8.Valid(body) || (len(bytes.TrimSpace(body)) > 0 && (json.Unmarshal(body, &q) != nil || q == nil)) {
			response(w, 400, failure("bad_request"))
			return
		}
		if path == "/api/login" || path == "/api/logout" || path == "/api/auth/password" {
			status, v := p.auth.auth(w, r, q)
			response(w, status, v)
			return
		}
		if p.auth.user(requestToken(r)) == "" {
			response(w, 401, failure("unauthorized"))
			return
		}
		if p.auth.shadow {
			response(w, 403, failure("read_only"))
			return
		}
		switch path {
		case "/api/call":
			method, _ := q["method"].(string)
			if !rpcName.MatchString(method) {
				response(w, 400, failure("missing_method"))
				return
			}
			response(w, 200, dispatch(method, obj(q["req"])))
			return
		case "/api/cockpit/toggle", "/api/bluetooth/toggle", "/api/logs/clean", "/api/logs/policy", "/api/wifi/kick", "/api/wifi/block", "/api/wifi/unblock", "/api/lan/bind", "/api/lan/unbind":
			response(w, 200, dispatch(path, q))
			return
		}
	default:
		response(w, 405, failure("method_not_allowed"))
		return
	}
	response(w, 404, failure("not_found"))
}

var rpcName = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9._-]{0,95}$`)

func dispatch(method string, q M) M {
	for _, name := range []string{"monitor", "power", "vpn", "sim", "comm"} {
		if res := callBackend(name, method, q); res != nil {
			return res
		}
	}
	if strings.HasPrefix(method, "/") {
		return failure("not_found")
	}
	if method == "wifi.set" {
		q = maps.Clone(q)
		if s, ok := q["country"].(string); ok {
			q["country"] = strings.ToUpper(strings.TrimSpace(s))
		}
	}
	res := muAPI(method, q)
	if method == "traffic.set" && truth(res["ok"]) {
		simClearTraffic()
		home.clear()
	}
	if method == "wifi.set" && truth(res["ok"]) {
		callBackend("monitor", "_sync_wifi", M{})
	}
	if method == "data" || method == "data.get" {
		if ip := callBackend("monitor", "_ip", M{}); ip != nil {
			attachIP(res, ip)
			res["cellular_ip"] = ip
		}
	}
	return res
}
func attachIP(data, ip M) {
	if str(data["address"]) == "" {
		data["address"] = ip["ipv4"]
	}
	for _, k := range []string{"ipv4", "ipv6", "public_ipv4"} {
		data[k] = ip[k]
	}
}
func main() {
	if cmd := commands[filepath.Base(os.Args[0])]; cmd != nil {
		os.Exit(cmd(os.Args[1:]))
	}
	if len(os.Args) > 1 {
		if cmd := commands[os.Args[1]]; cmd != nil {
			os.Exit(cmd(os.Args[2:]))
		}
	}
	shadow := flag.Bool("shadow", false, "loopback read-only comparison; no background workers or persistent sessions")
	listen := flag.String("listen", "0.0.0.0:8080", "HTTP address")
	tlsListen := flag.String("tls-listen", "", "HTTPS address (default 0.0.0.0:8443 outside shadow; set off to disable)")
	flag.Parse()
	if flag.NArg() > 0 {
		log.Fatal("unknown command")
	}
	tlsFlagSet := false
	flag.Visit(func(f *flag.Flag) {
		if f.Name == "tls-listen" {
			tlsFlagSet = true
		}
	})
	if *shadow {
		host, _, err := net.SplitHostPort(*listen)
		if err != nil || !net.ParseIP(host).IsLoopback() {
			log.Fatal("shadow requires a loopback address")
		}
	}
	tlsAddr := resolveTLSListen(*shadow, *listen, *tlsListen)
	tlsExplicit := tlsFlagSet || (!*shadow && strings.TrimSpace(os.Getenv("U30_TLS_LISTEN")) != "")
	if *shadow && tlsAddr != "" {
		host, _, err := net.SplitHostPort(tlsAddr)
		if err != nil || !net.ParseIP(host).IsLoopback() {
			log.Fatal("shadow tls-listen requires a loopback address")
		}
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	handler := newPanel(*shadow)
	s := http.Server{Handler: handler, ReadHeaderTimeout: 6 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 180 * time.Second, IdleTimeout: 45 * time.Second, MaxHeaderBytes: 32 << 10}
	var tlsServer *http.Server
	var tlsLn net.Listener
	if tlsAddr != "" {
		store, tErr := newTLSCertStore(*shadow)
		if tErr != nil || store == nil {
			msg := fmt.Sprintf("HTTPS listener disabled: certificate unavailable (%v)", tErr)
			if tlsExplicit {
				log.Fatal(msg)
			}
			log.Print(msg)
		} else if l, lErr := net.Listen("tcp", tlsAddr); lErr != nil {
			msg := fmt.Sprintf("HTTPS listener disabled: bind %s failed (%v)", tlsAddr, lErr)
			if tlsExplicit {
				log.Fatal(msg)
			}
			log.Print(msg)
		} else {
			tlsCfg := store.TLSConfig()
			tlsLn = tls.NewListener(l, tlsCfg)
			if tcpAddr, ok := l.Addr().(*net.TCPAddr); ok {
				handler.tlsPort = tcpAddr.Port
			}
			handler.tlsStore = store
			tlsServer = &http.Server{Handler: handler, TLSConfig: tlsCfg, ReadHeaderTimeout: 6 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 180 * time.Second, IdleTimeout: 45 * time.Second, MaxHeaderBytes: 32 << 10}
		}
	}
	if !*shadow {
		for _, name := range []string{"vpn", "power", "monitor", "sim", "comm"} {
			if fn := backends[name].start; fn != nil {
				fn(ctx)
			}
		}
	}
	done := make(chan struct{})
	go func() {
		<-ctx.Done()
		timeout, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = s.Shutdown(timeout)
		}()
		if tlsServer != nil {
			wg.Add(1)
			go func() {
				defer wg.Done()
				_ = tlsServer.Shutdown(timeout)
			}()
		}
		wg.Wait()
		close(done)
	}()
	if tlsServer != nil {
		go func() {
			if e := tlsServer.Serve(tlsLn); e != nil && e != http.ErrServerClosed {
				log.Printf("HTTPS server stopped: %v", e)
			}
		}()
	}
	if e := s.Serve(ln); e != nil && e != http.ErrServerClosed {
		log.Fatal(e)
	}
	<-done
}
