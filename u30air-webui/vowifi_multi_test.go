package main

import (
	"errors"
	"maps"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const multiSameMask = "8901230000000123456"

func TestMultiConfigPrivateAndBound(t *testing.T) {
	simSandbox(t)
	a, b, c := voLineID(euTestA), voLineID(multiSameMask), voLineID(euTestB)
	if a != "df1c62448833a055c87f27d9" || a == b || a != voLineID(euTestA+"F") || simMaskICCID(euTestA) != simMaskICCID(multiSameMask) {
		t.Fatal("invalid fixture or changed line ID")
	}
	valid := M{"multi_enabled": true, "multi_profiles": []string{a, b}, "busy_call_mode": "record"}
	if truth(voChange("config_set", valid)["ok"]) {
		t.Fatal("accepted uncached lines")
	}
	euCachePut(2, M{"ok": 1, "profiles_ok": true, "profiles": []M{{"enabled": true, "iccid": euTestA}, {"iccid": euTestB}, {"iccid": multiSameMask}}})
	for _, patch := range []M{{"slot": 1}, {"busy_call_mode": "yes"}, {"multi_enabled": "true"}, {"multi_profiles": []string{a}},
		{"multi_profiles": []string{a, a}}, {"multi_profiles": []string{b, c}}, {"multi_profiles": []string{euTestA, b}},
		{"multi_profiles": []string{a, strings.Repeat("a", 24)}}} {
		cfg := maps.Clone(valid)
		maps.Copy(cfg, patch)
		if truth(voChange("config_set", cfg)["ok"]) {
			t.Fatal("accepted invalid selection")
		}
	}
	commFixture(t, voConf, M{"preserve": true, "socks5_pass": "not-public", "card_policies": M{multiSameMask: M{"label": "b"}}})
	if res := voChange("config_set", valid); !truth(res["ok"]) {
		t.Fatal(res)
	}
	raw := readJSON(voConf)
	if !truth(raw["preserve"]) || !slices.Equal(commStrings(raw["multi_profiles"]), []string{euTestA, multiSameMask}) || raw["busy_call_mode"] != "record" {
		t.Fatal("private config not saved")
	}
	st := voStatus()
	if !slices.Equal(commStrings(obj(st["config"])["multi_profiles"]), []string{a, b}) || len(arr(st["multi_candidates"])) != 3 {
		t.Fatal("bad multi selection")
	}
	for _, key := range []string{"not-public", multiSameMask, euTestA, euTestB} {
		if strings.Contains(string(commJSON(st)), key) {
			t.Fatal("secret in status")
		}
	}
	euCachePut(2, nil)
	if !truth(voChange("config_set", M{"multi_profiles": []string{a, b}, "push_sms": true})["ok"]) {
		t.Fatal("expired cache blocked unrelated edit")
	}
	if !truth(voChange("config_set", M{"multi_enabled": false, "multi_profiles": []string{}})["ok"]) || truth(readJSON(voConf)["multi_enabled"]) {
		t.Fatal("unable to exit multi mode")
	}
}

func TestMultiSMSControlExactAndOnce(t *testing.T) {
	commSandbox(t)
	a, b := voLineID(euTestA), voLineID(euTestB)
	commFixture(t, "/proc/234", "")
	commFixture(t, voState, M{"pid": 234, "lines": []M{{"line_id": a}, {"line_id": b}}})
	var sends, polls atomic.Int32
	commPipe(t, func(q M) M {
		if q["line_id"] != a {
			t.Error("cross-line command")
		}
		if q["cmd"] == "send_sms" {
			sends.Add(1)
			return M{"ok": 0, "pending": true}
		}
		polls.Add(1)
		return M{"ok": 1, "delivery_status": "ack"}
	})
	q := M{"to": "12345", "text": "test", "operation_id": "multi-test", "line_id": a}
	if r := voAPI("send_sms", q); !truth(r["pending"]) {
		t.Fatal(r)
	}
	q["line_id"] = b
	if r := voAPI("send_sms", q); truth(r["pending"]) || truth(r["ok"]) {
		t.Fatal("mismatched retry")
	}
	q["line_id"] = a
	if r := voAPI("sms_status", q); r["delivery_status"] != "ack" {
		t.Fatal(r)
	}
	delete(q, "line_id")
	delete(q, "operation_id")
	if truth(voAPI("send_sms", q)["ok"]) || truth(voAPI("call", M{"to": "1234", "action": "dial"})["ok"]) {
		t.Fatal("implicit route")
	}
	commFixture(t, voState, M{"pid": 234, "registered": true})
	q["line_id"] = a
	if truth(voAPI("send_sms", q)["ok"]) || sends.Load() != 1 || polls.Load() != 1 {
		t.Fatal("stale line routed to old daemon")
	}
}

func TestMultiInboxPushRecoveryAndReadKeys(t *testing.T) {
	commSandbox(t)
	a, b := voLineID(euTestA), voLineID(multiSameMask)
	mask := simMaskICCID(euTestA)
	commFixture(t, voConf, M{"multi_profiles": []string{euTestA, multiSameMask}, "card_policies": M{euTestA: M{"label": "A"}, multiSameMask: M{"label": "B"}}})
	labels, phones := simContacts(nil, true)
	if labels[a] != "A" || labels[b] != "B" || labels[mask] != "" {
		t.Fatal("mask resolved to wrong line")
	}
	r := M{"line_id": a, "slot": 2, "id": "same", "time": "2026-12-01 12:01:01", "unread": true, "iccid_masked": mask, "channel": "vowifi", "peer": "otp", "direction": "inbound", "kind": "sms", "text": "code 123456"}
	s := maps.Clone(r)
	s["line_id"] = b
	rows := []M{r, s}
	all := voGroup(rows, M{"compact": true, "page_size": 10}, labels, phones)
	if len(commListOf(all["cards"])) != 2 || len(commListOf(all["threads"])) != 2 || all["total_unread"] != 2 {
		t.Fatal("inboxes merged")
	}
	items := commListOf(all["items"])
	if voReadKey(items[0]) == voReadKey(items[1]) {
		t.Fatal("read cursor collision")
	}
	page := voGroup(rows, M{"card": a}, labels, phones)
	if page["count"] != 1 || commListOf(page["items"])[0]["card_label"] != "A" {
		t.Fatal("wrong card filter")
	}
	if smsIMSKey(smsIMSMeta(r)) == smsIMSKey(smsIMSMeta(s)) {
		t.Fatal("wrong push identity")
	}
	commFixture(t, voMessages, M{"version": 1, "items": rows})
	if !truth(voInboxAPI("mark_read", M{"read_keys": []string{voReadKey(items[0])}})["ok"]) {
		t.Fatal("mark read failed")
	}
	after, err := voRead()
	if err != nil || truth(after[0]["unread"]) || !truth(after[1]["unread"]) {
		t.Fatal("wrong message marked")
	}
	s["id"] = "another"
	commFixture(t, voMessages, M{"version": 1, "items": rows})
	meta := smsIMSMeta(r)
	if ok, _, err := pushVoiceSource(meta); !ok || err != nil {
		t.Fatal("recovery lost source")
	}
	meta["line_id"] = b
	if ok, _, _ := pushVoiceSource(meta); ok {
		t.Fatal("changed source accepted")
	}
}

func TestMultiLockRequiresFreshDualProof(t *testing.T) {
	simSandbox(t)
	commFixture(t, voPendingSwitch, M{"version": 1, "slot": 2})
	commFixture(t, "/run/mu300-at4/cmd", "")
	id := voLineID(euTestA)
	orig := voQuietOpen
	t.Cleanup(func() { voQuietOpen = orig })
	script := &euScript{t: t}
	voQuietOpen = func(slot int) (euSession, error) {
		if slot != 2 {
			t.Fatal("main card access")
		}
		script.steps = []M{euChip(), euRows(euActiveRow(), euIdleRow()), euRows()}
		return script, nil
	}
	view := euAPI("euicc.overview", M{"slot": 2, "force": true, "no_reset": true})
	if !truth(view["ok"]) || obj(arr(view["profiles"])[0])["line_id"] != id {
		t.Fatal("no active line on read-only view")
	}
	if liveStatus(1, M{"pid": 1, "state": "registered", "lines": []M{{"line_id": id}}}, true, false) == nil {
		t.Fatal("live multi-profile update accepted")
	}
	ef := "981032547698103254F7"
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == "systemctl" {
			return "inactive", errors.New("stopped")
		}
		if bin == simATBin && args[len(args)-1] == "AT+CRSM=176,12258,0,0,10" {
			return "+CRSM: 144,0,\"" + ef + "\"\nOK", nil
		}
		t.Fatalf("unexpected command %s", bin)
		return "", nil
	}
	for _, q := range []M{{"line_id": id}, {"line_id": voLineID(euTestB), "confirm": true}, {"line_id": id, "confirm": true}} {
		if truth(voAPI("multi_ack", q)["ok"]) || !voPending() {
			t.Fatal("cleared without proof")
		}
	}
	ef = "981032547698103254F6"
	if r := voAPI("multi_ack", M{"line_id": id, "confirm": true}); !truth(r["ok"]) || voPending() {
		t.Fatal(r)
	}
}

