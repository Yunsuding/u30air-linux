package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

type nvFixture struct {
	serial, model, layout, names string
	parts                        map[string][]byte
	gpt                          []byte
	corrupt, short               string
}

func nvFixtureData() *nvFixture {
	d := &nvFixture{serial: "offline-SIMULATED", model: "U30 Air", parts: map[string][]byte{}, gpt: make([]byte, nvGPTSize)}
	le := binary.LittleEndian
	h, table := d.gpt[512:1024], d.gpt[1024:]
	copy(h, "EFI PART")
	le.PutUint32(h[12:], 92)
	le.PutUint64(h[24:], 1)
	le.PutUint64(h[72:], 2)
	le.PutUint32(h[80:], 128)
	le.PutUint32(h[84:], 128)
	for i, name := range append(nvRequired(), "boot_a") {
		start := uint64(128 + i)
		d.parts[name] = bytes.Repeat([]byte{byte(i), '\r', '\n', 255}, 128)
		d.layout += fmt.Sprintf("mmcblk0p%d %d 1\n", i+1, start)
		d.names += fmt.Sprintf("lrwxrwxrwx 1 root root 123 %s -> /dev/block/mmcblk0p%d\n", name, i+1)
		p := table[i*128:]
		le.PutUint64(p[32:], start)
		le.PutUint64(p[40:], start)
	}
	le.PutUint32(h[88:], crc32.ChecksumIEEE(table))
	le.PutUint32(h[16:], crc32.ChecksumIEEE(h[:92]))
	return d
}
func (d *nvFixture) run(out io.Writer, timeout time.Duration, args ...string) error {
	if slices.Equal(args, []string{"devices"}) {
		fmt.Fprintf(out, "List of devices attached\n%s\tdevice\n", d.serial)
		return nil
	}
	if len(args) < 3 || args[0] != "-s" || args[1] != d.serial {
		return errors.New("not pinned to the assigned serial")
	}
	switch args[2] {
	case "get-serialno":
		fmt.Fprint(out, d.serial)
		return nil
	case "shell", "exec-out":
		cmd := strings.TrimSuffix(strings.TrimPrefix(args[3], "su -c '"), "'")
		if strings.Contains(cmd, "> /dev") || strings.Contains(cmd, " of=") || strings.Contains(cmd, "/data/local/tmp") {
			return errors.New("writing on the device")
		}
		switch {
		case cmd == "id -u":
			fmt.Fprint(out, "0")
		case strings.HasPrefix(cmd, "getprop ro.product.model"):
			fmt.Fprint(out, d.model)
		case strings.HasPrefix(cmd, "for p in /sys/block"):
			fmt.Fprint(out, d.layout)
		case cmd == "ls -l /dev/block/by-name":
			fmt.Fprint(out, d.names)
		case cmd == "dd if=/dev/block/mmcblk0 bs=512 count=34 2>/dev/null | sha256sum":
			fmt.Fprintf(out, "%x  -\n", sha256.Sum256(d.gpt))
		case strings.HasPrefix(cmd, "dd if=/dev/block/mmcblk0"):
			_, err := out.Write(d.gpt)
			return err
		case strings.HasPrefix(cmd, "cat /dev/block/by-name/"):
			name := filepath.Base(cmd)
			if args[2] != "exec-out" || d.parts[name] == nil {
				return errors.New("bad binary transport")
			}
			raw := d.parts[name]
			if name == d.short {
				raw = raw[:32]
			}
			_, e := out.Write(raw)
			return e
		case strings.HasPrefix(cmd, "sha256sum /dev/block/by-name/"):
			name := filepath.Base(cmd)
			raw := d.parts[name]
			if name == d.corrupt {
				raw = nil
			}
			fmt.Fprintf(out, "%x  %s\n", sha256.Sum256(raw), name)
		default:
			return errors.New("unexpected shell command")
		}
		return nil
	}
	return errors.New("unknown command")
}
func TestNVBackupAndLegacyVerification(t *testing.T) {
	fixture := nvFixtureData()
	d, e := nvBind(fixture.run, "")
	if e != nil {
		t.Fatal(e)
	}
	dir := t.TempDir()
	if e = nvBackup(d, dir, true); e != nil {
		t.Fatal(e)
	}
	sums, e := nvVerify(dir, fixture.serial)
	if e != nil || len(nvCritical) != 19 || len(nvBootchain) != 9 || len(sums) != 33 || sums["boot_a.img"] == "" {
		t.Fatalf("bad manifest %v %v", len(sums), e)
	}
	if _, e = nvVerify(dir, "other-device"); e == nil {
		t.Fatal("serial mismatch accepted")
	}
	if e = nvBackup(d, dir, false); e == nil {
		t.Fatal("reused nonempty output directory")
	}
	if e = nvCommand([]string{"verify", "--dir", dir}); e != nil {
		t.Fatal(e)
	}
	// Python's existing 28-partition backups lack serial and text-file hashes.
	if e = os.Remove(filepath.Join(dir, "nv-device.json")); e != nil {
		t.Fatal(e)
	}
	var legacy strings.Builder
	for f, digest := range sums {
		if strings.HasSuffix(f, ".img") || f == "gpt-header.bin" {
			fmt.Fprintf(&legacy, "%s  %s\n", digest, f)
		}
	}
	if _, e = nvValidate(dir, "", legacy.String()); e != nil {
		t.Fatal(e)
	}
	if _, e = nvValidate(dir, fixture.serial, legacy.String()); e == nil {
		t.Fatal("legacy set cannot certify a serial")
	}
	for _, bad := range []string{legacy.String() + legacy.String(), legacy.String() + strings.Repeat("a", 64) + "  ../outside.img\n", strings.Replace(legacy.String(), "prodnv.img", "missing.img", 1)} {
		if _, e = nvValidate(dir, "", bad); e == nil {
			t.Fatal("corrupt manifest accepted")
		}
	}
}
func TestNVPartialBackupNeverPublishesSums(t *testing.T) {
	for _, mode := range []string{"missing", "hash", "size", "GPT"} {
		t.Run(mode, func(t *testing.T) {
			fixture := nvFixtureData()
			switch mode {
			case "missing":
				fixture.names = strings.Replace(fixture.names, "prodnv", "other", 1)
			case "hash":
				fixture.corrupt = "persist"
			case "size":
				fixture.short = "prodnv"
			case "GPT":
				fixture.gpt[1045] ^= 1
			}
			d, e := nvBind(fixture.run, fixture.serial)
			if e != nil {
				t.Fatal(e)
			}
			out := t.TempDir()
			if e = nvBackup(d, out, false); e == nil {
				t.Fatal("incomplete backup reported success")
			}
			if _, e = os.Stat(filepath.Join(out, "sha256sums.txt")); !os.IsNotExist(e) {
				t.Fatal("premature completion marker")
			}
		})
	}
}

