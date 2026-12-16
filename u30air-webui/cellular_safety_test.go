package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestPanelPolicyPreserveInvalidJSON(t *testing.T) {
	simSandbox(t)
	for _, path := range []string{simSlotFile, euMetaFile, perfFile, logFile} {
		simTestWrite(t, path, "{")
		var result M
		switch path {
		case simSlotFile:
			simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
			result = simProbe(1, false, false)
		case euMetaFile:
			result = euSetNickname(euMock(t, M{"ok": 1}), euTestA, "card")
		case perfFile:
			result = perfSet(M{"swappiness": 10})
		case logFile:
			result = updateLogs(M{"auto_clean": false})
		}
		if truth(result["ok"]) || readText(path) != "{" {
			t.Error("invalid JSON replaced", path)
		}
	}
}

func TestSIMCardDBRejectsDamage(t *testing.T) {
	simSandbox(t)
	for _, raw := range []string{"", "{", "null", "[]", "{}", `{"cards":null}`, `{"cards":[]}`, `{"cards":{"` + euTestA + `":false}}`} {
		for _, op := range []string{"save", "ims", "nickname"} {
			simTestWrite(t, simCardsFile, raw)
			var ok bool
			switch op {
			case "save":
				ok = truth(simSaveCard(M{"iccid": euTestA, "notes": "test"})["ok"])
			case "ims":
				ok = simSyncNumber("+12025550101", "", euTestA)
			case "nickname":
				ok = truth(euSetNickname(euMock(t, M{"ok": 1}), euTestA, "card")["ok"])
			}
			if ok || readText(simCardsFile) != raw {
				t.Errorf("%s overwrote damaged profile %q", op, raw)
			}
		}
	}
}

func TestSIMSafetyRejectsFailedSnapshotAfterRepair(t *testing.T) {
	simSandbox(t)
	for _, path := range []string{simCardsFile, simSlotFile, euMetaFile} {
		simTestWrite(t, path, "{")
		var snapshot M
		switch path {
		case simCardsFile:
			snapshot = simCardDB()
			obj(snapshot["cards"])[euTestA] = M{"nickname": "new"}
		case simSlotFile:
			snapshot = simSlotCache()
			obj(snapshot["1"])["is_euicc"] = true
		case euMetaFile:
			snapshot = readJSON(path)
			snapshot["nicknames"] = M{euTestA: "new"}
		}
		// A later successful read cannot make the earlier empty snapshot safe.
		simTestWrite(t, path, vpnJSON(M{"cards": M{euTestB: M{"nickname": "keep"}}}))
		repaired := readText(path)
		if saveJSON(path, snapshot) == nil || readText(path) != repaired {
			t.Error("failed snapshot replaced recovered file", path)
		}
	}
}

func TestSIMSafetyUnreadableDB(t *testing.T) {
	simSandbox(t)
	if err := os.MkdirAll(pathFor(simCardsFile), 0700); err != nil {
		t.Fatal(err)
	}
	r := simSaveCard(M{"iccid": euTestA, "notes": "test"})
	if truth(r["ok"]) || !strings.Contains(str(r["error"]), "读取失败") || simSyncNumber("+12025550101", "", euTestA) {
		t.Fatal("read error mistaken for a missing file", r)
	}
}

func TestSIMCardPendingReadFailure(t *testing.T) {
	simSandbox(t)
	root := simTrafficStore()
	simTestWrite(t, filepath.Join(root, "active-iccid"), euTestA)
	simTestWrite(t, filepath.Join(root, "conf"), "DEVICE=sipa_eth0\n")
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}})
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if args[0] != "traffic.set" {
			t.Fatal(bin, args)
		}
		simTestWrite(t, simCardsFile, "{")
		return `{"ok":1}`, nil
	}
	r := simSaveCard(M{"iccid": euTestA, "slot": 1, "cap_gb": 1})
	if !truth(r["partial"]) || obj(r["traffic_failed"])["traffic_pending"] == nil || readText(simCardsFile) != "{" {
		t.Fatal("overwrote profile during pending update", r)
	}
}

func TestSIMProfileReadbackPerField(t *testing.T) {
	simSandbox(t)
	root := simTrafficStore()
	simTestWrite(t, filepath.Join(root, "active-iccid"), euTestA)
	conf := filepath.Join(root, "conf")
	simTestWrite(t, conf, "DEVICE=sipa_eth0\nPLAN=old\n")
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}})
	writes := 0
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if args[0] != "traffic.set" {
			t.Fatal(bin, args)
		}
		writes++
		// The tool acknowledges every field but only applies CAP. Missing PLAN is not an empty PLAN.
		simTestWrite(t, conf, "DEVICE=sipa_eth0\nCAP=1073741824\n")
		return `{"ok":1}`, nil
	}
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"nickname": "old"}}})
	r := simSaveCard(M{"iccid": euTestA, "slot": 1, "cap_gb": 1, "daily_gb": 2, "nickname": "", "warn_pct": 75, "reset_day": 3, "over_limit_action": "cut_data"})
	pending := arr(obj(obj(simCardDB()["cards"])[euTestA])["traffic_pending"])
	if !truth(r["partial"]) || writes != 7 || !slices.Equal(pending, []any{"CUT", "DAILY", "DAILY_CUT", "PLAN", "RESET_DAY", "WARN"}) {
		t.Fatal("unconfirmed fields cleared", writes, pending, r)
	}
}

func simMockDeploy(t *testing.T, lock func(string) (func(), error)) {
	t.Helper()
	old := euLockDeploy
	euLockDeploy = lock
	t.Cleanup(func() { euLockDeploy = old })
}

