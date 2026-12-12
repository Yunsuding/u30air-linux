package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// An extracted package is needed by the maintained installer. Its normal
// --check exits before package_verify, so check both payloads here as well.
func nvPackage(root, dir string) error {
	raw, e := nvSmall(filepath.Join(root, "standalone", "bundle-manifest.json"))
	if e != nil {
		return e
	}
	var pinned struct {
		Tag     string `json:"baseline_tag"`
		Bundles []struct {
			Name   string
			SHA256 string
			Size   int64 `json:"size_bytes"`
		}
	}
	if json.Unmarshal(raw, &pinned) != nil || pinned.Tag == "" {
		return errors.New("本地离线包基线清单不可用")
	}
	metadata, e := nvSmall(filepath.Join(dir, "mu300", "manifest"))
	if e != nil {
		return e
	}
	sums, e := nvSmall(filepath.Join(dir, "mu300", "SHA256SUMS"))
	if e != nil {
		return e
	}
	fields := map[string]string{}
	for _, line := range strings.Split(string(metadata), "\n") {
		key, value, ok := strings.Cut(strings.TrimSuffix(line, "\r"), "=")
		if !ok {
			continue
		}
		if _, exists := fields[key]; exists {
			return errors.New("安装包清单含重复字段")
		}
		fields[key] = value
	}
	if fields["TAG"] != pinned.Tag || fields["SYSTEM"] != "ubuntu-24.04" || fields["OS"] != "ubuntu" || fields["UBUNTU"] != "24.04" || fields["KERNEL"] != "5.4" {
		return errors.New("安装包版本、系统或内核与 U30 Air 固定基线不符")
	}
	for field, asset := range map[string]string{"KERNEL": "mu300-kernel.tar.gz", "ROOTFS": "mu300-ubuntu-rootfs.tar.gz"} {
		want := fields["SHA256_"+field]
		if fields[field+"_ASSET"] != asset || !nvDigest.MatchString(want) {
			return errors.New("离线包文件名或哈希格式无效")
		}
		var bytes int64
		for _, entry := range pinned.Bundles {
			if entry.Name == asset && entry.SHA256 == want {
				bytes = entry.Size
			}
		}
		if bytes <= 0 {
			return fmt.Errorf("%s 与固定版本哈希不符", asset)
		}
		hits := 0
		for _, line := range strings.Split(string(sums), "\n") {
			f := strings.Fields(line)
			if len(f) == 2 && strings.TrimPrefix(f[1], "*") == asset {
				if f[0] != want {
					return fmt.Errorf("%s 与 SHA256SUMS 不一致", asset)
				}
				hits++
			}
		}
		if hits != 1 {
			return fmt.Errorf("%s 在 SHA256SUMS 中缺失或重复", asset)
		}
		have, e := nvHash(filepath.Join(dir, "payload", asset), bytes)
		if e != nil {
			return e
		}
		if have != want {
			return fmt.Errorf("%s 内容哈希不符", asset)
		}
	}
	return nil
}
func nvInstallerArgs(root, dir, platform string, check bool) (string, []string) {
	base := filepath.Join(root, "standalone", "upstream-installer")
	if platform == "windows" {
		args := []string{"-NoProfile", "-File", filepath.Join(base, "install.ps1"), "-Package", dir, "-NoResume", "-NoSelfUpdate", "-Lang", "zh"}
		if check {
			args = append(args, "-Check")
		}
		return "powershell.exe", args
	}
	args := []string{filepath.Join(base, "install.sh"), "--package", dir, "--no-resume"}
	if check {
		args = append(args, "--check")
	}
	return "/bin/sh", args
}
func nvInstallerEnv(base []string, serial, adb string) []string {
	env := []string{}
	for _, v := range base {
		k, _, _ := strings.Cut(v, "=")
		k = strings.ToUpper(k)
		if strings.HasPrefix(k, "MU300_") || k == "ANDROID_SERIAL" || k == "PATH" || k == "BASH_ENV" || k == "ENV" {
			continue
		}
		env = append(env, v)
	}
	path := filepath.Dir(adb) + string(os.PathListSeparator) + os.Getenv("PATH")
	return append(env, "ANDROID_SERIAL="+serial, "PATH="+path, "MU300_LANG=zh", "MU300_RESUME=0", "MU300_GUI=0")
}

