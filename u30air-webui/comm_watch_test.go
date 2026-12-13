package main

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

func TestCommFlashAndPollShareSMSHistory(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		simSandbox(t)
		commFixture(t, "/run/mu300-at4/cmd", "")
		commFixture(t, "/run/mu300/wan-user-down", "1")
		commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture"})
		old := M{"id": 10, "time": "2025-01-01", "sender": "fixture", "text": "old"}
		fresh := M{"id": 11, "time": "2026-01-01", "sender": "fixture", "text": "OTP 123456"}
		rows := []M{old}
		active := 1
		commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
			switch bin {
			case simTool:
				switch args[0] {
				case "status":
					return fmt.Sprintf(`{"ok":1,"active":%d,"wan_up":false,"capabilities":{"temporary_switch":true}}`, active), nil
				case "switch":
					active = num(args[1], 0)
					if active == 2 {
						rows = append(rows, fresh)
					}
					return "", nil
				}
			case "/usr/local/bin/mu300-api":
				if args[0] == "sms.list" {
					return string(commJSON(M{"ok": 1, "messages": rows})), nil
				}
			case "/opt/mu300/bin/mu300-sim-boot-prep":
				return "", nil
			}
			t.Fatalf("unexpected command %s %v", bin, args)
			return "", nil
		}
		w := commWatcher{}
		w.pollSMS(1, false)
		result := simFlashWorker(context.Background(), 1, 2, 30, true, true)
		if len(commListOf(result["captured_sms"])) != 1 || active != 1 {
			t.Fatal(result)
		}
		w.pollSMS(2, true)
		queue := commListOf(readJSON(commQueue)["items"])
		if len(queue) != 1 || queue[0]["category"] != "flash_sms" || queue[0]["otp_code"] != "123456" {
			t.Fatal(queue)
		}
		// Simulate a restart after delivery with no retry file or 90s dedup cache.
		commFixture(t, commQueue, M{})
		restarted := commWatcher{}
		restarted.pollSMS(2, true)
		if pushStats()["pending"] != 0 {
			t.Fatal("history replayed after restart")
		}
	})
}

func TestCommSMSBaselineAndCardIsolation(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture"})
	commFixture(t, commSeen, M{"sms": []string{"1:20:legacy"}})
	commFixture(t, "/run/mu300-at4/cmd", "")
	rows := []M{}
	commandMock = func(_ time.Duration, _ []byte, _ string, args ...string) (string, error) {
		if args[0] != "sms.list" {
			t.Fatal(args)
		}
		return string(commJSON(M{"ok": 1, "messages": rows})), nil
	}
	w := commWatcher{}
	for i, id := range []string{euTestA, euTestB} {
		commFixture(t, simSlotFile, M{"1": M{"iccid": id}})
		rows = []M{}
		if i == 0 {
			for n := range 101 {
				rows = append(rows, M{"id": n, "time": "2025", "text": "old"})
			}
		}
		w.pollSMS(2, true)
		if len(rows) > 0 {
			rows = rows[1:]
			w.pollSMS(2, true)
		}
		if pushStats()["pending"] != i {
			t.Fatal("first snapshot or a newly exposed old row was sent")
		}
		rows = append(rows, M{"id": 1, "time": "2026", "sender": "fixture", "text": "new message"})
		w.pollSMS(2, true)
		w.pollSMS(2, true)
		if pushStats()["pending"] != i+1 {
			t.Fatal("same index on a different card was suppressed or replayed", i, pushStats())
		}
	}
	commFixture(t, simSlotFile, M{"1": M{"iccid": euTestA}})
	w.pollSMS(2, true)
	if pushStats()["pending"] != 2 {
		t.Fatal("returning to a known card replayed SMS")
	}
	for _, secret := range []string{euTestA, euTestB, "fixture", "new message"} {
		if strings.Contains(readText(commSeen), secret) {
			t.Fatal("private data in SMS history")
		}
	}
}

func TestCommSMSConcurrentCaptureAndPartialFailure(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture", "bark_url": "https://example.invalid/key"})
	card := commSMSCard(2)
	rows := []M{{"id": 9, "time": "today", "text": "new"}}
	commTrackSMS(2, card, nil, "sms")
	commFixture(t, commQueue, "corrupt")
	commTrackSMS(2, card, rows, "flash_sms")
	commFixture(t, commQueue, M{})
	var wg sync.WaitGroup
	for _, category := range []string{"sms", "flash_sms"} {
		wg.Go(func() { commTrackSMS(2, card, rows, category) })
	}
	wg.Wait()
	if pushStats()["pending"] != 2 {
		t.Fatal("queue failure consumed the message or concurrent paths duplicated it")
	}
	delivered := map[string]int{}
	commHTTP = func(_ context.Context, endpoint string, _ []byte, _ map[string]string, _ time.Duration) (int, M) {
		delivered[endpoint]++
		if strings.HasSuffix(endpoint, "/fixture") && delivered[endpoint] == 1 {
			return 503, nil
		}
		return 200, M{"code": 200}
	}
	if pushDrain(true) != 2 || pushStats()["pending"] != 1 {
		t.Fatal("partial failure should retain only the failing target")
	}
	commTrackSMS(2, card, rows, "sms")
	commTrackSMS(2, card, rows, "flash_sms")
	if pushDrain(true) != 1 || pushStats()["pending"] != 0 || delivered["https://example.invalid/push"] != 1 || delivered["https://example.invalid/fixture"] != 2 {
		t.Fatal(delivered)
	}
}
