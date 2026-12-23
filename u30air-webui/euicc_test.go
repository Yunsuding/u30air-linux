package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

const (
	euTestEID = "89012345678901234567890123456789"
	euTestA   = "8901234567890123456"
	euTestB   = "8901234567890123457"
	euAidA    = "A0000005591010FFFFFFFF8900000100"
	euAidB    = "A0000005591010FFFFFFFF8900050500"
)

func simSandbox(t *testing.T) {
	t.Helper()
	oldRoot, oldRun, oldEnvMock, oldOpen := testRoot, commandMock, commandEnvMock, euOpen
	testRoot = t.TempDir()
	commandEnvMock = nil
	oldCache, oldAt, oldJob, oldOp := euState.view, euState.at, euState.job, euState.op
	oldGen, oldRef, oldDisk := euState.gen, euState.refreshing, euState.diskInfo
	oldAccepted, oldRequest := euState.accepted, euState.request
	euState.accepted = nil
	euState.view = [3]M{}
	euState.at = [3]time.Time{}
	euState.gen = [3]uint64{}
	euState.refreshing = [3]bool{}
	euState.diskInfo = [3]os.FileInfo{}
	euState.job = M{"running": false, "phase": "idle"}
	euState.op = M{"id": "", "running": false, "phase": "idle", "msg": "", "apdu_count": 0, "ok": nil, "error": "", "logs": []string{}}
	oldLive, oldFlash := simState.live, simState.flash
	simState.live = M{"phase": "idle", "running": false}
	simState.flash = M{"phase": "idle", "running": false}
	simClearTraffic()
	t.Cleanup(func() {
		euState.swrWG.Wait()
		testRoot, commandMock, commandEnvMock, euOpen = oldRoot, oldRun, oldEnvMock, oldOpen
		euState.view, euState.at, euState.job, euState.op = oldCache, oldAt, oldJob, oldOp
		euState.gen, euState.refreshing, euState.diskInfo = oldGen, oldRef, oldDisk
		euState.accepted, euState.request = oldAccepted, oldRequest
		simState.live, simState.flash = oldLive, oldFlash
		simClearTraffic()
	})
	simTestWrite(t, "/run/mu300/sim-slot", "0\n")
	commandMock = func(_ time.Duration, _ []byte, bin string, a ...string) (string, error) {
		if bin == "systemctl" && len(a) > 0 && a[0] == "is-active" {
			return "inactive", errors.New("inactive")
		}
		return "", fmt.Errorf("unexpected command %s", bin)
	}
}

func simTestWrite(t *testing.T, p, data string) {
	t.Helper()
	if e := writeAtomic(p, []byte(data), 0600); e != nil {
		t.Fatal(e)
	}
}

type euScript struct {
	t             *testing.T
	steps         []M
	commands      []string
	closed        int
	frames        int
	downloadProxy string
	noReset       bool
}

