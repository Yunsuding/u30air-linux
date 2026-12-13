package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

type device struct {
	client   *ssh.Client
	password string
}

func loadEnv(root string) (map[string]string, error) {
	cfg := map[string]string{"SSH_HOST": "192.168.78.1", "SSH_PORT": "22", "SSH_USER": "ubuntu", "SSH_PASSWORD": "", "SSH_KEY_PASS": "", "SSH_KNOWN_HOSTS_FILE": "", "SSH_HOST_KEY_ALIAS": ""}
	raw, e := os.ReadFile(filepath.Join(root, ".env"))
	if e != nil && !os.IsNotExist(e) {
		return nil, e
	}
	for _, line := range strings.Split(string(raw), "\n") {
		k, v, ok := strings.Cut(strings.TrimPrefix(strings.TrimSpace(line), "export "), "=")
		k = strings.TrimSpace(k)
		if _, want := cfg[k]; !ok || !want {
			continue
		}
		v = strings.TrimSpace(v)
		var text strings.Builder
		end := 0
		var quote rune
		escape := false
		for _, c := range v {
			if escape {
				text.WriteRune(c)
				end = text.Len()
				escape = false
				continue
			}
			if c == '\\' && quote != '\'' {
				escape = true
				continue
			}
			if quote != 0 {
				if c == quote {
					quote = 0
				} else {
					text.WriteRune(c)
					end = text.Len()
				}
				continue
			}
			if c == '#' {
				break
			}
			if c == '"' || c == '\'' {
				quote = c
				continue
			}
			text.WriteRune(c)
			if c != ' ' && c != '\t' {
				end = text.Len()
			}
		}
		if escape || quote != 0 {
			return nil, fmt.Errorf("无法解析 .env 中的 %s", k)
		}
		cfg[k] = text.String()[:end]
	}
	for k := range cfg {
		if s, ok := os.LookupEnv(k); ok {
			cfg[k] = s
		}
	}
	if cfg["SSH_PASSWORD"] == "" {
		cfg["SSH_PASSWORD"] = cfg["SSH_KEY_PASS"]
	}
	if cfg["SSH_HOST_KEY_ALIAS"] == "" {
		cfg["SSH_HOST_KEY_ALIAS"] = "u30air-device"
	}
	if cfg["SSH_KNOWN_HOSTS_FILE"] == "" {
		cfg["SSH_KNOWN_HOSTS_FILE"] = ".ssh_known_hosts"
	}
	if strings.ContainsAny(cfg["SSH_PASSWORD"], "\x00\r\n") {
		return nil, errors.New("密码含控制字符")
	}
	return cfg, nil
}
func connectDevice(root, pin string) (*device, error) {
	cfg, e := loadEnv(root)
	if e != nil {
		return nil, e
	}
	known := cfg["SSH_KNOWN_HOSTS_FILE"]
	if !filepath.IsAbs(known) {
		known = filepath.Join(root, known)
	}
	alias := net.JoinHostPort(cfg["SSH_HOST_KEY_ALIAS"], cfg["SSH_PORT"])
	var verify ssh.HostKeyCallback
	var algorithms []string
	if _, err := os.Stat(known); err == nil {
		verify, e = knownhosts.New(known)
		if e != nil {
			return nil, e
		}
		// Prefer the previously pinned algorithm when the server offers several.
		raw, err := os.ReadFile(known)
		if err != nil {
			return nil, err
		}
		for len(bytes.TrimSpace(raw)) > 0 {
			_, _, key, _, rest, err := ssh.ParseKnownHosts(raw)
			if err != nil {
				break
			}
			raw = rest
			if verify(alias, &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 22}, key) == nil {
				if key.Type() == ssh.KeyAlgoRSA {
					algorithms = append(algorithms, ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256)
				} else {
					algorithms = append(algorithms, key.Type())
				}
			}
		}
	} else if os.IsNotExist(err) {
		verify = func(_ string, _ net.Addr, key ssh.PublicKey) error {
			fp := ssh.FingerprintSHA256(key)
			if subtle.ConstantTimeCompare([]byte(pin), []byte(fp)) != 1 {
				return fmt.Errorf("首次连接，请从设备核对主机密钥后传入 -pin %s", fp)
			}
			if e := os.MkdirAll(filepath.Dir(known), 0700); e != nil {
				return e
			}
			f, e := os.OpenFile(known, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
			if e != nil {
				return e
			}
			defer f.Close()
			_, e = fmt.Fprintln(f, knownhosts.Line([]string{alias}, key))
			return e
		}
	} else {
		return nil, err
	}
	pass := cfg["SSH_PASSWORD"]
	config := &ssh.ClientConfig{User: cfg["SSH_USER"], Auth: []ssh.AuthMethod{ssh.Password(pass)}, HostKeyCallback: verify, HostKeyAlgorithms: algorithms}
	hosts := []string{cfg["SSH_HOST"]}
	if hosts[0] != "192.168.78.1" {
		hosts = append(hosts, "192.168.78.1")
	}
	for _, host := range hosts {
		sock, e := net.DialTimeout("tcp", net.JoinHostPort(host, cfg["SSH_PORT"]), 15*time.Second)
		if e != nil {
			continue
		}
		sock.SetDeadline(time.Now().Add(35 * time.Second))
		c, channels, requests, e := ssh.NewClientConn(sock, alias, config)
		if e != nil {
			sock.Close()
			return nil, e
		}
		sock.SetDeadline(time.Time{})
		return &device{ssh.NewClient(c, channels, requests), pass}, nil
	}
	return nil, errors.New("设备 TCP 连接失败")
}
func shellQuote(v string) string { return "'" + strings.ReplaceAll(v, "'", "'\"'\"'") + "'" }
func (d *device) run(script string, payload io.Reader, out io.Writer, timeout time.Duration) (err error) {
	// Opening and closing a channel can also hang if the TCP link goes
	// silent. Close the entire stalled connection, then let Session.Run
	// join its output writers before returning any buffer to the caller.
	closed := make(chan struct{})
	timer := time.AfterFunc(timeout, func() {
		d.client.Close()
		close(closed)
	})
	defer func() {
		if !timer.Stop() {
			<-closed
			err = errors.New("设备操作超时，已关闭连接，请重新连接检查状态")
		}
	}()
	s, e := d.client.NewSession()
	if e != nil {
		return e
	}
	defer s.Close()
	if payload == nil {
		payload = strings.NewReader("")
	}
	s.Stdin = io.MultiReader(strings.NewReader(d.password+"\n"), payload)
	s.Stdout = out
	// Read exactly one password line even when sudo is configured with NOPASSWD.
	cmd := "IFS= read -r pw; printf '%s\\n' \"$pw\" | sudo -S -p '' -v || exit 1; unset pw; sudo -n -- sh -c " + shellQuote("set -eu\n"+script) + "; exit $?"
	return s.Run(cmd)
}
func (d *device) output(script string) (string, error) {
	var b bytes.Buffer
	e := d.run(script, nil, &b, 50*time.Second)
	return strings.TrimSpace(b.String()), e
}
func (d *device) stage() (string, error) {
	path, e := d.output("umask 077; mktemp -d /tmp/u30ctl.XXXXXXXX")
	if e != nil || !regexp.MustCompile(`^/tmp/u30ctl\.[a-zA-Z0-9]{8}$`).MatchString(path) {
		return "", fmt.Errorf("创建临时目录失败 %v", e)
	}
	return path, nil
}
func (d *device) upload(dest string, data []byte) error {
	sum := fmt.Sprintf("%x", sha256.Sum256(data))
	script := "umask 077; cat > " + shellQuote(dest) + "; test \"$(sha256sum " + shellQuote(dest) + " | cut -d ' ' -f1)\" = " + sum
	return d.run(script, bytes.NewReader(data), io.Discard, 20*time.Minute)
}
