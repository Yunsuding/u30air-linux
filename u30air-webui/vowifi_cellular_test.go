package main

import (
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func cellInboxFixture(t *testing.T, sample func(int32) M) *atomic.Int32 {
	t.Helper()
	commSandbox(t)
	commFixture(t, "/run/mu300/sim-slot", "0")
	commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA, "cpin": "READY"}, "1": M{"iccid": euTestB}})
	var calls atomic.Int32
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == "/usr/local/bin/mu300-api" && len(args) == 1 {
			switch args[0] {
			case "sms.list":
				return string(commJSON(sample(calls.Add(1)))), nil
			case "sms.delete":
				return `{"ok":1}`, nil
			}
		}
		t.Errorf("unexpected command %s %v", bin, args)
		return `{"ok":0}`, nil
	}
	return &calls
}

func cellInboxSample(n int32) M {
	return M{"ok": 1, "messages": []M{{"id": n, "sender": "test", "unread": true}}}
}

func cellInboxPoll(t *testing.T) {
	t.Helper()
	// A faster poller makes the single prefetch overlap live cache hits.
	for i := range 5 {
		if i > 0 {
			time.Sleep(4 * time.Second)
		}
		if rows, ok := voCellular(false); !ok || len(rows) != 1 || num(rows[0]["id"], 0) != 1 {
			t.Fatal("missing initial sample", rows)
		}
	}
}

func TestVoCellularPollLatency(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		calls := cellInboxFixture(t, func(n int32) M {
			time.Sleep(1080 * time.Millisecond)
			rows := []M{{"id": "first", "time": "01", "unread": true}}
			if n > 1 {
				rows = append(rows, M{"id": "new", "time": "02", "unread": true})
			}
			return M{"ok": 1, "messages": rows}
		})
		start := time.Now()
		q := M{"compact": true, "page_size": 40, "view": "timeline"}
		for i := range 108 {
			time.Sleep(time.Until(start.Add(time.Duration(i) * 6 * time.Second)))
			before := time.Now()
			page := voInboxAPI("inbox", q)
			if page["cellular_ok"] != true || i > 0 && time.Since(before) != 0 {
				t.Fatalf("poll %d waited %v for the modem or lost its sample: %v", i, time.Since(before), page)
			}
			switch i {
			case 0, 4:
				rows := commListOf(page["items"])
				if len(rows) != 1 || rows[0]["channel"] != "cellular" || rows[0]["iccid_masked"] != simMaskICCID(euTestA) ||
					page["total_unread"] != 1+i/4 || i == 4 && rows[0]["id"] != "new" {
					t.Fatal("incorrect unread count or delta", page)
				}
				q["revision"], q["known"] = page["revision"], page["item_keys"]
			default:
				if page["unchanged"] != true {
					t.Fatal("unchanged inbox transferred again", page)
				}
			}
		}
		n := calls.Load()
		time.Sleep(5 * time.Minute)
		synctest.Wait() // Finish the last scheduled read before restoring the sandbox.
		if n != 27 || calls.Load() != n+1 {
			t.Fatalf("excessive, missing or recurring modem work: %d, after idle %d", n, calls.Load())
		}
		t.Logf("108 simulated 6 s polls, 1.08 s modem latency, %d samples, 1 blocking cold poll, 0 blocking warm polls", n)
	})
}

func TestVoCellularConcurrentRefresh(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		release := make(chan struct{})
		calls := cellInboxFixture(t, func(n int32) M {
			switch n {
			case 2:
				<-release
			case 3:
				return M{"ok": 0}
			case 4:
				return M{"ok": 1, "messages": []M{}}
			}
			return cellInboxSample(n)
		})
		cellInboxPoll(t)
		time.Sleep(3 * time.Second)
		if rows, ok := voCellular(false); !ok || num(rows[0]["id"], 0) != 1 || calls.Load() != 2 {
			t.Fatal("valid cache not available during prefetch")
		}
		results := make(chan bool, 16)
		for _, force := range []bool{true, false} {
			if !force {
				time.Sleep(2 * time.Second)
			}
			for range 8 {
				go func() {
					rows, ok := voCellular(force)
					results <- ok && len(rows) == 1 && num(rows[0]["id"], 0) == 2
				}()
			}
			synctest.Wait()
			if len(results) != 0 || calls.Load() != 2 {
				t.Fatal("force or expired read bypassed the pending sample")
			}
		}
		close(release)
		for range 16 {
			if !<-results {
				t.Fatal("lost the coalesced result")
			}
		}
		if page := voInboxAPI("inbox", M{"force_cellular": true}); page["cellular_ok"] != false || page["count"] != 0 {
			t.Fatal("failed refresh served stale data", page)
		}
		if rows, ok := voCellular(false); !ok || len(rows) != 0 || calls.Load() != 4 {
			t.Fatal("confirmed empty response confused with failure", rows)
		}
	})
}

