package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func standbySMSFixture(t *testing.T) {
	t.Helper()
	commSandbox(t)
	commFixture(t, "/run/mu300/sim-slot", "0")
	commFixture(t, "/run/mu300-at4/cmd", "")
	commFixture(t, standbyMode, "1")
	commFixture(t, standbyState, "ready")
	// The cached secondary ICCID is deliberately stale in every test.
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestB, "cpin": "READY"}, "1": M{"iccid": euTestA, "cpin": "UNKNOWN"}})
}

func standbySMSResult(cid string, rows ...M) M {
	return M{"ok": 1, "data": M{"store": "SM", "standby_card": commDigest(cid)[:24], "iccid_masked": simMaskICCID(cid), "line_id": voLineID(cid), "messages": append([]M{}, rows...)}}
}

func TestCommStandbyIsolation(t *testing.T) {
	for _, marker := range []string{standbyPref, standbyMode} {
		t.Run(filepath.Base(marker), func(t *testing.T) {
			commSandbox(t)
			commFixture(t, "/run/mu300/sim-slot", "0")
			commFixture(t, "/run/mu300-at4/cmd", "")
			commFixture(t, marker, "1")
			var n int
			commandMock = func(_ time.Duration, _ []byte, _ string, args ...string) (string, error) {
				n++
				return `{"ok":1}`, nil
			}
			q := M{"slot": "2", "number": "+12345", "text": "hello", "digits": "1", "code": "*123#", "id": "all", "operation_id": "standby-001"}
			for _, method := range []string{"sms.send", "sms.delete", "ussd.send", "ussd.cancel", "call.dial", "call.dtmf"} {
				if got := dispatch(method, q); got["error"] != standbyBlocked || truth(got["pending"]) || n != 0 {
					t.Fatal(method, got, n)
				}
			}
			q["query_only"] = true
			if got := dispatch("sms.send", q); !truth(got["pending"]) || n != 0 {
				t.Fatal(got, n)
			}
			if got := dispatch("sms.send", M{"slot": 1, "number": "+12345", "text": "hello"}); !truth(got["ok"]) || n != 1 {
				t.Fatal(got, n)
			}
			commPipe(t, func(cmd M) M {
				if cmd["cmd"] != "send_sms" {
					t.Error(cmd)
				}
				return M{"ok": 1}
			})
			if got := dispatch("vowifi.send_sms", M{"slot": 2, "to": "+12345", "text": "hello"}); !truth(got["ok"]) || n != 1 {
				t.Fatal(got, n)
			}
			commFixture(t, marker, "0")
			commFixture(t, "/run/mu300/sim-slot", "1")
			if got := dispatch("sms.send", M{"number": "+12345", "text": "hello"}); !truth(got["ok"]) || n != 2 {
				t.Fatal(got, n)
			}
			if err := os.Remove(pathFor("/run/mu300-at4/cmd")); err != nil {
				t.Fatal(err)
			}
			for _, method := range []string{"ussd.send", "sms.send", "sms.list"} {
				if got := muAPI(method, q); truth(got["ok"]) || n != 2 {
					t.Fatal(method, got, n)
				}
			}
		})
	}
}

func TestCommStandbyUnconfirmed(t *testing.T) {
	standbySMSFixture(t)
	w := commWatcher{}
	commandMock = func(time.Duration, []byte, string, ...string) (string, error) {
		t.Fatal("read before ready")
		return "", nil
	}
	for _, state := range []string{"", "starting", "locked", "radio_rejected"} {
		commFixture(t, standbyState, state)
		if w.pollSMS(2, true) || truth(commList(2)["ok"]) {
			t.Fatal(state)
		}
	}
	commFixture(t, standbyState, "ready")
	commFixture(t, voPendingSwitch, M{})
	if w.pollSMS(2, true) {
		t.Fatal("read across a profile switch")
	}
	if err := os.Remove(pathFor(voPendingSwitch)); err != nil {
		t.Fatal(err)
	}
	for _, sample := range []M{
		{"ok": 1, "messages": []M{}},
		{"ok": 1, "data": M{"store": "SM", "messages": []M{}}},
		standbySMSResult(euTestB, M{"slot": 1}),
		standbySMSResult(euTestB, M{"line_id": voLineID(euTestA)}),
		standbySMSResult(euTestB, M{"iccid_masked": simMaskICCID(euTestA)}),
	} {
		commandMock = func(time.Duration, []byte, string, ...string) (string, error) { return string(commJSON(sample)), nil }
		if w.pollSMS(2, true) {
			t.Fatal("unconfirmed baseline accepted", sample)
		}
	}
	commandMock = func(time.Duration, []byte, string, ...string) (string, error) {
		commFixture(t, standbyState, "starting")
		return string(commJSON(standbySMSResult(euTestB))), nil
	}
	if w.pollSMS(2, true) || commFile(commSeen) {
		t.Fatal("standby changed during read", readText(commSeen))
	}
}

