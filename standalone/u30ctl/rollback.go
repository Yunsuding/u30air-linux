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
	"maps"
	"os"
	"slices"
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

// Previous live standby runtime set (prior to deferred secondary RF & SIM2 RAT 152 deferral).
var prevStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "29080afd1a8531079ade2d4723c08e7e57fcce8bb8fdd7b80224f607d551f385",
	"/opt/mu300/bin/mu300-atd":           "8de9c5830eedb29cc8b5e9bd180e206bfbce034013b3e8fbe01737a951e96114",
	"/opt/mu300/bin/mu300-sim":           "1a7c448ead814da1e3547cfc4b05d11adf810a2dd556744023225d1cdca7e0f7",
	"/opt/mu300/bin/mu300-sim-boot-prep": "7713548266f8fedcf469cab0681917c41230486f17ebeea8a21834b99c2a7826",
	"/opt/mu300/bin/mu300-sim-radio":     "ed6ac003d6c099538838e086fd56e6ef0d64f87a3016ad71d98c251af6377d62",
	"/opt/mu300/bin/mu300-sim-u30":       "816a1f6827a22db600de2290d66b979cc26d557ffc0c6eec89a866d6bd37bcf8",
	"/opt/mu300/bin/mu300-sim2-start":    "19319390e1c8d19f5f37b6bd15ad279bc0a87e7382ce7bd214f7831062619e58",
	"/opt/mu300/bin/mu300-sim2-warmup":   "7f85ad120a63f313ea60717561f0b7fb29bd18bfb1951c9c53e1c555df092125",
	"/opt/mu300/bin/mu300-ussd":          "a11842989581c1474fdf938cf73d44b06c83365e972983bd94da2e137f33c5af",
	"/opt/mu300/bin/sms":                 "248545eb773f97c5b02ce44d155af90a570e2f1f1fbdd3dd2579490bda641213",
}

// Audited deferred secondary RF & SIM2 standby baseline (6614183/d9281af).
var deferredStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "39bcf5b8ad2e3c5b560b6f08f5464568a82ee95eb0e461734ac0e254d953e269",
	"/opt/mu300/bin/mu300-atd":           "8de9c5830eedb29cc8b5e9bd180e206bfbce034013b3e8fbe01737a951e96114",
	"/opt/mu300/bin/mu300-sim":           "1a7c448ead814da1e3547cfc4b05d11adf810a2dd556744023225d1cdca7e0f7",
	"/opt/mu300/bin/mu300-sim-boot-prep": "7713548266f8fedcf469cab0681917c41230486f17ebeea8a21834b99c2a7826",
	"/opt/mu300/bin/mu300-sim-radio":     "ed6ac003d6c099538838e086fd56e6ef0d64f87a3016ad71d98c251af6377d62",
	"/opt/mu300/bin/mu300-sim-u30":       "8fe4371d8e5f95d631dd0aea47883f482ad1d87df31f62a184b45979ea62fd55",
	"/opt/mu300/bin/mu300-sim2-start":    "ebb853b1156fd9e0abf87aeb28ababdef4fbc3176d38e2b34ed332fc891ceb13",
	"/opt/mu300/bin/mu300-sim2-warmup":   "7f85ad120a63f313ea60717561f0b7fb29bd18bfb1951c9c53e1c555df092125",
	"/opt/mu300/bin/mu300-ussd":          "a11842989581c1474fdf938cf73d44b06c83365e972983bd94da2e137f33c5af",
	"/opt/mu300/bin/sms":                 "248545eb773f97c5b02ce44d155af90a570e2f1f1fbdd3dd2579490bda641213",
}

// Audited live standby baseline shipped with ebdc6bf3 (mu300-atd and sms
// changed after d9281af). Devices on that release carry exactly this set, so
// snapshots taken before the round-4 runtime fixes must recognize it.
var ebdcStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "39bcf5b8ad2e3c5b560b6f08f5464568a82ee95eb0e461734ac0e254d953e269",
	"/opt/mu300/bin/mu300-atd":           "574f80b273f38e29557c66493480c446ed2f07f0b1d63dfcda85291974b38c5f",
	"/opt/mu300/bin/mu300-sim":           "1a7c448ead814da1e3547cfc4b05d11adf810a2dd556744023225d1cdca7e0f7",
	"/opt/mu300/bin/mu300-sim-boot-prep": "7713548266f8fedcf469cab0681917c41230486f17ebeea8a21834b99c2a7826",
	"/opt/mu300/bin/mu300-sim-radio":     "ed6ac003d6c099538838e086fd56e6ef0d64f87a3016ad71d98c251af6377d62",
	"/opt/mu300/bin/mu300-sim-u30":       "8fe4371d8e5f95d631dd0aea47883f482ad1d87df31f62a184b45979ea62fd55",
	"/opt/mu300/bin/mu300-sim2-start":    "ebb853b1156fd9e0abf87aeb28ababdef4fbc3176d38e2b34ed332fc891ceb13",
	"/opt/mu300/bin/mu300-sim2-warmup":   "7f85ad120a63f313ea60717561f0b7fb29bd18bfb1951c9c53e1c555df092125",
	"/opt/mu300/bin/mu300-ussd":          "a11842989581c1474fdf938cf73d44b06c83365e972983bd94da2e137f33c5af",
	"/opt/mu300/bin/sms":                 "cd020aabb58e2e3dcb219e8f022202ce765c895b4af050ebe9e7a6209a4f0aa7",
}

