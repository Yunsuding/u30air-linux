package main

import (
	"fmt"
	"maps"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
)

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

// Use the test executable as a stand-in for lpac. No subprocess sends traffic.
func TestEUProxyChildScope(t *testing.T) {
	const proxy = "socks5h://demo:fixture@proxy.invalid:1080"
	if os.Getenv("LPAC_APDU_AT_DEVICE") == "fake-euicc-child" {
		v := os.Getenv("https_proxy")
		if v == proxy && (os.Getenv("ALL_PROXY") != "" || os.Getenv("no_proxy") != "" || os.Getenv("NO_PROXY") != "" || os.Getenv("all_proxy") != v) {
			os.Exit(2)
		}
		if os.Getenv("EU_TEST_PROXY_FAILURE") == "1" {
			fmt.Printf("{\"type\":\"lpa\",\"payload\":{\"code\":-1,\"message\":%q,\"data\":%q}}\n", v, v)
			os.Exit(1)
		}
		fmt.Printf("{\"type\":\"lpa\",\"payload\":{\"code\":0,\"data\":{\"proxied\":%t}}}\n", v == proxy)
		os.Exit(0)
	}
	t.Setenv("https_proxy", "other")
	t.Setenv("ALL_PROXY", "other")
	t.Setenv("NO_PROXY", "*")
	t.Setenv("no_proxy", "*")
	child := &euNative{lpac: os.Args[0], slave: "fake-euicc-child", bridge: &euBridge{}, prepare: func(cmd *exec.Cmd) {
		if strings.Contains(strings.Join(cmd.Args, " "), "fixture") {
			t.Fatal("credential in command arguments")
		}
		cmd.Args = []string{os.Args[0], "-test.run=^TestEUProxyChildScope$"}
	}}
	child.setDownloadProxy(proxy)
	commands := [][]string{{"profile", "download"}, {"notification", "process", "-r", "5"}, {"chip", "info"}, {"profile", "list"}, {"notification", "list"}, {"profile", "enable"}}
	for i, args := range commands {
		r := child.run(12, args...)
		if !truth(r["ok"]) || obj(r["data"])["proxied"] != (i < 2) {
			t.Fatal("unexpected proxy environment", i)
		}
	}
	if os.Getenv("https_proxy") != "other" || os.Getenv("NO_PROXY") != "*" {
		t.Fatal("global environment altered")
	}
	child.setDownloadProxy("")
	if r := child.run(12, commands[0]...); obj(r["data"])["proxied"] != false {
		t.Fatal("default mode proxy leaked")
	}
	if !slices.Equal(euProxyEnv([]string{"No_Proxy=*", "HTTP_PROXY=other", "All_Proxy=other", "PATH=test"}, proxy), []string{"PATH=test", "http_proxy=" + proxy, "https_proxy=" + proxy, "all_proxy=" + proxy}) {
		t.Fatal("case-variant proxy variables leaked")
	}
	t.Setenv("EU_TEST_PROXY_FAILURE", "1")
	child.setDownloadProxy(proxy)
	for _, args := range commands[:2] {
		r := child.run(12, args...)
		if r["needs_confirmation"] != true || strings.Contains(string(commJSON(r)), "fixture") {
			t.Fatal("proxy failure must not expose the URL or permit another submission")
		}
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
