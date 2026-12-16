package main

import (
	"context"
	"fmt"
	"maps"
	"os"
	"slices"
	"strings"
	"testing"
)

func TestEUDownloadRejectsActiveOrUnknownSlot(t *testing.T) {
	for _, tc := range []struct {
		slot  int
		state string
	}{{1, "0"}, {2, "1"}, {2, "unknown"}} {
		t.Run(fmt.Sprint(tc.slot, "-", tc.state), func(t *testing.T) {
			simSandbox(t)
			simTestWrite(t, "/run/mu300/sim-slot", tc.state)
			s := euMock(t, failure("unexpected card access"))
			r := euStartDownload(tc.slot, M{"smdp": "server.invalid"}, false)
			if r["accepted"] != false || !strings.Contains(str(r["error"]), "数据卡") || s.closed != 0 || euExists(pathFor(euJournalPath)) {
				t.Fatal("unsafe download reserved or opened the card", r)
			}
		})
	}
}

func TestEUDownloadRechecksDataSlot(t *testing.T) {
	simSandbox(t)
	s := euMock(t, euChip(), euRows(euActiveRow()), M{"ok": 1}, euChip(), euRows(euActiveRow(), euIdleRow()))
	open := euOpen
	euOpen = func(slot int, progress euProgress, noReset bool) (euSession, error) {
		simTestWrite(t, "/run/mu300/sim-slot", "1")
		return open(slot, progress, noReset)
	}
	r := euStartDownload(2, M{"smdp": "server.invalid", "auto_notify": false}, false)
	j, err := euReadJournal()
	if truth(r["ok"]) || !strings.Contains(str(r["error"]), "数据卡") || len(s.commands) != 2 || s.closed != 1 || err != nil || j.Phase != "failed" || j.Chip != "" {
		t.Fatal("changed data slot reached submission", s.commands, j.Phase)
	}
}

func TestEUProtectedDownloadPreflight(t *testing.T) {
	simSandbox(t)
	s := euMock(t)
	reject := func(q M) {
		t.Helper()
		q["smdp"] = "server.invalid"
		q["operation_id"] = strings.Repeat("e", 32)
		if r := euAPI("euicc.download", q); r["accepted"] != false || r["ok"] != 0 || len(euState.accepted) != 0 || euExists(pathFor(euJournalPath)) || s.closed != 0 {
			t.Fatal("invalid options must not reserve the task or access the card", r)
		}
	}
	for _, x := range []any{nil, true, false, 1, []string{"vowifi"}, M{}, "direct", "socks5h://fake.invalid", "vowifi"} {
		reject(M{"download_proxy": x}) // No saved SOCKS5 on this device.
	}
	protected := func() M { return M{"install_only": true, "eid": euTestEID, "download_proxy": "vowifi"} }
	reject(protected())
	commFixture(t, voConf, M{"socks5_host": "proxy.invalid"})
	for _, q := range []M{
		{"socks5_host": "override.invalid"}, {"download_proxy": "default", "proxy_url": "override.invalid"},
		{"install_only": "true"}, {"install_only": 1}, {"install_only": nil},
		{"install_only": true, "download_proxy": "vowifi"}, {"install_only": true, "eid": euTestEID},
	} {
		reject(q)
	}
	for _, overrides := range []M{
		{"eid": ""}, {"eid": "missing"}, {"download_proxy": ""}, {"download_proxy": "default"}, {"download_proxy": "vpn:obsolete"},
		{"slot": 1}, {"auto_enable": true}, {"attach_imei": true}, {"imei": "123456789012345"},
	} {
		q := protected()
		maps.Copy(q, overrides)
		reject(q)
	}
	for _, path := range []string{simFlashMarker, "/run/mu300/sim-switching", "/run/mu300/sim-active-unknown", voPendingSwitch} {
		simTestWrite(t, path, "1")
		reject(protected())
		_ = simRemove(path)
	}
	simTestWrite(t, "/run/mu300/sim-slot", "1")
	reject(protected())
	for _, cfg := range []M{
		{"socks5_host": "host.invalid:80"}, {"socks5_host": "host.invalid/evil"},
		{"socks5_host": "x", "socks5_port": 65536}, {"socks5_host": "x", "socks5_port": true},
		{"socks5_host": "x", "socks5_pass": "unknown-user"}, {"socks5_host": "x", "socks5_user": "abc\n"},
	} {
		if _, err := euSOCKSURL(voConfigFrom(cfg)); err == nil {
			t.Fatal("invalid SOCKS settings accepted")
		}
	}
}

