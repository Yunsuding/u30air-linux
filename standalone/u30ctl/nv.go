package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"
)

var (
	nvCritical    = strings.Fields("prodnv miscdata persist ztecfg ztepersist calinv isedata teecfg_a teecfg_b nr_fixnv1_a nr_fixnv1_b nr_fixnv2_a nr_fixnv2_b nr_runtimenv1 nr_runtimenv2 nr_deltanv_a nr_deltanv_b nr_phy_a nr_phy_b")
	nvBootchain   = strings.Fields("sml_a sml_b uboot_a uboot_b trustos_a trustos_b vbmeta_a vbmeta_b misc")
	nvStockImages = strings.Fields("boot_a boot_b vendor_boot_a vendor_boot_b init_boot_a init_boot_b dtb_a dtb_b dtbo_a dtbo_b")
	nvSerial      = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}$`)
	nvU30         = regexp.MustCompile(`(?i)U30[ _]?Air`)
	nvDigest      = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
)

func nvRequired() []string { return append(append([]string{}, nvCritical...), nvBootchain...) }

type nvIdentity struct {
	Version int    `json:"version"`
	Serial  string `json:"serial"`
	Model   string `json:"model"`
}

func nvFindADB() (string, error) {
	if bin, err := exec.LookPath("adb"); err == nil {
		return bin, nil
	}
	exe := "adb"
	if runtime.GOOS == "windows" {
		exe += ".exe"
	}
	dirs := []string{projectRoot, filepath.Dir(projectRoot)}
	if home, err := os.UserHomeDir(); err == nil {
		dirs = append(dirs, filepath.Join(home, "Downloads"), filepath.Join(home, "Desktop"))
	}
	for _, dir := range dirs {
		if p, err := exec.LookPath(filepath.Join(dir, "platform-tools", exe)); err == nil {
			return p, nil
		}
	}
	return "", errors.New("找不到 adb，请安装 Android platform-tools")
}

type nvRun func(out io.Writer, timeout time.Duration, args ...string) error
type nvDevice struct {
	run      nvRun
	identity nvIdentity
}

func nvADB(bin string) nvRun {
	return func(out io.Writer, timeout time.Duration, args ...string) error {
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		cmd := exec.CommandContext(ctx, bin, args...)
		cmd.WaitDelay = 3 * time.Second
		cmd.Stdout = out
		// Never log the binary stream, serial or raw partition data.
		err := cmd.Run()
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}
}
func (d nvDevice) command(args ...string) (string, error) {
	if id := d.identity.Serial; id != "" {
		args = append([]string{"-s", id}, args...)
	}
	var out bytes.Buffer
	err := d.run(&out, 120*time.Second, args...)
	return strings.TrimSpace(strings.ReplaceAll(out.String(), "\r\n", "\n")), err
}
func (d nvDevice) root(cmd string) (string, error) { return d.command("shell", "su -c '"+cmd+"'") }
func nvBind(run nvRun, serial string) (nvDevice, error) {
	d := nvDevice{run: run}
	list, err := d.command("devices")
	if err != nil {
		return d, errors.New("无法读取 ADB 设备列表")
	}
	var ids []string
	for _, line := range strings.Split(list, "\n") {
		f := strings.Fields(line)
		if len(f) == 2 && f[1] == "device" && (serial == "" || serial == f[0]) {
			ids = append(ids, f[0])
		}
	}
	if len(ids) != 1 || !nvSerial.MatchString(ids[0]) || strings.HasPrefix(strings.ToUpper(ids[0]), "MU300LINUX") {
		return d, errors.New("需要唯一匹配且已授权的 Android 设备，请检查 --serial 和 USB 调试状态")
	}
	d.identity = nvIdentity{Version: 1, Serial: ids[0]}
	if err = d.checkSerial(); err != nil {
		return d, err
	}
	model, err := d.command("shell", "getprop ro.product.model; getprop ro.product.device")
	if err != nil || !nvU30.MatchString(model) {
		return d, errors.New("设备型号不是可确认的 U30 Air，已停止")
	}
	d.identity.Model = strings.ReplaceAll(model, "\n", " / ")
	if uid, err := d.root("id -u"); err != nil || uid != "0" {
		return d, errors.New("请先在 Android 中授予 ADB shell root 权限")
	}
	return d, nil
}
func (d nvDevice) checkSerial() error {
	id, err := d.command("get-serialno")
	if err != nil || id != d.identity.Serial {
		return errors.New("ADB 设备身份已变化，已停止")
	}
	return nil
}
func (d nvDevice) digest(part string) (string, error) {
	line, err := d.root("sha256sum /dev/block/by-name/" + part)
	fields := strings.Fields(line)
	if err != nil || len(fields) < 1 || !nvDigest.MatchString(fields[0]) {
		return "", fmt.Errorf("无法读取 %s 的设备端 SHA256", part)
	}
	return strings.ToLower(fields[0]), nil
}

// exec-out is binary-clean. Read directly to the host, without staging identity
// data on Android or opening a partition for writing.
func (d nvDevice) dump(path, command string, size int64) (string, error) {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return "", err
	}
	h := sha256.New()
	dst := &nvBoundedWriter{output: io.MultiWriter(f, h), remaining: size}
	err = d.run(dst, 5*time.Minute, "-s", d.identity.Serial, "exec-out", "su -c '"+command+"'")
	if err == nil {
		err = f.Sync()
	}
	if e := f.Close(); err == nil {
		err = e
	}
	if err != nil || dst.remaining != 0 {
		return "", fmt.Errorf("%s 导出失败或长度不符，备份未完成", filepath.Base(path))
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

type nvBoundedWriter struct {
	output    io.Writer
	remaining int64
}

func (w *nvBoundedWriter) Write(data []byte) (int, error) {
	if int64(len(data)) > w.remaining {
		return 0, errors.New("导出超过分区标称长度")
	}
	n, e := w.output.Write(data)
	w.remaining -= int64(n)
	return n, e
}

func nvCreate(dir, name string, data []byte) error {
	f, e := os.OpenFile(filepath.Join(dir, name), os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0600)
	if e != nil {
		return e
	}
	if _, e = f.Write(data); e == nil {
		e = f.Sync()
	}
	if err := f.Close(); e == nil {
		e = err
	}
	return e
}
func nvBackup(d nvDevice, dir string, stock bool) error {
	if dir == "" {
		key := regexp.MustCompile(`[^0-9A-Za-z_-]`).ReplaceAllString(d.identity.Serial, "_")
		dir = filepath.Join(projectRoot, "device-backups", "nv-backups", key+"-"+time.Now().Format("20060102-150405"))
	}
	out, err := filepath.Abs(dir)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(out, 0700); err != nil {
		return err
	}
	if info, e := os.Lstat(out); e != nil || !info.IsDir() {
		return errors.New("备份路径必须是独立目录")
	}
	if entries, e := os.ReadDir(out); e != nil || len(entries) != 0 {
		return errors.New("备份目录非空或不可读，请选择新目录")
	}
	layout, e := d.root(`for p in /sys/block/mmcblk0/mmcblk0p*; do echo "${p##*/} $(cat $p/start) $(cat $p/size)"; done`)
	if e != nil {
		return errors.New("无法读取设备分区布局")
	}
	names, e := d.root("ls -l /dev/block/by-name")
	if e != nil {
		return errors.New("无法读取分区名称")
	}
	sizes, err := nvSizes(layout, names)
	if err != nil {
		return err
	}
	parts := nvRequired()
	if stock {
		parts = append(parts, nvStockImages...)
	}
	var sums strings.Builder
	fmt.Printf("开始备份到 %s\n", out)
	count := 0
	for _, name := range parts {
		size := sizes[name]
		if size == 0 {
			continue
		} // only optional stock images can be absent
		dest := name + ".img"
		have, e := d.dump(filepath.Join(out, dest), "cat /dev/block/by-name/"+name, size)
		if e != nil {
			return e
		}
		want, e := d.digest(name)
		if e != nil {
			return e
		}
		if have != want {
			return fmt.Errorf("%s 设备与本地哈希不符，停止备份", name)
		}
		fmt.Fprintf(&sums, "%s  %s\n", have, dest)
		count++
		fmt.Printf("  [OK] %-16s %.2f MiB\n", name, float64(size)/(1<<20))
	}
	hash, e := d.dump(filepath.Join(out, "gpt-header.bin"), "dd if=/dev/block/mmcblk0 bs=512 count=34 2>/dev/null", nvGPTSize)
	if e != nil {
		return e
	}
	fmt.Fprintf(&sums, "%s  gpt-header.bin\n", hash)
	identity, e := json.Marshal(d.identity)
	if e != nil {
		return e
	}
	for _, item := range []struct {
		name string
		data []byte
	}{
		{"gpt-layout.txt", []byte(layout + "\n")}, {"by-name.txt", []byte(names + "\n")}, {"nv-device.json", append(identity, '\n')},
	} {
		if e = nvCreate(out, item.name, item.data); e != nil {
			return e
		}
		fmt.Fprintf(&sums, "%x  %s\n", sha256.Sum256(item.data), item.name)
	}
	if e = d.checkSerial(); e != nil {
		return e
	}
	// Re-read every file from disk before publishing the completion manifest.
	if _, e = nvValidate(out, d.identity.Serial, sums.String()); e != nil {
		return e
	}
	if e = nvCreate(out, "sha256sums.txt", []byte(sums.String())); e != nil {
		return e
	}
	fmt.Printf("[SUCCESS] 已校验 %d 个分区并保存 GPT，备份目录 %s\n请加密另存，切勿公开上传或跨设备写入。\n", count, out)
	return nil
}

func nvCommand(args []string) error {
	action := "backup"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		action, args = args[0], args[1:]
	}
	if action != "backup" && action != "verify" && action != "preflight" && action != "install" {
		return errors.New("nv 支持 backup、verify、preflight 和交互式 install")
	}
	fs := flag.NewFlagSet("nv "+action, flag.ContinueOnError)
	serial := fs.String("serial", "", "ADB 设备序列号")
	dir := fs.String("dir", "", "已有备份目录")
	out := fs.String("out", "", "新备份输出目录")
	boot := fs.Bool("include-boot-images", false, "另存存在的原厂启动镜像")
	pkg := fs.String("package", "", "已解压的离线安装包目录")
	confirm := fs.String("confirm-device", "", "再次指定需要预检或安装的 Android 设备序列号")
	if e := fs.Parse(args); e != nil {
		return e
	}
	if fs.NArg() != 0 {
		return errors.New("请使用命名参数，不接受额外位置参数")
	}
	if action != "backup" && (*dir == "" || *out != "" || *boot) {
		return errors.New("请用 --dir 指定已有备份目录")
	}
	if action == "backup" && (*dir != "" || *pkg != "" || *confirm != "") {
		return errors.New("新备份仅支持 --serial、--out 和 --include-boot-images")
	}
	if action == "verify" {
		if *pkg != "" || *confirm != "" {
			return errors.New("离线备份校验无需安装参数")
		}
		if _, e := nvVerify(*dir, *serial); e != nil {
			return e
		}
		fmt.Println("[OK] 备份中 28 个必需分区、GPT、分区布局及清单校验通过")
		return nil
	}
	if action == "preflight" || action == "install" {
		return nvPreflight(*dir, *serial, *confirm, *pkg, action == "install")
	}
	bin, e := nvFindADB()
	if e != nil {
		return e
	}
	d, e := nvBind(nvADB(bin), *serial)
	if e != nil {
		return e
	}
	return nvBackup(d, *out, *boot)
}