func (s *euScript) run(_ int, args ...string) M {
	s.t.Helper()
	s.commands = append(s.commands, strings.Join(args, " "))
	if len(s.steps) == 0 {
		s.t.Fatalf("unexpected non-scripted command %q", s.commands)
	}
	r := s.steps[0]
	s.steps = s.steps[1:]
	return r
}
func (s *euScript) close()                        { s.closed++ }
func (s *euScript) apduCount() int                { return s.frames }
func (s *euScript) setDownloadProxy(proxy string) { s.downloadProxy = proxy }
func euMock(t *testing.T, steps ...M) *euScript {
	s := &euScript{t: t, steps: steps}
	euOpen = func(slot int, p euProgress, noReset bool) (euSession, error) {
		s.noReset = noReset
		return s, nil
	}
	return s
}
func euChip() M { return M{"ok": 1, "data": M{"eidValue": euTestEID}} }
func euRows(rows ...M) M {
	data := make([]any, len(rows))
	for i, r := range rows {
		data[i] = r
	}
	return M{"ok": 1, "data": data}
}
func euActiveRow() M { return M{"iccid": euTestA, "isdpAid": euAidA, "profileState": "enabled"} }
func euIdleRow() M   { return M{"iccid": euTestB, "isdpAid": euAidB, "profileState": "disabled"} }
func TestEUParseAndMissingIDs(t *testing.T) {
	simSandbox(t)
	code := "LPA:1$test.invalid$private$$1"
	if r := simAPI("euicc.parse_lpa", M{"activation_code": code}); r["confirmation_required"] != true || truth(r["ok"]) {
		t.Fatal(r)
	}
	r := euParse(M{"activation_code": code, "confirmation_code": "123"})
	if r["lpa_str"] != code || r["matching_id"] != "private" {
		t.Fatal(r)
	}
	for _, q := range []M{{"slot": 3}, {"slot": 1.2}, {"slot": true}, {"eid": "bad"}} {
		if truth(simAPI("euicc.enable", q)["ok"]) {
			t.Fatal("invalid slot or EID accepted")
		}
	}
	if truth(euParse(M{"activation_code": "LPA:1$bad host$x"})["ok"]) {
		t.Fatal("invalid domain accepted")
	}
	for _, x := range []M{euRows(euActiveRow(), euActiveRow()), euRows(M{"iccid": euTestA}), {"ok": 1, "data": nil}} {
		if _, ok := euProfiles(x); ok {
			t.Fatal("duplicate, incomplete or unknown list accepted")
		}
	}
}
func TestEUOverviewPartialIsNeverCached(t *testing.T) {
	simSandbox(t)
	s := euMock(t, euChip(), failure("timeout"), euRows(), euChip(), euRows(euIdleRow(), euActiveRow()), euRows())
	r := simAPI("euicc.overview", M{})
	if r["partial"] != true || r["profiles_ok"] != false || obj(r["chip"])["installed_count"] != nil {
		t.Fatal(r)
	}
	r = simAPI("euicc.overview", M{})
	if r["partial"] != false || obj(arr(r["profiles"])[0])["iccid"] != euTestA || r["active_data_slot"] != 1 {
		t.Fatal(r)
	}
	if !truth(simAPI("euicc.overview", M{})["ok"]) || s.closed != 2 || len(s.commands) != 6 {
		t.Fatal("bad lease/cache behavior")
	}
}
func TestEUProfileWrongTargetAndUnknownState(t *testing.T) {
	simSandbox(t)
	list := euRows(euActiveRow(), euIdleRow())
	for _, verb := range []string{"enable", "disable", "delete"} {
		s := euMock(t, euChip(), list)
		r := simAPI("euicc."+verb, M{"slot": 2, "iccid": euTestA, "isdp_aid": euAidB, "auto_notify": false})
		if truth(r["ok"]) || s.closed != 1 || !slices.Equal(s.commands, []string{"chip info", "profile list"}) {
			t.Fatalf("%s %#v %v", verb, r, s.commands)
		}
	}
	s := euMock(t, euChip())
	if truth(simAPI("euicc.delete", M{"iccid": euTestA, "eid": strings.Repeat("2", 32)})["ok"]) || len(s.commands) != 1 {
		t.Fatal("EID mismatch allowed")
	}
	s = euMock(t, euChip(), list, failure("timeout"), euChip(), list)
	r := simAPI("euicc.enable", M{"iccid": euTestB, "auto_notify": false})
	if r["needs_confirmation"] != true || len(s.commands) != 5 || s.closed != 1 {
		t.Fatal("ambiguous write replayed", s.commands, r)
	}
	if !simChangeLock.TryLock() {
		t.Fatal("operation lock leaked")
	}
	simChangeLock.Unlock()
}
func TestEUActiveSlotAndPostDeleteReadback(t *testing.T) {
	simSandbox(t)
	euCachePut(1, M{"ok": 1, "profiles_ok": true, "profiles": []any{M{"iccid": euTestA, "enabled": false}}})
	s := euMock(t, euChip(), euRows(euActiveRow()))
	r := simAPI("euicc.delete", M{"slot": 1, "iccid": euTestA, "auto_notify": false})
	if truth(r["ok"]) || len(s.commands) != 2 {
		t.Fatal("stale cache permitted active-slot disable")
	}
	s = euMock(t, euChip(), euRows(euIdleRow()), M{"ok": 1}, euChip(), failure("read"))
	r = euProfileChange(s, 2, "delete", M{"iccid": euTestB, "auto_notify": false})
	if truth(r["ok"]) || !truth(r["needs_confirmation"]) {
		t.Fatal("unknown list interpreted as deletion", r)
	}
	s = euMock(t, euChip(), euRows(euIdleRow()), failure("timeout"), euChip(), euRows())
	r = euProfileChange(s, 2, "delete", M{"iccid": euTestB, "auto_notify": false})
	if !truth(r["ok"]) || len(s.commands) != 5 {
		t.Fatal("verified deletion replayed")
	}
}
func TestEUOneRetryOnlyAfterKnownCompatibilityRefusal(t *testing.T) {
	simSandbox(t)
	p := euProfile{euTestB, euAidB, "disabled"}
	enabled := euIdleRow()
	enabled["profileState"] = "enabled"
	s := euMock(t, failure("es10c_enable_profile: refresh refused"), euChip(), euRows(euIdleRow()), M{"ok": 1}, euChip(), euRows(enabled))
	if r := euWrite(s, 2, euTestEID, p, "enable"); !truth(r["ok"]) || len(s.commands) != 6 || !strings.HasSuffix(s.commands[3], " 0") {
		t.Fatal(s.commands, r)
	}
	s = euMock(t, failure("policy rejected"), euChip(), euRows(euIdleRow()))
	if truth(euWrite(s, 2, euTestEID, p, "enable")["ok"]) || len(s.commands) != 3 {
		t.Fatal("policy rejection retried")
	}
}
func TestEUNotificationScopeAndVerification(t *testing.T) {
	simSandbox(t)
	prev := M{"seqNumber": 1, "profileManagementOperation": "install", "iccid": euTestA}
	target := M{"seqNumber": 2, "profileManagementOperation": "install", "iccid": euTestB}
	other := M{"seqNumber": 3, "profileManagementOperation": "delete", "iccid": euTestB}
	s := euMock(t, euRows(prev, target, other), euChip(), M{"ok": 1}, euRows(prev, other))
	r := euSync(s, map[int]M{1: prev}, euTestB, euTestEID, []string{"install"}, "2")
	if r["processed"] != 1 || s.commands[2] != "notification process -r 2" {
		t.Fatal(s.commands, r)
	}
	s = euMock(t, euChip(), euRows(target), M{"ok": 1}, euChip(), euRows(target))
	if truth(euNotify(s, M{"seq": 2}, false)["ok"]) {
		t.Fatal("uncleared notification reported removed")
	}
	s = euMock(t, euChip(), euRows(M{"seqNumber": 0}))
	if truth(euNotify(s, M{"seq": 0}, true)["ok"]) || len(s.commands) != 2 {
		t.Fatal("sequence 0 was processed indiscriminately")
	}
}
func TestEUDownloadPreflightRejection(t *testing.T) {
	simSandbox(t)
	simChangeLock.Lock()
	defer simChangeLock.Unlock()
	for _, q := range []M{
		{"slot": 3}, {"eid": "invalid"}, {"operation_id": "invalid"}, {},
		{"activation_code": "LPA:1$test.invalid$fixture$$1"},
		{"smdp": "test.invalid"}, // SIM operation lock held
	} {
		r := simAPI("euicc.download", q)
		if truth(r["ok"]) || r["accepted"] != false || truth(r["needs_confirmation"]) || r["download"] != nil {
			t.Fatal("download preflight rejection did not signal non-acceptance")
		}
		if q["activation_code"] != nil && !truth(r["confirmation_required"]) {
			t.Fatal("missing confirmation code hint")
		}
	}
}