func TestNVWrongDeviceAndGPT(t *testing.T) {
	fixture := nvFixtureData()
	if _, e := nvBind(fixture.run, "not-the-target"); e == nil {
		t.Fatal("wrong serial accepted")
	}
	fixture.model = "another phone"
	if _, e := nvBind(fixture.run, ""); e == nil {
		t.Fatal("wrong model accepted")
	}
	fixture.model = "U30 Air"
	fixture.serial = "MU300LINUX-test"
	if _, e := nvBind(fixture.run, ""); e == nil {
		t.Fatal("Linux accepted as Android")
	}
	if _, e := nvBind(func(w io.Writer, _ time.Duration, args ...string) error {
		_, err := io.WriteString(w, "one\tdevice\ntwo\tdevice\n")
		return err
	}, ""); e == nil {
		t.Fatal("multiple devices accepted")
	}
	if nvCheckGPT(fixture.gpt[:100], fixture.layout) == nil || nvCheckGPT(fixture.gpt, strings.Replace(fixture.layout, " 128 ", " 127 ", 1)) == nil {
		t.Fatal("bad GPT layout accepted")
	}
	fixture.gpt[530] ^= 1
	if nvCheckGPT(fixture.gpt, fixture.layout) == nil {
		t.Fatal("bad GPT header CRC accepted")
	}
}