// Audited standby baseline immediately prior to mu300-atd bounded cold-boot TTY wait.
var preAtdWaitStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "b05b9befd3917e689667a9884b8b36140d95bd02442af09b730a504158170aa1",
	"/opt/mu300/bin/mu300-atd":           "574f80b273f38e29557c66493480c446ed2f07f0b1d63dfcda85291974b38c5f",
	"/opt/mu300/bin/mu300-sim":           "1a7c448ead814da1e3547cfc4b05d11adf810a2dd556744023225d1cdca7e0f7",
	"/opt/mu300/bin/mu300-sim-boot-prep": "7713548266f8fedcf469cab0681917c41230486f17ebeea8a21834b99c2a7826",
	"/opt/mu300/bin/mu300-sim-radio":     "ed6ac003d6c099538838e086fd56e6ef0d64f87a3016ad71d98c251af6377d62",
	"/opt/mu300/bin/mu300-sim-u30":       "8fe4371d8e5f95d631dd0aea47883f482ad1d87df31f62a184b45979ea62fd55",
	"/opt/mu300/bin/mu300-sim2-start":    "8517fa795594cada5154081b9ab4f5c8addf91f729cd27644c60ca25bf0c5ff0",
	"/opt/mu300/bin/mu300-sim2-warmup":   "517f8b8a0f80c74fc3cb101908ad32c6db222206236a44fe4cddc6a23b8863ff",
	"/opt/mu300/bin/mu300-ussd":          "a11842989581c1474fdf938cf73d44b06c83365e972983bd94da2e137f33c5af",
	"/opt/mu300/bin/sms":                 "4410f357147e17e17c34eb20cc65d41eea74d52fc9a2ae3f2dc4a6801d1b54f6",
}

// Audited standby baseline of App release d72390b: mu300-atd waited for the TTY before it made its command fifo.
var atdWaitStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "b05b9befd3917e689667a9884b8b36140d95bd02442af09b730a504158170aa1",
	"/opt/mu300/bin/mu300-atd":           "dab31291c1d9e97788981a00ef1a471ee09a3482ee099e755cde8a79a978835e",
	"/opt/mu300/bin/mu300-sim":           "1a7c448ead814da1e3547cfc4b05d11adf810a2dd556744023225d1cdca7e0f7",
	"/opt/mu300/bin/mu300-sim-boot-prep": "7713548266f8fedcf469cab0681917c41230486f17ebeea8a21834b99c2a7826",
	"/opt/mu300/bin/mu300-sim-radio":     "ed6ac003d6c099538838e086fd56e6ef0d64f87a3016ad71d98c251af6377d62",
	"/opt/mu300/bin/mu300-sim-u30":       "8fe4371d8e5f95d631dd0aea47883f482ad1d87df31f62a184b45979ea62fd55",
	"/opt/mu300/bin/mu300-sim2-start":    "8517fa795594cada5154081b9ab4f5c8addf91f729cd27644c60ca25bf0c5ff0",
	"/opt/mu300/bin/mu300-sim2-warmup":   "517f8b8a0f80c74fc3cb101908ad32c6db222206236a44fe4cddc6a23b8863ff",
	"/opt/mu300/bin/mu300-ussd":          "a11842989581c1474fdf938cf73d44b06c83365e972983bd94da2e137f33c5af",
	"/opt/mu300/bin/sms":                 "4410f357147e17e17c34eb20cc65d41eea74d52fc9a2ae3f2dc4a6801d1b54f6",
}

