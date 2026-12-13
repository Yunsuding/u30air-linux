package main

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

func TestCommIMSBootBeforeEventAdmission(t *testing.T) {
	commSandbox(t)
	now := time.Now()
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture"})
	before := now.Add(-time.Hour)
	if err := os.Chtimes(pathFor(commConf), before, before); err != nil {
		t.Fatal(err)
	}
	var rows []M
	for i, at := range []int64{0, now.Add(-10 * time.Minute).UnixMilli(), now.Add(-time.Second).UnixMilli(), now.Add(-2 * time.Hour).UnixMilli()} {
		rows = append(rows, M{"slot": 2, "kind": "sms", "direction": "inbound", "channel": "vowifi", "id": fmt.Sprint(i), "peer": "sender", "text": "hello", "time": "fixture", "push_at_ms": at})
	}
	rows[1]["otp_code"] = "123456"
	commFixture(t, voMessages, rows)
	smsRecoverSpool()
	jobs := commListOf(readJSON(commQueue)["items"])
	if len(jobs) != 1 || obj(jobs[0]["meta"])["voice_msg_id"] != "2" {
		t.Fatal(jobs)
	}
	if err := pushFinish(jobs[0], true, ""); err != nil {
		t.Fatal(err)
	}
	smsRecoverSpool()
	if pushStats()["pending"] != 0 {
		t.Fatal("already delivered")
	}
}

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
		for _, secret := range []string{"fixture", "123456", "OTP ", "https://"} {
			if strings.Contains(readText(commSeen), secret) {
				t.Fatal("plaintext in SMS outbox")
			}
		}
		// A reboot before delivery must rebuild the flash notification from
		// the original message, not send it as a new ordinary SMS.
		commFixture(t, commQueue, M{})
		w.pollSMS(2, true)
		queue = commListOf(readJSON(commQueue)["items"])
		if len(queue) != 1 || queue[0]["category"] != "flash_sms" || queue[0]["otp_code"] != "123456" {
			t.Fatal(queue)
		}
		http := commHTTP
		defer func() { commHTTP = http }()
		commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) { return 200, nil }
		if pushDrain(true) != 1 || pushStats()["pending"] != 0 {
			t.Fatal("flash delivery failed")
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
	if pushStats()["retrying"] != 1 {
		t.Fatal(pushStats())
	}
	commFixture(t, commQueue, M{})
	if pushStats()["waiting_sms"] != 1 {
		t.Fatal("only the failed target should be recoverable")
	}
	commTrackSMS(2, card, rows, "sms")
	commTrackSMS(2, card, rows, "flash_sms")
	if pushDrain(true) != 1 || pushStats()["pending"] != 0 || delivered["https://example.invalid/push"] != 1 || delivered["https://example.invalid/fixture"] != 2 {
		t.Fatal(delivered)
	}
}

func TestCommSMSBackpressureAndRecovery(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture", "bark_url": "https://example.invalid/key"})
	var full []M
	for i := range pushCapacity - 1 {
		full = append(full, M{"id": fmt.Sprintf("existing-%d", i)})
	}
	commFixture(t, commQueue, M{"items": full})
	original := readText(commQueue)
	if res := commPush("voice", "hello", "sms", "", nil, true); !truth(res["queue_error"]) || readText(commQueue) != original {
		t.Fatal("failed admission must preserve every old row and leave no dedup key", res)
	}
	card := commSMSCard(2)
	rows := []M{{"id": 23, "time": "today", "text": "message"}}
	commTrackSMS(2, card, nil, "sms")
	commTrackSMS(2, card, rows, "flash_sms")
	if readText(commQueue) != original || pushStats()["waiting_sms"] != 2 {
		t.Fatal(pushStats())
	}
	commFixture(t, commQueue, M{"items": full[1:]})
	commTrackSMS(2, card, rows, "sms")
	commTrackSMS(2, card, rows, "sms")
	got := commListOf(readJSON(commQueue)["items"])
	if len(got) != pushCapacity || got[0]["id"] != "existing-1" || got[38]["category"] != "flash_sms" || got[38]["target"] == got[39]["target"] || pushStats()["waiting_sms"] != 0 {
		t.Fatal(pushStats())
	}
}

func TestCommSMSRecoveryPreservesOTPExpiry(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture"})
		card := commSMSCard(2)
		rows := []M{{"id": 9, "text": "OTP 123456"}}
		commTrackSMS(2, card, nil, "sms")
		commTrackSMS(2, card, rows, "sms")
		commFixture(t, commQueue, M{})
		time.Sleep(299 * time.Second)
		commTrackSMS(2, card, rows, "sms")
		if pushStats()["oldest_age_s"] != 299 {
			t.Fatal("OTP age reset after reboot")
		}
		time.Sleep(time.Second)
		if pushDrain(true) != 0 || pushStats()["expired"] != 1 || pushStats()["waiting_sms"] != 0 {
			t.Fatal(pushStats())
		}
		commFixture(t, commQueue, M{})
		commTrackSMS(2, card, rows, "sms")
		if pushStats()["pending"] != 0 {
			t.Fatal("expired OTP replayed")
		}
	})
}