func TestEUDeployBusyRejectsBeforeReservation(t *testing.T) {
	simSandbox(t)
	old := euLockDeploy
	defer func() { euLockDeploy = old }()
	euLockDeploy = func(path string) (func(), error) {
		if path != pathFor("/run/u30air-deploy.lock") {
			t.Fatalf("unexpected installer lock %s", path)
		}
		return nil, errors.New("deploying")
	}
	q := M{"operation_id": strings.Repeat("d", 32), "slot": 2, "smdp": "test.invalid"}
	for _, action := range []string{"download", "enable", "disable", "delete", "sim_reset", "nickname", "notif_process", "notif_remove", "set_smdp"} {
		r := simAPI("euicc."+action, q)
		if truth(r["ok"]) || r["error"] != "deploying" || action == "download" && r["accepted"] != false {
			t.Fatal(action, r)
		}
	}
	if truth(simAPI("euicc.download_status", q)["ok"]) || len(euState.accepted) != 0 {
		t.Fatal("deployment claimed an operation ID")
	}
	probe := euMock(t, failure("芯片无响应"))
	view := simAPI("euicc.overview", M{"slot": 2, "force": true})
	if view["error"] != "deploying" || len(probe.commands) != 1 {
		t.Fatal("automatic reset bypassed the installer lock", view)
	}
	euLockDeploy = old
	s := euMock(t, euChip(), failure("fixture failure"))
	euStartDownload(2, q, false)
	if s.closed != 1 {
		t.Fatal("rejected request left a stale write lock or reserved the operation ID")
	}
}

func TestEUDownloadOperationIdentity(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, "/run/mu300/sim-slot", "1") // SIM 2 carries data while writing SIM 1.
	id, other := strings.Repeat("a", 32), strings.Repeat("b", 32)
	q := M{"operation_id": id, "slot": 1, "activation_code": "LPA:1$test.invalid$private", "confirmation_code": "fixture-secret", "auto_notify": false}
	status := func(query M) M { return simAPI("euicc.download_status", query) }
	unknown := func(r M) {
		t.Helper()
		if truth(r["ok"]) || !truth(r["needs_confirmation"]) || r["download"] != nil || r["accepted"] == false {
			t.Fatal("a missing or mismatched job must not return the latest result")
		}
	}
	unknown(status(M{"operation_id": id}))
	for _, invalid := range []any{nil, "", true, "abc", strings.ToUpper(id), " " + id, id + "a"} {
		bad := maps.Clone(q)
		bad["operation_id"] = invalid
		if truth(status(bad)["ok"]) || truth(simAPI("euicc.download", bad)["ok"]) {
			t.Fatal("malformed operation ID accepted")
		}
	}
	s := euMock(t, euChip(), euRows(euActiveRow()), M{"ok": 1}, euChip(), euRows(euActiveRow(), euIdleRow()))
	if !truth(euStartDownload(1, q, false)["ok"]) || len(s.commands) != 5 {
		t.Fatal("fixture download failed")
	}
	replay := simAPI("euicc.download", q)
	if replay["started"] != false {
		t.Fatal("duplicate submission started another download")
	}
	for _, r := range []M{replay, status(nil), status(M{"operation_id": id}), status(M{"operation_id": id, "slot": 1})} {
		d := obj(r["download"])
		if !truth(r["ok"]) || !truth(d["ok"]) || d["slot"] != 1 || d["operation_id"] != id || d["phase"] != "done" {
			t.Fatal("wrong completed job returned")
		}
		for _, private := range []string{"private", "fixture-secret", euTestEID, euTestB} {
			if bytes.Contains(commJSON(r), []byte(private)) {
				t.Fatal("download secrets or raw identifiers in status")
			}
		}
	}
	unknown(status(M{"operation_id": id, "slot": 2}))
	unknown(status(M{"operation_id": other}))
	conflict := maps.Clone(q)
	conflict["confirmation_code"] = "changed"
	unknown(simAPI("euicc.download", conflict))
	if s.closed != 1 || len(s.commands) != 5 {
		t.Fatal("operation was replayed")
	}
	next := maps.Clone(q)
	next["operation_id"] = other
	s = euMock(t, euChip(), failure("read failed"))
	euStartDownload(1, next, false)
	unknown(status(M{"operation_id": id}))
	unknown(simAPI("euicc.download", q))
	if obj(status(nil)["download"])["operation_id"] != other || s.closed != 1 || len(s.commands) != 2 {
		t.Fatal("superseded operation replayed or replaced the current job")
	}
}

