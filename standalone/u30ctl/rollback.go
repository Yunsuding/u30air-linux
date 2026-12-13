package main

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	"debug/buildinfo"
	"errors"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
)

// A checksum detects damage, not the source of an archive. Only restore
// locally trusted deployment originals. Do not extract their paths directly.
func verifySidecar(f *os.File, required bool) (bool, error) {
	name := f.Name() + ".sha256"
	info, err := os.Lstat(name)
	if os.IsNotExist(err) && !required {
		return false, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Size() > 128 {
		return false, errors.New("缺少有效的备份 SHA256 校验文件")
	}
	raw, err := os.ReadFile(name)
	if err != nil {
		return false, err
	}
	sum := sha256.New()
	if _, err = io.Copy(sum, f); err != nil {
		return false, err
	}
	if !strings.EqualFold(strings.TrimSpace(string(raw)), fmt.Sprintf("%x", sum.Sum(nil))) {
		return false, errors.New("备份 SHA256 校验失败")
	}
	return true, nil
}

func updatePaths(files release) string {
	var paths []string
	for p := range files {
		paths = append(paths, p[1:])
	}
	sort.Strings(paths)
	return strings.Join(paths, "\n") + "\n"
}

// The first Ubuntu standby release predates the watchdog reboot guard.
// Pin both the 23-file snapshot and its 21-file update counterpart:
// an ordinary deploy omits the IMS program and unit if both are unchanged.
// A tar digest cannot be used here: owner and timestamp metadata vary.
func firstStandbyRuntime(files release) bool {
	switch len(files) {
	case 23:
		return runtimeSetDigest(files) == "65bab227e83b765692a7fb54dded8570f8402bc7b796bb501578db3346ee6529"
	case 21:
		return files[imsBin] == nil && files[imsUnit] == nil && runtimeSetDigest(files) == "4a46bb2a2d6678e8a85d0c85d2d6d9ba873d3d412dfe49413bdb35fa8256e967"
	}
	return false
}

func runtimeSetDigest(files release) string {
	lines := make([]string, 0, len(files))
	for path := range files {
		lines = append(lines, path)
	}
	sort.Strings(lines)
	var sums strings.Builder
	for _, path := range lines {
		fmt.Fprintf(&sums, "%s  %s\n", digest(files[path]), path)
	}
	return digest([]byte(sums.String()))
}

// Only the regular Go update set is reversible here. A full installation
// includes mutable personal data and is deliberately outside this contract.
func rollbackRelease(root, name string) (release, error) {
	allowed, err := loadRelease(root, false, false, false, "")
	if err != nil {
		return nil, err
	}
	st, err := os.Lstat(name)
	if err != nil || !st.Mode().IsRegular() || st.Size() > 64<<20 {
		return nil, errors.New("部署原件类型或大小无效")
	}
	f, err := os.Open(name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if _, err := verifySidecar(f, true); err != nil {
		return nil, err
	}
	files := release{}
	var size int64
	err = provisionReadTar(f, func(key string, h *tar.Header, r io.Reader) error {
		dest := "/" + key
		if h.Name != key || (key != "paths" && key != "missing" && allowed[dest] == nil) || h.Typeflag != tar.TypeReg || h.Linkname != "" {
			return errors.New("仅支持完整的 Go 升级原件，含意外路径、链接或文件类型")
		}
		size += h.Size
		if size > 48<<20 || (key == "paths" || key == "missing") && h.Size > 4096 {
			return errors.New("部署原件超出大小限制")
		}
		return provisionReadFile(files, dest, h, r, "")
	})
	if err != nil {
		return nil, err
	}
	paths, hasPaths := files["/paths"]
	missing, hasMissing := files["/missing"]
	delete(files, "/paths")
	delete(files, "/missing")
	if files[imsBin] == nil && files[imsUnit] == nil {
		delete(allowed, imsBin)
		delete(allowed, imsUnit)
	}
	present, legacy := 0, 0
	for path, hash := range priorStandby {
		if data, ok := files[path]; ok {
			present++
			if digest(data) == hash {
				legacy++
			}
		}
	}
	if present == 0 { // Pre-standby archives did not replace these scripts.
		for path := range priorStandby {
			delete(allowed, path)
		}
	} else if present != len(priorStandby) || (legacy != 0 && legacy != present) {
		return nil, errors.New("双待运行时原件缺失或混用版本")
	}
	if !hasPaths || !hasMissing || len(missing) != 0 || string(paths) != updatePaths(allowed) || len(files) != len(allowed) {
		return nil, errors.New("升级前缺少文件或部署清单不符，拒绝不完整回退")
	}
	for p, b := range files {
		switch p {
		case panelBin, imsBin:
			info, e := buildinfo.Read(bytes.NewReader(b))
			expected, refErr := buildinfo.Read(bytes.NewReader(allowed[p]))
			if !arm64(b) || e != nil || refErr != nil || info.Path != expected.Path {
				return nil, fmt.Errorf("部署原件中的 Go 程序不匹配 %s", p)
			}
		default:
			if _, ok := priorStandby[p]; ok && legacy == len(priorStandby) {
				continue
			}
			if p == "/opt/mu300/bin/mobile-data" && !bytes.Equal(allowed[p], b) && firstStandbyRuntime(files) {
				continue
			}
			if p == imsUnit && digest(allowed[p]) == readyUplinkUnit && (digest(b) == oldUplinkUnit || digest(b) == priorUplinkUnit) {
				continue
			}
			if !bytes.Equal(allowed[p], b) {
				return nil, fmt.Errorf("不兼容的命令或服务原件 %s", p)
			}
		}
	}
	return files, nil
}

func (d *device) snapshot(root string) error {
	files, err := loadRelease(root, false, false, false, "")
	if err != nil {
		return err
	}
	dir, err := d.stage()
	if err != nil {
		return err
	}
	defer d.output("rm -rf -- " + dir)
	if err = d.upload(dir+"/paths", []byte(updatePaths(files))); err != nil {
		return err
	}
	if _, err = d.output("cd " + dir + "; exec 9>/run/u30air-deploy.lock; flock -n 9; " + collectOriginals); err != nil {
		return fmt.Errorf("无法在部署锁内创建快照 %w", err)
	}
	local, err := d.backup(dir, root)
	if err != nil {
		return err
	}
	if _, err = rollbackRelease(root, local); err != nil {
		return fmt.Errorf("快照不符合 Go 回退要求 %w", err)
	}
	fmt.Println("已验证 Go 运行时快照", local)
	return nil
}

func (d *device) verifyRestored(ctx context.Context, root string, files release) error {
	if err := d.verifyRuntime(files); err != nil {
		return err
	}
	return d.checkWeb(ctx, root, "8080", true, files[panelBin])
}
