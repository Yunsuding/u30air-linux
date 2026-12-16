package main

import (
	"compress/gzip"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	vpnExtra = "/mnt/mu300-disk/extra/vpn-mihomo"
	vpnShare = vpnExtra + "/share/mihomo"
	vpnCache = vpnBase + "/cache/mihomo"
)

var vpnGeoFiles = []string{"Country.mmdb", "GeoSite.dat"}
var vpnVersionRE = regexp.MustCompile("(?i)Mihomo(?:\\s+Meta)?\\s+v?([0-9]+\\.[0-9]+\\.[0-9]+(?:-[A-Za-z0-9._-]+)?)")

func vpnMatch(re *regexp.Regexp, text string) string {
	if sub := re.FindStringSubmatch(text); len(sub) > 1 {
		return strings.TrimSpace(sub[1])
	}
	return ""
}
func vpnFileSHA(path string) string {
	f, e := os.Open(path)
	if e != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, e = io.Copy(h, f); e != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}
func (n *vpnNetwork) mihomoBinary() (string, os.FileInfo) {
	for _, path := range []string{vpnExtra + "/bin/mihomo", "/opt/mu300/bin/mihomo", "/usr/local/bin/mihomo"} {
		binary, err := exec.LookPath(n.path(path))
		if err != nil {
			continue
		}
		if file, err := os.Stat(binary); err == nil && file.Mode().IsRegular() {
			return path, file
		}
	}
	return "", nil
}

func (n *vpnNetwork) testMihomoConfig(binary, config string) error {
	_, err := n.cmd(12, binary, "-t", "-d", n.path(vpnCache), "-f", config)
	return err
}

func (n *vpnNetwork) localInfo() vpnMap {
	local := vpnMap{"installed": false, "bin_path": vpnExtra + "/bin/mihomo", "version": "", "go_version": "", "build_tags": "", "bin_size": 0, "rss_mb": nil}
	if path, file := n.mihomoBinary(); file != nil {
		local["installed"] = true
		local["bin_path"] = path
		local["bin_size"] = file.Size()
		text, _ := n.cmd(4, path, "-v")
		local["version"] = vpnMatch(vpnVersionRE, text)
		local["go_version"] = vpnMatch(regexp.MustCompile("(go[0-9]+\\.[0-9]+(?:\\.[0-9]+)?)"), text)
		local["build_tags"] = vpnMatch(regexp.MustCompile("Use tags:\\s*([^\\r\\n]+)"), text)
	}
	if pids, _ := n.pids(); len(pids) > 0 {
		kb := vpnInt(vpnMatch(regexp.MustCompile("VmRSS:\\s*([0-9]+)"), n.read("/proc/"+pids[0]+"/status")))
		if kb > 0 {
			local["rss_mb"] = math.Round(float64(kb)*10/1024) / 10
		}
	}
	geo := vpnMap{}
	for _, name := range vpnGeoFiles {
		geo[name] = vpnMap{"exists": false}
		for _, dir := range []string{vpnCache, vpnShare} {
			path := n.path(dir + "/" + name)
			if info, e := os.Stat(path); e == nil {
				geo[name] = vpnMap{"exists": true, "size": info.Size(), "mtime_str": info.ModTime().Format("2006-01-02 15:04"), "age_days": max(0, math.Round(time.Since(info.ModTime()).Hours()*10/24)/10), "sha256": vpnFileSHA(path)}
				break
			}
		}
	}
	local["geo"] = geo
	return local
}
func vpnNewer(current, latest string) bool {
	rx := regexp.MustCompile("[0-9]+")
	nums := func(s string) []int64 {
		v := make([]int64, 4)
		for i, part := range rx.FindAllString(s, 4) {
			v[i] = vpnInt(part)
		}
		return v
	}
	return slices.Compare(nums(current), nums(latest)) < 0
}
func (n *vpnNetwork) engines(result vpnMap) vpnMap {
	n.updateMu.Lock()
	latest := vpnStr(n.upstream["latest_version"])
	n.updateMu.Unlock()
	for _, item := range vpnRows(result["engines"]) {
		if item["name"] != "mihomo" {
			continue
		}
		local := n.localInfo()
		if local["version"] != "" {
			item["version"] = local["version"]
		}
		if vpnInt(local["bin_size"]) > 0 {
			item["size"] = local["bin_size"]
		}
		if latest != "" {
			item["latest_version"] = latest
			item["has_update"] = vpnNewer(vpnStr(local["version"]), latest)
		}
	}
	return result
}

