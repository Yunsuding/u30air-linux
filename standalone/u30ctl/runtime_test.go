package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestRuntimeIdentity(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("no shell")
	}
	if _, e := exec.LookPath("sha256sum"); e != nil {
		t.Skip("no sha256sum")
	}
	files := release{panelBin: []byte("panel"), imsBin: []byte("ims"), vpnTimer: []byte("timer")}
	for _, scenario := range []string{"ok", "inactive", "old-running", "wrong-unit", "pid-change", "bad-ims", "no-exec", "failed", "changing", "link"} {
		t.Run(scenario, func(t *testing.T) {
			dir := t.TempDir()
			// Translate every device path, use a shell fixture instead of systemd.
			script := strings.NewReplacer("/proc/", "proc/", "'/opt/", "'opt/", "'/etc/", "'etc/").Replace(runtimeScript(files))
			if strings.Contains(script, "/proc/") || strings.Contains(script, "'/") {
				t.Fatal("unsafe runtime test")
			}
			for name, data := range map[string]string{"opt/mu300/bin/u30air-panel": "panel", "opt/mu300/bin/mu300-ims-go": "ims", vpnTimer[1:]: "timer", "proc/41/exe": "panel", "proc/42/exe": "ims"} {
				dest := filepath.Join(dir, name)
				if err := os.MkdirAll(filepath.Dir(dest), 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(dest, []byte(data), 0700); err != nil {
					t.Fatal(err)
				}
			}
			pre := `set -eu
systemctl(){
 if test "$1" = is-active; then return 0; fi
 if test "$3" = ActiveState; then
  if test "$5" = mu300-vowifi.service; then
   case "$scenario" in inactive|failed) echo "$scenario"; return;; changing) echo activating;return;; esac
  fi
  echo active
 elif test "$5" = u30air-webui.service; then
  if test "$scenario" = pid-change && test -f called; then echo 43; else touch called;echo 41;fi
 else echo 42;fi
}
case "$scenario" in
 no-exec) if [ "$fixture_os" != windows ]; then chmod -x opt/mu300/bin/u30air-panel; fi;;
 old-running) echo old >proc/41/exe;;
 bad-ims) echo old >proc/42/exe;;
 wrong-unit) echo old >` + vpnTimer[1:] + `;;
 link) if [ "$fixture_os" != windows ]; then mv opt/mu300/bin/u30air-panel data; ln -s ../../../data opt/mu300/bin/u30air-panel; fi;;
esac
`
			if runtime.GOOS == "windows" {
				// MSYS infers executability from the file header and may copy
				// symlink targets. Model only those two metadata bits.
				pre += `
test(){
 case "$1:$2" in
  -x:opt/mu300/bin/u30air-panel) [ "$scenario" != no-exec ];;
  -x:opt/mu300/bin/mu300-ims-go) return 0;;
  !:-L) [ "$3" != opt/mu300/bin/u30air-panel ] || [ "$scenario" != link ];;
  *) command test "$@";;
 esac
}
`
			}
			cmd := exec.Command(sh, "-c", pre+script)
			cmd.Dir = dir
			cmd.Env = append(os.Environ(), "scenario="+scenario, "fixture_os="+runtime.GOOS)
			out, err := cmd.CombinedOutput()
			if scenario == "no-exec" && !strings.Contains(string(out), "not executable opt/mu300/bin/u30air-panel") {
				t.Fatalf("wrong executable check: %s", out)
			}
			if (err == nil) != (scenario == "ok" || scenario == "inactive") {
				t.Fatalf("%v %s", err, out)
			}
			if scenario == "inactive" && !strings.Contains(string(out), "IMS 未启动") {
				t.Fatal(string(out))
			}
		})
	}
}

