package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

var (
	euRSPRoots = sync.OnceValue(func() *x509.CertPool {
		p := x509.NewCertPool()
		p.AppendCertsFromPEM([]byte(euRSPAnchors))
		return p
	})
	euRSPName       = regexp.MustCompile("(?i)^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$")
	errRSPProtocol  = errors.New("eSIM HTTPS 请求或响应格式无效")
	errRSPTransport = errors.New("eSIM 安全连接或运营商响应未确认")
)

// This check runs after Go has verified the chain, validity, DNS name and
// serverAuth. RSP signing/ECASD certificates must never authenticate a DP
// TLS server, even when they chain to the same GSMA CI.
func euCheckDPTLS(c tls.ConnectionState) error {
	for _, chain := range c.VerifiedChains {
		if len(chain) != 2 {
			continue
		}
		leaf := chain[0]
		if leaf.IsCA || leaf.KeyUsage&x509.KeyUsageDigitalSignature == 0 ||
			!slices.Contains(leaf.ExtKeyUsage, x509.ExtKeyUsageServerAuth) ||
			leaf.PublicKeyAlgorithm != x509.ECDSA || !bytes.Equal(leaf.AuthorityKeyId, chain[1].SubjectKeyId) {
			continue
		}
		for _, oid := range leaf.PolicyIdentifiers {
			switch oid.String() {
			case "2.23.146.1.2.1.3", "2.23.146.1.2.1.0.0.1.0":
				return nil
			}
		}
	}
	return errRSPTransport
}

// Never share roots between the proxy and the inner DP connection. For an
// HTTPS proxy net/http calls DialTLSContext for the first hop only, then
// applies TLSClientConfig to the origin after CONNECT. No ambient proxies.
func euRSPTransport(proxy string, roots *x509.CertPool) (*http.Transport, error) {
	if roots == nil {
		return nil, errRSPTransport
	}
	d := &net.Dialer{Timeout: 12 * time.Second}
	tr := &http.Transport{
		DialContext: d.DialContext, DisableKeepAlives: true, DisableCompression: true,
		TLSHandshakeTimeout: 15 * time.Second, ResponseHeaderTimeout: 35 * time.Second,
		MaxResponseHeaderBytes: 64 << 10,
		TLSClientConfig:        &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots, VerifyConnection: euCheckDPTLS},
	}
	if proxy == "" {
		return tr, nil
	}
	p, err := url.Parse(proxy)
	if err != nil || (p.Scheme != "https" && p.Scheme != "socks5h") || p.Hostname() == "" || p.Port() == "" || p.Path != "" || p.RawQuery != "" || p.Fragment != "" {
		return nil, errRSPProtocol
	}
	tr.Proxy = http.ProxyURL(p)
	if p.Scheme == "https" {
		pd := &tls.Dialer{NetDialer: d, Config: &tls.Config{MinVersion: tls.VersionTLS12, ServerName: p.Hostname()}}
		tr.DialTLSContext = pd.DialContext
	}
	return tr, nil
}

const euES9Path = "/gsma/rsp2/es9plus/"

// lpac v2.3.0 sends ES9+ over the stdio driver. Recreate the three fixed
// headers here instead of forwarding arbitrary headers or cookies.
func euRSPRequest(ctx context.Context, args []string, payload M) (*http.Request, bool, error) {
	raw, _ := payload["url"].(string)
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || len(u.Host) > 253 ||
		!euRSPName.MatchString(u.Hostname()) || (u.Port() != "" && u.Port() != "443") ||
		strings.HasSuffix(u.Host, ":") || raw != "https://"+u.Host+u.Path || !strings.HasPrefix(u.Path, euES9Path) {
		return nil, false, errRSPProtocol
	}
	verb := strings.TrimPrefix(u.Path, euES9Path)
	receipt := verb == "handleNotification"
	switch verb {
	case "initiateAuthentication", "authenticateClient", "getBoundProfilePackage", "cancelSession":
		if len(args) < 4 || args[0] != "profile" || args[1] != "download" || args[2] != "-s" || !strings.EqualFold(u.Host, args[3]) {
			return nil, false, errRSPProtocol
		}
	case "handleNotification":
		if len(args) < 3 || args[0] != "notification" || args[1] != "process" {
			return nil, false, errRSPProtocol
		}
	default:
		return nil, false, errRSPProtocol
	}
	tx, _ := payload["tx"].(string)
	if len(tx) == 0 || len(tx) > 1<<20 {
		return nil, false, errRSPProtocol
	}
	body, err := hex.DecodeString(tx)
	if err != nil || !euRSPObject(body) {
		return nil, false, errRSPProtocol
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, raw, bytes.NewReader(body))
	if err != nil {
		return nil, false, errRSPProtocol
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Admin-Protocol", "gsma/rsp/v2.2.0")
	req.Header.Set("User-Agent", "gsma-rsp-lpad")
	return req, receipt, nil
}

func euRSPObject(b []byte) bool {
	b = bytes.TrimSpace(b)
	return len(b) > 1 && b[0] == '{' && json.Valid(b)
}

// RoundTrip performs one POST. Do not follow redirects or pass an HTML
// proxy page to lpac, which treats a 2xx notification as permission to
// remove it. Return only generic errors, never operator bodies or URLs.
func euRSPPost(tr http.RoundTripper, req *http.Request, receipt bool) (M, error) {
	resp, err := tr.RoundTrip(req)
	if err != nil {
		return nil, errRSPTransport
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, errRSPTransport
	}
	const limit = 1 << 20
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(b) > limit {
		return nil, errRSPTransport
	}
	if receipt {
		if !((resp.StatusCode == 204 || resp.StatusCode == 200) && len(bytes.TrimSpace(b)) == 0) {
			var result struct {
				Header struct {
					Status struct {
						Value string `json:"status"`
					} `json:"functionExecutionStatus"`
				} `json:"header"`
			}
			if !euRSPObject(b) || json.Unmarshal(b, &result) != nil || result.Header.Status.Value != "Executed-Success" {
				return nil, errRSPProtocol
			}
		}
	} else if !euRSPObject(b) {
		return nil, errRSPProtocol
	}
	return M{"rcode": resp.StatusCode, "rx": hex.EncodeToString(b)}, nil
}

func euHTTPExchange(ctx context.Context, proxy string, args []string, payload M) (M, error) {
	ctx, cancel := context.WithTimeout(ctx, 50*time.Second)
	defer cancel()
	req, receipt, err := euRSPRequest(ctx, args, payload)
	if err != nil {
		return nil, err
	}
	tr, err := euRSPTransport(proxy, euRSPRoots())
	if err != nil {
		return nil, err
	}
	defer tr.CloseIdleConnections()
	return euRSPPost(tr, req, receipt)
}