func TestCommVoiceBackpressureNoReplay(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture"})
	before := time.Now().Add(-time.Hour)
	if err := os.Chtimes(pathFor(commConf), before, before); err != nil {
		t.Fatal(err)
	}
	var full []M
	for i := range pushCapacity - 1 {
		full = append(full, M{"id": fmt.Sprintf("existing-%d", i)})
	}
	commFixture(t, commQueue, M{"items": full})
	at := time.Now().Unix()
	commFixture(t, voEvents, fmt.Sprintf(`{"category":"sms","title":"first","created_at":%d}
{"category":"sms","title":"second","created_at":%d}`, at, at))
	commDrainVoice()
	if pushStats()["pending"] != pushCapacity || !commFile(voEvents+".draining") {
		t.Fatal("did not stop at the full queue")
	}
	// Existing notifications delivered and their dedup window elapsed.
	commFixture(t, commQueue, M{})
	commDrainVoice()
	rows := commListOf(readJSON(commQueue)["items"])
	if len(rows) != 1 || rows[0]["title"] != "second" || commFile(voEvents+".draining") {
		t.Fatal(rows)
	}
}

func TestCommSMSExhaustedAttemptsAreTerminal(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture"})
	card := commSMSCard(1)
	rows := []M{{"id": 4, "text": "message"}}
	commTrackSMS(1, card, nil, "sms")
	commTrackSMS(1, card, rows, "sms")
	for range len(pushBackoff) + 1 {
		if pushDrain(true) != 1 {
			t.Fatal(pushStats())
		}
	}
	if pushStats()["pending"] != 0 || pushStats()["failed"] != 1 || pushStats()["waiting_sms"] != 0 {
		t.Fatal(pushStats())
	}
	commFixture(t, commQueue, M{})
	commTrackSMS(1, card, rows, "sms")
	if pushStats()["pending"] != 0 {
		t.Fatal("exhausted target replayed")
	}
}

func commIMSFixture(t *testing.T, created int64) (M, M) {
	t.Helper()
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/fixture", "bark_url": "https://example.invalid/key"})
	before := time.Unix(created-1, 0)
	if err := os.Chtimes(pathFor(commConf), before, before); err != nil {
		t.Fatal(err)
	}
	row := M{"id": "inbound-fixture-id", "direction": "inbound", "kind": "sms", "slot": 2, "channel": "vowifi", "iccid_masked": "masked-card",
		"peer": "fixtureSender", "time": "2025-06-01 00:00:00", "text": "OTP 918273", "otp_code": "918273", "unread": true}
	ev := M{"voice_msg_id": row["id"], "category": "sms", "created_at": created, "slot": 2, "iccid_masked": "masked-card",
		"sender": "fixtureSender", "otp_code": "918273", "title": "[SIM 2 VoWiFi 短信] 验证码 918273",
		"body": "发件人: fixtureSender\n通道: VoWiFi IMS\n时间: 2025-06-01 00:00:00\n内容: OTP 918273"}
	commFixture(t, voMessages, []M{row})
	commFixture(t, voEvents, ev)
	commDrainVoice()
	if pushStats()["pending"] != 2 {
		t.Fatal(pushStats())
	}
	return row, ev
}

func TestCommIMSRecoveryAfterPartialDelivery(t *testing.T) {
	commSandbox(t)
	row, ev := commIMSFixture(t, time.Now().Unix()-90)
	for _, raw := range []string{"fixtureSender", "918273", "masked-card", "inbound-fixture-id", "example.invalid"} {
		if strings.Contains(readText(commSeen), raw) {
			t.Fatal("plaintext in IMS outbox")
		}
	}
	deliveries := map[string]int{}
	commHTTP = func(_ context.Context, url string, _ []byte, _ map[string]string, _ time.Duration) (int, M) {
		deliveries[url]++
		if strings.HasSuffix(url, "/fixture") && deliveries[url] == 1 {
			return 503, nil
		}
		return 200, M{"code": 200}
	}
	if pushDrain(true) != 2 || pushStats()["retrying"] != 1 {
		t.Fatal(pushStats())
	}
	commFixture(t, commQueue, M{})
	commFixture(t, voMessages, "invalid")
	commDrainVoice()
	if pushStats()["waiting_sms"] != 1 {
		t.Fatal("unreadable store must preserve pending targets")
	}
	row["unread"] = false
	commFixture(t, voMessages, []M{row})
	commDrainVoice()
	rows := commListOf(readJSON(commQueue)["items"])
	if len(rows) != 1 || rows[0]["channel"] != "webhook" || rows[0]["body"] != ev["body"] || rows[0]["title"] != ev["title"] ||
		num(rows[0]["created_at"], 0) != num(ev["created_at"], 0) || pushDrain(true) != 1 {
		t.Fatal(rows)
	}
	commFixture(t, commQueue, M{})
	commFixture(t, voEvents, ev)
	commDrainVoice()
	if pushStats()["pending"] != 0 || pushStats()["waiting_sms"] != 0 || deliveries["https://example.invalid/push"] != 1 ||
		deliveries["https://example.invalid/fixture"] != 2 {
		t.Fatal(deliveries, pushStats())
	}
}