func TestVoCellularWatchAndForce(t *testing.T) {
	for _, mode := range []string{"watch", "force", "switch", "failure"} {
		t.Run(mode, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				calls := cellInboxFixture(t, func(n int32) M {
					if mode == "failure" && n == 2 {
						return M{"ok": 0}
					}
					return cellInboxSample(n)
				})
				cellInboxPoll(t)
				want := 2
				switch mode {
				case "watch":
					(&commWatcher{}).pollSMS(1, false)
					if len(commListOf(readJSON(commSeen)["sms_cards"])) != 1 {
						t.Fatal("watcher did not update its own baseline")
					}
				case "force":
					if rows, ok := voCellular(true); !ok || num(rows[0]["id"], 0) != 2 {
						t.Fatal("force did not bypass the warm cache")
					}
				case "switch":
					commFixture(t, simSlotFile, M{"0": M{"iccid": simOtherMaskOwner}})
				case "failure":
					want = 3
				}
				time.Sleep(3 * time.Second)
				if rows, ok := voCellular(false); !ok || num(rows[0]["id"], 0) != want || int(calls.Load()) != want {
					t.Fatal("stale or duplicated refresh", rows, calls.Load())
				}
			})
		})
	}
}

func TestVoCellularIdentity(t *testing.T) {
	calls := cellInboxFixture(t, func(n int32) M {
		switch n {
		case 1:
			commFixture(t, simSlotFile, M{"0": M{"iccid": simOtherMaskOwner}})
		case 2:
			commFixture(t, "/run/mu300/sim-slot", "1")
			commFixture(t, "/run/mu300/sim-slot", "0")
		case 3:
			return M{"ok": 1, "messages": []M{{"id": n, "iccid": euTestA}}}
		}
		return cellInboxSample(n)
	})
	for i := range 3 {
		if rows, ok := voCellular(false); ok || rows != nil {
			t.Fatalf("unconfirmed read %d leaked across activations: %v", i+1, rows)
		}
	}
	if _, ok := voCellular(false); !ok {
		t.Fatal("failed to recover")
	}
	for _, card := range []M{{}, {"iccid": "123"}, {"iccid": simOtherMaskOwner, "cpin": "UNKNOWN"}} {
		commFixture(t, simSlotFile, M{"0": card})
		if _, ok := voCellular(false); ok || calls.Load() != 4 {
			t.Fatal("read through an unknown identity")
		}
	}
	commFixture(t, simSlotFile, M{"1": M{"iccid": euTestB}})
	commFixture(t, "/run/mu300/sim-slot", "1")
	if _, ok := voCellular(true); ok || calls.Load() != 4 {
		t.Fatal("missing SIM 2 broker")
	}
	commFixture(t, "/run/mu300-at4/cmd", "")
	if rows, ok := voCellular(false); !ok || rows[0]["slot"] != 2 || rows[0]["iccid_masked"] != simMaskICCID(euTestB) {
		t.Fatal("wrong SIM 2 data", rows)
	}
	commFixture(t, "/run/mu300/sim-switching", "")
	if _, ok := voCellular(false); ok || calls.Load() != 5 {
		t.Fatal("served data during a switch")
	}
}

func TestVoCellularDeleteDuringPrefetch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		release := make(chan struct{})
		calls := cellInboxFixture(t, func(n int32) M {
			if n == 2 {
				<-release
			}
			if n >= 3 {
				return M{"ok": 1, "messages": []M{}}
			}
			return cellInboxSample(n)
		})
		cellInboxPoll(t)
		time.Sleep(3 * time.Second)
		if r := commAPI("sms.delete", M{"slot": 1, "id": "all"}); !truth(r["ok"]) {
			t.Fatal(r)
		}
		close(release)
		synctest.Wait()
		if rows, ok := voCellular(false); !ok || len(rows) != 0 || calls.Load() != 4 {
			t.Fatal("late prefetch resurrected a deleted message", rows)
		}
	})
}