func TestEUDownloadConcurrentRetry(t *testing.T) {
	simSandbox(t)
	old := euLockDeploy
	defer func() { euLockDeploy = old }()
	released := make(chan struct{})
	euLockDeploy = func(path string) (func(), error) {
		return func() { close(released) }, nil
	}
	id := strings.Repeat("c", 32)
	q := M{"operation_id": id, "slot": 2, "smdp": "test.invalid"}
	hold := make(chan struct{})
	euOpen = func(int, euProgress, bool) (euSession, error) {
		<-hold
		return nil, errors.New("fixture unavailable")
	}
	defer func() {
		close(hold)
		simChangeLock.Lock() // Wait for the background worker before resetting the sandbox.
		simChangeLock.Unlock()
		select {
		case <-released:
		default:
			t.Error("background failure left the installer lock held")
		}
	}()
	start := simAPI("euicc.download", q)
	select {
	case <-released:
		t.Fatal("installer lock released before the background write completed")
	default:
	}
	again := simAPI("euicc.download", q)
	if start["accepted"] != true || again["accepted"] != true || start["started"] != true || again["started"] != false {
		t.Fatal("running operation was not deduplicated")
	}
	for _, r := range []M{start, again, simAPI("euicc.download_status", q)} {
		d := obj(r["download"])
		if !truth(r["ok"]) || !truth(d["running"]) || d["slot"] != 2 || d["operation_id"] != id {
			t.Fatal("running task lost its operation ID")
		}
	}
}

func TestEUDownloadUnknownNeverReplaysOrEnables(t *testing.T) {
	simSandbox(t)
	q := M{"activation_code": "LPA:1$test.invalid$private", "nickname": "fixture", "auto_enable": true, "auto_notify": false}
	s := euMock(t, euChip(), euRows(euActiveRow()), failure("timed out"), euChip(), euRows(euActiveRow(), euIdleRow()))
	r := euStartDownload(2, q, false)
	status := obj(simAPI("euicc.download_status", nil)["download"])
	out, _ := json.Marshal(status)
	if !truth(r["needs_confirmation"]) || status["phase"] != "unconfirmed" || strings.Contains(string(out), "private") || s.closed != 1 || len(s.commands) != 5 {
		t.Fatal(status, s.commands)
	}
	if r := euStartDownload(2, q, false); r["accepted"] != false || r["pending_slot"] != 2 || len(s.commands) != 5 {
		t.Fatal("legacy request superseded an unresolved download", r)
	}
	if !truth(euAcknowledge(str(status["operation_id"]), 2)["ok"]) {
		t.Fatal("could not confirm legacy task")
	}
	s = euMock(t, euChip(), failure("cannot list"))
	if truth(euStartDownload(2, q, false)["ok"]) || len(s.commands) != 2 {
		t.Fatal("activation code submitted before identity check")
	}
	s = euMock(t, euChip(), euRows(euActiveRow()), M{"ok": 1, "data": M{"iccid": euTestA}}, euChip(), euRows(euActiveRow(), euIdleRow()))
	if !truth(euStartDownload(2, q, false)["needs_confirmation"]) || len(s.commands) != 5 {
		t.Fatal("wrong downloaded identity accepted")
	}
}
func TestEUDownloadAndActivationAreIndependent(t *testing.T) {
	simSandbox(t)
	q := M{"activation_code": "LPA:1$test.invalid$private", "auto_enable": true, "auto_notify": false}
	s := euMock(t, euChip(), euRows(), M{"ok": 1}, euChip(), euRows(euIdleRow()))
	commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) { return "active", nil }
	r := euStartDownload(2, q, false)
	if !truth(r["ok"]) || r["new_iccid"] != euTestB || truth(obj(r["enable_result"])["ok"]) || r["warning"] == "" || len(s.commands) != 5 {
		t.Fatal(r, s.commands)
	}
}
func TestEUVoiceGuardAndRecovery(t *testing.T) {
	simSandbox(t)
	if e := saveJSON(voState, M{"pid": 123, "active_call": M{"state": "ringing"}}); e != nil {
		t.Fatal(e)
	}
	if e := os.MkdirAll(pathFor("/proc/123"), 0700); e != nil {
		t.Fatal(e)
	}
	s := euMock(t)
	if truth(simAPI("euicc.enable", M{"iccid": euTestB})["ok"]) || len(s.commands) > 0 {
		t.Fatal("interrupted a live call")
	}
	_ = simRemove(voState)
	var actions []string
	commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) {
		if name == "systemctl" {
			actions = append(actions, args[0])
			return "active", nil
		}
		return "", errors.New("unexpected command")
	}
	s = euMock(t, euChip(), failure("unknown list"))
	r := simAPI("euicc.enable", M{"iccid": euTestB, "auto_notify": false})
	if truth(r["ok"]) || r["vowifi_restored"] != true || !slices.Equal(actions, []string{"is-active", "stop", "start"}) || s.closed != 1 {
		t.Fatal(actions, r)
	}
}

