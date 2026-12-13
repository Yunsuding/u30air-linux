package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestEURSPRoots(t *testing.T) {
	// SHA-256 over DER, indexed by the complete Subject Key Identifier.
	want := map[string]string{
		"81370f5125d0b1d408d4c3b232e6d25e795bebfb": "5e3e91fd454327c3af5d32a7a73bbc59fe43aa7d85fd32d5db44423f80a56bb3",
		"4c27967ad20c14b391e9601e41e604ad57c0222f": "9c9fa2e94602c260137122d9704d79993a6ef6d067ce0999ec2f4c109dd7a1a2",
	}
	pool := x509.NewCertPool()
	for b := []byte(euRSPAnchors); len(bytes.TrimSpace(b)) > 0; {
		block, rest := pem.Decode(b)
		if block == nil || block.Type != "CERTIFICATE" {
			t.Fatal("invalid RSP anchor")
		}
		c, err := x509.ParseCertificate(block.Bytes)
		if err != nil || !c.IsCA || c.CheckSignatureFrom(c) != nil {
			t.Fatal("RSP anchor is not a self-signed CA")
		}
		id := hex.EncodeToString(c.SubjectKeyId)
		if want[id] != fmt.Sprintf("%x", sha256.Sum256(block.Bytes)) {
			t.Fatalf("unrecognized or duplicate root %s", id)
		}
		delete(want, id)
		pool.AddCert(c)
		b = rest
	}
	if len(want) != 0 || !pool.Equal(euRSPRoots()) {
		t.Fatal("RSP trust pool differs from pinned production CIs")
	}
}

const (
	euTestDP    = "dp.example.invalid"
	euTestURL   = "https://" + euTestDP + euES9Path
	euTestTLSv2 = "2.23.146.1.2.1.3"
	euTestTLSv3 = "2.23.146.1.2.1.0.0.1.0"
)

func TestEURSPRequest(t *testing.T) {
	dl := []string{"profile", "download", "-s", euTestDP}
	notify := []string{"notification", "process", "-r", "7"}
	for _, step := range []string{"initiateAuthentication", "authenticateClient", "getBoundProfilePackage", "cancelSession", "handleNotification"} {
		args := dl
		wantReceipt := step == "handleNotification"
		if wantReceipt {
			args = notify
		}
		req, receipt, err := euRSPRequest(t.Context(), args, M{"url": euTestURL + step, "tx": "7b7d", "headers": []string{"Authorization: ignored", "Cookie: ignored"}})
		if err != nil || receipt != wantReceipt || req.Method != "POST" || req.URL.String() != euTestURL+step {
			t.Fatal(step, err)
		}
		body, err := io.ReadAll(req.Body)
		req.Body.Close()
		if err != nil || string(body) != "{}" || len(req.Header) != 3 || req.Header.Get("Content-Type") != "application/json" ||
			req.Header.Get("X-Admin-Protocol") != "gsma/rsp/v2.2.0" || req.Header.Get("User-Agent") != "gsma-rsp-lpad" {
			t.Fatal("unexpected request body or headers", step)
		}
	}
	bad := func(args []string, target string, tx any) {
		t.Helper()
		req, _, err := euRSPRequest(t.Context(), args, M{"url": target, "tx": tx})
		if err != errRSPProtocol || req != nil {
			t.Errorf("unsafe request accepted: %q", target)
		}
	}
	const step = "authenticateClient"
	for _, target := range []string{
		"http://" + euTestDP + euES9Path + step, "https://user@" + euTestDP + euES9Path + step,
		"https://other.invalid" + euES9Path + step, euTestURL + step + "?secret", euTestURL + step + "#f",
		euTestURL + "%61uthenticateClient", euTestURL + "../" + step, euTestURL + "other", euTestURL + "handleNotification",
	} {
		bad(dl, target, "7b7d")
	}
	for _, host := range []string{"localhost", "127.0.0.1", "[::1]", "invalid..example", "test.invalid:8443", "test.invalid:", "-bad.invalid", strings.Repeat("x", 64) + ".invalid"} {
		bad(notify, "https://"+host+euES9Path+"handleNotification", "7b7d")
	}
	for _, tx := range []any{nil, 7, "", "7b7", "zz", "5b5d", "7b7d7b7d", "7b" + strings.Repeat("20", 1<<19) + "7d"} {
		bad(dl, euTestURL+step, tx)
	}
	bad(nil, euTestURL+step, "7b7d")
	bad(notify, euTestURL+step, "7b7d")
	bad([]string{"notification", "remove", "-r", "7"}, euTestURL+"handleNotification", "7b7d")
}

type euTestRoundTrip func(*http.Request) (*http.Response, error)