var vpnUpdateClient = vpnHTTPClient

func vpnRelease(repo string) (vpnMap, error) {
	var firstErr error
	for _, direct := range []bool{false, true} {
		req, err := http.NewRequest("GET", "https://api.github.com/repos/MetaCubeX/"+repo+"/releases/latest", nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", "u30air-webui")
		resp, e := vpnUpdateClient(14*time.Second, direct, false, nil).Do(req)
		if e != nil {
			if !direct && vpnShouldDirectRetry(e, 0) {
				firstErr = e
				continue
			}
			return nil, e
		}
		if resp.StatusCode != 200 {
			status := resp.StatusCode
			resp.Body.Close()
			roundErr := fmt.Errorf("版本查询 HTTP %d", status)
			if !direct && vpnShouldDirectRetry(nil, status) {
				firstErr = roundErr
				continue
			}
			return nil, roundErr
		}
		const limit = 4 << 20
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, limit+1))
		resp.Body.Close()
		if readErr != nil {
			if !direct && vpnShouldDirectRetry(readErr, 0) {
				firstErr = readErr
				continue
			}
			return nil, readErr
		}
		if len(body) > limit {
			return nil, fmt.Errorf("版本查询响应超过 4 MiB")
		}
		var data vpnMap
		if err := json.Unmarshal(body, &data); err != nil {
			return nil, err
		}
		return data, nil
	}
	return nil, firstErr
}
func vpnCheckRelease() (vpnMap, error) {
	rel, err := vpnRelease("mihomo")
	if err != nil {
		return nil, err
	}
	var asset vpnMap
	for _, a := range vpnRows(rel["assets"]) {
		name := strings.ToLower(vpnStr(a["name"]))
		if !strings.HasPrefix(name, "mihomo-linux-arm64-") || !strings.HasSuffix(name, ".gz") {
			continue
		}
		if asset == nil {
			asset = a
		}
		if !slicesAny(name, []string{"compatible", "go120", "go121", "go122", "go123", "cgo"}) {
			asset = a
			break
		}
	}
	tag := vpnStr(rel["tag_name"])
	version := strings.TrimLeft(tag, "vV")
	if version == "" || asset == nil {
		return nil, fmt.Errorf("未能解析到 linux-arm64 正式版安装包")
	}
	notes := []string{}
	for _, line := range strings.Split(vpnStr(rel["body"]), "\n") {
		if len(notes) < 6 && (strings.HasPrefix(line, "* ") || strings.HasPrefix(line, "- ")) {
			s, _, _ := strings.Cut(line[2:], " by @")
			notes = append(notes, s)
		}
	}
	geo := vpnMap{}
	geoErr := ""
	grel, e := vpnRelease("meta-rules-dat")
	if e != nil {
		geoErr = "获取 Geo 规则库发布信息失败：" + e.Error()
	}
	for _, a := range vpnRows(grel["assets"]) {
		for _, name := range vpnGeoFiles {
			if strings.EqualFold(vpnStr(a["name"]), name) {
				geo[name] = vpnMap{"url": a["browser_download_url"], "size": a["size"], "sha256": strings.TrimPrefix(vpnStr(a["digest"]), "sha256:")}
			}
		}
	}
	date, _, _ := strings.Cut(vpnStr(rel["published_at"]), "T")
	return vpnMap{"tag": tag, "latest_version": version, "published_at": date, "asset_name": asset["name"], "asset_url": asset["browser_download_url"], "asset_size": asset["size"], "asset_sha256": strings.TrimPrefix(vpnStr(asset["digest"]), "sha256:"), "notes": notes, "geo_upstream": geo, "geo_error": geoErr, "checked_at": time.Now().Format("15:04:05")}, nil
}
func (n *vpnNetwork) checkUpdates(force bool) vpnMap {
	local := n.localInfo()
	result := vpnMap{"ok": 1, "local": local, "update_state": n.updateStatus()}
	n.updateMu.Lock()
	cached := n.upstream
	age := time.Since(n.upstreamAt)
	n.updateMu.Unlock()
	if !force && (cached == nil || age >= 300*time.Second) {
		result["local_only"] = true
		return result
	}
	if force {
		data, err := vpnCheckRelease()
		if err != nil {
			return vpnMap{"ok": 0, "error": "查询上游版本失败：" + err.Error(), "local": local}
		}
		n.updateMu.Lock()
		n.upstream = data
		n.upstreamAt = time.Now()
		n.updateMu.Unlock()
		cached = data
	}
	result["upstream"] = cached
	result["has_kernel_update"] = vpnNewer(vpnStr(local["version"]), vpnStr(cached["latest_version"]))
	result["has_geo_update"] = false
	for _, name := range vpnGeoFiles {
		old := vpnObj(vpnObj(local["geo"])[name])
		latest := vpnStr(vpnObj(vpnObj(cached["geo_upstream"])[name])["sha256"])
		if !vpnTruthy(old["exists"]) || latest != "" && old["sha256"] != latest {
			result["has_geo_update"] = true
		}
	}
	return result
}
func (n *vpnNetwork) updateStatus() vpnMap {
	n.updateMu.Lock()
	defer n.updateMu.Unlock()
	result := maps.Clone(n.update)
	if result == nil {
		result = vpnMap{"running": false, "mode": "", "phase": "idle", "msg": "", "error": "", "started_at": 0, "finished_at": 0, "old_version": "", "new_version": "", "result_ok": nil}
	}
	result["ok"] = 1
	result["logs"] = slices.Clone(vpnStrings(result["logs"]))
	sub := vpnMap{"error": result["error"], "ok": nil}
	if ok, done := result["result_ok"].(bool); done {
		sub["ok"] = vpnOK(ok)
	}
	result["result"] = sub
	return result
}
func (n *vpnNetwork) logUpdate(phase, msg string) {
	n.updateMu.Lock()
	defer n.updateMu.Unlock()
	if n.update == nil {
		n.update = vpnMap{}
	}
	n.update["phase"] = phase
	n.update["msg"] = msg
	logs := append(vpnStrings(n.update["logs"]), "["+time.Now().Format("15:04:05")+"] "+msg)
	n.update["logs"] = logs[max(0, len(logs)-30):]
}
func (n *vpnNetwork) startUpdate(mode string, force bool) vpnMap {
	if !slices.Contains([]string{"kernel", "geo", "all"}, mode) {
		mode = "all"
	}
	n.updateMu.Lock()
	if truth(n.update["running"]) {
		n.updateMu.Unlock()
		return vpnError("已有正在执行的 Mihomo 升级任务，请稍候")
	}
	n.update = vpnMap{"running": true, "mode": mode, "phase": "checking", "msg": "正在查询上游正式版和摘要", "result_ok": nil, "error": "", "started_at": time.Now().Unix(), "finished_at": 0, "old_version": "", "new_version": "", "logs": []string{}}
	n.updateMu.Unlock()
	go func() {
		check := n.checkUpdates(true)
		old := vpnStr(vpnObj(check["local"])["version"])
		n.updateMu.Lock()
		n.update["old_version"] = old
		n.update["new_version"] = old
		n.updateMu.Unlock()
		version, err := n.performUpdate(mode, force, check)
		if err != nil {
			n.logUpdate("error", "更新中止："+err.Error())
		}
		n.updateMu.Lock()
		defer n.updateMu.Unlock()
		if err != nil {
			n.update["error"] = err.Error()
		} else {
			n.update["new_version"] = version
			n.upstreamAt = time.Time{}
		}
		n.update["result_ok"] = err == nil
		n.update["running"] = false
		n.update["finished_at"] = time.Now().Unix()
	}()
	return vpnMap{"ok": 1, "started": true, "state": n.updateStatus()}
}
func vpnAssetValid(raw, sha string) bool {
	u, e := url.Parse(raw)
	if e != nil || u.Scheme != "https" || u.Hostname() != "github.com" {
		return false
	}
	digest, e := hex.DecodeString(sha)
	return e == nil && len(digest) == 32
}
func vpnFetchAsset(raw, sha, path string) error {
	if !vpnAssetValid(raw, sha) {
		return fmt.Errorf("下载地址或 SHA256 摘要无效")
	}
	redirect := func(req *http.Request, via []*http.Request) error {
		if req.URL.Scheme != "https" || len(via) > 6 {
			return fmt.Errorf("%w: 下载地址重定向无效", errVPNDeterministic)
		}
		return nil
	}
	var firstErr error
	for _, direct := range []bool{false, true} {
		resp, err := vpnUpdateClient(240*time.Second, direct, false, redirect).Get(raw)
		var roundErr error
		status := 0
		shouldRetry := false
		if err != nil {
			if !vpnShouldDirectRetry(err, 0) {
				var certErr *tls.CertificateVerificationError
				if errors.As(err, &certErr) {
					return fmt.Errorf("下载服务器 TLS 证书校验失败")
				}
				if errors.Is(err, errVPNDeterministic) {
					return err
				}
				return fmt.Errorf("下载失败，请检查网络")
			}
			roundErr = fmt.Errorf("下载失败，请检查网络")
			shouldRetry = true
		} else if resp.StatusCode != 200 {
			status = resp.StatusCode
			resp.Body.Close()
			roundErr = fmt.Errorf("下载 HTTP %d", status)
			shouldRetry = vpnShouldDirectRetry(nil, status)
		} else {
			f, openErr := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0600)
			if openErr != nil {
				resp.Body.Close()
				return openErr
			}
			hash := sha256.New()
			size, e := io.Copy(io.MultiWriter(f, hash), io.LimitReader(resp.Body, (128<<20)+1))
			resp.Body.Close()
			closeErr := f.Close()
			if e == nil && closeErr == nil {
				if size == 0 || size > 128<<20 || !strings.EqualFold(sha, hex.EncodeToString(hash.Sum(nil))) {
					_ = os.Remove(path)
					return fmt.Errorf("文件大小或 SHA256 校验失败")
				}
				return nil
			}
			_ = os.Remove(path)
			rawErr := errors.Join(e, closeErr)
			if !vpnShouldDirectRetry(rawErr, 0) {
				return rawErr
			}
			roundErr = rawErr
			shouldRetry = true
		}
		if !direct && shouldRetry {
			firstErr = roundErr
			continue
		}
		return roundErr
	}
	return firstErr
}

