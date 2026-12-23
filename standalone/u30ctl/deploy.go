package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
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

// These audited units differ only in boot ordering and cold-boot conditions. Treat any
// other unit change, or a different binary, as requiring an IMS restart.
const oldUplinkUnit = "c631e7994e72d193cc1e8e74ba6f38c548b4a68262402348bec990e8e97aed68"
const readyUplinkUnit = "95bfcea3c701224f1ab12a4706fd9638760f45d30f50a9520e50160806a7aca2"
const priorUplinkUnit = "b6597c8718fa87c855489b9fe7753fc9c678b59f121c9325e3320203641ef838"

// A normal update carries the complete cold-boot set. Accept only the
// previous audited set or the current one for unattended rollback.
var priorStandby = map[string]string{
	"/opt/mu300/bin/mobile-data":         "0f2c00c7bb6d00e145bd8b34a4eeb5d0fc7fbd2d45e81e8a06f99cf834328149",
	"/opt/mu300/bin/mu300-atd":           "eb167661ba291e4894cc25c0f8f199a6fa0772e14b4e936915491e2fcb1733b8",
	"/opt/mu300/bin/mu300-sim":           "cfe911f829d7523b57fc356091d62ac2d07f9eba8b43215f9e87740e806dbfe5",
	"/opt/mu300/bin/mu300-sim-boot-prep": "50845553c90ad440ca1cb129ea67c91f6fd876540ba5e0c772772d0261d3b79c",
	"/opt/mu300/bin/mu300-sim-radio":     "c2ad95c4b70924cf907564a2c9e2cc50ecd5bdf27a1586f829e825dc5bacb74a",
	"/opt/mu300/bin/mu300-sim-u30":       "5c94f0a8171e22b6ec2453bcda3628d8a030e65beab4e7375c1b351234e16ab6",
	"/opt/mu300/bin/mu300-sim2-start":    "47ed02b6501df924bf534a9a26684a860344727f4600d8585cf13b0929918b4a",
	"/opt/mu300/bin/mu300-sim2-warmup":   "539e65c3c280c36fdfd51bd96ead3d0ad830cb010693bb82e92c3009e83a2f59",
	"/opt/mu300/bin/mu300-ussd":          "05b63df29c44f8d1c44dc218fce6ea42fa4001c1f9803f7c533490793e18d8e3",
	"/opt/mu300/bin/sms":                 "97b0f32c5373645b27cabec4273e72bd6e123ff6e88049c8ab88b12ea1f8ffac",
}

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
	for k := range priorStandby {
		if err := add(k, "device-runtime/opt-mu300/bin/"+filepath.Base(k)); err != nil {
			return nil, err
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
		for _, name := range strings.Fields("mu300-nfc mu300-power mu300-api lan-start wifi-client mu300-toolkit mu300-traffic mu300-backup modem-log-drain mu300-modem-coldboot hotspot-start mu300-update mu300-extra mu300-at mu300-sms-forward thermal-guard lpac") {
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
	for k := range priorStandby {
		if digest(files[k]) != sums[k] {
			return nil, fmt.Errorf("双待运行时校验不符 %s", k)
		}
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

const retiredUnits = "cockpit.socket mu300-telnetd.service mu300-update-notice.timer"

// Use the same installation markers before uploading and again under flock.
const provisionProbe = `
for p in opt/mu300/bin/u30air-panel opt/mu300/bin/mu300-ims-go opt/u30air-webui/server.py \
         opt/mu300/bin/mu300-sim2-start etc/systemd/system/u30air-webui.service \
         etc/systemd/system/mu300-atd4.service etc/systemd/system/u30air-uplink-ready.service \
         etc/systemd/system/mu300-atd.service.d/u30air-slot0.conf; do
 if test -e "/$p" || test -L "/$p"; then
  echo "检测到已安装的面板或定制底座 /$p"
  if test "${confirm_reprovision:-0}" != 1; then
   echo "请核对覆盖范围，确认重装时使用 -confirm-reprovision provision"
   exit 3
  fi
  break
 fi
done
`

const provisionPreview = `echo "完整安装将停用以下已安装的服务"
echo "` + retiredUnits + `"
echo "以下已有文件或链接可能被覆盖"
while read -r p; do
 if test -e "/$p" || test -L "/$p"; then echo "/$p"; fi
done
` + provisionProbe

// Provision only. Preserve live network and power daemons, and never execute
// the cold-boot SIM preparation, radio warmup or subscription job by hand.
const provisionServices = `
at4=mu300-atd4.service
at5=mu300-atd5.service
timer=mu300-vpn-subscriptions.timer
job=mu300-vpn-subscriptions.service
power=mu300-power.service
vpn=mu300-vpn.service
boot=("$at4" "$at5" "$timer" "$power" mu300-sim-prepare.service mu300-sim-warmup.service)
declare -A live=()
for unit in "$at4" "$at5" "$timer" "$power" "$vpn"; do
 case "$(systemctl is-active "$unit" || :)" in
  active) live[$unit]=1;;
  inactive|failed) live[$unit]=0;;
  *) exit 3;; # Do not take ownership of a service in transition.
 esac
done
at_open(){
 local pid
 pid=$(systemctl show -p MainPID --value "$1") || return 1
 [[ "$pid" =~ ^[1-9][0-9]*$ ]] && test "$(readlink "/proc/$pid/fd/3")" = "/dev/stty_nr$2"
}
at_available(){
 local fd
 # Older primary brokers can already own nr4/nr5. Never attach a second
 # reader to either channel or restart the primary brokers to free it.
 test -c /dev/stty_nr4 && test -c /dev/stty_nr5 &&
 { test ! -r /dev/sipc_sbuf || grep -q 'sbuf_5_006, state: 1,' /dev/sipc_sbuf; } &&
 at_open mu300-atd.service 1 && at_open mu300-atd2.service 2 || return 1
 # A legacy URC drainer may own a tty on stdin, not its parent's fd 3.
 for fd in /proc/[0-9]*/fd/*; do
  if test "${live[$at4]}" = 0 && { test "$fd" -ef /dev/stty_nr3 || test "$fd" -ef /dev/stty_nr4; }; then return 1; fi
  if test "${live[$at5]}" = 0 && test "$fd" -ef /dev/stty_nr5; then return 1; fi
 done
 return 0
}
start_new(){
 if test "${live[$1]}" = 0; then
  if ! systemctl is-active --quiet "$1"; then
   echo "$1" >> started.new
   systemctl start "$1"
  fi
  live[$1]=1
 fi
}
provision_start(){
 local unit
 if test -f /etc/mu300/vpn.conf && grep '^ENABLE=' /etc/mu300/vpn.conf | tail -n1 | grep -Eq "^ENABLE=[\"']?1[\"']?([[:space:]]|$)"; then
  boot+=("$vpn")
  echo "VPN 已设为开机启用。保留当前网络状态，配置变化待重启生效。"
 elif test "${live[$vpn]}" = 1; then
  echo "保留运行中的 VPN，未重启或切换线路。"
 fi
 for unit in "${boot[@]}"; do
  if ! systemctl is-enabled --quiet "$unit"; then
   echo "$unit" >> enabled.new
   systemctl enable "$unit"
  fi
 done
 echo "SIM 启动准备和条件预热待下次开机执行，未切卡或重启主通道。"
 if test "${live[$power]}" = 0; then
  echo "电源守护当前未启动，已设为开机启用，待重启生效。"
 elif ! cmp -s previous/opt/mu300/bin/mu300-power new/opt/mu300/bin/mu300-power; then
  echo "电源脚本已更新，保留原守护进程，待重启生效。"
 else
  echo "电源守护保留原进程，未重启。"
 fi
 if test "${live[$at4]}${live[$at5]}" != 11; then
  if at_available; then
   start_new "$at4"
   start_new "$at5"
  else
   echo "副卡 AT 通道未就绪或已被占用，未启动缺失的服务，待重启后核验。"
  fi
 fi
 # Clear any stale failure from the base image before provisioning/checking the timer.
 if test "${mode:-}" = full; then
  systemctl reset-failed mu300-vpn-subscriptions.service 2>/dev/null || :
 fi
 # OnBootSec may already have elapsed. Arming a dormant timer can
 # immediately refresh subscriptions and change an active VPN.
 if test "${live[$timer]}" = 0 && test -d /etc/mu300/vpn/subscriptions; then
  echo "已有订阅，避免立即刷新，订阅定时器待重启启用。"
 else
  start_new "$timer"
 fi
}
provision_check(){
 local unit n i
 systemctl is-active --quiet u30air-webui.service
 for unit in "${boot[@]}" u30air-webui.service; do
  test "$(systemctl is-enabled "$unit")" = enabled
 done
 for unit in "${boot[@]}" "$job" "$vpn" u30air-uplink-ready.service; do
  test "$(systemctl show -p LoadState --value "$unit")" = loaded
 done
 for unit in "$job" "$timer" mu300-sim-prepare.service mu300-sim-warmup.service; do
  test "$(systemctl show -p Result --value "$unit")" = success
 done
 [[ "$(systemctl show -p ExecStart --value "$job")" == *"argv[]=/opt/mu300/bin/u30air-panel subscription-timer ;"* ]]
 for unit in "$at4" "$at5" "$timer" "$power" "$vpn"; do
  test "${live[$unit]}" = 1 || continue
  systemctl is-active --quiet "$unit"
  if test "$unit" = "$timer"; then
   case "$(systemctl show -p SubState --value "$unit")" in waiting|running) ;; *) return 1;; esac
  else
   test "$(systemctl show -p SubState --value "$unit")" = running
  fi
  if test "$unit" = "$at4" || test "$unit" = "$at5"; then
   n=4; if test "$unit" = "$at5"; then n=5; fi
   for i in $(seq 1 10); do
    if test -p "/run/mu300-at$n/cmd" && at_open "$unit" "$n"; then break; fi
    sleep 1
   done
   test -p "/run/mu300-at$n/cmd"
   at_open "$unit" "$n"
  fi
  echo "运行状态已核验 $unit"
 done
}
retire_services(){
 local unit load boot_state active_state
 for unit in ` + retiredUnits + `; do
  load=$(systemctl show -p LoadState --value "$unit")
  case "$load" in not-found) continue;; loaded|masked) ;; *) return 1;; esac
  boot_state=$(systemctl is-enabled "$unit" || :)
  active_state=$(systemctl is-active "$unit" || :)
  case "$boot_state" in enabled|enabled-runtime|disabled|static|indirect|masked|masked-runtime) ;; *) return 1;; esac
  case "$active_state" in active|inactive|failed) ;; *) return 1;; esac
  # A masked active unit cannot be restarted without changing its mask.
  case "$boot_state:$active_state" in masked*:active) return 1;; esac
  echo "$unit $boot_state $active_state" >> retired.before
 done
 if ! test -f retired.before; then return 0; fi
 while read -r unit boot_state active_state; do
  case "$boot_state" in
   enabled) systemctl disable "$unit";;
   enabled-runtime) systemctl disable --runtime "$unit";;
  esac
  if test "$active_state" = active; then systemctl stop "$unit"; fi
  case "$(systemctl is-enabled "$unit" || :)" in disabled|static|indirect|masked|masked-runtime) ;; *) return 1;; esac
  case "$(systemctl is-active "$unit" || :)" in inactive|failed) ;; *) return 1;; esac
 done < retired.before
}
restore_services(){
 local unit boot_state active_state status=0
 while read -r unit boot_state active_state; do
  if test "$(systemctl is-enabled "$unit")" != "$boot_state"; then
   case "$boot_state" in
    enabled) systemctl enable "$unit" || status=1;;
    enabled-runtime) systemctl enable --runtime "$unit" || status=1;;
   esac
  fi
  if test "$active_state" = active && ! systemctl is-active --quiet "$unit"; then
   systemctl start "$unit" || status=1
  fi
  test "$(systemctl is-enabled "$unit")" = "$boot_state" || status=1
  test "$(systemctl is-active "$unit")" = "$active_state" || status=1
 done < retired.before
 return "$status"
}
`

var errIMSProtected = errors.New("本次更新需要重启 IMS 或长时间锁定读卡，已在停面板前中止")

const transaction = `#!/bin/bash
set -eu
cd "$1"
mode=$2
` + stateWriter + `
# Keep the installer lock through verification and the entire rollback trap.
exec 9>>/run/u30air-deploy.lock
flock -n 9 || { touch esim-busy; exit 4; }
if test "$mode" = full; then
` + provisionProbe + `
fi
# Do not roll an active/armed standby installation back to a panel
# that can silently hand data to the secondary SIM.
if test "$2" = restore && { test -e /run/mu300/sim2-standby-mode || test "$(cat /etc/mu300/sim2-standby 2>/dev/null || true)" = 1; }; then
 echo 'Disable standby and complete a normal single-SIM boot before restoring' >&2
 exit 3
fi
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
# A resumed registration is not evidence that the daemon stayed up.
ims_identity(){
 systemctl show -p MainPID -p InvocationID mu300-vowifi.service
}
same_ims(){
 if test "${keep_ims:-0}" = 1; then
  current=$(ims_identity) || return 1
  test "$current" = "$initial_ims"
 fi
}
if test "${keep_ims:-0}" = 1; then
 initial_ims=$(ims_identity)
 test -n "$initial_ims"
fi
before=$("$tool" install-check guard)
same_ims
was=0; systemctl is-active --quiet u30air-webui.service && was=1
enabled=0; systemctl is-enabled --quiet u30air-webui.service && enabled=1
if test "$2" = full; then
` + provisionServices + `
fi
ims=0
imsTouched=0
for p in opt/mu300/bin/mu300-ims-go etc/systemd/system/mu300-vowifi.service; do
 if test ! -e "new/$p" || cmp -s "new/$p" "/$p"; then continue; fi
 if test "$p" = etc/systemd/system/mu300-vowifi.service && test -f "/$p" && test ! -L "/$p"; then
  old=$(sha256sum "/$p")
  next=$(sha256sum "new/$p")
  case "${old%% *}:${next%% *}" in
   ` + priorUplinkUnit + ":" + readyUplinkUnit + "|" + readyUplinkUnit + ":" + priorUplinkUnit + "|" + oldUplinkUnit + ":" + readyUplinkUnit + `|` + readyUplinkUnit + ":" + oldUplinkUnit + `) continue ;;
  esac
 fi
 ims=1
done
# An unknown legacy panel may require holding the SIM lock for the
# entire rollback verification window. Never do that with protected IMS.
legacy_restore=0
if test "$2" = restore && test "${known_lock:-0}" != 1; then legacy_restore=1; fi
if test "${keep_ims:-0}" = 1; then
 ims_state=$(systemctl show -p ActiveState --value mu300-vowifi.service)
 if test "$before" = inactive; then
  test "$ims_state" = inactive || ims=1
 else
  pid=$(systemctl show -p MainPID --value mu300-vowifi.service)
  bin=/opt/mu300/bin/mu300-ims-go
  test "$ims_state" = active && test "$pid" -gt 0 && cmp -s "/proc/$pid/exe" "$bin" || ims=1
 fi
fi
if test "${keep_ims:-0}" = 1 && { test "$ims" = 1 || { test "$legacy_restore" = 1 && test "$before" != inactive; }; }; then
 echo "IMS restart required, no files installed"
 touch ims-restart-required
 exit 5
fi
# /tmp may be on a different filesystem. Charge each changed file against
# the device of its nearest existing parent, without credit for old blocks.
declare -A available=() saved=()
changes=()
while read -r p; do
 dest="/$p"
 if ! test -L "new/$p" && ! test -L "$dest" && cmp -s "new/$p" "$dest" && test "$(stat -c %a "new/$p")" = "$(stat -c %a "$dest")"; then continue; fi
 changes+=("$p")
 parent=${dest%/*}
 while ! test -d "$parent"; do parent=${parent%/*}; test -n "$parent" || parent=/; done
 dev=$(stat -Lc %d "$parent")
 if [[ ! -v available[$dev] ]]; then
  space=$(stat -f -c '%a %S' "$parent")
  read -r blocks blocksize <<< "$space"
  # Keep 8 MiB per filesystem for rollback metadata and restarting services.
  available[$dev]=$((blocks * blocksize - 8 * 1024 * 1024))
 fi
 size=$(stat -c %s "new/$p")
 # Charge extra blocks for rounding, the private directory and its entries.
 available[$dev]=$((available[$dev] - size - 16384))
 if (( available[$dev] < 0 )); then touch space-low; exit 3; fi
done < paths
copy_atomic(){
 local src=$1 dest=$2 parent tmp
 parent=${dest%/*}
 mkdir -p "$parent" || return 1
 tmp=$(mktemp -d "$parent/.u30.XXXXXXXX") || return 1
 # Link the original inode (including a symlink itself) before replacement.
 # A failed copy or rename leaves the destination untouched.
 if cp -a "$src" "$tmp/part" &&
    { if test -e "$dest" || test -L "$dest"; then ln -P -- "$dest" "$tmp/old"; fi; } &&
    mv -Tf "$tmp/part" "$dest"; then
  saved[$dest]=$tmp
  return 0
 fi
 rm -f -- "$tmp/part" "$tmp/old"
 rmdir "$tmp"
 return 1
}
rollback_probe(){
 local end=$((SECONDS + $2))
 until "$tool" install-check "$1" >/dev/null; do
  (( SECONDS < end )) || return 1
  sleep 1
 done
}
original_process(){
 local pid sum
 pid=$(systemctl show -p MainPID --value "$1") || return 1
 [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
 sum=$(sha256sum "/proc/$pid/exe") || return 1
 test "${sum%% *}" = "$2" && systemctl is-active --quiet "$1" &&
  test "$(systemctl show -p MainPID --value "$1")" = "$pid"
}
rollback(){
 trap - EXIT
 set +e
 local failed=0
 write_state rolling-back
 systemctl stop u30air-webui.service || failed=1
 # Stop and disable only our additions while their unit files still exist.
 if test -f started.new; then while read -r unit; do systemctl stop "$unit" || failed=1; done < started.new; fi
 if test -f enabled.new; then while read -r unit; do systemctl disable "$unit" || failed=1; done < enabled.new; fi
 if test "$enabled" = 0 && test -f panel-enable; then systemctl disable u30air-webui.service || failed=1; fi
 for p in "${changes[@]}"; do
  dest="/$p"
  tmp=${saved[$dest]:-}
  test -n "$tmp" || continue
  if test -e "previous/$p" || test -L "previous/$p"; then
   mv -Tf "$tmp/old" "$dest" || failed=1
  else
   rm -f -- "$dest" || failed=1
  fi
  rmdir "$tmp" || failed=1
 done
 systemctl daemon-reload || failed=1
 if test "$mode" = full && test -f retired.before; then restore_services || failed=1; fi
 # The original IMS daemon needs to read the SIM during rollback too.
 exec 8>&-
 if test "$imsTouched" = 1; then
  if "$tool" install-check guard >/dev/null || ! systemctl is-active --quiet mu300-vowifi.service; then
   systemctl restart mu300-vowifi.service || failed=1
  else
   failed=1
  fi
 fi
 if test "$was" = 1; then
  systemctl start u30air-webui.service || failed=1
 fi
 if test "$before" != inactive; then
  rollback_probe "$before" 120 && original_process mu300-vowifi.service "${old_ims%% *}" || failed=1
 fi
 if test "$was" = 1; then
  rollback_probe http 20 && original_process u30air-webui.service "${old_panel%% *}" || failed=1
 fi
 same_ims || failed=1
 # /tmp itself may be full. The launcher also recognizes this exit status.
 if test "$failed" = 1; then touch rollback-error; exit 6; fi
 touch rollback-done || exit 6
 echo "rollback attempted"
 exit 1
}
# Older panels may only know about the APDU lock. Exclude legacy writers
# until the old panel has stopped. FD 9 continues to protect the update.
# A busy card must abort before the rollback trap can stop any service.
mkdir -p /run/mu300
exec 8>>/run/mu300/euicc.lock
flock -n 8 || { touch esim-busy; exit 4; }
old_panel=
old_ims=
if test "$was" = 1 && test -f previous/opt/mu300/bin/u30air-panel; then
 old_panel=$(sha256sum previous/opt/mu300/bin/u30air-panel)
fi
if test "$before" != inactive; then
 bin=/opt/mu300/bin/mu300-ims-go
 old_ims=$(sha256sum "$bin")
fi
same_ims
trap rollback EXIT
systemctl stop u30air-webui.service || test "$was" = 0
test "$before" = "$("$tool" install-check guard)"
# FD 9 excludes new downloads throughout the transaction. IMS itself needs
# the APDU lock to read the IMEI and authenticate, even on a later rekey.
exec 8>&-
mkdir -p /opt/u30air-webui
for p in "${changes[@]}"; do
 copy_atomic "new/$p" "/$p"
done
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
if test "$legacy_restore" = 1; then
 # A restored panel may predate the deployment lock. Protect verification
 # again only after the daemon has had a chance to register.
 exec 8>>/run/mu300/euicc.lock
 flock -w 12 8
fi
if test "$enabled" = 0; then touch panel-enable; fi
systemctl enable u30air-webui.service
systemctl start u30air-webui.service
for i in $(seq 1 20); do "$tool" install-check http && break; sleep 1; done
"$tool" install-check http
if test "$2" = full; then
 provision_start > deferred
 provision_check > running
fi
read -r up _ < /proc/uptime
deadline=$(( ${up%%.*} + 210 ))
same_ims
touch ready
write_state "ready $deadline"
accepted=0
for i in $(seq 1 210); do
 if test -f reject; then exit 5; fi
 # Sample device uptime after observing the marker. A delayed SSH write or
 # a suspended process must not be able to commit an expired transaction.
 if test -f confirmed; then
  read -r up _ < /proc/uptime
  test "${up%%.*}" -lt "$deadline"
  accepted=1
  break
 fi
 read -r up _ < /proc/uptime
 test "${up%%.*}" -lt "$deadline"
 sleep 1
done
test "$accepted" = 1
write_state confirming
"$tool" install-check http
if test "$before" != inactive; then "$tool" install-check "$before"; fi
if test "$2" = full; then
 provision_check > running
 retire_services
fi
same_ims
trap - EXIT
for tmp in "${saved[@]}"; do
 rm -f -- "$tmp/old"
 rmdir "$tmp"
done
echo "panel ready"
`

// These audited Go panels take the installer lock for writes. This
// identifies lock behaviour only. Archive compatibility is checked separately.
func auditedInstallerLock(panelSHA string) bool {
	switch panelSHA {
	case "2b1fafe7128b94bea6680e4de93807846a31902817b0ee85d49b0f0a9095ab69",
		"e3429781316fcf3c76ef5f4bda532f86eef04d222399f4422060764e298f5a94",
		"acd777e028220270362122544c09ddaf9346433399392d31123dfb54261a38aa",
		"a2b3208d2f2c993e4225839c86784dc238295ed935e96873aaee1e14eecb1dc8",
		"ffae66c2331c1c7a4f4335847684cc0b87a9f0860cdb3bcb85ae2a1c1ef3b17e",
		"8f9aa28bd2a475811afe32d550d5b2aa75c4c7d38095424287fa1d20954b7d65",
		"cc6ac06f3db6c66a45ef1b5eed90bac37cd4af11b59f7502239ea1b167a2bbab",
		"272cf41d4a712fc61c7f0df15f7d1ccbaa0f6b3c4f7b1c90c769d5b582594ab3",
		"4d3ce0e49fed12ef4acff3a0a0c94a404f58abf1dd55934e4ea1e1d9f32560d1", // 4b70b6f6
		"253ef5a00f3aaa9eb09f6b57952e865a66d57f0f1d6d63c2f263ff0e4c8ffce2", // 62937267
		"2d917580c5fec85ec778f43d1765bb12f6a3633c73cbf091a230b2ee97980519", // b7ea52bf
		"a78ed73b8417d7cd19498ddffbde17818c34a96356ac8de7e8c2b0a0e393cbe7", // b818fe26
		"03b45976df794073b05481b5c164e752c4e361bbb21d92b79e80dd00d661df78", // 5c7bb6e1
		"537d548ce62c375c5a053c3ba61717e737823f39a1903a330e620fd89db7b8f5", // 7868afc2
		"ff8dee8ea4f8bd044b18ff92e9d7ce44066861be7c86c3605c94a0c8dc54d601": // 59bdda4d
		return true
	}
	return false
}

func knownInstallerLock(current, files release) bool {
	return bytes.Equal(current[panelBin], files[panelBin]) ||
		firstStandbyRuntime(files) ||
		auditedInstallerLock(digest(files[panelBin]))
}

func launchProbeCommand(id string) string {
	unitName := "u30ctl-apply-" + id
	return "if load=$(systemctl show -p LoadState --value " + unitName + ".service 2>/dev/null) && test \"$load\" = not-found && test ! -e /run/u30ctl-" + id + "/state; then echo absent; else echo active; fi"
}

func (d *device) deploy(root string, files release, full, restoring, keepIMS, confirmReprovision bool) error {
	// The running AT keepers are not restarted: closing their tty would lose
	// the channel. New conditions apply from the next boot.
	if restoring && hasAtdUnits(files) {
		known, skipped, err := d.replaceableAtdUnits()
		if err != nil {
			return err
		}
		for _, s := range skipped {
			fmt.Println(s)
		}
		files = keepAtdUnits(files, known)
	} else if !full && !restoring {
		var err error
		if files, err = d.addAtdUnits(root, files); err != nil {
			return err
		}
	}
	runtimeFiles := files
	confirmation := ""
	if full {
		confirmation = "export confirm_reprovision=0\n"
		if confirmReprovision {
			confirmation = "export confirm_reprovision=1\n"
		}
		if err := d.run(confirmation+provisionPreview, strings.NewReader(updatePaths(files)), os.Stdout, 50*time.Second); err != nil {
			return fmt.Errorf("完整安装预检未通过，未上传文件 %w", err)
		}
		var err error
		runtimeFiles, err = loadRelease(root, false, false, false, "")
		if err != nil {
			return err
		}
	}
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
				files = maps.Clone(files)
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
	if !full && hasAtdUnits(files) {
		known, _, err := d.replaceableAtdUnits()
		if err != nil {
			return err
		}
		if err = atdUnitsUnchanged(files, known); err != nil {
			return err
		}
	}
	if !full && !restoring {
		if _, err := rollbackRelease(root, local); err != nil {
			return fmt.Errorf("升级前运行时原件无法安全回滚，未部署: %w", err)
		}
	}
	fmt.Println("已校验本地回滚包", local)
	mode := "update"
	if full {
		mode = "full"
	} else if restoring {
		mode = "restore"
	}
	// systemd and the rollback deadline survive an interrupted SSH session.
	id := strings.TrimPrefix(filepath.Base(dir), "u30ctl.")
	// Keep shell expressions out of systemd-run's environment expansion.
	launch := confirmation + launchTransaction(dir, id, mode, reuseIMS)
	if restoring {
		// This release and the previous audited Go panels use the installer
		// lock for writes, so no long-lived APDU lock is needed on rollback.
		current, err := loadRelease(root, false, false, false, "")
		if err != nil {
			return err
		}
		if knownInstallerLock(current, files) {
			launch = "export known_lock=1\n" + launch
		}
	}
	if keepIMS {
		launch = "export keep_ims=1\n" + launch
	}
	if e = d.upload(dir+"/launch.sh", []byte(launch)); e != nil {
		return e
	}
	if _, e = d.output("mkdir -m 700 /run/u30ctl-" + id); e != nil {
		return fmt.Errorf("创建部署记录失败 %w", e)
	}
	fmt.Println("失联后可查询本次结果，运行 u30ctl deploy-status", id)
	unitName := "u30ctl-apply-" + id
	if _, e = d.output("systemd-run --unit=" + unitName + " --quiet --collect /bin/bash " + dir + "/launch.sh"); e != nil {
		out, serr := d.output(launchProbeCommand(id))
		if serr != nil || strings.TrimSpace(out) != "absent" {
			cleanup = false
		}
		return e
	}
	cleanup = false
	var checkErr error
	verified := false
	deadline := time.Now().Add(9 * time.Minute)
	for time.Now().Before(deadline) {
		pollStart := time.Now()
		result, err := d.output(readDeployState(id))
		if err != nil {
			return err
		}
		state, report, _ := strings.Cut(result, "\n")
		if state == "ims-protected" {
			return errIMSProtected
		}
		if state == "blocked" {
			return errors.New("部署、恢复或 eSIM 操作正在进行，本次未停止面板")
		}
		if state == "incomplete" {
			return errRollbackIncomplete
		}
		if state == "space-low" {
			return errTargetSpace
		}
		if state == "rolled-back" {
			if checkErr != nil {
				return fmt.Errorf("校验失败，已触发回滚 %w", checkErr)
			}
			return errors.New("设备未通过部署检查或未及时收到确认，已执行回滚，请核对服务")
		}
		if state == "failed" {
			return errors.New("设备未通过部署检查，请核对服务和回滚记录")
		}
		if state == "success" {
			if full {
				if report == "" {
					return errors.New("安装事务已完成，但缺少首装验收记录，请核对服务")
				}
				fmt.Println("面板及首装服务检查通过，以下项目区分当前运行和下次开机生效")
				fmt.Println(report)
				return nil
			}
			fmt.Println("服务和业务检查已通过")
			return nil
		}
		if state == "ready" && !verified {
			verified = true
			checkErr = verifyBefore(pollStart, deadline, report, func(ctx context.Context) error {
				if restoring {
					return d.verifyRestored(ctx, root, files)
				}
				if err := d.verifyRuntime(runtimeFiles); err != nil {
					return err
				}
				return d.checkWeb(ctx, root, "8080", true, nil, "")
			})
			marker := "confirmed"
			if checkErr != nil {
				marker = "reject"
			}
			if _, e = d.output(writeDecision(dir, id, marker)); e != nil {
				return e
			}
		}
		time.Sleep(2 * time.Second)
	}
	return errors.New("等待安装结果超时，请核对设备状态")
}