func (f euTestRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestEURSPResponses(t *testing.T) {
	const success = `{"header":{"functionExecutionStatus":{"status":"Executed-Success"}}}`
	for _, tc := range []struct {
		code    int
		body    string
		receipt bool
		want    error
	}{
		{200, "{}", false, nil}, {200, " \n{} ", false, nil},
		{204, "", true, nil}, {200, "", true, nil}, {200, success, true, nil},
		{204, "", false, errRSPProtocol}, {200, "[]", false, errRSPProtocol},
		{200, "{}garbage", false, errRSPProtocol}, {200, "<html>proxy login</html>", false, errRSPProtocol},
		{200, "<html>proxy login</html>", true, errRSPProtocol}, {202, "", true, errRSPProtocol},
		{200, "{}", true, errRSPProtocol}, {200, strings.Replace(success, "Executed-Success", "Failed", 1), true, errRSPProtocol},
		{307, success, true, errRSPTransport}, {301, "{}", false, errRSPTransport},
		{403, success, true, errRSPTransport}, {500, "{}", false, errRSPTransport},
		{200, "{" + strings.Repeat(" ", 1<<20) + "}", false, errRSPTransport},
		{0, "", false, errRSPTransport},
	} {
		calls := 0
		tr := euTestRoundTrip(func(*http.Request) (*http.Response, error) {
			calls++
			if tc.code == 0 {
				return nil, errors.New("sensitive transport details")
			}
			return &http.Response{StatusCode: tc.code, Header: http.Header{"Location": {"https://other.invalid/"}}, Body: io.NopCloser(strings.NewReader(tc.body))}, nil
		})
		req, _ := http.NewRequest("POST", euTestURL+"authenticateClient", nil)
		got, err := euRSPPost(tr, req, tc.receipt)
		if calls != 1 || err != tc.want || err != nil && got != nil || err == nil && (got["rcode"] != tc.code || got["rx"] != hex.EncodeToString([]byte(tc.body))) {
			t.Errorf("code=%d receipt=%v bytes=%d attempts=%d error=%v", tc.code, tc.receipt, len(tc.body), calls, err)
		}
	}
}

// Issue short-lived, local-only certificates, without touching either real CI.
func euIssueTestTLS(t *testing.T, parent *tls.Certificate, name, policy string, expired bool) tls.Certificate {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: name},
		NotBefore: now.Add(-2 * time.Hour), NotAfter: now.Add(time.Hour), BasicConstraintsValid: true}
	issuer, signer := tmpl, k
	if parent == nil {
		tmpl.IsCA = true
		tmpl.KeyUsage = x509.KeyUsageCertSign
	} else {
		issuer, signer = parent.Leaf, parent.PrivateKey.(*ecdsa.PrivateKey)
		tmpl.SerialNumber = big.NewInt(2)
		tmpl.KeyUsage = x509.KeyUsageDigitalSignature
		tmpl.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth}
		if ip := net.ParseIP(name); ip != nil {
			tmpl.IPAddresses = []net.IP{ip}
		} else {
			tmpl.DNSNames = []string{name}
		}
		if policy != "" {
			oid, err := x509.ParseOID(policy)
			if err != nil {
				t.Fatal(err)
			}
			tmpl.Policies = []x509.OID{oid}
		}
		if expired {
			tmpl.NotAfter = now.Add(-time.Hour)
		}
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, issuer, k.Public(), signer)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: k, Leaf: leaf}
}

func euTestTLSServer(t *testing.T, cert tls.Certificate, h http.HandlerFunc) *httptest.Server {
	t.Helper()
	s := httptest.NewUnstartedServer(h)
	s.Config.ErrorLog = log.New(io.Discard, "", 0)
	s.TLS = &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}
	s.StartTLS()
	t.Cleanup(s.Close)
	return s
}

func euTestTLSPost(t *testing.T, tr *http.Transport, ok bool) {
	t.Helper()
	defer tr.CloseIdleConnections()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "POST", euTestURL+"authenticateClient", strings.NewReader("{}"))
	if err != nil {
		t.Fatal(err)
	}
	got, err := euRSPPost(tr, req, false)
	if ok && (err != nil || got["rx"] != "7b7d") || !ok && (got != nil || err != errRSPTransport) {
		t.Fatalf("expected success=%v, got %v %v", ok, got, err)
	}
}

