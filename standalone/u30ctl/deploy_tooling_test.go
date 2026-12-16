package main

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
)

// Simulate the target filesystem, services and /proc entirely below t.TempDir.
const rollbackFixture = `
set -eu
flock(){ :; }
mkdir -p live/opt/mu300/bin new/opt/mu300/bin proc/{11,12}
panel=opt/mu300/bin/u30air-panel
daemon=opt/mu300/bin/mu300-ims-go
echo old-panel > "live/$panel"
echo old-ims > "live/$daemon"
cp "live/$panel" proc/11/exe
cp "live/$daemon" proc/12/exe
printf '%s\n' "$panel" "$daemon" > existing
cp existing paths
: > missing
tar -czf previous.tar.gz -C live "$panel" "$daemon"
echo new-ims > "new/$daemon"
cat > "new/$panel" <<'EOF'
#!/bin/sh
if test -f rolling; then
 echo "$2" >> probes
 case "$scenario:$2" in http:http|ims:registered) exit 1;; esac
fi
echo registered
EOF
chmod +x "new/$panel"
fake_service(){
 echo "$*" >> calls
 case "$1" in
  show) if test "${!#}" = mu300-vowifi.service; then echo 12; else echo 11; fi;;
  stop) if test -f stopped; then
   touch rolling
   if test "$scenario" = stale; then echo wrong > proc/11/exe; fi
   if test "$scenario" = stale-ims; then echo wrong > proc/12/exe; fi
  fi
  touch stopped;;
 esac
 return 0
}
if test "$scenario" = full-disk; then
 # Enough for either file alone with the reserve, but not both together.
 stat(){ if test "$1" = -f; then echo '2054 4096'; else command stat "$@"; fi; }
fi
if test "$scenario" = partial; then
 cp(){
  if test -f exhausted || test "$2" = "new/$daemon"; then
   echo partial > "$3"; touch exhausted; return 1
  fi
  command cp "$@"
 }
fi
touch reject
set -- "$PWD" update
`

func TestTargetSpaceAndAtomicRollback(t *testing.T) {
	for _, scenario := range []string{"full-disk", "partial"} {
		t.Run(scenario, func(t *testing.T) {
			dir := t.TempDir()
			out, err := runTransaction(t, dir, scenario, rollbackFixture)
			if err == nil {
				t.Fatal("deployment unexpectedly succeeded")
			}
			if _, err := os.Stat(filepath.Join(dir, "stopped")); (err == nil) != (scenario == "partial") {
				t.Fatalf("wrong preflight result %v %s", err, out)
			}
			if scenario == "partial" {
				if _, err := os.Stat(filepath.Join(dir, "exhausted")); err != nil {
					t.Fatal("copy failure not reached", string(out))
				}
			} else if _, err := os.Stat(filepath.Join(dir, "space-low")); err != nil {
				t.Fatal("missing target filesystem warning", string(out))
			}
			bin := filepath.Join(dir, "live/opt/mu300/bin")
			if tmp, _ := filepath.Glob(filepath.Join(bin, ".u30.*")); len(tmp) != 0 {
				t.Errorf("temporary files left: %v", tmp)
			}
			for name, want := range map[string]string{"u30air-panel": "old-panel", "mu300-ims-go": "old-ims"} {
				got, _ := os.ReadFile(filepath.Join(bin, name))
				if strings.TrimSpace(string(got)) != want {
					t.Errorf("%s not restored: %q %s", name, got, out)
				}
			}
		})
	}
}

func TestIncompleteRollbackWithoutMarker(t *testing.T) {
	bash := os.Getenv("TEST_POSIX_SHELL")
	if bash == "" {
		bash, _ = exec.LookPath("bash")
	}
	if bash == "" {
		t.Skip("no bash")
	}
	launch, _, _ := strings.Cut(launchTransaction("stage", "12345678", "update", ""), "sleep 90")
	launch = strings.NewReplacer("/run/u30ctl-12345678/state", "state", "/bin/bash", "bash").Replace(launch)
	cmd := exec.Command(bash, "-c", "mkdir stage; echo 'exit 6' >stage/apply.sh\n"+launch+"\ncat state")
	cmd.Dir = t.TempDir()
	if out, err := cmd.CombinedOutput(); err != nil || strings.TrimSpace(string(out)) != "incomplete" {
		t.Fatalf("missing incomplete status: %v %s", err, out)
	}
}