func TestNVPreflightGuards(t *testing.T) {
	for _, cmd := range [][]string{{"preflight", "--dir", "unused", "--serial", "one", "--confirm-device", "two", "--package", "unused"}, {"flash"}, {"install"}, {"backup", "--dir", "old"}, {"verify"}} {
		if e := nvCommand(cmd); e == nil {
			t.Fatal("unsafe request accepted", cmd)
		}
	}
	for _, platform := range []string{"windows", "linux", "darwin"} {
		_, args := nvInstallerArgs("root", "local package", platform, true)
		if !(slices.Contains(args, "-Check") && slices.Contains(args, "-NoResume") || slices.Contains(args, "--check") && slices.Contains(args, "--no-resume")) || !slices.Contains(args, "local package") {
			t.Fatal(args)
		}
		name, args := nvInstallerArgs("root", "local package", platform, false)
		base := filepath.Join("root", "standalone", "upstream-installer")
		if platform == "windows" {
			if name != "powershell.exe" || !slices.Equal(args, []string{"-NoProfile", "-File", filepath.Join(base, "install.ps1"), "-Package", "local package", "-NoResume", "-NoSelfUpdate", "-Lang", "zh"}) {
				t.Fatal(args)
			}
		} else if name != "/bin/sh" || !slices.Equal(args, []string{filepath.Join(base, "install.sh"), "--package", "local package", "--no-resume"}) {
			t.Fatal(args)
		}
	}
	env := nvInstallerEnv([]string{"ANDROID_SERIAL=old", "MU300_ANS_CONFIRM=INSTALL", "MU300_ANS_ERASE_SD=ERASE", "Mu300_Transaction=old", "MU300_NONINTERACTIVE=1", "MU300_GUI=1", "BASH_ENV=old", "ENV=bad", "KEEP=1"}, "one", "adb")
	if len(env) != 6 || !slices.Contains(env, "ANDROID_SERIAL=one") || !slices.Contains(env, "KEEP=1") || !slices.Contains(env, "MU300_GUI=0") || !slices.Contains(env, "MU300_RESUME=0") {
		t.Fatal("inherited installer override")
	}
}

func TestNVInteractiveOnly(t *testing.T) {
	f, e := os.Open(os.DevNull)
	if e != nil {
		t.Fatal(e)
	}
	defer f.Close()
	if nvConsole(f, f, f) {
		t.Fatal("non-interactive character device accepted")
	}
	for _, input := range []string{"", "\n", "INSTALL\n", "serial", "another\n", "serial \n"} {
		if nvConfirmInstall(strings.NewReader(input), io.Discard, "serial") == nil {
			t.Fatal("invalid confirmation accepted", input)
		}
	}
	if err := nvConfirmInstall(strings.NewReader("serial\r\n"), io.Discard, "serial"); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"install", "--dir", "test", "--package", "pkg", "--serial", "a", "--confirm-device", "b"},
		{"install", "--dir", "test", "--serial", "a", "--confirm-device", "a"},
		{"install", "--dir", "test", "--package", "pkg", "--serial", "a", "--confirm-device", "a", "--noninteractive"},
	} {
		if nvCommand(args) == nil {
			t.Fatal("unsafe command", args)
		}
	}
}

