package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
)

const (
	provisionVPNBundle = "u30air-patched-vpn-mihomo.tar.gz"
	provisionExtrasDir = "/mnt/mu300-disk/extra/"
	legacyPolicies     = "/opt/u30air-webui/client_policies.json"
	networkCache       = "etc/mu300/vpn/cache"
)

// Match component names on both export and import. Replacing a live lock
// file would let two writers hold locks on different inodes.
var networkScratch = [...]string{"*.lock", ".sub-remove-*", ".panel-*", ".u30tmp-*", ".u30.*", "*.part", "*.tmp"}

// provisionExtras returns target paths only. No extraction on the host, no
// implicit selection of a personal backup, and no release/network dependency.
func provisionExtras(root string, needVPN bool, personal string) (map[string][]byte, error) {
	files := map[string][]byte{}
	if needVPN {
		if err := provisionBundle(root, files); err != nil {
			return nil, err
		}
	}
	// The checked-in driver includes fixes beyond the bundled snapshot. Apply
	// this overlay last even when the target already has the Mihomo executable.
	overlay := filepath.Join(root, "standalone", "device-runtime", "extra-vpn")
	err := filepath.WalkDir(overlay, func(name string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		if !entry.Type().IsRegular() {
			return fmt.Errorf("VPN 运行时包含非普通文件")
		}
		rel, e := filepath.Rel(overlay, name)
		if e != nil || !filepath.IsLocal(rel) {
			return fmt.Errorf("VPN 运行时路径无效")
		}
		raw, e := os.ReadFile(name)
		if e != nil {
			return e
		}
		files[provisionExtrasDir+"vpn/"+filepath.ToSlash(rel)] = bytes.ReplaceAll(raw, []byte("\r\n"), []byte("\n"))
		return nil
	})
	if err != nil {
		return nil, err
	}
	if personal != "" {
		if err := provisionPersonal(personal, files); err != nil {
			return nil, err
		}
	}
	return files, nil
}

func provisionBundle(root string, files map[string][]byte) error {
	var lock struct {
		Bundles []struct {
			Name   string
			Size   int64 `json:"size_bytes"`
			SHA256 string
		}
	}
	raw, err := os.ReadFile(filepath.Join(root, "standalone", "bundle-manifest.json"))
	if err != nil {
		return err
	}
	if err = json.Unmarshal(raw, &lock); err != nil {
		return fmt.Errorf("离线包清单格式无效：%w", err)
	}
	var size int64
	var digest string
	found := false
	for _, b := range lock.Bundles {
		if b.Name != provisionVPNBundle {
			continue
		}
		if found {
			return fmt.Errorf("VPN 离线包清单条目重复")
		}
		found = true
		size, digest = b.Size, b.SHA256
	}
	if size <= 0 || len(digest) != 64 {
		return fmt.Errorf("VPN 离线包缺少锁定的大小或 SHA256")
	}
	name := filepath.Join(root, "device-backups", "offline-bundles", provisionVPNBundle)
	f, e := os.Open(name)
	if e != nil {
		return fmt.Errorf("无法打开 VPN 离线包：%w", e)
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return e
	}
	if !st.Mode().IsRegular() || st.Size() != size {
		return fmt.Errorf("VPN 离线包大小与锁定版本不一致")
	}
	h := sha256.New()
	if _, e = io.Copy(h, f); e != nil {
		return e
	}
	if !strings.EqualFold(fmt.Sprintf("%x", h.Sum(nil)), digest) {
		return fmt.Errorf("VPN 离线包 SHA256 校验失败")
	}
	err = provisionReadTar(f, func(name string, header *tar.Header, r io.Reader) error {
		if header.Typeflag == tar.TypeDir {
			return nil
		}
		if !fs.ValidPath(name) || strings.ContainsAny(name, "\\\r\n\x00") || !header.FileInfo().Mode().IsRegular() {
			return fmt.Errorf("VPN 离线包包含无效路径或文件类型")
		}
		if !strings.HasPrefix(name, "vpn/") && !strings.HasPrefix(name, "vpn-mihomo/") && name != ".vpn.sha256" && name != ".vpn-mihomo.sha256" {
			return fmt.Errorf("VPN 离线包包含未声明目录")
		}
		return provisionReadFile(files, provisionExtrasDir+name, header, r, "")
	})
	if err != nil {
		return err
	}
	if len(files[provisionExtrasDir+"vpn-mihomo/bin/mihomo"]) == 0 {
		return fmt.Errorf("VPN 离线包缺少 Mihomo 核心")
	}
	return nil
}