func TestCommIMSRecoveryRejectsReplacedSource(t *testing.T) {
	for _, key := range []string{"direction", "kind", "channel", "slot", "iccid_masked", "peer", "time", "text", "id", "deleted", "recipient", "expired"} {
		t.Run(key, func(t *testing.T) {
			commSandbox(t)
			row, _ := commIMSFixture(t, time.Now().Unix())
			commFixture(t, commQueue, M{})
			switch key {
			case "deleted":
				commFixture(t, voMessages, []M{})
			case "recipient":
				commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/other"})
			case "expired":
				if err := commEdit(commSeen, func(doc M) error {
					for _, ref := range obj(doc["sms_pending"]) {
						obj(ref)["expires"] = time.Now().Unix() - 1
					}
					return nil
				}); err != nil {
					t.Fatal(err)
				}
			default:
				row[key] = "changed"
				commFixture(t, voMessages, []M{row})
			}
			commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
				t.Fatal("stale or redirected notification delivered")
				return 0, nil
			}
			commDrainVoice()
			if pushDrain(true) != 0 || pushStats()["pending"] != 0 || pushStats()["waiting_sms"] != 0 {
				t.Fatal(pushStats())
			}
		})
	}
}

func TestCommSMSExpiryWhilePaused(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		commSandbox(t)
		cfg := M{"enabled": true, "webhook_url": "https://example.invalid/fixture"}
		commFixture(t, commConf, cfg)
		commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
			t.Fatal("expired notification delivered after re-enabling push")
			return 0, nil
		}
		card := commSMSCard(1)
		commTrackSMS(1, card, nil, "sms")
		commTrackSMS(1, card, []M{{"id": 1, "text": "ordinary"}}, "sms")
		cfg["enabled"] = false
		commFixture(t, commConf, cfg)
		time.Sleep(24*time.Hour - time.Second)
		if pushDrain(false) != 0 || pushStats()["pending"] != 1 {
			t.Fatal("notification lost before expiry", pushStats())
		}
		time.Sleep(time.Second)
		cfg["enabled"] = true
		commFixture(t, commConf, cfg)
		if pushDrain(true) != 0 || pushStats()["pending"] != 0 || pushStats()["expired"] != 1 || len(obj(readJSON(commSeen)["sms_pending"])) != 0 {
			t.Fatal(pushStats())
		}
	})
}

func TestCommIMSDelayedAdmission(t *testing.T) {
	// The IMS clock has milliseconds but the spool can be several seconds late.
	// A configuration change in that same second must respect the ordering.
	base := time.Now().Truncate(time.Second).Add(-time.Minute)
	for _, tc := range []struct {
		name    string
		stamp   time.Time
		changed string
		allow   bool
	}{
		{"normal", base.Add(750 * time.Millisecond), "", true},
		{"retargeted", base.Add(250 * time.Millisecond), commConf, false},
		{"policy", base.Add(250 * time.Millisecond), voConf, false},
		{"future", base.Add(time.Hour), "", false},
		{"expired", base.Add(-5 * time.Minute), "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			commSandbox(t)
			commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/old"})
			commFixture(t, voConf, M{"push_sms": true})
			row := M{"id": "delayed", "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "OTP 112233", "otp_code": "112233", "kind": "sms", "direction": "inbound", "push_at_ms": tc.stamp.UnixMilli()}
			meta := smsIMSMeta(row)
			meta["created_at"] = base.Add(time.Second).Unix()
			commFixture(t, voMessages, []M{row})
			commFixture(t, voEvents, meta)
			if tc.changed == commConf {
				commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://example.invalid/new"})
			}
			for _, path := range []string{commConf, voConf} {
				at := base.Add(-time.Hour)
				if path == tc.changed || tc.allow && path == commConf {
					at = base.Add(500 * time.Millisecond)
				}
				if err := os.Chtimes(pathFor(path), at, at); err != nil {
					t.Fatal(err)
				}
			}
			deliveries := 0
			commHTTP = func(_ context.Context, url string, _ []byte, _ map[string]string, _ time.Duration) (int, M) {
				if url != "https://example.invalid/old" {
					t.Fatal("retargeted notification")
				}
				deliveries++
				return 200, nil
			}
			if !tc.allow {
				smsRecoverSpool()
			}
			commDrainVoice()
			pushDrain(false)
			want := 0
			if tc.allow {
				want = 1
			}
			if deliveries != want || pushStats()["pending"] != 0 || pushStats()["waiting_sms"] != 0 || commFile(voEvents+".draining") {
				t.Fatal("delivery count", deliveries, pushStats())
			}
		})
	}
}