type euPipe struct {
	r *strings.Reader
	w bytes.Buffer
}

func (p *euPipe) Read(b []byte) (int, error)  { return p.r.Read(b) }
func (p *euPipe) Write(b []byte) (int, error) { return p.w.Write(b) }
func TestEUBridgeProtocol(t *testing.T) {
	var calls []string
	b := &euBridge{send: func(cmd string, _ int) (string, error) {
		calls = append(calls, cmd)
		switch {
		case strings.HasPrefix(cmd, "AT+CCHO="):
			return "+CCHO: 2\nOK", nil
		case strings.HasPrefix(cmd, "AT+CGLA="):
			return "+CGLA: 4,\"9000\"\nOK", nil
		}
		return "OK", nil
	}}
	p := &euPipe{r: strings.NewReader("AT+CCHC=1\r\nAT+CCHO=\"" + euAidA + "\"\rAT+CGLA=3,4,\"0000\"\nAT+CGLA=2,4,\"00ca\"\r\nAT+CCHC=2\r")}
	b.serve(p)
	if len(calls) != 3 || calls[1] != `AT+CGLA=2,4,"00CA"` || calls[2] != "AT+CCHC=2" || len(b.channels) != 0 || b.count.Load() != 1 ||
		!strings.Contains(p.w.String(), "ERROR\r\n+CGLA: 4,\"9000\"") {
		t.Fatal(calls, p.w.String())
	}
}
func TestEULPAFragmentedOutput(t *testing.T) {
	var steps []string
	b := &euBridge{progress: func(key, msg string, n int) { steps = append(steps, key) }}
	w := euLPAOutput{bridge: b}
	raw := "invalid\n" + `{"type":"progress","payload":{"message":"es10x_init"}}` + "\r\n" + `{"type":"lpa","payload":{"code":0,"data":[]}}` + "\n"
	for i := range []byte(raw) {
		_, _ = w.Write([]byte{raw[i]})
	}
	if !slices.Equal(steps, []string{"es10x_init"}) || !maps.Equal(M{"code": w.result["code"]}, M{"code": float64(0)}) {
		t.Fatal(w.result, steps)
	}
}

func TestEUCacheDiskReloadAndCLIInvalidation(t *testing.T) {
	simSandbox(t)
	s := euMock(t,
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
	)
	r1 := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if !truth(r1["ok"]) || r1["cached"] != false || r1["stale"] != false || r1["refreshing"] != false || len(s.commands) != 3 {
		t.Fatalf("expected cold miss, got %#v cmds=%d", r1, len(s.commands))
	}
	fi, err := os.Stat(pathFor(euCachePath(2)))
	if err != nil {
		t.Fatalf("missing tmpfs cache file: %v", err)
	}
	if runtime.GOOS != "windows" && fi.Mode().Perm() != 0600 {
		t.Fatalf("expected 0600 cache file, got %v", fi.Mode().Perm())
	}

	r2 := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if r2["cached"] != true || r2["stale"] != false || r2["refreshing"] != false || len(s.commands) != 3 || r2["cached_at"] != r1["cached_at"] {
		t.Fatalf("expected memory cache hit, got %#v cmds=%d", r2, len(s.commands))
	}

	// Simulate daemon restart while shared tmpfs snapshot remains on disk.
	euState.Lock()
	euState.view[2] = nil
	euState.at[2] = time.Time{}
	euState.diskInfo[2] = nil
	euState.Unlock()

	r3 := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if r3["cached"] != true || len(s.commands) != 3 || len(arr(r3["profiles"])) != 2 || r3["slot"] != 2 {
		t.Fatalf("expected disk cache reload without lpac calls, got %#v cmds=%d", r3, len(s.commands))
	}

	// Simulate external CLI (mu300-euicc) mutation removing tmpfs cache file.
	if err := os.Remove(pathFor(euCachePath(2))); err != nil {
		t.Fatal(err)
	}
	r4 := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if r4["cached"] != false || len(s.commands) != 6 {
		t.Fatalf("expected re-read after CLI cache removal, got cached=%v cmds=%d", r4["cached"], len(s.commands))
	}

	// Manual force=true must bypass fresh cache.
	r5 := simAPI("euicc.overview", M{"slot": 2, "force": true})
	if r5["cached"] != false || len(s.commands) != 9 {
		t.Fatalf("expected force bypass, got cached=%v cmds=%d", r5["cached"], len(s.commands))
	}
}

