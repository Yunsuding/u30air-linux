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