// Every indexed snapshot writes backup.json after its data entries. Read the
// index first, then read just the permitted payloads. No other device state
// (SSH keys, Tailscale identity, sessions or messages) enters the output map.
func provisionPersonal(name string, files map[string][]byte) error {
	f, err := os.Open(name)
	if err != nil {
		return err
	}
	defer f.Close()
	// Legacy network exports may not have a sidecar. If present it must
	// match the same file handle used for both parsing passes.
	verified, err := verifySidecar(f, false)
	if err != nil {
		return err
	}
	var index struct {
		Schema int
		Files  []struct{ Path, File, SHA256 string }
	}
	indexed := false
	err = provisionReadTar(f, func(key string, h *tar.Header, r io.Reader) error {
		if key != "backup.json" {
			return nil
		}
		if indexed || !h.FileInfo().Mode().IsRegular() || h.Size > 16<<20 {
			return fmt.Errorf("备份索引无效或重复")
		}
		indexed = true
		data, e := io.ReadAll(r)
		if e != nil {
			return e
		}
		if json.Unmarshal(data, &index) != nil || index.Schema != 1 || index.Files == nil {
			return fmt.Errorf("不支持此快照格式")
		}
		return nil
	})
	if err != nil {
		return err
	}
	type source struct{ dest, sha string }
	wanted := map[string]source{}
	for _, row := range index.Files {
		if row.File == "" {
			continue
		}
		dest, e := provisionPersonalPath(row.Path)
		if e != nil {
			return e
		}
		if dest == "" {
			continue
		}
		if !fs.ValidPath(row.File) || !strings.HasPrefix(row.File, "data/") || strings.ContainsAny(row.File, "\\\r\n\x00") || len(row.SHA256) != 64 {
			return fmt.Errorf("升级快照路径或文件校验信息无效")
		}
		if _, ok := wanted[row.File]; ok {
			return fmt.Errorf("升级快照条目重复")
		}
		wanted[row.File] = source{dest, row.SHA256}
	}
	before := len(files)
	err = provisionReadTar(f, func(key string, h *tar.Header, r io.Reader) error {
		if h.Typeflag == tar.TypeDir {
			return nil
		}
		if indexed {
			item, ok := wanted[key]
			if !ok {
				return nil
			}
			return provisionReadFile(files, item.dest, h, r, item.sha)
		}
		dest, e := provisionPersonalPath(key)
		if e != nil || dest == "" {
			return e
		}
		if !h.FileInfo().Mode().IsRegular() {
			return nil
		}
		return provisionReadFile(files, dest, h, r, "")
	})
	if err != nil {
		return err
	}
	if indexed && len(files)-before != len(wanted) {
		return fmt.Errorf("升级快照缺少索引指定的文件")
	}
	if len(files) == before {
		return fmt.Errorf("备份中没有可导入的 VPN 或终端配置，已中止")
	}
	// Only /etc is read by the device. Verify both copies before moving
	// older snapshots, and never overwrite an authoritative current file.
	const current = "/etc/mu300/client_policies.json"
	if old, ok := files[legacyPolicies]; ok {
		if _, exists := files[current]; !exists {
			files[current] = old
		}
		delete(files, legacyPolicies)
	}
	if !verified {
		if indexed {
			fmt.Fprintln(os.Stderr, "提示：备份缺少外部 SHA256 摘要，已按归档内索引核对待恢复文件。")
		} else {
			fmt.Fprintln(os.Stderr, "警告：旧版网络备份缺少外部 SHA256 摘要，无法核对原包完整性，请确认来源可信。")
		}
	}
	return nil
}

func provisionPersonalPath(name string) (string, error) {
	rel := strings.TrimPrefix(strings.TrimPrefix(name, "/"), "./")
	switch rel {
	case "etc/mu300/vpn.conf", "etc/mu300/dhcp-hosts.conf", "etc/mu300/client_policies.json", "opt/u30air-webui/client_policies.json":
	default:
		if !strings.HasPrefix(rel, "etc/mu300/vpn/") {
			return "", nil
		}
	}
	if !fs.ValidPath(rel) || strings.ContainsAny(rel, "\\\r\n\x00") {
		return "", fmt.Errorf("备份路径无效")
	}
	if rel == networkCache || strings.HasPrefix(rel, networkCache+"/") {
		return "", nil
	}
	for _, part := range strings.Split(rel, "/") {
		for _, pattern := range networkScratch {
			if match, _ := path.Match(pattern, part); match {
				return "", nil
			}
		}
	}
	target := "/" + rel
	if target != legacyPolicies && !checkedPath(target) {
		return "", fmt.Errorf("备份含有无法安装的网络配置路径")
	}
	return target, nil
}
func provisionReadFile(files map[string][]byte, dest string, h *tar.Header, r io.Reader, digest string) error {
	if _, exists := files[dest]; exists {
		return fmt.Errorf("备份路径重复")
	}
	if !h.FileInfo().Mode().IsRegular() || h.Size < 0 || h.Size > 64<<20 {
		return fmt.Errorf("备份文件类型或大小无效")
	}
	data := make([]byte, int(h.Size))
	if _, e := io.ReadFull(r, data); e != nil {
		return e
	}
	if digest != "" && !strings.EqualFold(fmt.Sprintf("%x", sha256.Sum256(data)), digest) {
		return fmt.Errorf("升级快照文件校验失败")
	}
	files[dest] = data
	return nil
}
func provisionReadTar(f *os.File, visit func(string, *tar.Header, io.Reader) error) error {
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	gz, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer gz.Close()
	tr := tar.NewReader(gz)
	for {
		h, e := tr.Next()
		if e == io.EOF {
			break
		}
		if e != nil {
			return fmt.Errorf("备份归档损坏：%w", e)
		}
		if e = visit(strings.TrimPrefix(h.Name, "./"), h, tr); e != nil {
			return e
		}
	}
	// tar.Reader may stop at the end-of-archive blocks before the gzip CRC.
	_, err = io.Copy(io.Discard, gz)
	return err
}
