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
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	externalTLSCert = "/etc/mu300/tls/cert.pem"
	externalTLSKey  = "/etc/mu300/tls/key.pem"
	autoTLSCert     = "/opt/u30air-webui/.tls-cert.pem"
	autoTLSKey      = "/opt/u30air-webui/.tls-key.pem"
	defaultTLSAddr  = "0.0.0.0:8443"
)

func init() {
	registerCLI("tls-fingerprint", tlsFingerprintCLI)
}

func resolveTLSListen(shadow bool, httpListen, flagVal string) string {
	val := strings.TrimSpace(flagVal)
	if shadow {
		switch strings.ToLower(val) {
		case "", "off", "disabled", "0", "false", "none":
			return ""
		}
		return val
	}
	if val == "" {
		val = strings.TrimSpace(os.Getenv("U30_TLS_LISTEN"))
	}
	if val == "" {
		host, _, err := net.SplitHostPort(strings.TrimSpace(httpListen))
		if err != nil {
			return defaultTLSAddr
		}
		return net.JoinHostPort(host, "8443")
	}
	switch strings.ToLower(val) {
	case "off", "disabled", "0", "false", "none":
		return ""
	}
	return val
}

type tlsCertStore struct {
	mu       sync.Mutex
	shadow   bool
	cert     *tls.Certificate
	sha256   string
	source   string
	certPath string
	keyPath  string
	certMod    time.Time
	keyMod     time.Time
	certSize   int64
	keySize    int64
	failKey    string
	retryAfter time.Time
	lastWarn   time.Time
}

func loadRegularPair(certPath, keyPath string) (*tls.Certificate, string, time.Time, time.Time, int64, int64, *x509.Certificate, error) {
	cReal, kReal := pathFor(certPath), pathFor(keyPath)
	cst, err := os.Lstat(cReal)
	if err != nil || !cst.Mode().IsRegular() {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, errors.New("certificate not a regular file")
	}
	kst, err := os.Lstat(kReal)
	if err != nil || !kst.Mode().IsRegular() {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, errors.New("private key not a regular file")
	}
	// Reject group-writable or world-accessible private keys on POSIX.
	if os.PathSeparator == '/' && kst.Mode().Perm()&0027 != 0 {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, errors.New("private key permissions too broad")
	}
	certBytes, err := os.ReadFile(cReal)
	if err != nil {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, err
	}
	keyBytes, err := os.ReadFile(kReal)
	if err != nil {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, err
	}
	pair, err := tls.X509KeyPair(certBytes, keyBytes)
	if err != nil || len(pair.Certificate) == 0 {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, errors.New("invalid TLS certificate/key pair")
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		return nil, "", time.Time{}, time.Time{}, 0, 0, nil, err
	}
	pair.Leaf = leaf
	sum := sha256.Sum256(leaf.Raw)
	return &pair, hex.EncodeToString(sum[:]), cst.ModTime(), kst.ModTime(), cst.Size(), kst.Size(), leaf, nil
}

func collectSelfSignedSANs() ([]string, []net.IP) {
	dnsSeen := map[string]struct{}{}
	var dnsNames []string
	addDNS := func(h string) {
		h = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(h)), ".")
		if h == "" {
			return
		}
		if net.ParseIP(h) != nil {
			return
		}
		if _, ok := dnsSeen[h]; !ok {
			dnsSeen[h] = struct{}{}
			dnsNames = append(dnsNames, h)
		}
	}
	ipSeen := map[string]struct{}{}
	var ips []net.IP
	addIP := func(ip net.IP) {
		if ip == nil {
			return
		}
		key := ip.String()
		if _, ok := ipSeen[key]; !ok {
			ipSeen[key] = struct{}{}
			ips = append(ips, ip)
		}
	}
	addDNS("localhost")
	addDNS("u30air.local")
	for _, h := range strings.Split(os.Getenv("U30_ALLOWED_HOSTS"), ",") {
		h = strings.TrimSpace(h)
		if ip := net.ParseIP(h); ip != nil {
			addIP(ip)
		} else {
			addDNS(h)
		}
	}
	addIP(net.ParseIP("127.0.0.1"))
	addIP(net.ParseIP("::1"))
	if addrs, err := net.InterfaceAddrs(); err == nil {
		for _, a := range addrs {
			if ipNet, ok := a.(*net.IPNet); ok && ipNet.IP != nil && !ipNet.IP.IsUnspecified() && !ipNet.IP.IsMulticast() {
				addIP(ipNet.IP)
			}
		}
	}
	return dnsNames, ips
}

func generateSelfSignedPair() error {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return err
	}
	now := time.Now().UTC()
	dnsNames, ips := collectSelfSignedSANs()
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   "U30Air Linux Panel",
			Organization: []string{"U30Air Linux"},
		},
		NotBefore:             now.Add(-1 * time.Hour),
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              dnsNames,
		IPAddresses:           ips,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		return err
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		return err
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	if err := writeAtomic(autoTLSKey, keyPEM, 0600); err != nil {
		return err
	}
	if err := writeAtomic(autoTLSCert, certPEM, 0644); err != nil {
		return err
	}
	return nil
}

