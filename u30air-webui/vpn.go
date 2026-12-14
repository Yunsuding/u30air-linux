package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	vpnBase          = "/etc/mu300/vpn"
	vpnProfiles      = vpnBase + "/profiles"
	vpnSubscriptions = vpnBase + "/subscriptions"
	vpnMerged        = vpnProfiles + "/mihomo"
	vpnRuntime       = "/run/mu300-vpn/mihomo.yaml"
	vpnPolicies      = "/etc/mu300/client_policies.json"
	vpnRefreshFile   = vpnBase + "/sub-auto-refresh.json"
)

type mihomoConn struct {
	Upload   int64    `json:"upload"`
	Download int64    `json:"download"`
	Chains   []string `json:"chains"`
	Metadata struct {
		SourceIP string `json:"sourceIP"`
	} `json:"metadata"`
}
type mihomoConnsResp struct {
	Connections []mihomoConn `json:"connections"`
}

type vpnMap = map[string]any
type vpnNetwork struct {
	path                                                             func(string) string
	panel                                                            string
	cmd                                                              func(int, ...string) (string, error)
	controller                                                       func(string, string, vpnMap, time.Duration) (int, vpnMap)
	download                                                         func(string, bool) (string, error)
	configMu, refreshMu, stationsMu, blockMu, updateMu, ipMu, sockMu sync.Mutex
	sockTransports                                                   map[string]*http.Transport
	stationCount                                                     int
	countAt                                                          time.Time
	stations                                                         []vpnMap
	stationAt                                                        time.Time
	lastIP                                                           map[string]lanIP
	update, upstream                                                 vpnMap
	upstreamAt                                                       time.Time
	retryDelay                                                       time.Duration
}