func TestVoProfileCIDLengthsAndTrailingF(t *testing.T) {
	if got := voProfileCID("894450123456789012FF"); got != "894450123456789012" {
		t.Fatalf("expected 18-digit ICCID after stripping FF, got %q", got)
	}
	if got := voProfileCID("8986001234567890123f"); got != "8986001234567890123" {
		t.Fatalf("expected 19-digit ICCID after trimming trailing f, got %q", got)
	}
	if got := voProfileCID("89860012345678901234"); got != "89860012345678901234" {
		t.Fatalf("expected 20-digit ICCID preserved, got %q", got)
	}
	if got := voProfileCID("89445012345678901FFF"); got != "" {
		t.Fatalf("expected 17-digit ICCID rejected, got %q", got)
	}
}

func TestPendingLockAllowsStoppedSimResetOnly(t *testing.T) {
	simSandbox(t)
	commFixture(t, voPendingSwitch, M{"version": 1, "slot": 2})
	commFixture(t, "/run/mu300-at4/cmd", "")
	origQuiet := voQuietOpen
	origOpen := euOpen
	t.Cleanup(func() {
		voQuietOpen = origQuiet
		euOpen = origOpen
	})
	voQuietOpen = func(slot int) (euSession, error) {
		if slot != 2 {
			t.Fatal("unexpected slot", slot)
		}
		return &euScript{t: t, steps: []M{euChip(), euRows(euActiveRow(), euIdleRow()), euRows()}}, nil
	}
	euOpen = func(slot int, progress euProgress, noReset bool) (euSession, error) {
		t.Fatal("euOpen must not be used during pending sim_reset refresh")
		return nil, nil
	}

	// 1. Active VoWiFi must reject sim_reset while voPending is set.
	svcState := "active"
	var cmds []string
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == "systemctl" {
			if len(args) > 0 && args[0] == "start" {
				t.Fatal("sim_reset must never start VoWiFi")
			}
			if svcState == "active" {
				return "active", nil
			}
			return svcState, errors.New("stopped")
		}
		if bin == simATBin {
			at := args[len(args)-1]
			cmds = append(cmds, at)
			switch at {
			case "AT+CLCC":
				return "OK", nil
			case "AT+CFUN=0":
				return "", errors.New("AT command timeout")
			case "AT+CFUN?":
				return "+CFUN: 0\nOK", nil
			case "AT+SFUN=2":
				return "OK", nil
			case "AT+CPIN?":
				return "+CPIN: READY\nOK", nil
			case "AT+CCID":
				return "+CCID: \"" + euTestA + "\"\nOK", nil
			case "AT+CIMI":
				return "234150000000000\nOK", nil
			case "AT+CRSM=178,12032,1,4,0":
				return "+CRSM: 144,0,\"61124F10A0000005591010FFFFFFFF8900000100\"\nOK", nil
			default:
				return "+CRSM: 106,131\nOK", nil
			}
		}
		t.Fatalf("unexpected command %s %v", bin, args)
		return "", nil
	}
	if r := euAPI("euicc.sim_reset", M{"slot": 2}); truth(r["ok"]) {
		t.Fatalf("expected sim_reset blocked while VoWiFi active, got %v", r)
	}
	if len(cmds) != 0 {
		t.Fatalf("unexpected AT commands while active: %v", cmds)
	}

	// 2. Stopped VoWiFi with live pid > 0 still rejects sim_reset.
	svcState = "inactive"
	commFixture(t, "/proc/4242", "")
	commFixture(t, voState, M{"pid": 4242, "state": "connecting", "slot": 2})
	if r := euAPI("euicc.sim_reset", M{"slot": 2}); truth(r["ok"]) {
		t.Fatalf("expected sim_reset blocked while live pid exists, got %v", r)
	}
	_ = os.Remove(pathFor("/proc/4242"))
	_ = os.Remove(pathFor(voState))

	// 3. Mutating verbs remain strictly blocked while voPending is set.
	for _, verb := range []string{"enable", "disable", "delete", "nickname", "set_smdp"} {
		r := euAPI("euicc."+verb, M{"slot": 2, "iccid": euTestA, "nickname": "x", "smdp": "test.invalid"})
		if truth(r["ok"]) || !strings.Contains(str(r["error"]), "停止多号码待机") {
			t.Fatalf("expected %s blocked while voPending, got %v", verb, r)
		}
	}

	// 4. Stopped VoWiFi allows sim_reset, recovers via AT+CFUN? check after AT+CFUN=0 timeout,
	//    returns refreshed quiet overview, and preserves voPending marker.
	r := euAPI("euicc.sim_reset", M{"slot": 2})
	if !truth(r["ok"]) {
		t.Fatalf("expected stopped sim_reset to succeed, got %v", r)
	}
	if !voPending() {
		t.Fatal("sim_reset must preserve ims-profile-pending.json until explicit unlock")
	}
	if !slices.Equal(cmds[:5], []string{"AT+CLCC", "AT+CFUN=0", "AT+CFUN?", "AT+SFUN=2", "AT+CPIN?"}) {
		t.Fatalf("unexpected reset AT sequence: %v", cmds)
	}
	if ov := obj(r["overview"]); !truth(ov["ok"]) || !truth(ov["profiles_ok"]) {
		t.Fatalf("expected refreshed quiet overview, got %v", ov)
	}

	// 5. euOverview reports can_reset=true for timeout errors.
	timeoutSession := &euScript{t: t, steps: []M{failure("AT 命令响应超时 (euicc_init)")}}
	ov := euOverview(timeoutSession, 2)
	if truth(ov["ok"]) || !truth(ov["can_reset"]) {
		t.Fatalf("expected can_reset=true on timeout error, got %v", ov)
	}
	if !euCanResetErr("AT timeout") || !euCanResetErr("request timed out") || euCanResetErr("无效卡槽") {
		t.Fatal("unexpected euCanResetErr result")
	}
}
