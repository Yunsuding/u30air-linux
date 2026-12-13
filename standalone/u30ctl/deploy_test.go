package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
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
func TestTransactionInTemporaryRoot(t *testing.T) {
	bash := os.Getenv("TEST_POSIX_SHELL")
	if bash == "" {
		bash, _ = exec.LookPath("bash")
	}
	if bash == "" {
		t.Skip("no bash")
	}
	// Execute only a translated transaction. No sudo, systemd, or absolute device paths.
	for _, scenario := range []string{"confirm", "reject", "busy", "changed", "ims-changed", "writing", "legacy-writing"} {
		t.Run(scenario, func(t *testing.T) {
			dir := t.TempDir()
			script := strings.NewReplacer(
				"bin=/opt/mu300/bin/", "bin=$PWD/live/opt/mu300/bin/", "unit=/etc/systemd/system/", "unit=$PWD/live/",
				"/run/u30air-deploy.lock", "$PWD/deploy.lock", "/run/mu300", "$PWD/run",
				"/opt/u30air-webui", "$PWD/live/opt/u30air-webui", "\"/$p\"", "\"$PWD/live/$p\"",
				"systemctl ", "fake_service ", "sleep 1", ":", "sleep 2", ":").Replace(transaction)
			if strings.Contains(script, "\"/$p\"") || strings.Contains(script, "/run/mu300") || strings.Contains(script, "systemctl ") || strings.Contains(script, "sudo ") {
				t.Fatal("untranslated device path")
			}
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
  if test -n "${real_flock:-}"; then
   if flock -n "$PWD/deploy.lock" true; then touch unsafe; fi
   case "$1" in
    stop|start|restart) if flock -n "$PWD/run/euicc.lock" true; then touch unsafe; fi;;
   esac
  fi
  return 0
 }
 mkdir -p live/opt/mu300/bin new/opt/mu300/bin
 echo old > live/opt/mu300/bin/mu300-ims-go
 echo new > new/opt/mu300/bin/mu300-ims-go
 echo opt/mu300/bin/mu300-ims-go > existing
 echo opt/mu300/bin/u30air-panel > missing
 cat existing missing > paths
 tar -czf previous.tar.gz -C live opt/mu300/bin/mu300-ims-go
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
 confirm) touch confirmed;;
 reject) touch reject;;
 changed) echo concurrent > live/opt/mu300/bin/mu300-ims-go;;
 writing) exec 7>>deploy.lock; flock -n 7;;
 legacy-writing) mkdir -p run; exec 7>>run/euicc.lock; flock -n 7;;
 esac
 set -- "$PWD" update
 if test "$scenario" = ims-changed; then
  chmod +x live/opt/mu300/bin/mu300-ims-go
  echo current > live/mu300-vowifi.service
  sums=$(sha256sum live/opt/mu300/bin/mu300-ims-go live/mu300-vowifi.service | cut -d ' ' -f1 | tr -d '\n')
  set -- "$PWD" update "$sums"
  echo concurrent > live/mu300-vowifi.service
 fi
 `
			cmd := exec.Command(bash, "-c", pre+"\n"+script)
			cmd.Dir = dir
			cmd.Env = append(os.Environ(), "scenario="+scenario)
			out, e := cmd.CombinedOutput()
			if (e == nil) != (scenario == "confirm") {
				t.Fatalf("exit %v %s", e, out)
			}
			b, e := os.ReadFile(filepath.Join(dir, "live/opt/mu300/bin/mu300-ims-go"))
			if e != nil {
				t.Fatal(e)
			}
			want := "old"
			if scenario == "confirm" {
				want = "new"
			} else if scenario == "changed" {
				want = "concurrent"
			}
			if strings.TrimSpace(string(b)) != want {
				t.Fatalf("%s want %s", b, want)
			}
			calls, _ := os.ReadFile(filepath.Join(dir, "calls"))
			if _, err := os.Stat(filepath.Join(dir, "unsafe")); !os.IsNotExist(err) {
				t.Fatal("installer lock not held throughout transaction")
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
			if restarts != map[string]int{"confirm": 1, "reject": 2, "busy": 0, "changed": 0}[scenario] {
				t.Fatalf("unexpected restarts %d %s %s", restarts, calls, out)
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