func TestSIMDeployBlocksSwitches(t *testing.T) {
	simSandbox(t)
	attempts := 0
	simMockDeploy(t, func(path string) (func(), error) {
		if path != pathFor(euDeployLock) {
			t.Fatal(path)
		}
		attempts++
		return nil, errors.New("busy")
	})
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		t.Errorf("command during deployment: %s %v", bin, args)
		return "", errors.New("blocked")
	}
	for _, method := range []string{"sim.switch", "sim.flash_switch"} {
		if r := simAPI(method, M{"slot": 2}); truth(r["ok"]) || !strings.Contains(str(r["error"]), "稍后") {
			t.Error(method, r)
		}
	}
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}})
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"over_limit_action": "switch_sim"}}})
	simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
	q := simQuota{switched: map[string]bool{}, cooldown: map[string]time.Time{}}
	q.check(time.Now())
	if attempts != 3 || len(q.cooldown) != 0 || len(q.switched) != 0 {
		t.Fatal(attempts, q)
	}
	if !simChangeLock.TryLock() {
		t.Fatal("SIM lock leaked")
	}
	simChangeLock.Unlock()
}

func TestSIMSafetyDeployWorkerLifetime(t *testing.T) {
	for _, method := range []string{"sim.switch", "sim.flash_switch"} {
		t.Run(method, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				simSandbox(t)
				oldCancel := simState.cancel
				defer func() { simState.cancel = oldCancel }()
				locked := false
				simMockDeploy(t, func(string) (func(), error) {
					locked = true
					return func() { locked = false }, nil
				})
				proceed := make(chan struct{})
				commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
					if bin == simTool && args[0] == "status" {
						return `{"ok":1,"active":1,"wan_up":true,"capabilities":{"temporary_switch":true}}`, nil
					}
					<-proceed
					return "", errors.New("mock broker unavailable")
				}
				r := simAPI(method, M{"slot": 2})
				synctest.Wait()
				if !truth(r["started"]) || !locked {
					t.Error("worker lost deployment lock", r)
				}
				close(proceed)
				synctest.Wait()
				if locked || !simChangeLock.TryLock() {
					t.Fatal("locks leaked after worker failure")
				}
				simChangeLock.Unlock()
			})
		})
	}
}

func TestSIMFlashRecoveryRetries(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		simSandbox(t)
		commFixture(t, simFlashMarker, M{"orig_slot": 1, "target_slot": 2, "held": false})
		simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
		simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
		simTestWrite(t, filepath.Join(simTrafficStore(), "conf"), "DEVICE=sipa_eth0\n")
		var tries []time.Time
		locked := false
		simMockDeploy(t, func(string) (func(), error) {
			tries = append(tries, time.Now())
			if len(tries) < 3 {
				return nil, errors.New("busy")
			}
			euState.job["running"] = len(tries) == 3
			locked = true
			return func() { locked = false }, nil
		})
		active, switches := 2, 0
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			if !locked {
				return "", errors.New("unlocked")
			}
			switch bin {
			case simTool:
				if args[0] == "status" {
					return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":true,"capabilities":{"temporary_switch":true}}`, active), nil
				}
				if args[0] == "switch" && args[1] == "1" {
					if len(tries) != 5 {
						t.Fatal("recovery during call or eSIM write")
					}
					switches++
					active = 1
					return "", nil
				}
			case simATBin:
				switch args[len(args)-1] {
				case "AT+CLCC":
					if len(tries) == 4 {
						return "+CLCC: 1,0,0,0,0\nOK", nil
					}
				case "AT+CPIN?":
					return "+CPIN: READY", nil
				case "AT+CCID":
					return "+CCID: " + euTestA, nil
				}
				return "OK", nil
			}
			t.Fatal(bin, args)
			return "", nil
		}
		err := simRecoverFlash()
		if err != nil || locked || switches != 1 || len(tries) != 5 || tries[1].Sub(tries[0]) <= 0 ||
			tries[2].Sub(tries[1]) <= tries[1].Sub(tries[0]) || euExists(pathFor(simFlashMarker)) || !truth(obj(simStatus()["flash"])["ok"]) {
			t.Fatal(err, tries, switches, simStatus())
		}
	})
}

func TestSIMFlashRecoverySuperseded(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		simSandbox(t)
		commFixture(t, simFlashMarker, M{"orig_slot": 1, "target_slot": 2, "held": false})
		simChangeLock.Lock()
		done := make(chan error, 1)
		go func() { done <- simRecoverFlash() }()
		synctest.Wait()
		if !truth(obj(simStatus()["flash"])["running"]) {
			t.Error("missing retry status")
		}
		// A manual switch succeeded before the retry.
		err := simRemove(simFlashMarker)
		simChangeLock.Unlock()
		if err != nil {
			t.Fatal(err)
		}
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			t.Errorf("stale recovery tried %s %v", bin, args)
			return "", errors.New("unexpected")
		}
		if err := <-done; err != nil || truth(obj(simStatus()["flash"])["running"]) {
			t.Fatal(err, simStatus())
		}
	})
}

func TestSIMFlashRecoveryBounded(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		simSandbox(t)
		commFixture(t, simFlashMarker, M{"orig_slot": 1, "target_slot": 2, "held": false})
		attempts := 0
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
		defer cancel()
		old := simState.ctx
		simState.ctx = ctx
		defer func() { simState.ctx = old }()
		simMockDeploy(t, func(string) (func(), error) { attempts++; return nil, errors.New("busy") })
		start := time.Now()
		err := simRecoverFlash()
		fl := obj(simStatus()["flash"])
		if err == nil || attempts != 8 || time.Since(start) < 210*time.Second || ctx.Err() != nil ||
			fl["phase"] != "failed" || truth(fl["running"]) || str(fl["error"]) == "" || !euExists(pathFor(simFlashMarker)) {
			t.Fatal("recovery did not stop safely", attempts, fl)
		}
	})
}