func TestCommStandbyPollAndDelta(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		standbySMSFixture(t)
		commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/sms"})
		const log = "/run/mu300-at4/urc/stty_nr3.log"
		commFixture(t, log, "")
		w := commWatcher{clip: 1, lastKeep: time.Now(), lastSMS: time.Now(), offsets: map[string]int64{}, rings: map[string]time.Time{}}
		var reads atomic.Int32
		sample := standbySMSResult(euTestA)
		commandMock = func(_ time.Duration, _ []byte, _ string, args ...string) (string, error) {
			if len(args) != 1 || args[0] != "sms.list" {
				t.Error(args)
				return "", nil
			}
			reads.Add(1)
			return string(commJSON(sample)), nil
		}
		poll := func() {
			w.lastSMS = time.Now() // SIM 1 has just completed its own unrelated read.
			w.round()
			synctest.Wait()
		}
		poll()
		poll()
		if reads.Load() != 1 || pushStats()["pending"] != 0 {
			t.Fatal("bad initial baseline", reads.Load())
		}
		row := M{"id": 7, "sender": "fixture", "time": "2026-01-01", "text": "hello"}
		sample = standbySMSResult(euTestA, row)
		time.Sleep(36 * time.Second)
		poll()
		if reads.Load() != 2 || pushStats()["pending"] != 1 {
			t.Fatal("lost SMS without CMTI", reads.Load(), pushStats())
		}
		// Ignore duplicate URCs, then move to a distinct profile with the
		// same masked ICCID and a preexisting message at another index.
		urc := "+CMTI: \"SM\",7\r\n"
		commFixture(t, log, urc)
		poll()
		sample = standbySMSResult(simOtherMaskOwner, M{"id": 8, "text": "old"})
		commFixture(t, log, urc+urc)
		poll()
		if reads.Load() != 4 || pushStats()["pending"] != 1 {
			t.Fatal("replay on switch", reads.Load(), pushStats())
		}
		sample = standbySMSResult(simOtherMaskOwner, M{"id": 7, "text": "partial", "parts": 2, "have": 1})
		time.Sleep(36 * time.Second)
		poll()
		if pushStats()["pending"] != 1 {
			t.Fatal("sent partial SMS")
		}
		sample = standbySMSResult(simOtherMaskOwner, row)
		time.Sleep(36 * time.Second)
		poll()
		poll()
		if pushStats()["pending"] != 2 {
			t.Fatal("wrong card isolation", pushStats())
		}
		cards := commListOf(readJSON(commSeen)["sms_cards"])
		if len(cards) != 2 || cards[0]["card"] != commDigest(euTestA)[:24] || cards[1]["card"] != commDigest(simOtherMaskOwner)[:24] || strings.Contains(readText(commSeen), euTestA) {
			t.Fatal(cards)
		}
		// A durable pending reference is recoverable only from the matching profile.
		commFixture(t, commQueue, M{})
		if !w.pollSMS(2, true) || len(commListOf(readJSON(commQueue)["items"])) != 1 {
			t.Fatal("wrong profile recovered")
		}
		sample = standbySMSResult(euTestA, row)
		if !w.pollSMS(2, true) || len(commListOf(readJSON(commQueue)["items"])) != 2 {
			t.Fatal("lost second profile reference")
		}
	})
}