func vpnNew(path func(string) string, panel string) *vpnNetwork {
	n := &vpnNetwork{path: path, panel: panel, cmd: vpnCommand, retryDelay: time.Second, lastIP: map[string]lanIP{}}
	n.controller = n.mihomoRequest
	n.download = vpnDownload
	return n
}
func vpnCommand(sec int, cmd ...string) (string, error) {
	return runCmd(time.Duration(sec)*time.Second, cmd[0], cmd[1:]...)
}
func vpnStr(a any) string {
	if a == nil {
		return ""
	}
	return strings.TrimSpace(fmt.Sprint(a))
}
func vpnInt(a any) int64 {
	if n, ok := a.(float64); ok {
		return int64(n)
	}
	i, _ := strconv.ParseInt(vpnStr(a), 10, 64)
	return i
}
func vpnTruthy(a any) bool {
	switch strings.ToLower(vpnStr(a)) {
	case "1", "yes", "true", "on":
		return true
	}
	return false
}
func vpnOK(a bool) int {
	if a {
		return 1
	}
	return 0
}
func vpnError(err any) vpnMap { return vpnMap{"ok": 0, "error": fmt.Sprint(err)} }
func vpnOr(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
func vpnObj(value any) vpnMap   { r, _ := value.(vpnMap); return r }
func vpnSHA(data []byte) string { return fmt.Sprintf("%x", sha256.Sum256(data)) }
func vpnJSON(value any) string  { b, _ := json.MarshalIndent(value, "", "  "); return string(b) + "\n" }
func vpnRows(value any) []vpnMap {
	if a, ok := value.([]vpnMap); ok {
		return a
	}
	list, _ := value.([]any)
	rows := []vpnMap{}
	for _, v := range list {
		if m := vpnObj(v); m != nil {
			rows = append(rows, m)
		}
	}
	return rows
}
func vpnStrings(value any) []string {
	if a, ok := value.([]string); ok {
		return a
	}
	list, _ := value.([]any)
	var out []string
	for _, v := range list {
		if s := vpnStr(v); s != "" {
			out = append(out, s)
		}
	}
	return out
}
func vpnRead(path string) string { b, _ := os.ReadFile(path); return string(b) }
func vpnExists(path string) bool { _, err := os.Stat(path); return err == nil }
func vpnReadMap(path string) vpnMap {
	obj := vpnMap{}
	if json.Unmarshal([]byte(vpnRead(path)), &obj) != nil || obj == nil {
		return vpnMap{}
	}
	return obj
}
func (n *vpnNetwork) read(path string) string { return vpnRead(n.path(path)) }
func (n *vpnNetwork) overlay() vpnMap {
	m := vpnReadMap(n.path(filepath.Join(n.panel, "vpn_overlay.json")))
	if vpnTruthy(m["enabled"]) {
		return m
	}
	return nil
}
func (n *vpnNetwork) meta(path string) map[string]string {
	m := map[string]string{}
	for _, line := range strings.Split(n.read(path), "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), "=")
		if ok && !strings.HasPrefix(k, "#") {
			m[strings.TrimSpace(k)] = strings.Trim(strings.TrimSpace(v), "'\"")
		}
	}
	return m
}
func vpnKV(m map[string]string) string {
	var b strings.Builder
	for _, k := range slices.Sorted(maps.Keys(m)) {
		v := strings.NewReplacer("'", "", "\r", "", "\n", "").Replace(m[k])
		fmt.Fprintf(&b, "%s='%s'\n", k, v)
	}
	return b.String()
}

// Hard links keep the previous inode available even for a large kernel or
// GeoIP update. All writers use a temp file on the destination filesystem.
type vpnOldFile struct{ path, backup string }
type vpnTxn struct {
	files []vpnOldFile
	dirs  []string
}

func (t *vpnTxn) commitTemp(path, name string) error {
	backup := ""
	if st, e := os.Lstat(path); e == nil {
		if !st.Mode().IsRegular() {
			return fmt.Errorf("目标文件类型不支持: %s", path)
		}
		backup = name + ".old"
		if err := os.Link(path, backup); err != nil {
			return err
		}
	} else if !os.IsNotExist(e) {
		return e
	}
	if err := os.Rename(name, path); err != nil {
		if backup != "" {
			os.Remove(backup)
		}
		return err
	}
	t.files = append(t.files, vpnOldFile{path, backup})
	return nil
}
func (t *vpnTxn) replaceFile(path string, mode os.FileMode, srcPath string) error {
	dir := filepath.Dir(path)
	if filepath.Dir(srcPath) == dir && strings.HasPrefix(filepath.Base(srcPath), ".mihomo.new-") {
		if st, e := os.Lstat(srcPath); e == nil && st.Mode().IsRegular() {
			if tmp, e := os.CreateTemp(dir, ".panel-"); e == nil {
				name := tmp.Name()
				_ = tmp.Close()
				_ = os.Remove(name)
				if os.Link(srcPath, name) == nil {
					defer os.Remove(name)
					if e = os.Chmod(name, mode); e == nil {
						return t.commitTemp(path, name)
					}
				}
			}
		}
	}
	f, e := os.Open(srcPath)
	if e != nil {
		return e
	}
	defer f.Close()
	return t.replace(path, mode, f)
}
func (t *vpnTxn) replace(path string, mode os.FileMode, src io.Reader) error {
	dir := filepath.Dir(path)
	if !vpnExists(dir) {
		if err := os.MkdirAll(dir, 0700); err != nil {
			return err
		}
		t.dirs = append(t.dirs, dir)
	}
	tmp, err := os.CreateTemp(dir, ".panel-")
	if err != nil {
		return err
	}
	name := tmp.Name()
	defer os.Remove(name)
	_, err = io.Copy(tmp, src)
	if err == nil {
		err = tmp.Chmod(mode)
	}
	if err == nil {
		err = tmp.Sync()
	}
	closeErr := tmp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return t.commitTemp(path, name)
}
func (t *vpnTxn) write(path, data string, mode os.FileMode) error {
	return t.replace(path, mode, strings.NewReader(data))
}
func (t *vpnTxn) finish(restore bool) error {
	var result error
	for i := len(t.files) - 1; i >= 0; i-- {
		f := t.files[i]
		var err error
		switch {
		case restore && f.backup != "":
			err = os.Rename(f.backup, f.path)
		case restore:
			err = os.Remove(f.path)
		case f.backup != "":
			err = os.Remove(f.backup)
		}
		result = errors.Join(result, err)
	}
	if restore {
		for i := len(t.dirs) - 1; i >= 0; i-- {
			_ = os.Remove(t.dirs[i])
		}
	}
	return result
}
func vpnSave(path, data string, mode os.FileMode) error {
	var t vpnTxn
	if err := t.write(path, data, mode); err != nil {
		return err
	}
	return t.finish(false)
}
func (n *vpnNetwork) locked(refresh bool, fn func() vpnMap) vpnMap {
	lock, path := &n.configMu, "/run/mu300-vpn/panel-selection.lock"
	if refresh {
		lock, path = &n.refreshMu, vpnBase+"/.panel-refresh.lock"
	}
	lock.Lock()
	defer lock.Unlock()
	if err := os.MkdirAll(filepath.Dir(n.path(path)), 0700); err != nil {
		return vpnError(err)
	}
	f, err := os.OpenFile(n.path(path), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return vpnError(err)
	}
	defer f.Close()
	if err = vpnFlock(f); err != nil {
		return vpnError(err)
	}
	return fn()
}

func (n *vpnNetwork) mihomoTransport(sockPath string) *http.Transport {
	n.sockMu.Lock()
	defer n.sockMu.Unlock()
	if n.sockTransports == nil {
		n.sockTransports = map[string]*http.Transport{}
	}
	if tr, ok := n.sockTransports[sockPath]; ok {
		return tr
	}
	tr := &http.Transport{
		MaxIdleConnsPerHost: 2,
		IdleConnTimeout:     30 * time.Second,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", sockPath)
		},
	}
	n.sockTransports[sockPath] = tr
	return tr
}

