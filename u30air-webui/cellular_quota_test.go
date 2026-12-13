package main

import (
	"encoding/json"
	"path/filepath"
	"testing"
	"time"
)

func TestSIMQuotaRequiresCurrentCardAndReadback(t *testing.T) {
	simSandbox(t)
	root := simTrafficStore()
	marker, conf := filepath.Join(root, "active-iccid"), filepath.Join(root, "conf")
	simTestWrite(t, marker, euTestA)
	simTestWrite(t, conf, "DEVICE=sipa_eth0\nCAP=1024\n")
	simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}})
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"nickname": "existing", "cap_gb": 0}}})
	original := readText(simCardsFile)
	cid, writes := euTestB, 0
	commandMock = func(_ time.Duration, input []byte, bin string, args ...string) (string, error) {
		if bin == simATBin && args[len(args)-1] == "AT+CCID" {
			return "+CCID: " + cid, nil
		}
		var req M
		if args[0] != "traffic.set" || json.Unmarshal(input, &req) != nil || req["key"] != "cap" || req["value"] != "0" {
			t.Fatal(bin, args, req)
		}
		writes++
		profile := obj(obj(simCardDB()["cards"])[euTestA])
		if simQuotaPeriod(M{"trusted": true, "cycle_bytes": 20, "cap_bytes": 10}, profile, time.Now()) != "pending" {
			t.Fatal("in-flight profile allowed automatic failover", profile)
		}
		if writes > 1 {
			simTestWrite(t, conf, "DEVICE=sipa_eth0\nCAP=0\n")
		}
		return `{"ok":1}`, nil
	}
	q := M{"slot": 1, "require_active": true, "cap_gb": 0}
	reject := func() {
		t.Helper()
		if r := simSaveCard(q); truth(r["ok"]) || truth(r["profile_saved"]) || writes != 0 || readText(simCardsFile) != original {
			t.Fatal("stale quota request modified data", r)
		}
	}
	reject() // no card supplied
	q["iccid"] = euTestA
	reject() // physical card changed after the slot was cached
	cid = euTestA
	simTestWrite(t, marker, euTestB)
	reject()
	simTestWrite(t, marker, euTestA)
	simChangeLock.Lock()
	func() {
		defer simChangeLock.Unlock()
		reject()
	}()
	if r := simSaveCard(q); truth(r["ok"]) || !truth(r["partial"]) || obj(r["traffic_failed"])["cap"] == nil {
		t.Fatal("tool reported success but live cap did not change", r)
	}
	if r := simSaveCard(q); !truth(r["ok"]) || writes != 2 {
		t.Fatal("failed to reconcile live settings", r)
	}
	profile := obj(obj(simCardDB()["cards"])[euTestA])
	if profile["traffic_pending"] != nil || profile["nickname"] != "existing" {
		t.Fatal("profile lost or left pending", profile)
	}
	// A process can stop after the tool wrote the setting but before the
	// profile was confirmed. Recovery should skip already correct live values.
	profile["traffic_pending"] = []string{"CAP"}
	commFixture(t, simCardsFile, M{"cards": M{euTestA: profile}})
	if r := simSaveCard(q); !truth(r["ok"]) || writes != 2 {
		t.Fatal("unchanged value rewritten", r)
	}
	if recovered := obj(obj(simCardDB()["cards"])[euTestA]); recovered["traffic_pending"] != nil {
		t.Fatal("interrupted save did not recover", recovered)
	}
}

func TestSIMQuotaRawConfig(t *testing.T) {
	simSandbox(t)
	simTestWrite(t, "/etc/mu300/mobile-data.conf", "MU300_APN='test.apn'\n")
	if simAPN(1)["apn"] != "test.apn" {
		t.Fatal("APN lost shell quoting support")
	}
	root := simTrafficStore()
	conf := filepath.Join(root, "conf")
	simTestWrite(t, filepath.Join(root, "active-iccid"), euTestA)
	simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}})
	const good = "DEVICE=sipa_eth0\nCAP=1073741824\n"
	q := M{"slot": 1, "iccid": euTestA, "require_active": true, "cap_gb": 1}
	writes := 0
	commandMock = func(_ time.Duration, input []byte, bin string, args ...string) (string, error) {
		if bin == simATBin && args[len(args)-1] == "AT+CCID" {
			return "+CCID: " + euTestA, nil
		}
		var req M
		if args[0] != "traffic.set" || json.Unmarshal(input, &req) != nil || req["key"] != "cap" || req["value"] != "1073741824" {
			t.Fatal(bin, args, req)
		}
		writes++
		return `{"ok":1}`, nil // leave the invalid value in place
	}
	for i, invalid := range []string{"'1073741824'", `"1073741824"`, " 1073741824", "1073741824 ", "1073741824\r", ""} {
		simTestWrite(t, conf, good+"CAP="+invalid+"\n")
		r := simSaveCard(q)
		if writes != i+1 || truth(r["ok"]) || !truth(r["partial"]) || obj(r["traffic_failed"])["cap"] == nil {
			t.Fatal("invalid last value accepted", i, writes, r)
		}
	}
	// Only exact KEY= lines participate, with the last matching line winning.
	simTestWrite(t, conf, "CAP=bad\n"+good+" CAP=0\nCAP =0\n#CAP=0\ninvalid\n")
	if r := simSaveCard(q); !truth(r["ok"]) || writes != 6 || obj(r["profile"])["traffic_pending"] != nil {
		t.Fatal("incorrect duplicate handling", writes, r)
	}
}

func TestSIMQuotaRejectsWrongTrafficInterface(t *testing.T) {
	simSandbox(t)
	root := simTrafficStore()
	simTestWrite(t, filepath.Join(root, "active-iccid"), euTestA)
	simTestWrite(t, filepath.Join(root, "conf"), "DEVICE=sipa_eth0\n")
	simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}})
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"over_limit_action": "switch_sim"}}})
	now := time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)
	q := simQuota{switched: map[string]bool{}, cooldown: map[string]time.Time{}}
	row := M{"clock": 1, "available": 1, "daily": M{"used": 0}, "cycle": M{"used": 20}, "cap": M{"bytes": 10}}
	raw := M{"ok": 1, "traffic": row}
	reads := 0
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == simATBin && args[len(args)-1] == "AT+CCID" {
			return "+CCID: " + euTestA, nil
		}
		if args[0] != "traffic.get" {
			t.Fatal("unexpected failover activity", bin, args)
		}
		reads++
		out, err := json.Marshal(raw)
		return string(out), err
	}
	for i, wrong := range []any{nil, "", "sipa_eth8"} {
		row["device"] = wrong
		if usage := simActiveSummary(true); truth(usage["trusted"]) || usage["cycle_bytes"] != nil || usage["warning"] == "" {
			t.Fatal("displayed mismatched traffic", usage)
		}
		q.check(now)
		if reads != (i+1)*2 || len(q.cooldown) != 0 {
			t.Fatal("wrong interface entered failover", wrong, reads)
		}
	}
	for slot, name := range map[int]string{1: "sipa_eth0", 2: "sipa_eth8"} {
		row["device"] = name
		if !truth(simSlotSummary(slot, raw)["trusted"]) || truth(simSlotSummary(3-slot, raw)["trusted"]) || truth(simSlotSummary(0, raw)["trusted"]) {
			t.Fatal("wrong slot trust", slot)
		}
	}
}
