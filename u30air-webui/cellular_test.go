package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestSIMSlotProbeAndCommandLock(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	var commands []string
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin != simATBin {
			t.Fatalf("unexpected hardware toggle %s", bin)
		}
		cmd := args[len(args)-1]
		commands = append(commands, cmd)
		switch cmd {
		case "AT+CFUN?":
			return "+CFUN: 2\nOK", nil
		case "AT+CPIN?":
			return "+CPIN: READY\nOK", nil
		case "AT+CCID":
			return "ERROR", nil
		case "AT+CRSM=176,12258,0,0,10":
			return `+CRSM: 144,0,"981032547698103254F6"`, nil
		case "AT+CIMI":
			return "460001234567890\nOK", nil
		case "AT+CRSM=178,12032,1,4,0":
			return "+CRSM: 144,0,\"61124F10" + euAidA + "\"", nil
		}
		return "ERROR", nil
	}
	r := simAPI("sim.probe_slot", M{"slot": 2})
	if !truth(r["contact_ok"]) || r["is_euicc"] != true || r["iccid"] != euTestA || r["carrier"] != "中国移动" || len(commands) != 9 {
		t.Fatal(r, commands)
	}
	if _, e := simAT(2, "AT+CSQ\nATD", 1, 1); e == nil {
		t.Fatal("compound command accepted")
	}
	simTestWrite(t, "/run/mu300/sim-switching", "1")
	if _, e := simAT(2, "AT+CSQ", 1, 1); e == nil || len(commands) != 9 {
		t.Fatal("command issued during switch")
	}
}
func TestSIMMissingBrokerNeverWakesOnRead(t *testing.T) {
	simSandbox(t)
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		t.Fatalf("unexpected command %s", bin)
		return "", nil
	}
	r := simAPI("sim.probe_slot", M{"slot": 2, "power_sim": false})
	if r["cpin"] != "BROKER_DOWN" {
		t.Fatal(r)
	}
	if truth(simAPI("sim.probe_slot", M{"slot": 3})["ok"]) {
		t.Fatal("bad slot")
	}
}
func TestSIMPhoneMergeAndAmbiguity(t *testing.T) {
	simSandbox(t)
	if r := simSaveCard(M{"iccid": euTestA, "phone": "+123456789"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if simSyncNumber("+999999", simMaskICCID(euTestA), "") || simCardPhones()[euTestA] != "+123456789" {
		t.Fatal("IMS overwrote manual number")
	}
	sameMask := "8901234999999993456"
	if r := simSaveCard(M{"iccid": sameMask, "phone": "987654321"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	p := simCardPhones()
	if p["3456"] != "" || p[simMaskICCID(euTestA)] != "" || p[sameMask] != "987654321" {
		t.Fatal("ambiguous phone fallback")
	}
}
func TestSIMSwapRollbackAndInterruptedRestore(t *testing.T) {
	for _, failureAt := range []string{"save", "stop", "start", "is-active", "json", "mismatch", "restore", "success"} {
		t.Run(failureAt, func(t *testing.T) {
			simSandbox(t)
			root := simTrafficStore()
			simTestWrite(t, "/run/mu300/sim-slot", "1")
			if err := saveJSON(simSlotFile, M{"1": M{"iccid": euTestB}}); err != nil {
				t.Fatal(err)
			}
			simTestWrite(t, filepath.Join(root, "active-iccid"), euTestA+"\n")
			simTestWrite(t, filepath.Join(root, "conf"), "DEVICE=sipa_eth0\n")
			const original = "mu300-traffic 1\nd 2026-12-12 30 50"
			simTestWrite(t, filepath.Join(root, "ledger"), original+"\n")
			simTestWrite(t, filepath.Join(root, "by-iccid", euTestB, "conf"), "CAP=999\nYEARLY=10000\n")
			blocked := false
			commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
				op := args[0]
				if (!blocked && op == failureAt) || (failureAt == "restore" && op == "start") {
					blocked = true
					return "", errors.New("simulated fault")
				}
				if op == "json" {
					dev := "sipa_eth8"
					if failureAt == "mismatch" {
						dev = "wrong"
					}
					return fmt.Sprintf(`{"cycle":{"used":0},"daily":{"used":0},"device":%q}`, dev), nil
				}
				return "", nil
			}
			ok := simSyncLedger(euTestB, 2)
			marker := filepath.Join(root, "active-iccid")
			pending := filepath.Join(root, "swap-pending")
			if failureAt == "restore" {
				if ok || !euExists(pathFor(pending)) || readText(marker) != euTestA {
					t.Fatal("lost recovery marker")
				}
				failureAt = "success"
				ok = simSyncLedger(euTestB, 2)
			}
			if euExists(pathFor(pending)) {
				t.Fatal("unresolved transaction")
			}
			if failureAt == "success" {
				conf := simConf(filepath.Join(root, "conf"))
				if !ok || readText(marker) != euTestB || readText(filepath.Join(root, "by-iccid", euTestA, "ledger")) != original || conf["DEVICE"] != "sipa_eth8" || conf["YEARLY"] != "10000" {
					t.Fatal("bad ledger switch", conf)
				}
			} else if ok || readText(marker) != euTestA || readText(filepath.Join(root, "ledger")) != original || readText(filepath.Join(root, "conf")) != "DEVICE=sipa_eth0" {
				t.Fatal("rollback failed")
			}
		})
	}
}
func TestSIMSavePartialAndRetryOnlyFailed(t *testing.T) {
	simSandbox(t)
	root := simTrafficStore()
	simTestWrite(t, filepath.Join(root, "active-iccid"), euTestA)
	simTestWrite(t, filepath.Join(root, "conf"), "DEVICE=sipa_eth0\n")
	if e := saveJSON(simSlotFile, M{"0": M{"iccid": euTestA}}); e != nil {
		t.Fatal(e)
	}
	var keys []string
	commandMock = func(_ time.Duration, input []byte, bin string, args ...string) (string, error) {
		if args[0] != "traffic.set" {
			t.Fatal(args)
		}
		var q M
		_ = json.Unmarshal(input, &q)
		key := str(q["key"])
		keys = append(keys, key)
		if key == "daily" && len(keys) == 2 {
			return `{"ok":0,"error":"fixture"}`, nil
		}
		conf := filepath.Join(root, "conf")
		simTestWrite(t, conf, simReplaceConf(readText(conf), strings.ToUpper(key), str(q["value"])))
		return `{"ok":1}`, nil
	}
	q := M{"iccid": euTestA, "slot": 1, "cap_gb": 1, "daily_gb": 1}
	a := simSaveCard(q)
	if a["partial"] != true || a["profile_saved"] != true || truth(a["ok"]) {
		t.Fatal(a)
	}
	b := simSaveCard(q)
	if !truth(b["ok"]) || !slices.Equal(keys, []string{"cap", "daily", "daily"}) {
		t.Fatal(b, keys)
	}
	simTestWrite(t, filepath.Join(root, "active-iccid"), euTestB)
	q["cap_gb"] = 2
	c := simSaveCard(q)
	if c["partial"] != true || len(keys) != 3 {
		t.Fatal("marker change did not stop writes", c, keys)
	}
}
func TestSIMSwitchConfirmedStateOnly(t *testing.T) {
	for _, tc := range []struct {
		obs   simObservation
		held  bool
		phase string
	}{
		{simObservation{2, true, "ok"}, false, "done"},
		{simObservation{2, false, "ok"}, true, "done"},
		{simObservation{2, false, "no_data_kept"}, false, "no_data_kept"},
		{simObservation{2, true, "no_data_kept"}, false, "no_data_kept"},
		{simObservation{1, false, "rolled_back"}, false, "rolled_back"},
		{simObservation{}, false, "unknown"},
		{simObservation{2, nil, "ok"}, false, "failed"},
	} {
		r := simOutcome(1, 2, tc.held, nil, tc.obs)
		if r["phase"] != tc.phase || truth(r["ok"]) != (tc.phase == "done") {
			t.Fatal(tc, r)
		}
	}
}
func TestSIMProtectActiveAndUnverifiedSlot(t *testing.T) {
	simSandbox(t)
	for _, state := range []string{`{"ok":1,"active":1}`, `{"ok":1,"busy":1,"capabilities":{"temporary_switch":true}}`, `{"ok":1,"active":0}`} {
		commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) {
			if name != simTool || !slices.Equal(args, []string{"status", "--json"}) {
				t.Fatal(name, args)
			}
			return state, nil
		}
		if truth(simAPI("sim.flash_switch", M{"slot": 2})["ok"]) {
			t.Fatal("unsafe temporary switch")
		}
		if !simChangeLock.TryLock() {
			t.Fatal("SIM lock leaked")
		}
		simChangeLock.Unlock()
	}
	simTestWrite(t, "/run/mu300/sim-active-unknown", "1")
	if truth(euReset(2, true)["ok"]) {
		t.Fatal("reset despite unknown active slot")
	}
}
func TestSIMFlashRestoresOriginalEvenAfterFailure(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	simTestWrite(t, "/run/mu300/wan-user-down", "1")
	active := 1
	var switched []string
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		switch bin {
		case simTool:
			if args[0] == "status" {
				return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":false,"capabilities":{"temporary_switch":true}}`, active), nil
			}
			if args[0] == "switch" {
				switched = append(switched, args[1])
				active = num(args[1], 0)
				if active == 2 {
					return "", errors.New("timeout after radio switch")
				}
				return "", nil
			}
		case "/usr/local/bin/mu300-api":
			return `{"ok":1,"messages":[]}`, nil
		case "/opt/mu300/bin/mu300-sim-boot-prep":
			return "", nil
		}
		t.Fatalf("unexpected call %s %v", bin, args)
		return "", nil
	}
	r := simFlashWorker(context.Background(), 1, 2, 30, true, true)
	if !slices.Equal(switched, []string{"2", "1"}) || r["actual_slot"] != 1 || r["wan_up"] != false || truth(r["ok"]) || !simHeld() || euExists(pathFor(simFlashMarker)) {
		t.Fatal(switched, r)
	}
}
func TestSIMQuotaBoundaries(t *testing.T) {
	now := time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		used M
		key  string
	}{
		{M{"trusted": false, "cycle_bytes": 20, "cap_bytes": 1}, ""},
		{M{"trusted": true, "today_bytes": 20, "daily_cap_bytes": 20}, "day:2027-01-01"},
		{M{"trusted": true, "cycle_bytes": 30, "cap_bytes": 20, "reset_day": 31}, "month:2026-12-31"},
		{M{"trusted": true, "yearly_cap_bytes": 100, "yearly_bytes": 100, "yearly_start": "2026-02-01"}, "year:2026-02-01"},
		{M{"trusted": true, "yearly_cap_bytes": 100}, "year:unknown"},
	} {
		if got := simQuotaPeriod(tc.used, M{}, now); got != tc.key {
			t.Fatal(tc, got)
		}
	}
}
func TestSIMFlashRejectsCorruptRecovery(t *testing.T) {
	simSandbox(t)
	before := []string{}
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		before = append(before, strings.Join(args, " "))
		return "", nil
	}
	simTestWrite(t, simFlashMarker, `{"orig_slot":1,"target_slot":1}`)
	if simRecoverFlash() == nil || !reflect.DeepEqual(before, []string{}) {
		t.Fatal(before)
	}
	if _, e := os.Stat(pathFor(simFlashMarker)); e != nil {
		t.Fatal("corrupt marker discarded")
	}
}
func TestSIMFlashPoweredDownBackupCard(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		simSandbox(t)
		simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
		simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
		store := simTrafficStore()
		simTestWrite(t, filepath.Join(store, "active-iccid"), euTestA)
		simTestWrite(t, filepath.Join(store, "conf"), "DEVICE=sipa_eth0\n")
		commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}, "1": M{"iccid": euTestB}})
		active := 1
		listCalls := 0
		var switched []string
		commandEnvMock = func(_ time.Duration, env []string, _ []byte, bin string, args ...string) (string, error) {
			if bin == simATBin {
				switch args[len(args)-1] {
				case "AT+CLCC":
					return "OK", nil
				case "AT+CFUN?":
					return "+CFUN: 1", nil
				case "AT+CPIN?":
					return "+CPIN: READY", nil
				case "AT+CIMI":
					return "460001234567890", nil
				case "AT+CCID":
					if slices.Contains(env, "MU300_SIM_SLOT=1") {
						return "+CCID: " + euTestB, nil
					}
					return "+CCID: " + euTestA, nil
				default:
					return "OK", nil
				}
			}
			if commandMock != nil {
				return commandMock(0, nil, bin, args...)
			}
			return "", nil
		}
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			switch bin {
			case simTool:
				switch args[0] {
				case "active":
					return fmt.Sprintf("%d", active-1), nil
				case "status":
					return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":true,"capabilities":{"temporary_switch":true}}`, active), nil
				case "switch":
					switched = append(switched, args[1])
					active = num(args[1], 0)
					simTestWrite(t, "/run/mu300/sim-slot", fmt.Sprintf("%d\n", active-1))
					return "", nil
				}
			case simATBin:
				if args[len(args)-1] == "AT+CLCC" {
					return "OK", nil
				}
				return "+CCID: " + euTestA, nil
			case "/usr/local/bin/mu300-api":
				switch args[0] {
				case "sms.list":
					listCalls++
					if active == 1 {
						// Backup slot is SFUN=3 powered down prior to switch.
						return `{"ok":0,"error":"sim powered down"}`, nil
					}
					if listCalls == 2 {
						return `{"ok":1,"messages":[{"id":"1","time":"100","sender":"Bank","text":"Old msg"}]}`, nil
					}
					return `{"ok":1,"messages":[{"id":"1","time":"100","sender":"Bank","text":"Old msg"},{"id":"2","time":"200","sender":"Auth","text":"Code 987654"}]}`, nil
				case "call.status":
					return `{"ok":1,"calls":[]}`, nil
				}
			case "/opt/mu300/bin/mu300-sim-boot-prep":
				return "", nil
			}
			t.Fatalf("unexpected call %s %v", bin, args)
			return "", nil
		}
		r := simFlashWorker(context.Background(), 1, 2, 15, true, true)
		if !truth(r["ok"]) || !slices.Equal(switched, []string{"2", "1"}) || active != 1 {
			t.Fatal(switched, r)
		}
		msgs, _ := r["captured_sms"].([]M)
		if len(msgs) != 1 || msgs[0]["id"] != "2" {
			t.Fatalf("expected only post-switch new message captured, got %v", r["captured_sms"])
		}

		// If reading still fails after powering up the target slot, flash switch must fail and roll back.
		switched = nil
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			switch bin {
			case simTool:
				switch args[0] {
				case "active":
					return fmt.Sprintf("%d", active-1), nil
				case "status":
					return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":true,"capabilities":{"temporary_switch":true}}`, active), nil
				case "switch":
					switched = append(switched, args[1])
					active = num(args[1], 0)
					simTestWrite(t, "/run/mu300/sim-slot", fmt.Sprintf("%d\n", active-1))
					return "", nil
				}
			case simATBin:
				if args[len(args)-1] == "AT+CLCC" {
					return "OK", nil
				}
				return "+CCID: " + euTestA, nil
			case "/usr/local/bin/mu300-api":
				if args[0] == "call.status" {
					return `{"ok":1,"calls":[]}`, nil
				}
				return `{"ok":0,"error":"channel dead"}`, nil
			case "/opt/mu300/bin/mu300-sim-boot-prep":
				return "", nil
			}
			t.Fatalf("unexpected call %s %v", bin, args)
			return "", nil
		}
		r = simFlashWorker(context.Background(), 1, 2, 15, true, true)
		if truth(r["ok"]) || !slices.Equal(switched, []string{"2", "1"}) || active != 1 {
			t.Fatal(switched, r)
		}

		// Conservative !baseline timestamp filtering: old rows stay in baseline,
		// ambiguous [switchStart-15s, switchStart) rows are kept in captured WITHOUT
		// triggering early return until a real post-switch SMS arrives (id=3).
		switched = nil
		oldTS := time.Now().Add(-2 * time.Minute).Format(time.DateTime)
		ambiguousTS := time.Now().Add(-2 * time.Second).Format(time.DateTime)
		smsPolls := 0
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			switch bin {
			case simTool:
				switch args[0] {
				case "active":
					return fmt.Sprintf("%d", active-1), nil
				case "status":
					return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":true,"capabilities":{"temporary_switch":true}}`, active), nil
				case "switch":
					switched = append(switched, args[1])
					active = num(args[1], 0)
					simTestWrite(t, "/run/mu300/sim-slot", fmt.Sprintf("%d\n", active-1))
					return "", nil
				}
			case simATBin:
				if args[len(args)-1] == "AT+CLCC" {
					return "OK", nil
				}
				return "+CCID: " + euTestA, nil
			case "/usr/local/bin/mu300-api":
				if args[0] == "call.status" {
					return `{"ok":1,"calls":[]}`, nil
				}
				if active == 1 {
					return `{"ok":0,"error":"sim powered down"}`, nil
				}
				smsPolls++
				if smsPolls == 1 {
					return fmt.Sprintf(`{"ok":1,"messages":[{"id":"1","time":%q,"sender":"Bank","text":"Old"},{"id":"2","time":%q,"sender":"Auth","text":"MaybeOld"}]}`, oldTS, ambiguousTS), nil
				}
				freshTS := time.Now().Add(time.Second).Format(time.DateTime)
				return fmt.Sprintf(`{"ok":1,"messages":[{"id":"1","time":%q,"sender":"Bank","text":"Old"},{"id":"2","time":%q,"sender":"Auth","text":"MaybeOld"},{"id":"3","time":%q,"sender":"OTP","text":"Code 998877"}]}`, oldTS, ambiguousTS, freshTS), nil
			case "/opt/mu300/bin/mu300-sim-boot-prep":
				return "", nil
			}
			t.Fatalf("unexpected call %s %v", bin, args)
			return "", nil
		}
		r = simFlashWorker(context.Background(), 1, 2, 15, true, true)
		if !truth(r["ok"]) || !slices.Equal(switched, []string{"2", "1"}) || str(r["note"]) == "" || smsPolls < 2 {
			t.Fatalf("expected ambiguous message not to exit early before id=3 poll: polls=%d switched=%v res=%v", smsPolls, switched, r)
		}
		msgs, _ = r["captured_sms"].([]M)
		if len(msgs) != 2 || msgs[0]["id"] != "2" || msgs[1]["id"] != "3" {
			t.Fatalf("expected id=2 and confirmed id=3 captured without old id=1, got %v", r["captured_sms"])
		}
	})
}