func TestEUProtectedDownloadKeepsOriginalProfile(t *testing.T) {
	simSandbox(t)
	commFixture(t, voConf, M{"socks5_host": "[2001:db8::1]", "socks5_port": 1081, "socks5_user": "a@b", "socks5_pass": "masked:?#/"})
	id := strings.Repeat("a", 32)
	q := M{"slot": 2, "eid": euTestEID, "download_proxy": "vowifi", "install_only": true, "auto_enable": false, "attach_imei": false, "smdp": "server.invalid", "operation_id": id}
	target := M{"seqNumber": 4, "profileManagementOperation": "install", "iccid": euTestB}
	s := euMock(t, euChip(), euRows(euActiveRow()), euRows(), M{"ok": 1, "data": M{"seqNumber": 4}}, euChip(), euRows(euActiveRow(), euIdleRow()), euRows(target), euChip(), M{"ok": 1}, euRows())
	r := euStartDownload(2, q, false)
	if !truth(r["ok"]) || r["enabled"] != false || !s.noReset || s.downloadProxy != "socks5h://a%40b:masked%3A%3F%23%2F@[2001:db8::1]:1081" ||
		s.commands[3] != "profile download -s server.invalid" || s.commands[8] != "notification process -r 4" || len(s.commands) != 10 {
		t.Fatal("isolated download or receipt check failed")
	}
	commFixture(t, voConf, M{})
	if replay := euAPI("euicc.download", q); replay["started"] != false || s.closed != 1 {
		t.Fatal("same ID replayed after config change")
	}
	changed := maps.Clone(q)
	changed["download_proxy"] = "default"
	if r := euAPI("euicc.download", changed); r["needs_confirmation"] != true || s.closed != 1 {
		t.Fatal("transport changed on retry")
	}
	for _, secret := range []string{"masked%3A", "masked:", "a@b", "2001:db8"} {
		if strings.Contains(string(commJSON(euJobStatus()))+readText(euJournalPath), secret) {
			t.Fatal("proxy details persisted")
		}
	}
}

func TestEUProtectedInstallGuardUnderLease(t *testing.T) {
	simSandbox(t)
	commFixture(t, voConf, M{"socks5_host": "proxy.invalid"})
	s := euMock(t, euChip(), euRows(euActiveRow()))
	open := euOpen
	euOpen = func(slot int, progress euProgress, noReset bool) (euSession, error) {
		if slot != 2 || progress == nil || !noReset {
			t.Fatal("protected download opened wrong channel")
		}
		simTestWrite(t, "/run/mu300/sim-slot", "1")
		return open(slot, progress, noReset)
	}
	q := M{"smdp": "server.invalid", "eid": euTestEID, "download_proxy": "vowifi", "install_only": true, "auto_notify": false}
	if r := euStartDownload(2, q, false); truth(r["ok"]) || len(s.commands) != 2 || s.closed != 1 {
		t.Fatal("submitted on changed data slot")
	}
}

func TestEUProtectedInstallUnexpectedSwitch(t *testing.T) {
	simSandbox(t)
	commFixture(t, voConf, M{"socks5_host": "proxy.invalid"})
	prev := euActiveRow()
	prev["profileState"] = "disabled"
	next := euIdleRow()
	next["profileState"] = "enabled"
	s := euMock(t, euChip(), euRows(euActiveRow()), M{"ok": 1}, euChip(), euRows(prev, next))
	q := M{"smdp": "server.invalid", "eid": euTestEID, "download_proxy": "vowifi", "install_only": true, "auto_notify": false}
	if r := euStartDownload(2, q, false); r["needs_confirmation"] != true || truth(r["ok"]) || len(s.commands) != 5 {
		t.Fatal("unexpected profile state not flagged")
	}
	if retry := euStartDownload(2, q, false); retry["pending_slot"] != 2 || len(s.commands) != 5 {
		t.Fatal("unconfirmed download resubmitted")
	}
}

func TestEUQuietRecoveryIncludesDownload(t *testing.T) {
	simSandbox(t)
	id := strings.Repeat("a", 32)
	if euReserveJournal(id, 2, 123) != nil || !euBeforeSubmit(id, euTestEID, map[string]euProfile{euTestA: {}}) {
		t.Fatal("journal preflight")
	}
	euRecoverDownload()
	orig := voQuietOpen
	t.Cleanup(func() { voQuietOpen = orig })
	s := &euScript{t: t, steps: []M{euChip(), euRows(euActiveRow(), euIdleRow()), euRows(), failure("芯片无响应")}}
	voQuietOpen = func(slot int) (euSession, error) { return s, nil }
	for _, ok := range []bool{true, false} {
		view := euAPI("euicc.overview", M{"slot": 2, "force": true, "no_reset": true})
		d := obj(view["download"])
		if truth(view["ok"]) != ok || d["operation_id"] != id || d["compared"] != true || d["needs_confirmation"] != true || !strings.Contains(str(d["msg"]), "已增加") {
			t.Fatal("read-only overview lost recovery state")
		}
	}
	if len(s.commands) != 4 || s.closed != 2 {
		t.Fatal("quiet overview performed a reset")
	}
}

