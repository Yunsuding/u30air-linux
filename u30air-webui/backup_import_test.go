package main

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"
)

func TestPanelBackupLimits(t *testing.T) {
	p := panelFixture(t, false)
	token := panelLogin(t, p)
	calls := 0
	commandMock = func(timeout time.Duration, input []byte, name string, args ...string) (string, error) {
		calls++
		if timeout < time.Minute || len(args) != 1 || args[0] != "backup.import" || !strings.Contains(string(input), "fixture-pass") {
			t.Fatal("backup must only be passed via stdin")
		}
		return `{"ok":1,"valid":true,"text":"nothing to change"}`, nil
	}
	large := strings.Repeat("x", 4<<20)
	request := func(method, file, tok string, code int) M {
		t.Helper()
		body, _ := json.Marshal(M{"method": method, "req": M{"file": file, "passphrase": "fixture-pass", "dry_run": true}})
		w := panelRequest(p, "/api/call", string(body), tok, "")
		var r M
		if w.Code != code || json.Unmarshal(w.Body.Bytes(), &r) != nil || strings.Contains(w.Body.String(), "fixture-pass") {
			t.Fatal("unexpected response", w.Code)
		}
		return r
	}
	request("backup.import", large, "", 413)
	request("job.status", large, token, 413)
	p.largeUpload.Lock()
	request("backup.import", large, token, 503)
	p.largeUpload.Unlock()
	request("backup.import", strings.Repeat("\n", 4<<20), token, 413)
	if request("backup.import", large+"x", token, 200)["accepted"] != false {
		t.Fatal("oversized file")
	}
	if !truth(request("backup.import", large, token, 200)["valid"]) || calls != 1 {
		t.Fatal("incorrect import dispatch")
	}
}

func TestPanelBackupJobReplacement(t *testing.T) {
	panelFixture(t, false)
	marker := "/run/mu300-api/job/started"
	setRevision := func(n int64) {
		t.Helper()
		if err := writeAtomic(marker, []byte("100\n"), 0600); err != nil {
			t.Fatal(err)
		}
		when := time.Unix(100, n)
		if err := os.Chtimes(pathFor(marker), when, when); err != nil {
			t.Fatal(err)
		}
	}
	calls := 0
	swap := false
	changeDuringPreview := false
	commandMock = func(_ time.Duration, input []byte, _ string, args ...string) (string, error) {
		calls++
		if args[0] == "job.status" {
			if swap {
				setRevision(300000000)
			}
			return `{"ok":1,"job":{"kind":"backup-import","started":100,"rc":0,"state":"done"}}`, nil
		}
		if strings.Contains(string(input), "expected_job") {
			t.Fatal("panel marker leaked to CLI")
		}
		if strings.Contains(string(input), "dry_run") {
			if changeDuringPreview {
				setRevision(400000000)
			}
			return `{"ok":1,"valid":true}`, nil
		}
		setRevision(200000000)
		return `{"ok":1,"job":"backup-import"}`, nil
	}
	check := func() M { return muAPI("backup.import", M{"file": "fixture", "dry_run": true}) }
	apply := func(preview M) M {
		return muAPI("backup.import", M{"file": "fixture", "expected_job": preview["job_revision"]})
	}
	before := check()
	setRevision(100000000)
	if apply(before)["accepted"] != false || calls != 1 {
		t.Fatal("submitted over a different job")
	}
	start := apply(check())
	status := muAPI("job.status", nil)
	if !truth(start["ok"]) || start["job_revision"] == nil || status["job_revision"] != start["job_revision"] {
		t.Fatal("missing job identity")
	}
	swap = true
	if muAPI("job.status", nil)["job_revision"] != nil {
		t.Fatal("claimed a job replaced during status read")
	}
	swap = false
	if muAPI("job.status", nil)["job_revision"] == start["job_revision"] {
		t.Fatal("accepted a replacement in the same second")
	}
	changeDuringPreview = true
	if check()["accepted"] != false {
		t.Fatal("accepted a job replacement during preview")
	}
}

func TestPanelEngineJobIdentity(t *testing.T) {
	panelFixture(t, false)
	marker := "/run/mu300-api/job/started"
	change := true
	commandMock = func(_ time.Duration, _ []byte, _ string, args ...string) (string, error) {
		if args[0] == "job.status" {
			return `{"ok":1,"job":{"kind":"vpn-engine","started":100,"rc":0,"state":"done"}}`, nil
		}
		if change {
			simTestWrite(t, marker, "100")
		}
		return `{"ok":1,"job":"vpn-engine"}`, nil
	}
	start := muAPI("vpn.engine_install", M{"name": "mihomo"})
	if start["job_revision"] == nil || muAPI("job.status", nil)["job_revision"] != start["job_revision"] {
		t.Fatal(start)
	}
	change = false
	if !truth(muAPI("vpn.engine_install", M{"name": "mihomo"})["needs_confirmation"]) {
		t.Fatal("accepted a stale job")
	}
	when := time.Unix(100, 1)
	if err := os.Chtimes(pathFor(marker), when, when); err != nil {
		t.Fatal(err)
	}
	if muAPI("job.status", nil)["job_revision"] == start["job_revision"] {
		t.Fatal("replaced job matched")
	}
}