type vpnStaged struct {
	src, dest string
	mode      os.FileMode
}

func (n *vpnNetwork) stageKernel(dir, target, version string) (string, error) {
	gz, e := os.Open(filepath.Join(dir, "mihomo.gz"))
	if e != nil {
		return "", e
	}
	defer gz.Close()
	r, e := gzip.NewReader(gz)
	if e != nil {
		return "", e
	}
	defer r.Close()
	parent := filepath.Dir(n.path(target))
	if e = os.MkdirAll(parent, 0755); e != nil {
		return "", e
	}
	f, e := os.CreateTemp(parent, ".mihomo.new-")
	if e != nil {
		return "", e
	}
	path := f.Name()
	defer func() {
		if e != nil {
			os.Remove(path)
		}
	}()
	size, e := io.Copy(f, io.LimitReader(r, (256<<20)+1))
	e = errors.Join(e, f.Chmod(0755), f.Sync(), f.Close())
	if e != nil {
		return "", e
	}
	if size > 256<<20 {
		e = fmt.Errorf("内核过大")
		return "", e
	}
	var text string
	text, e = n.cmd(6, path, "-v")
	if e != nil || vpnMatch(vpnVersionRE, text) != version {
		e = fmt.Errorf("新内核版本与发布信息不符")
		return "", e
	}
	if vpnExists(n.path(vpnRuntime)) && vpnExists(n.path(vpnCache)) {
		if e = n.testMihomoConfig(path, n.path(vpnRuntime)); e != nil {
			e = fmt.Errorf("新内核对当前配置的预检未通过")
			return "", e
		}
	}
	return path, nil
}
func (n *vpnNetwork) installUpdate(files []vpnStaged) vpnMap {
	var t vpnTxn
	fail := func(err error, restart bool) vpnMap {
		n.logUpdate("rollback", "更新失败，正在恢复旧文件")
		rollback := t.finish(true)
		if restart && rollback == nil {
			rollback = n.restart("", true)
		}
		if rollback != nil {
			return vpnError(fmt.Sprintf("%v，回滚也失败：%v", err, rollback))
		}
		return vpnError(fmt.Sprintf("%v，已回滚到升级前版本", err))
	}
	for _, file := range files {
		if e := t.replaceFile(n.path(file.dest), file.mode, file.src); e != nil {
			return fail(e, false)
		}
	}
	restart := n.enabled() && n.isMihomo()
	if restart {
		n.logUpdate("restarting", "正在重启 VPN 并确认 Mihomo 进程及控制器")
		if e := n.restart("", true); e != nil {
			return fail(e, true)
		}
	}
	_ = t.finish(false)
	return vpnMap{"ok": 1, "restarted": restart}
}
func (n *vpnNetwork) syncVersion(version string) {
	components := n.path(vpnExtra + "/components")
	if old := vpnRead(components); old != "" && version != "" {
		r := regexp.MustCompile("(?i)(mihomo[\\s:=]+v?)[0-9]+\\.[0-9]+\\.[0-9]+(?:-[A-Za-z0-9._-]+)?")
		value := r.ReplaceAllStringFunc(old, func(s string) string { return r.FindStringSubmatch(s)[1] + version })
		if regexp.MustCompile("^v?[0-9]+\\.[0-9]+\\.[0-9]+$").MatchString(strings.TrimSpace(old)) {
			value = version + "\n"
		}
		if old != value {
			_ = vpnSave(components, value, 0644)
		}
	}
	path := n.path(vpnExtra + "/manifest")
	old := vpnRead(path)
	if old == "" {
		return
	}
	lines := strings.Split(old, "\n")
	for i, line := range lines {
		parts := strings.Fields(line)
		if len(parts) != 2 || !filepath.IsLocal(parts[1]) {
			continue
		}
		if hash := vpnFileSHA(n.path(vpnExtra + "/" + parts[1])); hash != "" {
			lines[i] = hash + "  " + parts[1]
		}
	}
	_ = vpnSave(path, strings.Join(lines, "\n"), 0644)
}
func (n *vpnNetwork) performUpdate(mode string, force bool, check vpnMap) (string, error) {
	if !truth(check["ok"]) {
		return "", errors.New(vpnStr(check["error"]))
	}
	local, up := vpnObj(check["local"]), vpnObj(check["upstream"])
	version := vpnStr(local["version"])
	needKernel := mode != "geo" && (force || truth(check["has_kernel_update"]) || !truth(local["installed"]))
	if needKernel && !vpnAssetValid(vpnStr(up["asset_url"]), vpnStr(up["asset_sha256"])) {
		return "", fmt.Errorf("内核下载地址或 SHA256 无效")
	}
	geo := vpnObj(up["geo_upstream"])
	if mode != "kernel" {
		if e := vpnStr(up["geo_error"]); e != "" {
			return "", errors.New(e)
		}
		for _, name := range vpnGeoFiles {
			item := vpnObj(geo[name])
			if !vpnAssetValid(vpnStr(item["url"]), vpnStr(item["sha256"])) {
				return "", fmt.Errorf("%s 缺少有效下载地址或 SHA256", name)
			}
		}
	}
	dir, e := os.MkdirTemp("", "mu300-mihomo-upd-")
	if e != nil {
		return "", e
	}
	defer os.RemoveAll(dir)
	var files []vpnStaged
	if mode != "kernel" {
		for _, name := range vpnGeoFiles {
			item := vpnObj(geo[name])
			if mode != "geo" && vpnObj(vpnObj(local["geo"])[name])["sha256"] == item["sha256"] {
				continue
			}
			path := filepath.Join(dir, name)
			n.logUpdate("downloading_geo", "下载并校验 "+name)
			if e = vpnFetchAsset(vpnStr(item["url"]), vpnStr(item["sha256"]), path); e != nil {
				return "", e
			}
			if vpnExists(n.path(vpnShare)) {
				files = append(files, vpnStaged{path, vpnShare + "/" + name, 0644})
			}
			files = append(files, vpnStaged{path, vpnCache + "/" + name, 0600})
		}
	}
	if needKernel {
		n.logUpdate("downloading_kernel", "下载并校验 "+vpnStr(up["asset_name"]))
		if e = vpnFetchAsset(vpnStr(up["asset_url"]), vpnStr(up["asset_sha256"]), filepath.Join(dir, "mihomo.gz")); e != nil {
			return "", e
		}
		n.logUpdate("verifying_kernel", "核对版本和当前配置兼容性")
		target := vpnStr(local["bin_path"])
		version = vpnStr(up["latest_version"])
		path, e := n.stageKernel(dir, target, version)
		if e != nil {
			return "", e
		}
		defer os.Remove(path)
		files = append(files, vpnStaged{path, target, 0755})
	}
	if len(files) == 0 {
		n.logUpdate("done", "已是最新，无需更新")
		return version, nil
	}
	result := n.locked(false, func() vpnMap { return n.installUpdate(files) })
	if !truth(result["ok"]) {
		return "", errors.New(vpnStr(result["error"]))
	}
	n.syncVersion(version)
	status := "已离线安装"
	if truth(result["restarted"]) {
		status = "当前运行"
	}
	n.logUpdate("done", "升级完成，"+status+" Mihomo v"+version)
	return version, nil
}