func TestEUProxyChildScope(t *testing.T) {
	const proxy = "socks5h://demo:fixture@proxy.invalid:1080"
	for _, k := range []string{"https_proxy", "No_Proxy", "ALL_PROXY", "LPAC_HTTP", "LIBEUICC_DEBUG_HTTP", "LPAC_APDU_AT_DEBUG"} {
		t.Setenv(k, "fixture")
	}
	for _, test := range []struct {
		mode  string
		args  []string
		calls int
		proxy string
	}{
		{"download", []string{"profile", "download", "-s", "server.invalid"}, 3, proxy},
		{"receipt", []string{"notification", "process", "-r", "5"}, 1, proxy},
		{"local", []string{"profile", "list"}, 0, proxy},
		{"receipt", []string{"notification", "process", "3"}, 1, ""},
	} {
		calls := 0
		child := euStdioChild(t, test.mode, func(ctx context.Context, got string, args []string, payload M) (M, error) {
			calls++
			if got != test.proxy || !slices.Equal(args, test.args) || len(arr(payload["headers"])) != 1 || ctx.Err() != nil {
				t.Error("wrong proxy, args or request")
			}
			return M{"rcode": 200, "rx": "7b7d"}, nil
		})
		child.setDownloadProxy(test.proxy)
		if r := child.run(10, test.args...); !truth(r["ok"]) || calls != test.calls {
			t.Fatal("unexpected child exchange", test.mode, calls)
		}
	}
	if os.Getenv("https_proxy") != "fixture" || os.Getenv("LPAC_HTTP") != "fixture" {
		t.Fatal("global environment altered")
	}
}

func TestEUDownloadSessionFrames(t *testing.T) {
	for _, ok := range []bool{true, false} {
		t.Run(fmt.Sprint(ok), func(t *testing.T) {
			simSandbox(t)
			after := euRows(euActiveRow(), euIdleRow())
			if !ok {
				after = euRows(euActiveRow())
			}
			s := euMock(t, euChip(), euRows(euActiveRow()), M{"ok": ok, "apdu_count": 191}, euChip(), after)
			s.frames = 238
			open := euOpen
			euOpen = func(slot int, progress euProgress, noReset bool) (euSession, error) {
				progress("apdu", "progress", 235)
				return open(slot, progress, noReset)
			}
			r := euStartDownload(2, M{"smdp": "server.invalid", "auto_notify": false, "auto_enable": false}, false)
			if truth(r["ok"]) != ok || r["apdu_count"] != 238 || euJobStatus()["apdu_count"] != 238 || len(s.commands) != 5 {
				t.Fatal("the last count must include the final profile read")
			}
			euState.job = M{}
			euRecoverDownload()
			if euJobStatus()["apdu_count"] != 238 || len(s.commands) != 5 {
				t.Fatal("lost frame total or replayed work on recovery")
			}
		})
	}
}

func TestEUSavedProxyForPendingReceipt(t *testing.T) {
	simSandbox(t)
	commFixture(t, voConf, M{"socks5_host": "relay.invalid", "socks5_port": 1080})
	s := euMock(t, euChip(), euRows(M{"seqNumber": 7, "profileManagementOperation": "enable", "iccid": euTestB}), M{"ok": 1}, euChip(), euRows())
	q := M{"slot": 2, "eid": euTestEID, "seq": 7, "download_proxy": "vpn:missing", "no_reset": true}
	if r := euAPI("euicc.notif_process", q); truth(r["ok"]) || len(s.commands) > 0 || s.closed != 0 {
		t.Fatal("opened card for a stale relay")
	}
	q["download_proxy"] = "vowifi"
	if r := euAPI("euicc.notif_process", q); !truth(r["ok"]) || !s.noReset || s.downloadProxy != "socks5h://relay.invalid:1080" || len(s.commands) != 5 || s.commands[2] != "notification process -r 7" {
		t.Fatalf("unexpected receipt path: %v %v", s.commands, r["ok"])
	}
}

func TestEUDownloadCleanFailureDoesNotLockUnconfirmed(t *testing.T) {
	simSandbox(t)
	s := euMock(
		t,
		euChip(), euRows(euActiveRow()), M{"ok": 0, "error": "未能连接 SM-DP+ 服务器或下载已取消"}, euChip(), euRows(euActiveRow()),
		euChip(), euRows(euActiveRow()), M{"ok": 1, "data": M{"seqNumber": 9}}, euChip(), euRows(euActiveRow(), euIdleRow()),
	)
	q := M{"slot": 2, "eid": euTestEID, "smdp": "server.invalid", "auto_notify": false, "auto_enable": false, "operation_id": strings.Repeat("d", 32)}
	r := euStartDownload(2, q, false)
	if truth(r["ok"]) || truth(r["needs_confirmation"]) || len(s.commands) != 5 {
		t.Fatalf("clean pre-ES9 download failure must not enter unconfirmed: %#v cmds=%v", r, s.commands)
	}
	retry := euStartDownload(2, M{"slot": 2, "eid": euTestEID, "smdp": "server.invalid", "auto_notify": false, "auto_enable": false, "operation_id": strings.Repeat("e", 32)}, false)
	if !truth(retry["ok"]) || retry["pending_slot"] != nil || len(s.commands) != 10 {
		t.Fatalf("new download should succeed cleanly after clean failure: %#v cmds=%v", retry, s.commands)
	}
}