func TestSIMFlashLateAmbiguousPoll(t *testing.T) {
	// Late ambiguous-timestamp SMS arriving on a subsequent poll tick when !baseline must still not trigger early exit.
	synctest.Test(t, func(t *testing.T) {
		simSandbox(t)
		simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
		simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
		store := simTrafficStore()
		simTestWrite(t, filepath.Join(store, "active-iccid"), euTestA)
		simTestWrite(t, filepath.Join(store, "conf"), "DEVICE=sipa_eth0\n")
		commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}, "1": M{"iccid": euTestB}})
		lateActive := 1
		var lateSwitched []string
		latePolls := 0
		oldTS := time.Now().Add(-2 * time.Minute).Format(time.DateTime)
		ambiguousLateTS := time.Now().Add(-3 * time.Second).Format(time.DateTime)
		commandEnvMock = func(_ time.Duration, env []string, _ []byte, bin string, args ...string) (string, error) {
			if bin == simATBin {
				switch args[len(args)-1] {
				case "AT+CLCC":
					return "OK", nil
				case "AT+CFUN?":
					return "+CFUN: 1", nil
				case "AT+CPIN?":
					return "+CPIN: READY", nil
				case "AT+CIMI":
					return "460001234567890", nil
				case "AT+CCID":
					if slices.Contains(env, "MU300_SIM_SLOT=1") {
						return "+CCID: " + euTestB, nil
					}
					return "+CCID: " + euTestA, nil
				default:
					return "OK", nil
				}
			}
			if commandMock != nil {
				return commandMock(0, nil, bin, args...)
			}
			return "", nil
		}
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			switch bin {
			case simTool:
				switch args[0] {
				case "active":
					return fmt.Sprintf("%d", lateActive-1), nil
				case "status":
					return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":true,"capabilities":{"temporary_switch":true}}`, lateActive), nil
				case "switch":
					lateSwitched = append(lateSwitched, args[1])
					lateActive = num(args[1], 0)
					simTestWrite(t, "/run/mu300/sim-slot", fmt.Sprintf("%d\n", lateActive-1))
					return "", nil
				}
			case simATBin:
				if args[len(args)-1] == "AT+CLCC" {
					return "OK", nil
				}
				return "+CCID: " + euTestA, nil
			case "/usr/local/bin/mu300-api":
				if args[0] == "call.status" {
					return `{"ok":1,"calls":[]}`, nil
				}
				if lateActive == 1 {
					return `{"ok":0,"error":"sim powered down"}`, nil
				}
				latePolls++
				switch latePolls {
				case 1:
					return fmt.Sprintf(`{"ok":1,"messages":[{"id":"10","time":%q,"sender":"Bank","text":"Old"}]}`, oldTS), nil
				case 2:
					return fmt.Sprintf(`{"ok":1,"messages":[{"id":"10","time":%q,"sender":"Bank","text":"Old"},{"id":"11","time":%q,"sender":"Auth","text":"LateAmbiguous"}]}`, oldTS, ambiguousLateTS), nil
				default:
					confirmedTS := time.Now().Add(time.Second).Format(time.DateTime)
					return fmt.Sprintf(`{"ok":1,"messages":[{"id":"10","time":%q,"sender":"Bank","text":"Old"},{"id":"11","time":%q,"sender":"Auth","text":"LateAmbiguous"},{"id":"12","time":%q,"sender":"OTP","text":"Code 112233"}]}`, oldTS, ambiguousLateTS, confirmedTS), nil
				}
			case "/opt/mu300/bin/mu300-sim-boot-prep":
				return "", nil
			}
			t.Fatalf("unexpected call %s %v", bin, args)
			return "", nil
		}
		lateRes := simFlashWorker(context.Background(), 1, 2, 15, true, true)
		if !truth(lateRes["ok"]) || !slices.Equal(lateSwitched, []string{"2", "1"}) || latePolls < 3 {
			t.Fatalf("expected late ambiguous poll to wait for confirmed poll >=3, got polls=%d res=%v", latePolls, lateRes)
		}
		lateMsgs, _ := lateRes["captured_sms"].([]M)
		if len(lateMsgs) != 2 || lateMsgs[0]["id"] != "11" || lateMsgs[1]["id"] != "12" {
			t.Fatalf("expected ambiguous id=11 and confirmed id=12, got %v", lateRes["captured_sms"])
		}
	})
}

func TestSIMProbePowersOffEmptyStandbySlot(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	var cmds []string
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		switch bin {
		case simTool:
			return `{"ok":1,"active":1}`, nil
		case simATBin:
			cmd := args[len(args)-1]
			cmds = append(cmds, cmd)
			switch cmd {
			case "AT+CFUN?":
				return "+CFUN: 1", nil
			case "AT+CPIN?":
				return "+CME ERROR: SIM not inserted", nil
			default:
				return "OK", nil
			}
		}
		t.Fatalf("unexpected call %s %v", bin, args)
		return "", nil
	}
	res := simProbe(2, true, false)
	if !truth(res["ok"]) || truth(res["contact_ok"]) {
		t.Fatalf("unexpected probe result for empty slot: %#v", res)
	}
	if !slices.Equal(cmds, []string{"AT+CFUN?", "AT+CPIN?", "AT+SFUN=2", "AT+CPIN?", "AT+SFUN=3"}) {
		t.Fatalf("expected AT+SFUN=3 power-off after empty probe, got %v", cmds)
	}
}