func TestEURSPTLS(t *testing.T) {
	ci := euIssueTestTLS(t, nil, "test CI", "", false)
	other := euIssueTestTLS(t, nil, "test CI", "", false) // same issuer name, different signing key
	roots := x509.NewCertPool()
	roots.AddCert(ci.Leaf)
	if _, err := euRSPTransport("", nil); err != errRSPTransport {
		t.Fatal("nil roots must not select ambient system roots")
	}
	for _, proxy := range []string{"http://proxy.invalid:443", "socks5://proxy.invalid:1080", "https://proxy.invalid", "https://:443", "https://proxy.invalid:443/x", "https://proxy.invalid:443?key=x", "https://proxy.invalid:443#f"} {
		if tr, err := euRSPTransport(proxy, roots); tr != nil || err != errRSPProtocol {
			t.Error("invalid proxy accepted", proxy)
		}
	}
	for _, tc := range []struct {
		desc, name, policy string
		issuer             *tls.Certificate
		expired, ok        bool
	}{
		{"v2", euTestDP, euTestTLSv2, &ci, false, true},
		{"v3", euTestDP, euTestTLSv3, &ci, false, true},
		{"wrong-key", euTestDP, euTestTLSv2, &other, false, false},
		{"wrong-host", "other.invalid", euTestTLSv2, &ci, false, false},
		{"expired", euTestDP, euTestTLSv2, &ci, true, false},
		{"dp-auth", euTestDP, "2.23.146.1.2.1.4", &ci, false, false},
		{"no-role", euTestDP, "", &ci, false, false},
	} {
		t.Run(tc.desc, func(t *testing.T) {
			var hits atomic.Int32
			cert := euIssueTestTLS(t, tc.issuer, tc.name, tc.policy, tc.expired)
			srv := euTestTLSServer(t, cert, func(w http.ResponseWriter, r *http.Request) {
				hits.Add(1)
				if r.TLS.ServerName != euTestDP || r.Method != "POST" {
					t.Error("unexpected SNI or method")
				}
				io.WriteString(w, "{}")
			})
			tr, err := euRSPTransport("", roots)
			if err != nil || tr.Proxy != nil || tr.TLSClientConfig.MinVersion < tls.VersionTLS12 || tr.TLSClientConfig.InsecureSkipVerify {
				t.Fatal("invalid direct transport")
			}
			tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
				if addr != euTestDP+":443" {
					return nil, errors.New("unexpected destination")
				}
				return (&net.Dialer{}).DialContext(ctx, network, srv.Listener.Addr().String())
			}
			euTestTLSPost(t, tr, tc.ok)
			if tc.ok && hits.Load() != 1 || !tc.ok && hits.Load() != 0 {
				t.Fatal("unexpected number of POSTs", hits.Load())
			}
		})
	}
}

func TestEURSPHTTPSProxy(t *testing.T) {
	// x509.SetFallbackRoots is process-wide and one-shot. Run with synthetic
	// system roots in a child so no other tests or system stores are affected.
	if os.Getenv("EU_TEST_HTTPS_PROXY_CHILD") != "1" {
		cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestEURSPHTTPSProxy$")
		cmd.Env = append(os.Environ(), "EU_TEST_HTTPS_PROXY_CHILD=1", "GODEBUG=x509usefallbackroots=1")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("proxy test: %v\n%s", err, out)
		}
		return
	}
	system := euIssueTestTLS(t, nil, "test public CA", "", false)
	ci := euIssueTestTLS(t, nil, "test RSP CI", "", false)
	outer, inner := x509.NewCertPool(), x509.NewCertPool()
	outer.AddCert(system.Leaf)
	inner.AddCert(ci.Leaf)
	x509.SetFallbackRoots(outer)
	for _, tc := range []struct {
		name          string
		proxyCA, dpCA *tls.Certificate
		connect, post bool
	}{
		{"separate-roots", &system, &ci, true, true},
		{"public-root-at-DP", &system, &system, true, false},
		{"RSP-root-at-proxy", &ci, &ci, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var connects, posts atomic.Int32
			dpcert := euIssueTestTLS(t, tc.dpCA, euTestDP, euTestTLSv2, false)
			proxycert := euIssueTestTLS(t, tc.proxyCA, "127.0.0.1", "", false)
			proxy := euTestTLSServer(t, proxycert, func(w http.ResponseWriter, r *http.Request) {
				connects.Add(1)
				if r.Method != "CONNECT" || r.Host != euTestDP+":443" {
					t.Error("unexpected CONNECT target")
					return
				}
				conn, rw, err := w.(http.Hijacker).Hijack()
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.Close()
				conn.SetDeadline(time.Now().Add(5 * time.Second))
				rw.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n")
				if err := rw.Flush(); err != nil {
					t.Error(err)
					return
				}
				// Terminate the tunnel in this handler. Never dial the target.
				dp := tls.Server(conn, &tls.Config{Certificates: []tls.Certificate{dpcert}, MinVersion: tls.VersionTLS12})
				in, err := http.ReadRequest(bufio.NewReader(dp))
				if err != nil {
					if tc.post {
						t.Error(err)
					}
					return
				}
				defer in.Body.Close()
				posts.Add(1)
				body, err := io.ReadAll(in.Body)
				if err != nil || !bytes.Equal(body, []byte("{}")) || in.Method != "POST" || in.Host != euTestDP ||
					dp.ConnectionState().ServerName != euTestDP || in.Header.Get("Proxy-Authorization") != "" {
					t.Error("incorrect inner request")
				}
				io.WriteString(dp, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
			})
			tr, err := euRSPTransport(proxy.URL, inner)
			if err != nil || tr.Proxy == nil || tr.DialTLSContext == nil {
				t.Fatal("missing HTTPS proxy transport")
			}
			euTestTLSPost(t, tr, tc.post)
			if connects.Load() > 1 || posts.Load() > 1 || (connects.Load() == 1) != tc.connect || (posts.Load() == 1) != tc.post {
				t.Fatalf("CONNECT=%d POST=%d", connects.Load(), posts.Load())
			}
		})
	}
}