func TestRollbackRecoveryChecks(t *testing.T) {
	for _, scenario := range []string{"http", "ims", "stale", "stale-ims", "healthy"} {
		t.Run(scenario, func(t *testing.T) {
			dir := t.TempDir()
			out, err := runTransaction(t, dir, scenario, rollbackFixture)
			_, failed := os.Stat(filepath.Join(dir, "rollback-error"))
			_, done := os.Stat(filepath.Join(dir, "rollback-done"))
			ok := scenario == "healthy"
			if err == nil || (failed == nil) == ok || (done == nil) != ok {
				t.Fatalf("wrong rollback status, done=%v error=%v %s", done == nil, failed == nil, out)
			}
			if ok {
				probes, _ := os.ReadFile(filepath.Join(dir, "probes"))
				if !strings.Contains(string(probes), "http") || !strings.Contains(string(probes), "registered") {
					t.Fatalf("missing recovery checks %q", probes)
				}
			}
		})
	}
}

type untrustedShadow struct {
	ssh.Conn
	attempts atomic.Int32
}

func (s *untrustedShadow) OpenChannel(kind string, _ []byte) (ssh.Channel, <-chan *ssh.Request, error) {
	if kind == "direct-tcpip" {
		s.attempts.Add(1)
	}
	return nil, nil, io.EOF
}

func TestShadowRequiresIdentityBeforeLogin(t *testing.T) {
	conn := &untrustedShadow{}
	d := device{client: &ssh.Client{Conn: conn}}
	if err := d.verifyWeb(t.TempDir(), "18081", false); err == nil || conn.attempts.Load() != 0 {
		t.Fatal("login attempted without a verified shadow unit")
	}
}

func TestShadowListenerOwnership(t *testing.T) {
	bash := os.Getenv("TEST_POSIX_SHELL")
	if bash == "" {
		bash, _ = exec.LookPath("bash")
	}
	if bash == "" {
		t.Skip("no bash")
	}
	for _, scenario := range []string{"match", "other", "shared", "inactive", "permanent", "digest", "pid"} {
		t.Run(scenario, func(t *testing.T) {
			script := `set -eu
mkdir -p proc/123
printf panel > panel
ln panel proc/123/exe
systemctl(){
 test "${!#}" = fixture.service || return 1
 case "$3" in
 MainPID) if test "$scenario" = pid; then echo 0; else echo 123; fi;;
 ActiveState) if test "$scenario" = inactive; then echo failed; else echo active; fi;;
 Transient) if test "$scenario" = permanent; then echo no; else echo yes; fi;;
 *) return 1;;
 esac
}
ss(){
 owner=123
 if test "$scenario" = other; then owner=1234; fi
 echo "LISTEN 0 1 127.0.0.1:18081 0.0.0.0:* users:((\"panel\",pid=$owner,fd=4))"
 if test "$scenario" = shared; then echo "LISTEN 0 1 127.0.0.1:18081 0.0.0.0:* users:((\"other\",pid=55,fd=4))"; fi
}
if test "$scenario" = digest; then echo bad > panel; fi
` + strings.ReplaceAll(shadowIdentity("fixture.service", "panel", digest([]byte("panel"))), "/proc/", "proc/")
			cmd := exec.Command(bash, "-c", script)
			cmd.Dir = t.TempDir()
			cmd.Env = append(os.Environ(), "scenario="+scenario)
			if out, err := cmd.CombinedOutput(); (err == nil) != (scenario == "match") {
				t.Fatalf("identity check %v %s", err, out)
			}
		})
	}
}