func (n *vpnNetwork) closeMihomoIdle() {
	sockPath := n.path("/run/mu300-vpn/mihomo-control.sock")
	n.sockMu.Lock()
	tr := n.sockTransports[sockPath]
	n.sockMu.Unlock()
	if tr != nil {
		tr.CloseIdleConnections()
	}
}

func (n *vpnNetwork) mihomoRequest(method, path string, body vpnMap, timeout time.Duration) (int, vpnMap) {
	var stream io.Reader
	if body != nil {
		stream = bytes.NewBufferString(vpnJSON(body))
	}
	req, err := http.NewRequest(method, "http://localhost"+path, stream)
	if err != nil {
		return 0, nil
	}
	req.Header.Set("Content-Type", "application/json")
	tr := n.mihomoTransport(n.path("/run/mu300-vpn/mihomo-control.sock"))
	client := http.Client{Transport: tr, Timeout: timeout}
	resp, err := client.Do(req)
	if err != nil {
		tr.CloseIdleConnections()
		return 0, nil
	}
	defer resp.Body.Close()
	var obj vpnMap
	if method == "GET" && path == "/connections" {
		var conns mihomoConnsResp
		if json.NewDecoder(io.LimitReader(resp.Body, 16<<20)).Decode(&conns) == nil {
			obj = vpnMap{"connections": conns.Connections}
		}
	} else {
		_ = json.NewDecoder(io.LimitReader(resp.Body, 16<<20)).Decode(&obj)
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	return resp.StatusCode, obj
}

var vpnIDPattern = regexp.MustCompile("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$")

func (n *vpnNetwork) activeProfile() string { return strings.TrimSpace(n.read(vpnBase + "/active")) }
func (n *vpnNetwork) isMihomo() bool {
	id := n.activeProfile()
	if id == "" || id == "mihomo" {
		return true
	}
	if !vpnIDPattern.MatchString(id) {
		return false
	}
	dir := vpnProfiles + "/" + id
	if typ := n.meta(dir + "/meta")["TYPE"]; typ != "" {
		return strings.EqualFold(typ, "mihomo")
	}
	return vpnExists(n.path(dir + "/config.yaml"))
}
func (n *vpnNetwork) enabled() bool {
	on := true
	for _, line := range strings.Split(n.read("/etc/mu300/vpn.conf"), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if !ok || strings.TrimSpace(key) != "ENABLE" {
			continue
		}
		s := vpnFields(value, 0)[0]
		on = s != "0" && s != "'0'" && s != "\"0\""
	}
	return on
}
func (n *vpnNetwork) pids() ([]string, error) {
	text, err := n.cmd(2, "pidof", "mihomo")
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 1 && text == "" {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("Mihomo 进程检查失败: %w", err)
	}
	pids := strings.Fields(text)
	for _, pid := range pids {
		if vpnInt(pid) <= 0 {
			return nil, fmt.Errorf("无法确认 Mihomo 进程 PID")
		}
	}
	return pids, nil
}
func (n *vpnNetwork) restart(profile string, wait bool) error {
	var old []string
	var err error
	if wait {
		old, err = n.pids()
		if err != nil {
			return err
		}
	}
	n.closeMihomoIdle()
	if profile != "" {
		_, err = n.cmd(15, "/opt/mu300/bin/mu300-vpn", "use", profile)
	} else {
		_, err = n.cmd(25, "systemctl", "restart", "mu300-vpn.service")
	}
	n.closeMihomoIdle()
	if err != nil {
		return fmt.Errorf("服务重启失败: %w", err)
	}
	if !wait {
		return nil
	}
	for attempt := 0; attempt < 20; attempt++ {
		if attempt > 0 {
			time.Sleep(n.retryDelay)
		}
		pids, e := n.pids()
		if e != nil {
			return e
		}
		if len(pids) == 0 {
			err = fmt.Errorf("未找到 Mihomo 进程")
			continue
		}
		if slices.ContainsFunc(pids, func(pid string) bool { return slices.Contains(old, pid) }) {
			err = fmt.Errorf("Mihomo 旧进程 PID 未变化")
			continue
		}
		code, data := n.controller("GET", "/proxies", nil, time.Second)
		if code == 200 && vpnObj(data["proxies"]) != nil {
			return nil
		}
		err = fmt.Errorf("Mihomo 控制器无响应或响应无效")
	}
	return err
}