// Audited standby baseline of ad585da: SIM1 was published without a final check after a deferred SIM2 start.
var preColdCheckStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "b05b9befd3917e689667a9884b8b36140d95bd02442af09b730a504158170aa1",
	"/opt/mu300/bin/mu300-atd":           "ffe08e6dc92cbfdbc8c326ed3cf4d046a1cd243b9b46fb025144c91eac1646a6",
	"/opt/mu300/bin/mu300-sim":           "1a7c448ead814da1e3547cfc4b05d11adf810a2dd556744023225d1cdca7e0f7",
	"/opt/mu300/bin/mu300-sim-boot-prep": "7713548266f8fedcf469cab0681917c41230486f17ebeea8a21834b99c2a7826",
	"/opt/mu300/bin/mu300-sim-radio":     "ed6ac003d6c099538838e086fd56e6ef0d64f87a3016ad71d98c251af6377d62",
	"/opt/mu300/bin/mu300-sim-u30":       "8fe4371d8e5f95d631dd0aea47883f482ad1d87df31f62a184b45979ea62fd55",
	"/opt/mu300/bin/mu300-sim2-start":    "8517fa795594cada5154081b9ab4f5c8addf91f729cd27644c60ca25bf0c5ff0",
	"/opt/mu300/bin/mu300-sim2-warmup":   "517f8b8a0f80c74fc3cb101908ad32c6db222206236a44fe4cddc6a23b8863ff",
	"/opt/mu300/bin/mu300-ussd":          "a11842989581c1474fdf938cf73d44b06c83365e972983bd94da2e137f33c5af",
	"/opt/mu300/bin/sms":                 "4410f357147e17e17c34eb20cc65d41eea74d52fc9a2ae3f2dc4a6801d1b54f6",
}

// Audited 128M panel systemd unit prior to MemoryMax expansion.
const priorPanelUnit = "b69e415789791a4b624bf76ffaf854e48541e3b1364dbe601be4167bc0bb74ba"

func auditedStandbySet(files release) bool {
	for _, set := range []map[string]string{priorStandby, prevStandby, deferredStandby, ebdcStandby, preAtdWaitStandby, atdWaitStandby, preColdCheckStandby} {
		if len(set) == 0 {
			continue
		}
		matched := true
		for path, hash := range set {
			data, ok := files[path]
			if !ok || digest(data) != hash {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

// The first Ubuntu standby release predates the watchdog reboot guard.
// Pin both the 23-file snapshot and its 21-file update counterpart:
// an ordinary deploy omits the IMS program and unit if both are unchanged.
// A tar digest cannot be used here: owner and timestamp metadata vary.
func firstStandbyRuntime(files release) bool {
	files = maps.Clone(files)
	for p := range atdUnits {
		delete(files, p) // Not part of those fingerprints.
	}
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
		if h.Name != key || (key != "paths" && key != "missing" && allowed[dest] == nil && atdUnits[dest] == nil) || h.Typeflag != tar.TypeReg || h.Linkname != "" {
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
	// Archives from before the units were part of an update carry none of them;
	// others carry those the device had. The current units also suit the older
	// scripts, which exit and are restarted until the tty is there.
	for p, sums := range atdUnits {
		if data, ok := files[p]; ok {
			if !slices.Contains(sums, digest(data)) {
				return nil, fmt.Errorf("不兼容的命令或服务原件 %s", p)
			}
			allowed[p] = data
		}
	}
	if files[imsBin] == nil && files[imsUnit] == nil {
		delete(allowed, imsBin)
		delete(allowed, imsUnit)
	}
	present, matchedAllowed := 0, 0
	for path := range priorStandby {
		if data, ok := files[path]; ok {
			present++
			if bytes.Equal(allowed[path], data) {
				matchedAllowed++
			}
		}
	}
	auditedStandby := present == len(priorStandby) && auditedStandbySet(files)
	if present == 0 { // Pre-standby archives did not replace these scripts.
		for path := range priorStandby {
			delete(allowed, path)
		}
	} else if present != len(priorStandby) {
		return nil, errors.New("双待运行时原件缺失或混用版本")
	} else if !auditedStandby && matchedAllowed != 0 && matchedAllowed != present && !firstStandbyRuntime(files) {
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
			if _, ok := priorStandby[p]; ok && auditedStandby {
				continue
			}
			if p == "/opt/mu300/bin/mobile-data" && !bytes.Equal(allowed[p], b) && firstStandbyRuntime(files) {
				continue
			}
			if p == imsUnit && digest(allowed[p]) == readyUplinkUnit && (digest(b) == oldUplinkUnit || digest(b) == priorUplinkUnit) {
				continue
			}
			if p == panelUnit && digest(b) == priorPanelUnit {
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
	if files, err = d.addAtdUnits(root, files); err != nil {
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
	return d.checkWeb(ctx, root, "8080", true, files[panelBin], "")
}
