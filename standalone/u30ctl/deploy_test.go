package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPathBoundary(t *testing.T) {
	for _, path := range []string{"/etc/mu300/../shadow", "/etc/shadow", "/etc/mu300/evil\nline", "/opt/mu300/bin/../lib/secret", "/usr/local/bin/\x00"} {
		if _, e := (release{path: []byte("no")}).archive(); e == nil {
			t.Fatalf("path accepted %q", path)
		}
	}
}
func TestOfflineDeployment(t *testing.T) {
	files, e := loadRelease("../..", false, false, false, "")
	if e != nil {
		t.Fatal(e)
	}
	blob, e := files.archive()
	if e != nil {
		t.Fatal(e)
	}
	gz, e := gzip.NewReader(bytes.NewReader(blob))
	if e != nil {
		t.Fatal(e)
	}
	defer gz.Close()
	r := tar.NewReader(gz)
	count := 0
	for {
		h, e := r.Next()
		if e == io.EOF {
			break
		}
		if e != nil {
			t.Fatal(e)
		}
		b, e := io.ReadAll(r)
		if e != nil {
			t.Fatal(e)
		}
		if h.Name == "paths" {
			continue
		}
		target := strings.TrimPrefix(h.Name, "new")
		if !bytes.Equal(files[target], b) || !checkedPath(target) {
			t.Fatal(h.Name)
		}
		if !arm64(b) && bytes.Contains(b, []byte("python")) {
			t.Fatal("Python dependency", h.Name)
		}
		count++
	}
	if count != len(files) || count < 12 {
		t.Fatal("incomplete deployment")
	}
}
func runTransaction(t *testing.T, dir, scenario, pre string) ([]byte, error) {
	t.Helper()
	bash := os.Getenv("TEST_POSIX_SHELL")
	if bash == "" {
		bash, _ = exec.LookPath("bash")
	}
	if bash == "" {
		t.Skip("no bash")
	}
	// Execute only a translated transaction. No sudo, systemd, or absolute device paths.
	if err := os.WriteFile(filepath.Join(dir, "uptime"), []byte("500.55 800.1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	script := strings.NewReplacer(
		"SECONDS + $2", "SECONDS", // Exercise failed rollback probes without waiting minutes.
		"/proc/uptime", "uptime", "/proc/$pid/exe", "$PWD/proc/$pid/exe",
		"bin=/opt/mu300/bin/", "bin=$PWD/live/opt/mu300/bin/", "unit=/etc/systemd/system/", "unit=$PWD/live/",
		"/run/u30air-deploy.lock", "$PWD/deploy.lock", "/run/mu300", "$PWD/run",
		"/opt/u30air-webui", "$PWD/live/opt/u30air-webui", "\"/$p\"", "\"$PWD/live/$p\"",
		"/etc/mu300/vpn", "\"$PWD/live/etc/mu300/vpn\"", "test -c /dev/stty_nr", "test -f \"$PWD/dev/stty_nr\"",
		"in /proc/", "in \"$PWD/proc/\"", " -ef /dev/stty_nr", " -ef \"$PWD/dev/stty_nr\"",
		"/dev/sipc_sbuf", "\"$PWD/dev/sipc_sbuf\"", "readlink \"/proc/", "cat \"$PWD/proc/", "test -p ", "test -f ",
		"systemctl ", "fake_service ", "sleep 1", ":", "sleep 2", ":").Replace(transaction)
	for _, raw := range []string{"\"/$p\"", "/run/mu300", "systemctl ", "sudo ", "\"/proc/", "in /proc/", " -ef /dev/"} {
		if strings.Contains(script, raw) {
			t.Fatalf("untranslated device path %q", raw)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "simulate.sh"), []byte(pre+"\n"+script), 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(bash, "simulate.sh")
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "scenario="+scenario)
	return cmd.CombinedOutput()
}

func TestTransactionInTemporaryRoot(t *testing.T) {
	for _, scenario := range []string{"confirm", "restore-confirm", "restore-reject", "reject", "timeout", "late-confirm", "busy", "changed", "ims-changed", "writing", "legacy-writing"} {
		t.Run(scenario, func(t *testing.T) {
			dir := t.TempDir()
			pre := `
 set -eu
 # Git Bash may lack flock. Exercise the rejection paths there too.
 if ! command -v flock >/dev/null; then
  flock(){ case "$scenario:$2" in writing:9|legacy-writing:8) return 1;; *) return 0;; esac; }
 else
  real_flock=1
 fi
 fake_service(){
  echo "$*" >> calls
  # FD 9 always protects the installer. A legacy panel may only use FD 8.
  if test -n "${real_flock:-}"; then
   if flock -n "$PWD/deploy.lock" true; then touch unsafe; fi
  fi
  case "$1:${2:-}" in
   stop:u30air-webui.service)
    if ! test -f stopped; then
     if test -n "${real_flock:-}" && flock -n "$PWD/run/euicc.lock" true; then touch unsafe; fi
     touch stopped
    fi;;
   restart:mu300-vowifi.service)
    # Model a real IMS daemon taking the APDU lock on both install and rollback.
    if ( : <&8 ) 2>/dev/null; then touch unsafe; fi
    if test -n "${real_flock:-}" && ! flock -n "$PWD/run/euicc.lock" true; then touch unsafe; fi;;
   start:u30air-webui.service)
    if test -n "${real_flock:-}" && test "$scenario" = restore-confirm && flock -n "$PWD/run/euicc.lock" true; then touch unsafe; fi;;
  esac
  return 0
 }
 atd=etc/systemd/system/mu300-atd.service
 mkdir -p live/opt/mu300/bin new/opt/mu300/bin live/etc/systemd/system new/etc/systemd/system
 echo old > live/opt/mu300/bin/mu300-ims-go
 echo new > new/opt/mu300/bin/mu300-ims-go
 echo old > live/$atd
 echo new > new/$atd
 printf '%s\n' opt/mu300/bin/mu300-ims-go $atd > existing
 echo opt/mu300/bin/u30air-panel > missing
 cat existing missing > paths
 tar -czf previous.tar.gz -C live opt/mu300/bin/mu300-ims-go $atd
 cat > new/opt/mu300/bin/u30air-panel <<'EOF'
#!/bin/sh
if test "$2" = guard; then
 echo guard >> guards
 if test "$scenario" = busy && test "$(wc -l < guards)" -gt 1; then exit 1; fi
fi
echo registered
EOF
 chmod +x new/opt/mu300/bin/u30air-panel
 case "$scenario" in
 confirm|restore-confirm) touch confirmed;;
 reject|restore-reject) touch reject;;
 late-confirm)
  touch confirmed
  # Simulate suspend or a delayed marker on the second uptime sample.
  read(){
   if test "${2:-}" = up && test -f ready; then up=$deadline; return 0; fi
   builtin read "$@"
  };;
 changed) echo concurrent > live/opt/mu300/bin/mu300-ims-go;;
 writing) exec 7>>deploy.lock; flock -n 7;;
 legacy-writing) mkdir -p run; exec 7>>run/euicc.lock; flock -n 7;;
 esac
 set -- "$PWD" update
 case "$scenario" in restore-*) set -- "$PWD" restore;; esac
 if test "$scenario" = ims-changed; then
  chmod +x live/opt/mu300/bin/mu300-ims-go
  echo current > live/mu300-vowifi.service
  sums=$(sha256sum live/opt/mu300/bin/mu300-ims-go live/mu300-vowifi.service | cut -d ' ' -f1 | tr -d '\n')
  set -- "$PWD" update "$sums"
  echo concurrent > live/mu300-vowifi.service
 fi
 `
			out, e := runTransaction(t, dir, scenario, pre)
			success := scenario == "confirm" || scenario == "restore-confirm"
			if (e == nil) != success {
				t.Fatalf("exit %v %s", e, out)
			}
			b, e := os.ReadFile(filepath.Join(dir, "live/opt/mu300/bin/mu300-ims-go"))
			if e != nil {
				t.Fatal(e)
			}
			want := "old"
			if success {
				want = "new"
			} else if scenario == "changed" {
				want = "concurrent"
			}
			if strings.TrimSpace(string(b)) != want {
				t.Fatalf("%s want %s", b, want)
			}
			if want == "concurrent" {
				want = "old"
			}
			if b, e = os.ReadFile(filepath.Join(dir, "live/etc/systemd/system/mu300-atd.service")); e != nil || strings.TrimSpace(string(b)) != want {
				t.Fatalf("AT unit %s want %s %v", b, want, e)
			}
			calls, _ := os.ReadFile(filepath.Join(dir, "calls"))
			if reloads := strings.Count(string(calls), "daemon-reload"); success && reloads != 1 || strings.HasSuffix(scenario, "reject") && reloads != 2 {
				t.Fatalf("%d reloads %s", reloads, calls)
			}
			if strings.Contains(string(calls), "mu300-atd") || strings.Contains(string(calls), "mu300-power") || strings.Contains(string(calls), "mu300-vpn") {
				t.Fatal("ordinary update touched provision services")
			}
			if _, err := os.Stat(filepath.Join(dir, "unsafe")); !os.IsNotExist(err) {
				t.Fatal("wrong installer or APDU lock ownership")
			}
			if scenario == "writing" || scenario == "legacy-writing" {
				if _, err := os.Stat(filepath.Join(dir, "esim-busy")); err != nil || strings.Contains(string(calls), "stop ") {
					t.Fatalf("busy eSIM must abort before service stop or rollback: %v %s %s", err, calls, out)
				}
			}
			if _, err := os.Stat(filepath.Join(dir, "previous")); scenario == "ims-changed" && (len(calls) > 0 || !os.IsNotExist(err)) {
				t.Fatal("changed IMS must abort before any service operations")
			}
			restarts := strings.Count(string(calls), "restart mu300-vowifi")
			if restarts != map[string]int{"confirm": 1, "restore-confirm": 1, "restore-reject": 2, "reject": 2, "timeout": 2, "late-confirm": 2}[scenario] {
				t.Fatalf("unexpected restarts %d %s %s", restarts, calls, out)
			}
		})
	}
}

func TestProvisionPreview(t *testing.T) {
	dir := t.TempDir()
	sh, err := exec.LookPath("sh")
	if err != nil {
		sh = filepath.Join(os.Getenv("ProgramFiles"), "Git", "bin", "sh.exe")
	}
	files := release{panelBin: nil, panelUnit: nil, imsBin: nil}
	for _, path := range []string{panelBin, panelUnit} {
		provisionFixtureFile(t, filepath.Join(dir, path[1:]), []byte("installed"))
	}
	script := strings.ReplaceAll(provisionPreview, `"/$p"`, `"./$p"`)
	for _, confirm := range []string{"0", "1"} {
		cmd := exec.Command(sh, "-ec", script)
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "confirm_reprovision="+confirm)
		cmd.Stdin = strings.NewReader(updatePaths(files))
		out, err := cmd.CombinedOutput()
		if (err == nil) != (confirm == "1") || strings.Contains(string(out), imsBin) {
			t.Fatalf("unexpected preview %v %s", err, out)
		}
		for _, want := range append(strings.Fields(retiredUnits), panelBin, panelUnit) {
			if !strings.Contains(string(out), want) {
				t.Fatalf("missing %s from preview %s", want, out)
			}
		}
	}
}