func TestEUCacheDynamicOverlayAndInvalidationHooks(t *testing.T) {
	simSandbox(t)
	s := euMock(t,
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
	)
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	commandMock = func(_ time.Duration, _ []byte, bin string, _ ...string) (string, error) {
		if bin == simATBin {
			return "+CPIN: READY\nOK", nil
		}
		return `{"ok":1}`, nil
	}

	_ = simAPI("euicc.overview", M{"slot": 2})
	if len(s.commands) != 3 {
		t.Fatalf("expected 3 cmds, got %d", len(s.commands))
	}

	// 1. Dynamic sim.card_save nickname + phone overlay requires zero lpac calls.
	if r := simAPI("sim.card_save", M{"iccid": euTestA, "nickname": "工作副号", "phone": "+447700900111"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	r := simAPI("euicc.overview", M{"slot": 2})
	first := obj(arr(r["profiles"])[0])
	if r["cached"] != true || len(s.commands) != 3 || first["nickname"] != "工作副号" || first["phone"] != "+447700900111" {
		t.Fatalf("expected live metadata overlay on cached response, got first=%#v cached=%v cmds=%d", first, r["cached"], len(s.commands))
	}

	// 2. sim.probe_slot must invalidate slot 2 cache.
	if p := simAPI("sim.probe_slot", M{"slot": 2, "power_sim": false, "check_euicc": false}); !truth(p["ok"]) {
		t.Fatal(p)
	}
	if euCacheGet(2) != nil {
		t.Fatal("sim.probe_slot left stale slot 2 cache")
	}
	_ = simAPI("euicc.overview", M{"slot": 2})
	if len(s.commands) != 6 {
		t.Fatalf("expected re-read after sim.probe_slot, cmds=%d", len(s.commands))
	}

	// 3. at.send must invalidate slot 2 cache.
	_ = muAPI("at.send", M{"slot": 2, "cmd": "AT"})
	if euCacheGet(2) != nil {
		t.Fatal("at.send left stale slot 2 cache")
	}
	_ = simAPI("euicc.overview", M{"slot": 2})
	if len(s.commands) != 9 {
		t.Fatalf("expected re-read after at.send, cmds=%d", len(s.commands))
	}

	// 4. backup.import (non-dry-run) must invalidate caches.
	simTestWrite(t, "/run/mu300-api/job/started", "1\n")
	commandMock = func(_ time.Duration, _ []byte, bin string, _ ...string) (string, error) {
		if bin == simATBin {
			return "+CPIN: READY\nOK", nil
		}
		if err := writeAtomic("/run/mu300-api/job/started", []byte("2\n"), 0600); err != nil {
			return "", err
		}
		// Both writes can land in one filesystem timestamp tick; real jobs are far apart.
		later := time.Now().Add(time.Second)
		if err := os.Chtimes(pathFor("/run/mu300-api/job/started"), later, later); err != nil {
			return "", err
		}
		return `{"ok":1,"job":"backup-import"}`, nil
	}
	_ = muAPI("backup.import", M{"file": "fixture"})
	if euCacheGet(2) != nil {
		t.Fatal("backup.import left stale slot 2 cache")
	}
	_ = simAPI("euicc.overview", M{"slot": 2})
	if len(s.commands) != 12 {
		t.Fatalf("expected re-read after backup.import, cmds=%d", len(s.commands))
	}

	// 5. Live single-line VoWiFi iccid_masked mismatch auto-invalidates cache.
	simTestWrite(t, "/proc/4321", "")
	commFixture(t, voState, M{"pid": 4321, "slot": 2, "state": "registered", "iccid_masked": simMaskICCID(euTestB)})
	r2 := simAPI("euicc.overview", M{"slot": 2})
	if r2["cached"] != false || len(s.commands) != 15 {
		t.Fatalf("expected cache self-heal on VoWiFi line mismatch, got cached=%v cmds=%d", r2["cached"], len(s.commands))
	}
}

func TestEUCacheSWRAndGenerationGuard(t *testing.T) {
	simSandbox(t)
	s := euMock(t,
		euChip(), euRows(euActiveRow()), euRows(),
		euChip(), euRows(euActiveRow(), euIdleRow()), euRows(),
	)
	_ = simAPI("euicc.overview", M{"slot": 2})
	if len(s.commands) != 3 {
		t.Fatal(len(s.commands))
	}

	// Backdate both memory and disk beyond fresh TTL (10m) but within stale TTL (24h).
	past := time.Now().Add(-15 * time.Minute)
	euState.Lock()
	euState.at[2] = past
	euState.Unlock()

	staleResp := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if staleResp["cached"] != true || staleResp["stale"] != true || staleResp["refreshing"] != true || len(arr(staleResp["profiles"])) != 1 {
		t.Fatalf("expected immediate stale SWR response with refreshing=true, got %#v", staleResp)
	}
	euState.swrWG.Wait()
	if len(s.commands) != 6 {
		t.Fatalf("expected background SWR to run 3 commands, got %d", len(s.commands))
	}
	freshResp := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if freshResp["cached"] != true || freshResp["stale"] != false || freshResp["refreshing"] != false || len(arr(freshResp["profiles"])) != 2 {
		t.Fatalf("expected refreshed 2-profile cache after SWR, got %#v", freshResp)
	}

	// Generation guard must discard SWR result if cache was invalidated mid-flight.
	euState.Lock()
	euState.at[2] = time.Now().Add(-15 * time.Minute)
	euState.Unlock()
	entered := make(chan struct{})
	proceed := make(chan struct{})
	s2 := &euScript{t: t, steps: []M{euChip(), euRows(euActiveRow(), euIdleRow()), euRows()}}
	euOpen = func(slot int, _ euProgress, noReset bool) (euSession, error) {
		if !noReset {
			t.Error("SWR must always pass noReset=true")
		}
		close(entered)
		<-proceed
		return s2, nil
	}
	swrResp := simAPI("euicc.overview", M{"slot": 2, "force": false})
	if swrResp["refreshing"] != true {
		t.Fatalf("expected SWR started, got %#v", swrResp)
	}
	<-entered
	euCachePut(2, nil)
	close(proceed)
	euState.swrWG.Wait()
	if euCacheGet(2) != nil {
		t.Fatal("stale SWR overwritten an invalidated generation")
	}
}

func TestEUCacheQuietStandbyVsMultiBypass(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, standbyMode, "1")
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	orig := voQuietOpen
	t.Cleanup(func() { voQuietOpen = orig })
	script := &euScript{t: t, steps: []M{
		euChip(), euRows(euActiveRow()), euRows(),
		euChip(), euRows(euActiveRow()), euRows(),
		euChip(), euRows(euActiveRow()), euRows(),
	}}
	voQuietOpen = func(slot int) (euSession, error) { return script, nil }

	r1 := simAPI("euicc.overview", M{"slot": 2})
	r2 := simAPI("euicc.overview", M{"slot": 2})
	if r1["cached"] != false || r2["cached"] != true || len(script.commands) != 3 {
		t.Fatalf("standby overview should use cache on repeat read: r1=%v r2=%v cmds=%d", r1["cached"], r2["cached"], len(script.commands))
	}

	// voPending must bypass cache.
	commFixture(t, voPendingSwitch, M{"version": 1, "slot": 2})
	r3 := simAPI("euicc.overview", M{"slot": 2})
	if r3["cached"] != false || len(script.commands) != 6 {
		t.Fatalf("voPending must bypass cache: r3=%v cmds=%d", r3["cached"], len(script.commands))
	}
	_ = os.Remove(pathFor(voPendingSwitch))

	// Live multi-profile lines must bypass cache.
	simTestWrite(t, "/proc/4322", "")
	commFixture(t, voState, M{"pid": 4322, "slot": 2, "state": "registered", "lines": []M{{"line_id": voLineID(euTestA)}}})
	r4 := simAPI("euicc.overview", M{"slot": 2})
	if r4["cached"] != false || len(script.commands) != 9 {
		t.Fatalf("live multi lines must bypass cache: r4=%v cmds=%d", r4["cached"], len(script.commands))
	}
}

func TestEUChangeOverviewMetadataAndAutoStartDisabledHint(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	commFixture(t, voConf, M{
		"slot":                 2,
		"auto_start_on_switch": false,
		"card_policies": M{
			euTestB: M{"preset": "voxi_uk", "auto_start_on_switch": false},
		},
	})
	disabledA := M{"iccid": euTestA, "isdpAid": euAidA, "profileState": "disabled"}
	enabledB := M{"iccid": euTestB, "isdpAid": euAidB, "profileState": "enabled"}
	disabledB := M{"iccid": euTestB, "isdpAid": euAidB, "profileState": "disabled"}

	var actions []string
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		switch bin {
		case "systemctl":
			actions = append(actions, args[0])
			if args[0] == "is-active" {
				return "active", nil
			}
			return "", nil
		case simATBin:
			return "+CPIN: READY\nOK", nil
		}
		return "", fmt.Errorf("unexpected command %s", bin)
	}

	euMock(t,
		euChip(), euRows(euActiveRow(), euIdleRow()), M{"ok": 1}, euChip(), euRows(disabledA, enabledB),
		euChip(), euRows(disabledA, enabledB), euRows(),
	)
	enRes := simAPI("euicc.enable", M{"slot": 2, "iccid": euTestB, "isdp_aid": euAidB, "auto_notify": false})
	if !truth(enRes["ok"]) || enRes["vowifi_auto_start_disabled"] != true || enRes["vowifi_quiesced"] != true || truth(enRes["vowifi_auto_started"]) {
		t.Fatalf("expected vowifi_auto_start_disabled + vowifi_quiesced without auto start, got %#v", enRes)
	}
	if slices.Contains(actions, "start") {
		t.Fatalf("systemctl start must not run when auto_start_on_switch is false, got %v", actions)
	}
	enOv := obj(enRes["overview"])
	if !truth(enOv["ok"]) || enOv["cached"] != false || num(enOv["cached_at"], 0) <= 0 || enOv["download"] == nil || enOv["download_proxies"] == nil {
		t.Fatalf("enable overview missing cache/workspace metadata: %#v", enOv)
	}

	actions = nil
	euMock(t,
		euChip(), euRows(disabledA, enabledB), M{"ok": 1}, euChip(), euRows(disabledA, disabledB),
		euChip(), euRows(disabledA, disabledB), euRows(),
	)
	disRes := simAPI("euicc.disable", M{"slot": 2, "iccid": euTestB, "isdp_aid": euAidB, "auto_notify": false})
	if !truth(disRes["ok"]) || disRes["vowifi_quiesced"] != true || disRes["vowifi_auto_start_disabled"] != nil {
		t.Fatalf("expected vowifi_quiesced without auto_start_disabled on disable, got %#v", disRes)
	}
	disOv := obj(disRes["overview"])
	if !truth(disOv["ok"]) || disOv["cached"] != false || num(disOv["cached_at"], 0) <= 0 || disOv["download"] == nil || disOv["download_proxies"] == nil {
		t.Fatalf("disable overview missing cache/workspace metadata: %#v", disOv)
	}
}