func TestCommStandbyMergedInbox(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		standbySMSFixture(t)
		var calls atomic.Int32
		commandMock = func(time.Duration, []byte, string, ...string) (string, error) {
			switch calls.Add(1) {
			case 1:
				return `{"ok":1,"data":{"messages":[{"id":1,"sender":"test","text":"primary"}]}}`, nil
			case 2:
				time.Sleep(4 * time.Second)
				return string(commJSON(standbySMSResult(simOtherMaskOwner, M{"id": 1, "sender": "test", "text": "secondary"}))), nil
			default:
				t.Error("cached panel poll made an extra modem request")
				return "", nil
			}
		}
		before := time.Now()
		rows, ok := voCellular(false)
		if ok || len(rows) != 1 || rows[0]["slot"] != 1 || time.Since(before) > 2*time.Second {
			t.Fatal(rows, ok)
		}
		time.Sleep(3 * time.Second)
		synctest.Wait()
		q := M{"compact": true, "page_size": 40, "view": "timeline"}
		page := voInboxAPI("inbox", q)
		rows = commListOf(page["items"])
		if page["cellular_ok"] != true || len(rows) != 2 || rows[0]["read_key"] == rows[1]["read_key"] {
			t.Fatal(page)
		}
		for _, row := range rows {
			if row["slot"] == 2 && (row["line_id"] != voLineID(simOtherMaskOwner) || row["text"] != "secondary" || row["iccid"] != nil) {
				t.Fatal(row)
			}
		}
		q["revision"], q["known"] = page["revision"], page["item_keys"]
		if next := voInboxAPI("inbox", q); next["unchanged"] != true {
			t.Fatal(next)
		}
		commFixture(t, standbyState, "starting")
		if rows, ok := voCellular(false); ok || len(rows) != 1 || rows[0]["slot"] != 1 {
			t.Fatal("standby data leaked across unready state", rows, ok)
		}
	})
}

