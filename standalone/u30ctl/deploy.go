package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

const panelBin = "/opt/mu300/bin/u30air-panel"
const imsBin = "/opt/mu300/bin/mu300-ims-go"
const sysdir = "/etc/systemd/system/"
const vpnTimer = sysdir + "mu300-vpn-subscriptions.service.d/u30air-merge.conf"
const panelUnit = sysdir + "u30air-webui.service"
const imsUnit = sysdir + "mu300-vowifi.service"

type release map[string][]byte

var validTarget = regexp.MustCompile(`^/(opt/mu300/(bin|lib)|etc/(systemd/system|systemd/journald.conf.d|mu300|sysctl.d)|usr/local/bin|mnt/mu300-disk/extra)/[\p{L}0-9._/@+-]+$`)

func checkedPath(name string) bool { return validTarget.MatchString(name) && path.Clean(name) == name }
func digest(b []byte) string       { return fmt.Sprintf("%x", sha256.Sum256(b)) }
func arm64(b []byte) bool {
	return len(b) >= 64 && string(b[:6]) == "\x7fELF\x02\x01" && b[18] == 183 && b[19] == 0
}
func loadRelease(root string, full, needVPN, needPower bool, personal string) (release, error) {
	base := filepath.Join(root, "standalone")
	files := release{}
	add := func(dest, src string) error {
		b, e := os.ReadFile(filepath.Join(base, filepath.FromSlash(src)))
		if e != nil {
			return e
		}
		files[dest] = b
		return nil
	}
	for target, src := range map[string]string{panelBin: "go-runtime/u30air-panel", panelUnit: "go-runtime/u30air-webui.service", vpnTimer: "go-runtime/u30air-merge.conf", imsBin: "device-runtime/opt-mu300/bin/mu300-ims-go", imsUnit: "device-runtime/systemd/mu300-vowifi.service"} {
		if e := add(target, src); e != nil {
			return nil, e
		}
	}
	if !arm64(files[panelBin]) || !arm64(files[imsBin]) || !strings.Contains(string(files[panelUnit]), "ExecStart="+panelBin+"\n") || !strings.Contains(string(files[imsUnit]), "ExecStart="+imsBin+" run\n") {
		return nil, errors.New("无效的 ARM64 程序或服务配置")
	}
	for _, name := range []string{"mu300-mihomo", "mu300-euicc", "mu300-sqc-charge", "mu300-vowifi", "u30air-wait-uplink"} {
		script := []byte("#!/bin/sh\nexec " + panelBin + " " + name + " \"$@\"\n")
		files["/opt/mu300/bin/"+name] = script
		if name == "mu300-mihomo" || name == "mu300-euicc" || name == "mu300-vowifi" {
			files["/usr/local/bin/"+name] = script
		}
	}
	if full {
		extra, e := provisionExtras(root, needVPN, personal)
		if e != nil {
			return nil, e
		}
		for dest, data := range extra {
			if _, exists := files[dest]; exists {
				return nil, errors.New("重复路径")
			}
			files[dest] = data
		}
		for _, name := range strings.Fields("mu300-vpn.service mu300-vpn-subscriptions.service mu300-vpn-subscriptions.timer") {
			files[sysdir+name] = files["/mnt/mu300-disk/extra/vpn/service/systemd/"+name]
			if len(files[sysdir+name]) == 0 {
				return nil, fmt.Errorf("缺少 %s", name)
			}
		}
		for k, v := range map[string]string{
			"/opt/mu300/bin/mu300-vpn": "/mnt/mu300-disk/extra/vpn/bin/mu300-vpn",
			"/usr/local/bin/mu300-vpn": "/mnt/mu300-disk/extra/vpn/bin/mu300-vpn",
			"/usr/local/bin/mihomo":    "/mnt/mu300-disk/extra/vpn-mihomo/bin/mihomo",
			"/opt/mu300/lib/vpn":       "/mnt/mu300-disk/extra/vpn/lib/vpn",
		} {
			files[k] = []byte(v)
		}
		if needPower {
			if e := add("/etc/mu300/power.conf", "device-runtime/etc-mu300-templates/power.conf"); e != nil {
				return nil, e
			}
		}
		for _, name := range strings.Fields("mu300-nfc mu300-power mu300-api lan-start wifi-client mu300-toolkit mu300-traffic mu300-backup modem-log-drain mu300-modem-coldboot hotspot-start mu300-update mu300-extra mu300-at mu300-sim mu300-sim-u30 mu300-sim2-start mu300-sim2-warmup mu300-sim-boot-prep mobile-data sms mu300-sms-forward mu300-ussd thermal-guard lpac") {
			if e := add("/opt/mu300/bin/"+name, "device-runtime/opt-mu300/bin/"+name); e != nil {
				return nil, e
			}
		}
		for _, name := range strings.Fields("mu300-vpn-subscriptions.timer.d/interval.conf mu300-atd4.service mu300-atd5.service mu300-sim-prepare.service mu300-sim-warmup.service mu300-atd.service.d/u30air-slot0.conf mu300-atd2.service.d/u30air-slot0.conf mu300-mobile-data.service.d/fast-redial.conf u30air-uplink-ready.service mu300-vpn.service.d/affinity.conf") {
			if e := add(sysdir+name, "device-runtime/systemd/"+name); e != nil {
				return nil, e
			}
		}
		for _, name := range strings.Fields("sysctl.d/90-u30air-emmc.conf sysctl.d/10-bufferbloat.conf systemd/journald.conf.d/10-mu300.conf") {
			if e := add("/etc/"+name, "device-runtime/system-tuning/"+name); e != nil {
				return nil, e
			}
		}
		if e := add("/opt/mu300/lib/sim-config.sh", "device-runtime/opt-mu300/lib/sim-config.sh"); e != nil {
			return nil, e
		}
	}
	lock, e := os.ReadFile(filepath.Join(base, "go-runtime", "checksums.json"))
	if e != nil {
		return nil, e
	}
	var sums map[string]string
	if json.Unmarshal(lock, &sums) != nil {
		return nil, errors.New("校验清单损坏")
	}
	for _, k := range []string{panelBin, panelUnit, vpnTimer, imsBin, imsUnit} {
		if digest(files[k]) != sums[k] {
			return nil, fmt.Errorf("%s 与锁定版本不一致", k)
		}
	}
	return files, nil
}
func fileMode(k string) int64 {
	switch {
	case strings.HasPrefix(k, "/etc/mu300/"), strings.HasSuffix(k, ".sha256"):
		return 0600
	case strings.Contains(k, "/bin/"), strings.Contains(k, "/hooks/"), strings.HasSuffix(k, "/vpn/install.sh"), strings.HasSuffix(k, "/vpn/lib/vpn/mihomo.sh"), strings.HasSuffix(k, "/vpn/lib/vpn/openvpn-up"), strings.HasSuffix(k, "/vpn/service/procd/mu300-vpn"):
		return 0755
	}
	return 0644
}
func (files release) archive() ([]byte, error) {
	var buf bytes.Buffer
	zip := gzip.NewWriter(&buf)
	tw := tar.NewWriter(zip)
	keys := []string{}
	for k := range files {
		if !checkedPath(k) {
			return nil, fmt.Errorf("非法安装路径 %q", k)
		}
		keys = append(keys, k)
	}
	sort.Strings(keys)
	if len(keys) == 0 {
		return nil, errors.New("安装包为空")
	}
	var list strings.Builder
	put := func(name string, data []byte, mode int64) error {
		if e := tw.WriteHeader(&tar.Header{Name: name, Size: int64(len(data)), Mode: mode}); e != nil {
			return e
		}
		_, e := tw.Write(data)
		return e
	}
	for _, k := range keys {
		if k == "/opt/mu300/lib/vpn" || k == "/opt/mu300/bin/mu300-vpn" || k == "/usr/local/bin/mu300-vpn" || k == "/usr/local/bin/mihomo" {
			target := string(files[k])
			if !strings.HasPrefix(target, "/mnt/mu300-disk/extra/") || !checkedPath(target) {
				return nil, errors.New("非法链接")
			}
			if e := tw.WriteHeader(&tar.Header{Name: "new" + k, Linkname: target, Typeflag: tar.TypeSymlink, Mode: 0777}); e != nil {
				return nil, e
			}
		} else if e := put("new"+k, files[k], fileMode(k)); e != nil {
			return nil, e
		}
		fmt.Fprintln(&list, k[1:])
	}
	if e := put("paths", []byte(list.String()), 0600); e != nil {
		return nil, e
	}
	if e := tw.Close(); e != nil {
		return nil, e
	}
	if e := zip.Close(); e != nil {
		return nil, e
	}
	return buf.Bytes(), nil
}
func (d *device) backup(dir, root string) (string, error) {
	outdir := filepath.Join(root, "device-backups", "go-deploy", time.Now().Format("20060102-150405.000"))
	if e := os.MkdirAll(outdir, 0700); e != nil {
		return "", e
	}
	local := filepath.Join(outdir, "previous.tar.gz")
	f, e := os.OpenFile(local, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if e != nil {
		return "", e
	}
	h := sha256.New()
	err := d.run("cd "+dir+"; cat previous.tar.gz", nil, io.MultiWriter(h, f), 20*time.Minute)
	if e = f.Close(); err != nil {
		return "", err
	}
	if e != nil {
		return "", e
	}
	sum, e := d.output("cd " + dir + "; sha256sum previous.tar.gz | cut -d ' ' -f1")
	if e != nil || sum != fmt.Sprintf("%x", h.Sum(nil)) {
		return "", errors.New("本地回滚包校验失败")
	}
	return local, os.WriteFile(local+".sha256", []byte(sum+"\n"), 0600)
}

const prepare = `tar -xzf release.tar.gz
` + collectOriginals

const collectOriginals = `touch existing missing
while read -r p; do
 if [ -f "/$p" ] || [ -L "/$p" ]; then echo "$p" >> existing
 elif [ -e "/$p" ]; then exit 3
 else echo "$p" >> missing; fi
done < paths
tar -C / -czf previous.tar.gz --no-recursion -T "$PWD/existing" -C "$PWD" missing paths
`
const transaction = `#!/bin/bash
set -eu
cd "$1"
# Keep the installer lock through verification and the entire rollback trap.
exec 9>>/run/u30air-deploy.lock
flock -n 9 || { touch esim-busy; exit 4; }
# Recheck skipped files under the lock after a potentially long upload.
if test -n "${3:-}"; then
 bin=/opt/mu300/bin/mu300-ims-go
 unit=/etc/systemd/system/mu300-vowifi.service
 test -x "$bin" && test ! -L "$bin" && test ! -L "$unit" || exit 3
 test "$(sha256sum "$bin" "$unit" | cut -d ' ' -f1 | tr -d '\n')" = "$3"
fi
tool="$PWD/new/opt/mu300/bin/u30air-panel"
test -x "$tool"
mkdir previous
tar -xzf previous.tar.gz -C previous
# Abort if another installer changed a target during the backup download.
while read -r p; do
 if test -L "previous/$p"; then test "$(readlink "previous/$p")" = "$(readlink "/$p")"
 else test ! -L "/$p"; cmp -s "previous/$p" "/$p"; fi
done < existing
while read -r p; do test ! -e "/$p" && test ! -L "/$p" || exit 3; done < missing
test ! -e /run/mu300/sim-switching
before=$("$tool" install-check guard)
was=0; systemctl is-active --quiet u30air-webui.service && was=1
enabled=0; systemctl is-enabled --quiet u30air-webui.service && enabled=1
ims=0
imsTouched=0
for p in opt/mu300/bin/mu300-ims-go etc/systemd/system/mu300-vowifi.service; do
 if test -e "new/$p" && ! cmp -s "new/$p" "/$p"; then ims=1; fi
done
copy_atomic(){
 local src=$1 dest=$2 parent tmp
 parent=$(dirname "$dest") || return 1
 mkdir -p "$parent" || return 1
 tmp=$(mktemp -d "$parent/.u30.XXXXXXXX") || return 1
 cp -a "$src" "$tmp/part" || return 1
 mv -Tf "$tmp/part" "$dest" || return 1
 rmdir "$tmp"
}
rollback(){
 trap - EXIT
 set +e
 systemctl stop u30air-webui.service
 while read -r p; do copy_atomic "previous/$p" "/$p" || touch rollback-error; done < existing
 while read -r p; do rm -f -- "/$p" || touch rollback-error; done < missing
 systemctl daemon-reload || touch rollback-error
 if test "$imsTouched" = 1; then
  if "$tool" install-check guard >/dev/null || ! systemctl is-active --quiet mu300-vowifi.service; then
   systemctl restart mu300-vowifi.service || touch rollback-error
  else
   touch rollback-error
  fi
 fi
 if test -f enabled.new; then while read -r unit; do systemctl disable "$unit" || touch rollback-error; done < enabled.new; fi
 if test "$enabled" = 0; then systemctl disable u30air-webui.service || touch rollback-error; fi
 if test "$was" = 1; then systemctl start u30air-webui.service || touch rollback-error; fi
 echo "rollback attempted"
 exit 1
}
# Older panels hold only the APDU session lock. Keep it even while verifying
# a restored version, which may not yet know about the installer lock.
# A busy card must abort before the rollback trap can stop any service.
mkdir -p /run/mu300
exec 8>>/run/mu300/euicc.lock
flock -n 8 || { touch esim-busy; exit 4; }
trap rollback EXIT
systemctl stop u30air-webui.service || test "$was" = 0
test "$before" = "$("$tool" install-check guard)"
mkdir -p /opt/u30air-webui
while read -r p; do
 if ! test -L "new/$p" && ! test -L "/$p" && cmp -s "new/$p" "/$p" && test "$(stat -c %a "new/$p")" = "$(stat -c %a "/$p")"; then continue; fi
 copy_atomic "new/$p" "/$p"
done < paths
systemctl daemon-reload
if test "$ims" = 1 && test "$before" != inactive; then
 test "$before" = "$("$tool" install-check guard)"
 imsTouched=1
 systemctl restart mu300-vowifi.service
fi
if test "$before" != inactive; then
 for i in $(seq 1 60); do "$tool" install-check "$before" >/dev/null && break; sleep 2; done
 "$tool" install-check "$before"
fi
systemctl enable u30air-webui.service
systemctl start u30air-webui.service
for i in $(seq 1 20); do "$tool" install-check http && break; sleep 1; done
"$tool" install-check http
if test "$2" = full; then
 vpnUnit=""
 if test -f /etc/mu300/vpn.conf && grep '^ENABLE=' /etc/mu300/vpn.conf | tail -n1 | grep -Eq '^ENABLE="?1"?([[:space:]]|$)'; then vpnUnit=mu300-vpn.service; fi
 for unit in $vpnUnit mu300-atd4.service mu300-atd5.service mu300-sim-prepare.service mu300-sim-warmup.service mu300-power.service mu300-vpn-subscriptions.timer; do
  if ! systemctl is-enabled --quiet "$unit"; then
   echo "$unit" >> enabled.new
   systemctl enable "$unit"
  fi
 done
fi
touch ready
for i in $(seq 1 210); do
 if test -f reject; then exit 5; fi
 if test -f confirmed; then break; fi
 sleep 1
done
test -f confirmed
"$tool" install-check http
if test "$before" != inactive; then "$tool" install-check "$before"; fi
if test "$2" = full; then
 systemctl disable --now cockpit.socket mu300-telnetd.service mu300-update-notice.timer 2>/dev/null || true
fi
trap - EXIT
echo "panel ready"
`

func (d *device) deploy(root string, files release, full, restoring bool) error {
	var reuseIMS string
	if !full && !restoring {
		// Reuse both installed IMS files only when both match the release.
		sums, e := d.output("sha256sum " + imsBin + " " + imsUnit + " 2>/dev/null || :")
		if e != nil {
			return e
		}
		expected := digest(files[imsBin]) + "  " + imsBin + "\n" + digest(files[imsUnit]) + "  " + imsUnit
		if sums == expected {
			if _, err := d.output("test -x " + imsBin + " && test ! -L " + imsBin + " && test ! -L " + imsUnit); err == nil {
				reuseIMS = digest(files[imsBin]) + digest(files[imsUnit])
				delete(files, imsBin)
				delete(files, imsUnit)
			}
		}
	}
	data, e := files.archive()
	if e != nil {
		return e
	}
	if full {
		total := len(data) + 64<<20
		for _, b := range files {
			total += 4 * len(b)
		}
		if _, e := d.output(fmt.Sprintf("test \"$(df -Pk /tmp | awk 'NR==2 {print $4}')\" -gt %d; test ! -d /opt/mu300/lib/vpn || test -L /opt/mu300/lib/vpn", total/1024)); e != nil {
			return errors.New("完整安装空间不足，或旧 VPN 为实体目录，需要先迁移原件")
		}
	}
	dir, e := d.stage()
	if e != nil {
		return e
	}
	cleanup := true
	defer func() {
		if cleanup {
			d.output("rm -rf -- " + dir)
		}
	}()
	fmt.Printf("上传 %d 个文件，共 %.1f MiB\n", len(files), float64(len(data))/(1<<20))
	if e = d.upload(dir+"/release.tar.gz", data); e != nil {
		return e
	}
	if e = d.upload(dir+"/apply.sh", []byte(transaction)); e != nil {
		return e
	}
	if _, e = d.output("cd " + dir + "; " + prepare); e != nil {
		return fmt.Errorf("准备回滚包失败 %w", e)
	}
	local, e := d.backup(dir, root)
	if e != nil {
		return e
	}
	fmt.Println("已校验本地回滚包", local)
	mode := "update"
	if full {
		mode = "full"
	}
	// systemd and the rollback deadline survive an interrupted SSH session.
	script := "cd " + dir + "; if /bin/bash ./apply.sh " + dir + " " + mode + " " + reuseIMS + "; then touch success; else touch failed; fi; sleep 90; rm -rf -- " + dir
	cleanup = false
	if _, e = d.output("systemd-run --quiet --collect /bin/bash -c " + shellQuote(script)); e != nil {
		return e
	}
	var checkErr error
	verified := false
	deadline := time.Now().Add(9 * time.Minute)
	for time.Now().Before(deadline) {
		state, err := d.output("cd " + dir + "; if test -f esim-busy; then echo blocked; elif test -f rollback-error; then echo incomplete; elif test -f success; then echo success; elif test -f failed; then echo failed; elif test -f ready; then echo ready; fi")
		if err != nil {
			return err
		}
		if state == "blocked" {
			return errors.New("部署、恢复或 eSIM 操作正在进行，本次未停止面板")
		}
		if state == "incomplete" {
			return errors.New("回滚未完全确认，请核对本地备份与服务")
		}
		if state == "failed" {
			if checkErr != nil {
				return fmt.Errorf("校验失败，已触发回滚 %w", checkErr)
			}
			return errors.New("设备未通过部署检查，请核对服务和回滚记录")
		}
		if state == "success" {
			fmt.Println("服务和业务检查已通过")
			return nil
		}
		if state == "ready" && !verified {
			verified = true
			if restoring {
				checkErr = d.verifyRestored(root, files)
			} else {
				checkErr = d.verifyWeb(root, "8080", true)
			}
			marker := "confirmed"
			if checkErr != nil {
				marker = "reject"
			}
			if _, e = d.output("touch " + dir + "/" + marker); e != nil {
				return e
			}
		}
		time.Sleep(2 * time.Second)
	}
	return errors.New("等待安装结果超时，请核对设备状态")
}