func TestEUOpStatusProgressTracking(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	commFixture(t, voConf, M{
		"slot":                 2,
		"auto_start_on_switch": false,
		"card_policies": M{
			euTestB: M{"preset": "voxi_uk", "auto_start_on_switch": false},
		},
	})
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		switch bin {
		case "systemctl":
			if args[0] == "is-active" {
				return "inactive", errors.New("inactive")
			}
			return "", nil
		case simATBin:
			return "+CPIN: READY\nOK", nil
		}
		return "", fmt.Errorf("unexpected command %s", bin)
	}

	unknown := simAPI("euicc.op_status", M{"slot": 2, "op_id": "deadbeef12345678"})
	if !truth(unknown["ok"]) || unknown["matched"] != false {
		t.Fatalf("expected ok=1 matched=false for unknown op_id, got %#v", unknown)
	}
	invalid := simAPI("euicc.op_status", M{"slot": 2, "op_id": "bad!id"})
	if truth(invalid["ok"]) {
		t.Fatalf("expected invalid op_id failure, got %#v", invalid)
	}

	opID := "abcd1234ef567890"
	disabledA := M{"iccid": euTestA, "isdpAid": euAidA, "profileState": "disabled"}
	enabledB := M{"iccid": euTestB, "isdpAid": euAidB, "profileState": "enabled"}
	s := &euScript{
		t: t,
		steps: []M{
			euChip(), euRows(euActiveRow(), euIdleRow()), M{"ok": 1}, euChip(), euRows(disabledA, enabledB),
			euChip(), euRows(disabledA, enabledB), euRows(),
		},
	}
	firstOpen := true
	euOpen = func(slot int, p euProgress, noReset bool) (euSession, error) {
		if firstOpen && p != nil {
			firstOpen = false
			p("apdu", "正在与 eUICC 交互（第 3 帧 APDU）", 3)
			p("apdu", "正在与 eUICC 交互（第 3 帧 APDU）", 3)
		}
		return s, nil
	}
	res := simAPI("euicc.enable", M{"slot": 2, "iccid": euTestB, "isdp_aid": euAidB, "auto_notify": false, "op_id": opID})
	if !truth(res["ok"]) {
		t.Fatalf("expected enable success, got %#v", res)
	}
	statusRes := simAPI("euicc.op_status", M{"slot": 2, "op_id": opID})
	if !truth(statusRes["ok"]) || statusRes["matched"] != true {
		t.Fatalf("expected matched op_status, got %#v", statusRes)
	}
	op := obj(statusRes["op"])
	if op["running"] != false || op["ok"] != true || num(op["apdu_count"], 0) < 3 {
		t.Fatalf("unexpected op summary: %#v", op)
	}
	logs, _ := op["logs"].([]string)
	if len(logs) < 4 {
		t.Fatalf("expected >=4 milestone logs, got %v", logs)
	}
	apduHits := 0
	for _, line := range logs {
		if strings.Contains(line, euTestB) || strings.Contains(line, euTestEID) {
			t.Fatalf("raw ICCID/EID leaked into op logs: %q", line)
		}
		if strings.Contains(line, "第 3 帧 APDU") {
			apduHits++
		}
	}
	if apduHits != 1 {
		t.Fatalf("expected consecutive duplicate APDU log to be deduplicated, got %d hits in %v", apduHits, logs)
	}

	// op_status remains allowed even when standby dual-SIM protection is active.
	simTestWrite(t, standbyMode, "1\n")
	standbySt := simAPI("euicc.op_status", M{"slot": 2, "op_id": opID})
	if !truth(standbySt["ok"]) || standbySt["matched"] != true {
		t.Fatalf("op_status should remain readable under standby lock: %#v", standbySt)
	}
}