func TestProvisionTransaction(t *testing.T) {
	const pre = `
set -eu
flock(){ :; }
mkdir -p live/opt/mu300/bin live/etc/mu300 new/opt/mu300/bin dev run-at{4,5} proc/{1,2,4,5}/fd
echo old > live/opt/mu300/bin/mu300-power
echo new > new/opt/mu300/bin/mu300-power
echo opt/mu300/bin/mu300-power > existing
echo opt/mu300/bin/u30air-panel > missing
cat existing missing > paths
tar -czf previous.tar.gz -C live opt/mu300/bin/mu300-power
printf '#!/bin/sh\necho inactive\n' > new/opt/mu300/bin/u30air-panel
chmod +x new/opt/mu300/bin/u30air-panel
for n in 1 2 4 5; do echo "/dev/stty_nr$n" > "proc/$n/fd/3"; done
touch dev/stty_nr{4,5} run-at{4,5}/cmd confirmed
declare -A active=() enabledUnits=()
case "$scenario" in
 installed|confirmed-install)
  echo custom >live/opt/mu300/bin/mu300-ims-go
  if test "$scenario" = confirmed-install; then export confirm_reprovision=1; fi;;
 disable-error|restore-error|disable-ok)
  enabledUnits[cockpit.socket]=1
  active[mu300-telnetd.service]=1
  enabledUnits[mu300-update-notice.timer]=1
  active[mu300-update-notice.timer]=1;;
 preserved)
  for u in mu300-atd{4,5}.service mu300-power.service mu300-vpn.service; do active[$u]=1; enabledUnits[$u]=1; done
  mkdir -p live/etc/mu300/vpn/subscriptions
  echo "ENABLE='1'" > live/etc/mu300/vpn.conf;;
 occupied) echo /dev/stty_nr4 > proc/1/fd/3;;
 drainer) ln dev/stty_nr5 proc/1/fd/0;;
 late-failure)
  active[mu300-atd4.service]=1
  enabledUnits[mu300-atd4.service]=1
  active[mu300-power.service]=1;;
 bad-at) echo /dev/stty_nr1 > proc/4/fd/3;;
esac
fake_service(){
 local u=${!#}
 echo "$*" >> calls
 case "$1" in
  is-active)
   if test "${active[$u]:-0}" = 1; then echo active; else echo inactive; return 3; fi;;
  is-enabled)
   if test "${enabledUnits[$u]:-0}" = 1; then echo enabled; else echo disabled; return 1; fi;;
  enable)
   if test "$scenario:$u" = restore-error:cockpit.socket; then return 1; fi
   enabledUnits[$u]=1;;
  disable) enabledUnits[$u]=0;;
  start)
   active[$u]=1
   if test "$scenario:$u" = start-error:mu300-vpn-subscriptions.timer; then return 1; fi;;
  stop)
   active[$u]=0
   case "$scenario:$u" in disable-error:mu300-update-notice.timer|restore-error:mu300-update-notice.timer) return 1;; esac;;
  daemon-reload) ;;
  show)
   case "$3" in
    MainPID) case "$u" in mu300-atd.service) echo 1;; mu300-atd2.service) echo 2;; mu300-atd4.service) echo 4;; mu300-atd5.service) echo 5;; esac;;
    LoadState) if test "$scenario:$u" = fresh:cockpit.socket; then echo not-found; else echo loaded; fi;;
    ExecStart) echo 'argv[]=/opt/mu300/bin/u30air-panel subscription-timer ;';;
    Result) if test "$scenario:$u" = bad-job:mu300-vpn-subscriptions.service; then echo exit-code; else echo success; fi;;
    SubState)
     if test "$scenario:$u" = late-failure:mu300-vpn-subscriptions.timer && test -f ready; then echo dead
     elif test "$u" = mu300-vpn-subscriptions.timer; then echo waiting
     else echo running; fi;;
    *) return 1;;
   esac;;
  *) return 1;;
 esac
}
set -- "$PWD" full
`
	for _, scenario := range []string{"fresh", "preserved", "occupied", "drainer", "start-error", "late-failure", "bad-at", "bad-job",
		"installed", "confirmed-install", "disable-ok", "disable-error", "restore-error"} {
		t.Run(scenario, func(t *testing.T) {
			dir := t.TempDir()
			out, err := runTransaction(t, dir, scenario, pre)
			read := func(name string) string {
				data, _ := os.ReadFile(filepath.Join(dir, name))
				return string(data)
			}
			calls := read("calls")
			if scenario == "installed" {
				if err == nil || strings.Contains(calls, "stop ") || !strings.Contains(string(out), "-confirm-reprovision") {
					t.Fatalf("unconfirmed reinstall: %v %s %s", err, out, calls)
				}
				return
			}
			ok := scenario == "fresh" || scenario == "preserved" || scenario == "occupied" || scenario == "drainer" || scenario == "confirmed-install" || scenario == "disable-ok"
			if strings.HasPrefix(scenario, "disable-") || scenario == "restore-error" {
				for _, action := range []string{"disable cockpit.socket", "stop mu300-telnetd.service", "disable mu300-update-notice.timer", "stop mu300-update-notice.timer"} {
					if !strings.Contains(calls, action) {
						t.Fatalf("missing %s: %s", action, calls)
					}
				}
				for _, action := range []string{"enable cockpit.socket", "start mu300-telnetd.service", "enable mu300-update-notice.timer", "start mu300-update-notice.timer"} {
					if strings.Contains(calls, action) == ok {
						t.Fatalf("wrong recovery %s: %s", action, calls)
					}
				}
				_, failed := os.Stat(filepath.Join(dir, "rollback-error"))
				if (failed == nil) != (scenario == "restore-error") || strings.Contains(calls, "start cockpit.socket") || strings.Contains(calls, "enable mu300-telnetd.service") {
					t.Fatal("wrong service recovery", calls)
				}
			}
			if (err == nil) != ok || !strings.Contains(calls, "enable mu300-sim-warmup.service") {
				t.Fatalf("exit %v %s %s", err, out, calls)
			}
			for _, call := range []string{"restart ", "start mu300-sim-", "start mu300-power", "stop mu300-power", "start mu300-vpn.service", "start mu300-vpn-subscriptions.service", "stop mu300-vpn.service"} {
				if strings.Contains(calls, call) {
					t.Fatalf("unexpected %q in %s", call, calls)
				}
			}
			if ok {
				deferred, running := read("deferred"), read("running")
				if !strings.Contains(deferred, "待重启") || strings.TrimSpace(read("live/opt/mu300/bin/mu300-power")) != "new" {
					t.Fatalf("missing provision result %s", deferred)
				}
				switch scenario {
				case "fresh":
					if !strings.Contains(calls, "reset-failed mu300-vpn-subscriptions.service") {
						t.Fatalf("did not reset stale subscription failure: %s", calls)
					}
					for _, u := range []string{"mu300-atd4.service", "mu300-atd5.service", "mu300-vpn-subscriptions.timer"} {
						if !strings.Contains(calls, "start "+u) || !strings.Contains(running, u) {
							t.Fatalf("%s not started and verified %s", u, calls)
						}
					}
				case "preserved":
					if !strings.Contains(calls, "reset-failed mu300-vpn-subscriptions.service") {
						t.Fatalf("did not reset stale subscription failure: %s", calls)
					}
					if strings.Contains(calls, "start mu300-") || !strings.Contains(running, "mu300-power") || !strings.Contains(running, "mu300-vpn.service") || !strings.Contains(deferred, "已有订阅") {
						t.Fatal(calls, deferred, running)
					}
				case "occupied", "drainer":
					if strings.Contains(calls, "start mu300-atd") || !strings.Contains(deferred, "已被占用") {
						t.Fatal(calls, deferred)
					}
				}
				return
			}
			if strings.TrimSpace(read("live/opt/mu300/bin/mu300-power")) != "old" || read("live/opt/mu300/bin/u30air-panel") != "" {
				t.Fatal("files not rolled back")
			}
			for _, u := range strings.Fields(read("started.new")) {
				if !strings.Contains(calls, "stop "+u) {
					t.Fatalf("did not stop %s", u)
				}
			}
			for _, u := range strings.Fields(read("enabled.new")) {
				if !strings.Contains(calls, "disable "+u) {
					t.Fatalf("did not disable %s", u)
				}
			}
			_, readyErr := os.Stat(filepath.Join(dir, "ready"))
			if (readyErr == nil) != (scenario == "late-failure" || scenario == "disable-error" || scenario == "restore-error") || scenario == "late-failure" && (strings.Contains(calls, "stop mu300-atd4") || strings.Contains(calls, "disable mu300-atd4")) {
				t.Fatal(calls)
			}
		})
	}
}