func nvGuard(root, dir, serial, pkg string, run nvRun) error {
	hashes, e := nvVerify(dir, "")
	if e != nil {
		return e
	}
	if hashes["nv-device.json"] != "" {
		raw, e := nvSmall(filepath.Join(dir, "nv-device.json"))
		if e != nil {
			return e
		}
		var id nvIdentity
		if fmt.Sprintf("%x", sha256.Sum256(raw)) != hashes["nv-device.json"] || json.Unmarshal(raw, &id) != nil || id.Serial != serial {
			return errors.New("所选备份与目标设备序列号不匹配")
		}
	}
	if e = nvPackage(root, pkg); e != nil {
		return e
	}
	d, e := nvBind(run, serial)
	if e != nil {
		return e
	}
	// Also binds legacy Python backups without serial metadata to the live device.
	have, e := d.digest("prodnv")
	if e != nil || have != hashes["prodnv.img"] {
		return errors.New("备份与当前设备的 prodnv 无法匹配，已停止")
	}
	gpt, e := d.root("dd if=/dev/block/mmcblk0 bs=512 count=34 2>/dev/null | sha256sum")
	if f := strings.Fields(gpt); e != nil || len(f) < 1 || strings.ToLower(f[0]) != hashes["gpt-header.bin"] {
		return errors.New("设备分区布局与备份不同，已停止")
	}
	return d.checkSerial()
}

func nvConfirmInstall(in io.Reader, out io.Writer, serial string) error {
	fmt.Fprintln(out, "接下来将打开正式安装器。安装可能覆盖启动分区、重新分区或清空 Android 数据和 SD 卡。NV 备份不包含个人数据。")
	fmt.Fprintln(out, "请先另存完整数据并确保供电稳定，安装中勿拔线。原安装器将另行要求确认。")
	fmt.Fprintf(out, "仅在确认预检结果后手动输入目标序列号 %s，直接回车取消 > ", serial)
	answer, err := bufio.NewReader(in).ReadString('\n')
	if err != nil || strings.TrimSuffix(strings.TrimSuffix(answer, "\n"), "\r") != serial {
		return errors.New("已取消启动安装器")
	}
	return nil
}

func nvInstallFlow(install bool, guard, ask func() error, run func(check bool) error) error {
	if e := guard(); e != nil {
		return e
	}
	fmt.Println("备份、设备身份及安装包校验通过。安装器预检可能向设备临时目录推送检查脚本。")
	if e := run(true); e != nil {
		return fmt.Errorf("安装器预检失败，请检查存储条件：%w", e)
	}
	if !install {
		fmt.Println("预检结束。请核对上面的安装器检查结果。未发起分区写入或授权正式安装。")
		return nil
	}
	if e := ask(); e != nil {
		return e
	}
	// The prompt can stay open indefinitely. Re-read the backup and payloads,
	// and re-bind the requested device before handing it to the installer.
	if e := guard(); e != nil {
		return e
	}
	return run(false)
}

func nvPreflight(dir, serial, confirm, pkg string, install bool) error {
	if !nvSerial.MatchString(serial) || serial != confirm || pkg == "" {
		return errors.New("需指定 --dir 备份目录、--package 解压目录、--serial 设备序列号，并用 --confirm-device 再次输入该序列号")
	}
	if install && !nvConsole(os.Stdin, os.Stdout, os.Stderr) {
		return errors.New("正式安装只允许在交互终端中运行，请取消管道和输入输出重定向")
	}
	pkg, e := filepath.Abs(pkg)
	if e != nil {
		return e
	}
	bin, e := nvFindADB()
	if e != nil {
		return e
	}
	guard := func() error { return nvGuard(projectRoot, dir, serial, pkg, nvADB(bin)) }
	ask := func() error { return nvConfirmInstall(os.Stdin, os.Stdout, serial) }
	return nvInstallFlow(install, guard, ask, func(check bool) error {
		name, args := nvInstallerArgs(projectRoot, pkg, runtime.GOOS, check)
		var cmd *exec.Cmd
		if check {
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Minute)
			defer cancel()
			cmd = exec.CommandContext(ctx, name, args...)
		} else {
			// Do not cut off a partition write with a preflight timeout.
			cmd = exec.Command(name, args...)
			cmd.Stdin = os.Stdin
		}
		cmd.Env = nvInstallerEnv(os.Environ(), serial, bin)
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		return cmd.Run()
	})
}