func TestNVInstallFlow(t *testing.T) {
	for _, tt := range []struct {
		name    string
		install bool
		failAt  int
		want    string
	}{
		{"check", false, 0, "gc"},
		{"guard", true, 1, "g"},
		{"preflight", true, 2, "gc"},
		{"cancel", true, 3, "gca"},
		{"swapped", true, 4, "gcag"},
		{"install-error", true, 5, "gcagi"},
		{"install", true, 0, "gcagi"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			steps := ""
			advance := func(step string) error {
				steps += step
				if len(steps) == tt.failAt {
					return errors.New("cancelled")
				}
				return nil
			}
			err := nvInstallFlow(tt.install, func() error { return advance("g") }, func() error { return advance("a") }, func(check bool) error {
				if check {
					return advance("c")
				}
				return advance("i")
			})
			if (tt.failAt != 0) != (err != nil) || steps != tt.want {
				t.Fatal(steps, err)
			}
		})
	}
}
func nvFakePackage(t *testing.T) (string, string) {
	t.Helper()
	root, pkg := t.TempDir(), t.TempDir()
	for _, dir := range []string{filepath.Join(root, "standalone"), filepath.Join(pkg, "mu300"), filepath.Join(pkg, "payload")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	write := func(file string, raw []byte) {
		if e := os.WriteFile(file, raw, 0600); e != nil {
			t.Fatal(e)
		}
	}
	manifest := "TAG=v1\nSYSTEM=ubuntu-24.04\nOS=ubuntu\nUBUNTU=24.04\nKERNEL=5.4\n"
	sums := ""
	var bundles []map[string]any
	for field, name := range map[string]string{"ROOTFS": "mu300-ubuntu-rootfs.tar.gz", "KERNEL": "mu300-kernel.tar.gz"} {
		raw := []byte(name)
		digest := fmt.Sprintf("%x", sha256.Sum256(raw))
		bundles = append(bundles, map[string]any{"name": name, "size_bytes": len(raw), "sha256": digest})
		manifest += fmt.Sprintf("%s_ASSET=%s\nSHA256_%s=%s\n", field, name, field, digest)
		sums += digest + "  " + name + "\n"
		write(filepath.Join(pkg, "payload", name), raw)
	}
	baseline, _ := json.Marshal(map[string]any{"baseline_tag": "v1", "bundles": bundles})
	write(filepath.Join(root, "standalone", "bundle-manifest.json"), baseline)
	write(filepath.Join(pkg, "mu300", "manifest"), []byte(manifest))
	write(filepath.Join(pkg, "mu300", "SHA256SUMS"), []byte(sums))
	return root, pkg
}
func TestNVPackageRequiresPinnedPayloads(t *testing.T) {
	root, pkg := nvFakePackage(t)
	if e := nvPackage(root, pkg); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(filepath.Join(pkg, "payload", "mu300-kernel.tar.gz"), []byte(strings.Repeat("X", len("mu300-kernel.tar.gz"))), 0600); e != nil {
		t.Fatal(e)
	}
	if nvPackage(root, pkg) == nil {
		t.Fatal("tampered payload accepted")
	}
}

func TestNVGuardRefusesSwap(t *testing.T) {
	root, pkg := nvFakePackage(t)
	f := nvFixtureData()
	f.model = "ZTE U30 Air\nU30_Air"
	d, e := nvBind(f.run, f.serial)
	if e != nil {
		t.Fatal(e)
	}
	dir := t.TempDir()
	if e = nvBackup(d, dir, false); e != nil {
		t.Fatal(e)
	}
	guard := func() error { return nvGuard(root, dir, f.serial, pkg, f.run) }
	if e = guard(); e != nil {
		t.Fatal(e)
	}
	orig := f.serial
	f.serial = "other"
	if guard() == nil {
		t.Fatal("changed serial accepted")
	}
	f.serial = orig
	f.parts["prodnv"][0] ^= 1
	if guard() == nil {
		t.Fatal("changed prodnv accepted")
	}
	f.parts["prodnv"][0] ^= 1
	f.gpt[512] ^= 1
	if guard() == nil {
		t.Fatal("changed GPT accepted")
	}
}
