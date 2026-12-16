package main

import (
	"fmt"
	"strings"
	"testing"
)

func TestEUAcceptedMatchesJournalWindow(t *testing.T) {
	simSandbox(t)
	for i := 1; i <= 66; i++ {
		id := fmt.Sprintf("%032x", i)
		s := euMock(t, euChip(), failure("fixture"))
		euStartDownload(2, M{"operation_id": id, "smdp": "test.invalid"}, false)
		if s.closed != 1 {
			t.Fatalf("job %d not accepted", i)
		}
	}
	j, err := euReadJournal()
	if err != nil || len(j.Previous) != 63 || len(euState.accepted) != 64 || !euState.accepted[j.ID] || j.Previous[0] != fmt.Sprintf("%032x", 3) {
		t.Fatalf("history mismatch: memory=%d, previous=%d, err=%v", len(euState.accepted), len(j.Previous), err)
	}
	for _, id := range j.Previous {
		if !euState.accepted[id] {
			t.Fatal("missing retained ID", id)
		}
	}
	euState.accepted = nil
	euState.job = nil
	euRecoverDownload()
	if len(euState.accepted) != 64 || !euState.accepted[j.ID] || !euState.accepted[j.Previous[0]] {
		t.Fatal("recovery lost the durable ID window")
	}
}

func TestEUInterruptedRecovery(t *testing.T) {
	simSandbox(t)
	id := strings.Repeat("c", 32)
	q := M{"slot": 2, "operation_id": id, "smdp": "test.invalid"}
	if r := euReserveJournal(id, 2, 123); r != nil {
		t.Fatal(r)
	}
	euRecoverDownload()
	if d := euJobStatus(); d["phase"] != "failed" || truth(d["running"]) {
		t.Fatal(d)
	}
	if !euBeforeSubmit(id, euTestEID, map[string]euProfile{euTestA: {}}) {
		t.Fatal("snapshot")
	}
	euRecoverDownload()
	if r := euAPI("euicc.download", q); !truth(r["needs_confirmation"]) {
		t.Fatal("replayed", r)
	}
	if r := euAPI("euicc.download", M{"operation_id": strings.Repeat("a", 32), "smdp": "test.invalid"}); r["accepted"] != false || r["pending_slot"] != 2 || euJobStatus()["operation_id"] != id {
		t.Fatal("unresolved journal replaced", r)
	}
	view := M{"ok": 1, "profiles_ok": true, "chip": M{"eid": euTestEID}, "profiles": []M{{"iccid": euTestA}}}
	euCheckRecovered(1, view)
	if truth(euJobStatus()["compared"]) {
		t.Fatal("wrong slot")
	}
	euCheckRecovered(2, view)
	if !strings.Contains(str(euJobStatus()["msg"]), "未变化") {
		t.Fatal(euJobStatus())
	}
	view["profiles"] = []M{{"iccid": euTestB}, {"iccid": euTestA}}
	euCheckRecovered(2, view)
	if d := euJobStatus(); !truth(d["needs_confirmation"]) || truth(d["ok"]) || !strings.Contains(str(d["msg"]), "已增加") {
		t.Fatal(d)
	}
	view["chip"] = M{"eid": strings.Repeat("9", 32)}
	euCheckRecovered(2, view)
	if !strings.Contains(str(euJobStatus()["msg"]), "不符") {
		t.Fatal(euJobStatus())
	}
	if truth(euAcknowledge(id, 1)["ok"]) || !truth(euAPI("euicc.download_ack", q)["ok"]) {
		t.Fatal("ack scope")
	}
	euRecoverDownload()
	if d := euJobStatus(); d["phase"] != "checked" || truth(d["needs_confirmation"]) {
		t.Fatal(d)
	}
	if r := euAPI("euicc.download", q); !truth(r["needs_confirmation"]) {
		t.Fatal("replay after acknowledgement", r)
	}
	for _, secret := range []string{euTestA, euTestB, euTestEID, "test.invalid"} {
		if strings.Contains(readText(euJournalPath), secret) {
			t.Fatal("private journal field")
		}
	}
}

func TestEUJournalResultAndCorruption(t *testing.T) {
	simSandbox(t)
	id := strings.Repeat("b", 32)
	if r := euReserveJournal(id, 2, 123); r != nil {
		t.Fatal(r)
	}
	if !euFinishJournal(id, M{"phase": "done", "finished_at": 129, "warning": "private", "activation_code": "private"}) {
		t.Fatal("finish")
	}
	euRecoverDownload()
	if d := euJobStatus(); !truth(d["ok"]) || num(d["elapsed_s"], 0) != 6 || str(d["warning"]) == "" || strings.Contains(readText(euJournalPath), "private") {
		t.Fatal(d)
	}
	if r := euReserveJournal(strings.Repeat("e", 32), 1, 130); r != nil {
		t.Fatal(r)
	}
	if !truth(euReserveJournal(id, 2, 140)["needs_confirmation"]) {
		t.Fatal("old id replay")
	}
	simTestWrite(t, euJournalPath, "corrupt")
	if r := euReserveJournal(id, 2, 141); r["accepted"] != false || readText(euJournalPath) != "corrupt" {
		t.Fatal(r)
	}
}