func newTLSCertStore(shadow bool) (*tlsCertStore, error) {
	s := &tlsCertStore{shadow: shadow}
	if pair, fp, cm, km, cs, ks, _, err := loadRegularPair(externalTLSCert, externalTLSKey); err == nil {
		s.cert, s.sha256, s.source = pair, fp, "external"
		s.certPath, s.keyPath, s.certMod, s.keyMod, s.certSize, s.keySize = externalTLSCert, externalTLSKey, cm, km, cs, ks
		return s, nil
	} else if _, cErr := os.Lstat(pathFor(externalTLSCert)); cErr == nil {
		fmt.Fprintf(os.Stderr, "[TLS] external cert present but invalid (%v), falling back to self-signed\n", err)
	}
	if pair, fp, cm, km, cs, ks, leaf, err := loadRegularPair(autoTLSCert, autoTLSKey); err == nil {
		if time.Now().Add(30 * 24 * time.Hour).Before(leaf.NotAfter) {
			s.cert, s.sha256, s.source = pair, fp, "self_signed"
			s.certPath, s.keyPath, s.certMod, s.keyMod, s.certSize, s.keySize = autoTLSCert, autoTLSKey, cm, km, cs, ks
			return s, nil
		}
	}
	if shadow {
		return nil, nil
	}
	if err := generateSelfSignedPair(); err != nil {
		return nil, err
	}
	pair, fp, cm, km, cs, ks, _, err := loadRegularPair(autoTLSCert, autoTLSKey)
	if err != nil {
		return nil, err
	}
	s.cert, s.sha256, s.source = pair, fp, "self_signed"
	s.certPath, s.keyPath, s.certMod, s.keyMod, s.certSize, s.keySize = autoTLSCert, autoTLSKey, cm, km, cs, ks
	return s, nil
}

func (s *tlsCertStore) maybeReloadExternalLocked() {
	cst, cErr := os.Lstat(pathFor(externalTLSCert))
	kst, kErr := os.Lstat(pathFor(externalTLSKey))
	if cErr != nil || kErr != nil || !cst.Mode().IsRegular() || !kst.Mode().IsRegular() {
		return
	}
	if s.source == "external" && cst.ModTime().Equal(s.certMod) && kst.ModTime().Equal(s.keyMod) && cst.Size() == s.certSize && kst.Size() == s.keySize {
		return
	}
	failKey := fmt.Sprintf("%d:%d:%d:%d", cst.ModTime().UnixNano(), kst.ModTime().UnixNano(), cst.Size(), kst.Size())
	if s.failKey == failKey && time.Now().Before(s.retryAfter) {
		return
	}
	pair, fp, cm, km, cs, ks, _, err := loadRegularPair(externalTLSCert, externalTLSKey)
	if err != nil {
		s.failKey = failKey
		s.retryAfter = time.Now().Add(30 * time.Second)
		if time.Since(s.lastWarn) > 60*time.Second {
			s.lastWarn = time.Now()
			fmt.Fprintf(os.Stderr, "[TLS] keeping cached certificate; external reload failed (%v)\n", err)
		}
		return
	}
	s.failKey = ""
	s.retryAfter = time.Time{}
	s.cert, s.sha256, s.source = pair, fp, "external"
	s.certPath, s.keyPath, s.certMod, s.keyMod, s.certSize, s.keySize = externalTLSCert, externalTLSKey, cm, km, cs, ks
}

func (s *tlsCertStore) GetCertificate(*tls.ClientHelloInfo) (*tls.Certificate, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.maybeReloadExternalLocked()
	if s.cert == nil {
		return nil, errors.New("no TLS certificate loaded")
	}
	return s.cert, nil
}

func (s *tlsCertStore) Fingerprint() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.maybeReloadExternalLocked()
	return s.sha256
}

func (s *tlsCertStore) Source() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.maybeReloadExternalLocked()
	return s.source
}

func (s *tlsCertStore) TLSConfig() *tls.Config {
	return &tls.Config{
		MinVersion:     tls.VersionTLS12,
		GetCertificate: s.GetCertificate,
	}
}

func tlsFingerprintCLI(args []string) int {
	asJSON := false
	for _, a := range args {
		if a == "--json" || a == "-json" {
			asJSON = true
		}
	}
	store, err := newTLSCertStore(true)
	if err != nil || store == nil {
		if asJSON {
			_ = json.NewEncoder(os.Stdout).Encode(M{"ok": 0, "error": "no_certificate"})
		} else {
			fmt.Fprintln(os.Stderr, "no TLS certificate present yet")
		}
		return 1
	}
	fp, src := store.Fingerprint(), store.Source()
	if asJSON {
		_ = json.NewEncoder(os.Stdout).Encode(M{"ok": 1, "source": src, "sha256": fp})
		return 0
	}
	fmt.Printf("source=%s sha256=%s\n", src, fp)
	return 0
}