func TestEnvQuotedSecret(t *testing.T) {
	dir := t.TempDir()
	if os.Getenv("SSH_PASSWORD") != "" {
		t.Skip("host provides password")
	}
	if err := os.WriteFile(filepath.Join(dir, ".env"), []byte("export SSH_PASSWORD=' test # with spaces ' # comment\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg, e := loadEnv(dir)
	if e != nil || cfg["SSH_PASSWORD"] != " test # with spaces " {
		t.Fatal("quoted .env value changed")
	}
}

func TestKnownInstallerLockAndPingWait(t *testing.T) {
	audited := []string{
		"2b1fafe7128b94bea6680e4de93807846a31902817b0ee85d49b0f0a9095ab69",
		"e3429781316fcf3c76ef5f4bda532f86eef04d222399f4422060764e298f5a94",
		"acd777e028220270362122544c09ddaf9346433399392d31123dfb54261a38aa",
		"a2b3208d2f2c993e4225839c86784dc238295ed935e96873aaee1e14eecb1dc8",
		"ffae66c2331c1c7a4f4335847684cc0b87a9f0860cdb3bcb85ae2a1c1ef3b17e",
		"8f9aa28bd2a475811afe32d550d5b2aa75c4c7d38095424287fa1d20954b7d65",
		"cc6ac06f3db6c66a45ef1b5eed90bac37cd4af11b59f7502239ea1b167a2bbab",
		"272cf41d4a712fc61c7f0df15f7d1ccbaa0f6b3c4f7b1c90c769d5b582594ab3",
	}
	for _, h := range audited {
		if !auditedInstallerLock(h) {
			t.Fatalf("expected auditedInstallerLock(%s) = true", h)
		}
	}
	if auditedInstallerLock(strings.Repeat("0", 64)) {
		t.Fatal("unexpected lock acceptance for unknown digest")
	}
	current := release{panelBin: []byte("current-panel")}
	if !knownInstallerLock(current, release{panelBin: []byte("current-panel")}) {
		t.Fatal("current release panel should satisfy knownInstallerLock")
	}
	futureWithLock := release{panelBin: []byte("future-panel\x00/run/u30air-deploy.lock\x00")}
	if knownInstallerLock(current, futureWithLock) {
		t.Fatal("unaudited panel embedding deploy lock path should not satisfy knownInstallerLock")
	}
	unknownWithoutLock := release{panelBin: []byte("legacy-panel-without-lock")}
	if knownInstallerLock(current, unknownWithoutLock) {
		t.Fatal("panel without deploy lock should not satisfy knownInstallerLock")
	}

	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/ping" {
			http.NotFound(w, r)
			return
		}
		if hits.Add(1) < 3 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":1}`))
	}))
	defer srv.Close()
	_, port, err := net.SplitHostPort(srv.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	dial := (&net.Dialer{}).DialContext
	if err := waitHTTPReady(dial, port, 3*time.Second); err != nil {
		t.Fatalf("waitHTTPReady failed: %v", err)
	}
	if hits.Load() < 3 {
		t.Fatalf("expected >= 3 attempts, got %d", hits.Load())
	}

	alwaysFail := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer alwaysFail.Close()
	_, failPort, err := net.SplitHostPort(alwaysFail.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	if err := waitHTTPReady(dial, failPort, 350*time.Millisecond); err == nil {
		t.Fatal("expected waitHTTPReady timeout error")
	}

	oversized := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(bytes.Repeat([]byte("a"), 4097))
	}))
	defer oversized.Close()
	_, bigPort, err := net.SplitHostPort(oversized.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	if err := waitHTTPReady(dial, bigPort, 350*time.Millisecond); err == nil || !strings.Contains(err.Error(), "响应过大") {
		t.Fatalf("expected oversized /api/ping body rejection, got %v", err)
	}

	probe := launchProbeCommand("abc123")
	if !strings.Contains(probe, "systemctl show -p LoadState --value u30ctl-apply-abc123.service") ||
		!strings.Contains(probe, `test "$load" = not-found`) ||
		!strings.Contains(probe, "test ! -e /run/u30ctl-abc123/state") {
		t.Fatalf("unexpected launchProbeCommand: %s", probe)
	}
}