func TestCommStandbyRuntime(t *testing.T) {
	runtimeDir, err := filepath.Abs("../standalone/device-runtime/opt-mu300")
	if err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(runtimeDir, "bin", "sms")
	if _, err = os.Stat(script); os.IsNotExist(err) {
		t.Skip("standalone runtime not packaged")
	}
	if _, err = exec.LookPath("sh"); err != nil {
		t.Skip("requires POSIX sh")
	}
	dir := t.TempDir()
	if err := exec.Command("mkfifo", filepath.Join(dir, "cmd")).Run(); err != nil {
		t.Fatal(err)
	}
	if _, err = exec.LookPath("sha256sum"); err != nil {
		if err := os.WriteFile(filepath.Join(dir, "sha256sum"), []byte("#!/bin/sh\nexec shasum -a 256\n"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	const mock = `#!/bin/sh
set -eu
[ "$MU300_AT_DIR" -ef "$PWD" ] && [ "$MU300_SIM_SLOT" = 1 ] || exit 1
[ "$(cat lock/pid)" = "$MU300_AT_LOCK_HELD" ] || exit 1
case "$3" in
    'AT+CPIN?') [ "$MODE" != pin ] || { echo '+CPIN: SIM PIN'; echo OK; exit; }; echo '+CPIN: READY' ;;
    'AT+CCID')
        if [ "$MODE" = switched ] && [ -f read ]; then echo "+CCID: $OTHER"; else echo "+CCID: \"$CARD\""; fi ;;
    'AT+CPMS?')
        used=1
        [ "$MODE" != empty ] || used=0
        if [ "$MODE" = repair ] && [ ! -f cpms ] || [ "$MODE" = rejected ]; then
            echo '+CPMS: "ME",1,30,"ME",1,30,"ME",1,30'
        else
            echo "+CPMS: \"SM\",$used,30,\"SM\",$used,30,\"SM\",$used,30"
        fi ;;
    'AT+CPMS="SM","SM","SM"') [ "$MODE" = repair ] || [ "$MODE" = rejected ] || exit 1; touch cpms ;;
    'AT+CNMI?')
        if [ "$MODE" = repair ] && [ ! -f cnmi ]; then echo '+CNMI: 2,2,0,1,1'
        elif [ "$MODE" = empty ]; then echo '+CNMI: 0,0,0,0,0'
        else echo '+CNMI: 2,1,0,1,1'; fi ;;
    'AT+CNMI=2,1,0,1,1') [ "$MODE" = repair ] || exit 1; touch cnmi ;;
    'AT+CMGF?') if [ "$MODE" = repair ] && [ ! -f cmgf ]; then echo '+CMGF: 1'; else echo '+CMGF: 0'; fi ;;
    'AT+CMGF=0') [ "$MODE" = repair ] || exit 1; touch cmgf ;;
    'AT+CMGL=4')
        if [ "$MODE" = repair ]; then [ -f cpms ] && [ -f cmgf ] && [ -f cnmi ] || exit 1; fi
        touch read
        case "$MODE" in
            error) echo '+CMS ERROR: 500'; exit ;;
            missing|empty) ;;
            partial) echo '+CMGL: 7,0,,17'; echo '0000' ;;
            *) echo '+CMGL: 7,0,,17'; echo '000004912143000862101000000000020041' ;;
        esac
        [ "$MODE" != timeout ] || exit ;;
    *) exit 1 ;;
esac
printf 'OK\r\n'
`
	if err := os.WriteFile(filepath.Join(dir, "mu300-at"), []byte(mock), 0700); err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"valid", "empty", "repair", "rejected", "pin", "switched", "timeout", "partial", "missing", "error"} {
		_ = os.Remove(filepath.Join(dir, "read"))
		cmd := exec.Command("sh", filepath.Join(runtimeDir, "bin", "mu300-api"), "sms.list")
		cmd.Dir = dir
		cmd.Env = []string{"PATH=" + dir + ":" + os.Getenv("PATH"), "MU300_AT_DIR=" + dir, "MU300_SIM_SLOT=1", "MU300_SMS_STANDBY=1", "MU300_SMS_AWK=" + filepath.Join(runtimeDir, "lib", "sms-pdu.awk"), "CARD=" + euTestA, "OTHER=" + simOtherMaskOwner, "MODE=" + mode}
		cmd.Env = append(cmd.Env, "MU300_API_NOROOT=1", "MU300_API_RUN="+filepath.Join(dir, "api"), "MU300_SYSROOT="+dir, "MU300_BIN="+filepath.Join(runtimeDir, "bin"), "MU300_LIBDIR="+filepath.Join(runtimeDir, "lib"))
		out, err := cmd.CombinedOutput()
		if _, e := os.Stat(filepath.Join(dir, "lock")); !os.IsNotExist(e) {
			t.Fatal("stale lock", mode)
		}
		if strings.Contains(string(out), euTestA) {
			t.Fatal("unmasked identity")
		}
		if mode != "valid" && mode != "empty" && mode != "repair" {
			if err == nil || strings.Contains(string(out), "messages") {
				t.Fatal(mode, err, string(out))
			}
			continue
		}
		var resp M
		if err != nil || json.Unmarshal(out, &resp) != nil || !truth(resp["ok"]) {
			t.Fatal(mode, err, string(out))
		}
		result := obj(resp["data"])
		if result["store"] != "SM" || result["line_id"] != voLineID(euTestA) || result["standby_card"] != commDigest(euTestA)[:24] || result["iccid_masked"] != simMaskICCID(euTestA) {
			t.Fatal(mode, err, string(out))
		}
		rows := commListOf(result["messages"])
		if mode != "empty" && (len(rows) != 1 || rows[0]["text"] != "A") || mode == "empty" && len(rows) != 0 {
			t.Fatal(mode, string(out))
		}
	}
}

func TestStandbyRejectedInboxBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		standbySMSFixture(t)
		standbyReading.Lock()
		old := standbyReading.sample
		standbyReading.Unlock()
		defer func() { standbyReading.Lock(); standbyReading.sample = old; standbyReading.Unlock() }()
		set := func(s standbySample) { standbyReading.Lock(); standbyReading.sample = s; standbyReading.Unlock() }
		rejected := func() { set(standbySample{at: time.Now(), rejectCodes: "11"}) }
		var reads atomic.Int32
		commandMock = func(_ time.Duration, _ []byte, _ string, args ...string) (string, error) {
			if len(args) != 1 || args[0] != "sms.list" {
				t.Error(args)
			}
			reads.Add(1)
			return string(commJSON(standbySMSResult(euTestA))), nil
		}
		w := commWatcher{}
		poll := func(event bool, want int32) {
			w.pollStandby(event, true)
			synctest.Wait()
			if reads.Load() != want {
				t.Fatalf("got %d reads, want %d", reads.Load(), want)
			}
		}
		rejected()
		poll(false, 1)
		time.Sleep(36 * time.Second)
		poll(false, 1)
		poll(true, 2)
		time.Sleep(36 * time.Second)
		poll(false, 3) // stale rejection cannot suppress a read
		time.Sleep(36 * time.Second)
		rejected()
		poll(false, 3)
		set(standbySample{at: time.Now(), registered: true})
		poll(false, 4)
		time.Sleep(2 * time.Minute)
		rejected()
		poll(false, 5)
	})
}