func TestIMSBootOnlyChange(t *testing.T) {
	current, err := os.ReadFile("../../standalone/device-runtime/systemd/mu300-vowifi.service")
	if err != nil {
		t.Fatal(err)
	}
	prior := strings.Replace(string(current), "After=mu300-sim-prepare.service mu300-sim-warmup.service\nConditionPathExists=|!/run/mu300/sim2-standby-mode\nConditionPathExists=|/run/mu300/sim2-standby-ims-ok\n", "", 1)
	legacy := strings.NewReplacer("Wants=network-online.target u30air-uplink-ready.service", "Wants=network-online.target", "u30air-uplink-ready.service", "u30air-wait-uplink.service").Replace(prior)
	if digest([]byte(prior)) != priorUplinkUnit || digest(current) != readyUplinkUnit || digest([]byte(legacy)) != oldUplinkUnit {
		t.Fatal("unexpected changes to IMS boot-only pair")
	}
	const audited = "2b1fafe7128b94bea6680e4de93807846a31902817b0ee85d49b0f0a9095ab69"
	restorePanels := map[string]string{
		"legacy-restore":   digest([]byte("legacy panel")),
		"audited-restore":  audited,
		"unknown-restore":  audited[:63] + "8",
		"restore-5c7bb6e1": "03b45976df794073b05481b5c164e752c4e361bbb21d92b79e80dd00d661df78",
		"restore-7868afc2": "537d548ce62c375c5a053c3ba61717e737823f39a1903a330e620fd89db7b8f5",
		"restore-59bdda4d": "ff8dee8ea4f8bd044b18ff92e9d7ce44066861be7c86c3605c94a0c8dc54d601",
	}
	for _, tc := range []struct {
		name      string
		old, next string
		blocked   bool
	}{
		{"prior", prior, string(current), false}, {"prior-restore", string(current), prior, false}, {"boot", legacy, string(current), false}, {"reverse", string(current), legacy, false},
		{"changed-pid", legacy, string(current), false}, {"changed-instance", legacy, string(current), false},
		{"legacy-restore", string(current), legacy, true},
		{"audited-restore", string(current), string(current), false},
		{"unknown-restore", string(current), string(current), true},
		{"restore-5c7bb6e1", string(current), string(current), false},
		{"restore-7868afc2", string(current), string(current), false},
		{"restore-59bdda4d", string(current), string(current), false},
		{"old-process", legacy, string(current), true},
		{"unknown", string(current) + "# unknown\n", legacy, true}, {"binary", legacy, string(current), true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			pre := `
set -eu
export keep_ims=1
flock(){ :; }
fake_service(){
 echo "$*" >> calls
 if test "$1" = show; then
  if test "${3:-}" = ActiveState;then echo active;return;fi
  if test "${4:-}" = --value;then echo 41;return;fi
  if test "$scenario" = changed-instance && test -f ready; then echo InvocationID=new;else echo InvocationID=old;fi
  if test "$scenario" = changed-pid && test -f ready; then echo MainPID=42;else echo MainPID=41;fi
 fi
 return 0
}
unitpath=etc/systemd/system/mu300-vowifi.service
binpath=opt/mu300/bin/mu300-ims-go
mkdir -p live/etc/systemd/system live/opt/mu300/bin new/etc/systemd/system new/opt/mu300/bin
printf '%s' ` + shellQuote(tc.old) + ` >live/$unitpath
printf '%s' ` + shellQuote(tc.next) + ` >new/$unitpath
echo original >live/$binpath
cp live/$binpath new/$binpath
mkdir -p proc/41
cp live/$binpath proc/41/exe
if test "$scenario" = old-process; then echo stale >proc/41/exe;fi
if test "$scenario" = binary; then echo changed >new/$binpath;fi
printf '%s\n' "$unitpath" "$binpath" > existing
echo opt/mu300/bin/u30air-panel >missing
cat existing missing >paths
tar -czf previous.tar.gz -C live "$unitpath" "$binpath"
printf '#!/bin/sh\necho registered\n' >new/opt/mu300/bin/u30air-panel
chmod +x new/opt/mu300/bin/u30air-panel
touch confirmed
set -- "$PWD" update
unset known_lock
`
			if panelSHA, restore := restorePanels[tc.name]; restore {
				pre += "set -- \"$PWD\" restore\n"
				if auditedInstallerLock(panelSHA) {
					pre += "export known_lock=1\n"
				}
			}
			out, err := runTransaction(t, dir, tc.name, pre)
			calls, _ := os.ReadFile(filepath.Join(dir, "calls"))
			changed := tc.name == "changed-pid" || tc.name == "changed-instance"
			if _, err := os.Stat(filepath.Join(dir, "rollback-error")); (err == nil) != changed {
				t.Fatalf("rollback must report any IMS discontinuity: %v", err)
			}
			if (err != nil) != (tc.blocked || changed) || strings.Contains(string(calls), "restart") || tc.blocked && strings.Contains(string(calls), "stop ") {
				t.Fatalf("%v %s %s", err, out, calls)
			}
			if !tc.blocked {
				state, err := os.ReadFile(filepath.Join(dir, "job-state"))
				expected := "confirming"
				if changed {
					expected = "rolling-back"
				}
				if err != nil || strings.TrimSpace(string(state)) != expected {
					t.Fatalf("job state %q %v", state, err)
				}
			}
			_, reason := os.Stat(filepath.Join(dir, "ims-restart-required"))
			if (reason == nil) != tc.blocked {
				t.Fatalf("unexpected reason %v", reason)
			}
			unit, err := os.ReadFile(filepath.Join(dir, "live", imsUnit[1:]))
			want := tc.next
			if tc.blocked || changed {
				want = tc.old
			}
			if err != nil || string(unit) != want {
				t.Fatalf("wrong unit after install: %v", err)
			}
		})
	}
}
