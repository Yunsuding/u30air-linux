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

func TestCommConfigConcurrentRollback(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://old.invalid"})
	started, release := make(chan struct{}), make(chan struct{})
	first, second := make(chan error, 1), make(chan error, 1)
	go func() {
		first <- commCommitConfig(func(cfg M) error {
			cfg["webhook_url"] = "https://committed.invalid"
			close(started)
			<-release
			return nil
		})
	}()
	<-started
	marker, err := os.Stat(pathFor(commPushPending))
	if err != nil {
		close(release)
		<-first
		t.Fatal(err)
	}
	go func() {
		second <- commCommitConfig(func(cfg M) error {
			cfg["webhook_url"] = "https://rollback.invalid"
			// Force the second snapshot to fail after its file edit.
			return writeAtomic(voMessages, []byte("broken"), 0600)
		})
	}()
	// An unguarded second writer replaces the marker before it waits
	// for the first writer's file lock, taking a stale rollback snapshot.
	replaced := false
	for deadline := time.Now().Add(250 * time.Millisecond); time.Now().Before(deadline); {
		if cur, err := os.Stat(pathFor(commPushPending)); err != nil || !os.SameFile(cur, marker) {
			replaced = true
			break
		}
		time.Sleep(time.Millisecond)
	}
	close(release)
	a, b := <-first, <-second
	if replaced || a != nil || b == nil || commConfig()["webhook_url"] != "https://committed.invalid" ||
		commFile(commPushPending) || !smsIMSCurrent(time.Now().Add(time.Second).UnixMilli(), false) {
		t.Fatalf("overlapping transactions: replaced=%v first=%v second=%v pending=%v", replaced, a, b, commFile(commPushPending))
	}
}

func TestCommIMSScopedWatermarks(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://global.invalid", "card_routes": M{
		euTestA: M{"enabled": true, "webhook_url": "https://old.invalid", "tg_chat_id": "1", "tg_bot_token": "fixture"},
	}})
	now := time.Now()
	past := now.Add(-time.Minute)
	if err := os.Chtimes(pathFor(commConf), past, past); err != nil {
		t.Fatal(err)
	}
	var rows []M
	for _, cid := range []string{euTestA, euTestB} {
		for _, offset := range []time.Duration{-5 * time.Second, 30 * time.Second} {
			rows = append(rows, M{"id": fmt.Sprint(len(rows)), "line_id": voLineID(cid), "slot": 2, "kind": "sms",
				"direction": "inbound", "channel": "vowifi", "peer": "fixture", "text": "hello", "time": "fixture",
				"push_at_ms": now.Add(offset).UnixMilli()})
		}
	}
	commFixture(t, voMessages, rows)
	if r := commCardRouteSave(M{"iccid": euTestA, "webhook_url": "https://new.invalid"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := commSave(M{"push_calls": false}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	smsRecoverSpool()
	jobs := commListOf(readJSON(commQueue)["items"])
	got := map[string]string{}
	for _, job := range jobs {
		got[str(obj(job["meta"])["voice_msg_id"])] = str(job["channel"])
	}
	if len(jobs) != 4 || got["0"] != "telegram" || got["1"] != "telegram" || got["2"] != "webhook" || got["3"] != "webhook" {
		t.Errorf("unchanged recipients missing or new target received old SMS: %v", got)
	}
	if r := commCardRouteDelete(M{"iccid": euTestA}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	for i, row := range rows {
		job := smsIMSJob(smsIMSMeta(row))
		job.smsObservedMS = row["push_at_ms"].(int64)
		if targets, _ := pushPlan(commConfig(), job); len(targets) != i/2 {
			t.Errorf("fallback targets for row %d: %d", i, len(targets))
		}
	}
}

func TestCommIMSInheritedRecipients(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "tg_bot_token": "old", "webhook_url": "https://global.invalid", "card_routes": M{
		euTestA: M{"enabled": true, "tg_chat_id": "1", "webhook_url": "https://card.invalid"},
		euTestB: M{"enabled": true, "tg_chat_id": "2", "tg_bot_token": "own"},
	}})
	past := time.Now().Add(-time.Minute)
	if err := os.Chtimes(pathFor(commConf), past, past); err != nil {
		t.Fatal(err)
	}
	if r := commSave(M{"tg_bot_token": "new", "webhook_url": "https://new.invalid"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	for _, tc := range []struct{ cid, channel string }{{euTestA, "webhook"}, {euTestB, "telegram"}} {
		job := smsIMSJob(M{"source": "vowifi", "line_id": voLineID(tc.cid)})
		job.smsObservedMS = past.Add(time.Second).UnixMilli()
		targets, _ := pushPlan(commConfig(), job)
		if len(targets) != 1 || targets[0].channel != tc.channel {
			t.Errorf("expected only unchanged %s target", tc.channel)
		}
	}
	stamp := readJSON(commPushStamp)
	stamp["scopes"] = "broken"
	commFixture(t, commPushStamp, stamp)
	if smsIMSCurrent(time.Now().Add(time.Second).UnixMilli(), false) {
		t.Fatal("corrupt recipient watermarks did not block admission")
	}
}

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
		rows = append(rows, M{"line_id": voLineID(euTestA), "slot": 2, "kind": "sms", "direction": "inbound", "channel": "vowifi", "id": fmt.Sprint(i), "peer": "sender", "text": "hello", "time": "fixture", "push_at_ms": at})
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
	commFixture(t, voEvents, fmt.Sprintf(`{"category":"sms","title":"first","created_at":%d,"line_id":%q}
{"category":"sms","title":"second","created_at":%d,"line_id":%q}`, at, voLineID(euTestA), at, voLineID(euTestA)))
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
	commFixture(t, simSlotFile, M{"1": M{"iccid": euTestA}})
	row := M{"id": "inbound-fixture-id", "direction": "inbound", "kind": "sms", "slot": 2, "channel": "vowifi", "iccid_masked": simMaskICCID(euTestA),
		"peer": "fixtureSender", "time": "2025-06-01 00:00:00", "text": "OTP 918273", "otp_code": "918273", "unread": true}
	ev := M{"voice_msg_id": row["id"], "category": "sms", "created_at": created, "slot": 2, "iccid_masked": simMaskICCID(euTestA),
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
	for _, raw := range []string{"fixtureSender", "918273", simMaskICCID(euTestA), "inbound-fixture-id", "example.invalid"} {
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
			row := M{"id": "delayed", "line_id": voLineID(euTestA), "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "OTP 112233", "otp_code": "112233", "kind": "sms", "direction": "inbound", "push_at_ms": tc.stamp.UnixMilli()}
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

func TestCommRoundSkipsInactiveUnpoweredSlotAndIMSSkewUnrelatedEdit(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/hook"})
	commFixture(t, voConf, M{"push_sms": true})
	t0 := time.Now().Add(-30 * time.Second)
	_ = os.Chtimes(pathFor(commConf), t0, t0)
	_ = os.Chtimes(pathFor(voConf), t0, t0)

	// Unrelated voChange update must not advance push_sms_at_ms or swallow an SMS observed earlier in the 10s window.
	smsAt := time.Now().Add(-5 * time.Second).UnixMilli()
	if res := voChange("config_set", M{"dh_group": 19}); !truth(res["ok"]) {
		t.Fatal(res)
	}
	if !smsIMSCurrent(smsAt, true) {
		t.Fatal("unrelated vowifi.json edit must not swallow recent SMS")
	}
	// Clock skew tolerance (+120s) vs far future (+300s).
	if !smsIMSCurrent(time.Now().Add(60*time.Second).UnixMilli(), false) {
		t.Fatal("expected +60s clock rollback tolerance to accept SMS")
	}
	if smsIMSCurrent(time.Now().Add(300*time.Second).UnixMilli(), false) {
		t.Fatal("far-future SMS must still be rejected")
	}
	// Toggling push_sms off and back on updates the cutoff and blocks pre-toggle SMS.
	if res := voChange("config_set", M{"push_sms": false}); !truth(res["ok"]) {
		t.Fatal(res)
	}
	if res := voChange("config_set", M{"push_sms": true}); !truth(res["ok"]) {
		t.Fatal(res)
	}
	if smsIMSCurrent(smsAt, true) {
		t.Fatal("re-enabling push_sms must block older SMS")
	}

	// commWatcher.round must not poll slot 2 when standby is inactive and slot 1 is active.
	commFixture(t, cellBrokerDir(1)+"/cmd", "")
	commFixture(t, cellBrokerDir(2)+"/cmd", "")
	var polled []string
	commandMock = func(_ time.Duration, input []byte, bin string, args ...string) (string, error) {
		if bin == simTool {
			if args[0] == "active" {
				return "0", nil
			}
			return `{"ok":1,"active":1,"capabilities":{}}`, nil
		}
		if bin == simATBin {
			return "", nil
		}
		polled = append(polled, fmt.Sprintf("%s %v %s", bin, args, string(input)))
		return `{"ok":1,"messages":[]}`, nil
	}
	w := commWatcher{clip: 1, lastKeep: time.Now(), offsets: map[string]int64{}, rings: map[string]time.Time{}}
	w.round()
	if len(polled) != 1 || !strings.Contains(polled[0], "sms.list") || strings.Contains(polled[0], `"slot":2`) {
		t.Fatalf("expected only active slot 1 poll, got %v", polled)
	}
}

func TestCommNTPRollbackBlocksPreEditFutureEvents(t *testing.T) {
	t.Run("recipient change via commSave blocks fast-clock inbox and spool events", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/old"})
		commFixture(t, voConf, M{"push_sms": true})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		_ = os.Chtimes(pathFor(voConf), t0, t0)

		futureTime := time.Now().Add(60 * time.Second)
		row := M{"id": "skewed-1", "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "OTP 445566", "otp_code": "445566", "kind": "sms", "direction": "inbound", "push_at_ms": futureTime.UnixMilli()}
		meta := smsIMSMeta(row)
		meta["created_at"] = futureTime.Unix()
		commFixture(t, voMessages, []M{row})
		commFixture(t, voEvents, meta)

		if res := commSave(M{"webhook_url": "https://example.invalid/new"}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("skewed-1")[:24], futureTime.UnixMilli(), true) {
			t.Fatal("pre-edit future-dated SMS must be blocked after recipient edit")
		}
		// Genuine post-edit normal-time SMS (R2-P2-1) MUST NOT be suppressed by blocked earlier skewed events.
		freshAt := time.Now().Add(500 * time.Millisecond).UnixMilli()
		if !smsIMSCurrentEvent(commDigest("fresh-after-edit")[:24], freshAt, true) {
			t.Fatal("post-edit normal-time SMS was falsely suppressed by future-dated pre-edit block")
		}
		commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
			t.Fatal("pre-edit future-dated SMS leaked to new recipient after NTP rollback")
			return 0, nil
		}
		smsRecoverSpool()
		commDrainVoice()
		if pushDrain(true) != 0 || pushStats()["pending"] != 0 || pushStats()["waiting_sms"] != 0 {
			t.Fatal(pushStats())
		}
	})

	t.Run("push_sms toggle blocks pre-toggle fast-clock event by digest and keeps post-toggle events flowing", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/hook"})
		commFixture(t, voConf, M{"push_sms": true})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		_ = os.Chtimes(pathFor(voConf), t0, t0)

		futureAt := time.Now().Add(60 * time.Second).UnixMilli()
		commFixture(t, voMessages, []M{{"id": "skewed-2", "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "hello", "kind": "sms", "direction": "inbound", "push_at_ms": futureAt}})

		// Unrelated edit before any push_sms toggle must leave +60s tolerance intact.
		if res := voChange("config_set", M{"dh_group": 19}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if !smsIMSCurrentEvent(commDigest("skewed-2")[:24], futureAt, false) {
			t.Fatal("unrelated dh_group edit must not swallow +60s clock-skewed SMS")
		}

		// Toggling push_sms snapshots future event digest and blocks the pre-toggle fast-clock SMS.
		if res := voChange("config_set", M{"push_sms": false}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if res := voChange("config_set", M{"push_sms": true}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("skewed-2")[:24], futureAt, false) {
			t.Fatal("push_sms toggle must block pre-toggle fast-clock SMS")
		}
		// Subsequent unrelated edit preserves blocked_ids while allowing fresh post-toggle events.
		if res := voChange("config_set", M{"dh_group": 20}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("skewed-2")[:24], futureAt, false) {
			t.Fatal("unrelated edit dropped blocked_ids watermark")
		}
		if !smsIMSCurrentEvent(commDigest("fresh-2")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("fresh post-toggle event was falsely blocked")
		}
	})

	t.Run("stamp write failure rolls back config edit and blocks on corrupt stamp", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/old"})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		// Block stamp file creation by making commPushStamp path a directory.
		if err := os.MkdirAll(pathFor(commPushStamp), 0700); err != nil {
			t.Fatal(err)
		}
		if res := commSave(M{"webhook_url": "https://example.invalid/new"}); truth(res["ok"]) {
			t.Fatal("expected commSave to fail when stamp cannot be saved")
		}
		if cfg := commConfig(); cfg["webhook_url"] != "https://example.invalid/old" {
			t.Fatalf("expected commConf rollback on stamp write error, got %v", cfg["webhook_url"])
		}
		if smsIMSCurrentEvent(commDigest("any")[:24], time.Now().UnixMilli(), false) {
			t.Fatal("corrupt/unreadable stamp must fail closed")
		}
	})

	t.Run("snapshot retains fresh future digests ahead of >=512 priorBlocked and fails closed above capacity", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/old"})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		var prior []string
		for i := 0; i < 600; i++ {
			prior = append(prior, fmt.Sprintf("prior-%04d", i))
		}
		if err := saveJSON(commPushStamp, M{"cutoff_ms": t0.UnixMilli(), "conf_mtime_ms": t0.UnixMilli(), "blocked_ids": prior}); err != nil {
			t.Fatal(err)
		}
		futureAt := time.Now().Add(60 * time.Second).UnixMilli()
		commFixture(t, voMessages, []M{{"id": "fresh-skewed", "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "hi", "kind": "sms", "direction": "inbound", "push_at_ms": futureAt}})
		if res := commSave(M{"webhook_url": "https://example.invalid/new"}); !truth(res["ok"]) {
			t.Fatalf("expected save with 1 fresh future event to succeed, got %v", res)
		}
		if smsIMSCurrentEvent(commDigest("fresh-skewed")[:24], futureAt, false) {
			t.Fatal("fresh future digest was evicted by >=512 priorBlocked")
		}
		if got := len(commStrings(readJSON(commPushStamp)["blocked_ids"])); got != 512 {
			t.Fatalf("expected truncated blocked_ids cap 512, got %d", got)
		}

		var tooMany []M
		for i := 0; i < 513; i++ {
			tooMany = append(tooMany, M{"id": fmt.Sprintf("active-%04d", i), "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "hi", "kind": "sms", "direction": "inbound", "push_at_ms": time.Now().Add(60 * time.Second).UnixMilli()})
		}
		commFixture(t, voMessages, tooMany)
		if res := commSave(M{"webhook_url": "https://example.invalid/overflow"}); truth(res["ok"]) {
			t.Fatal("expected save to fail closed when >512 active future IMS events exist")
		}
		if cfg := commConfig(); cfg["webhook_url"] != "https://example.invalid/new" {
			t.Fatalf("expected rollback on >512 future events, got %v", cfg["webhook_url"])
		}
	})

	t.Run("independent broken guards cannot be cleared by sibling config save", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/ok"})
		commFixture(t, voConf, M{"push_sms": true})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		_ = os.Chtimes(pathFor(voConf), t0, t0)

		commConfGuardBroken.Store(true)
		if res := voChange("config_set", M{"dh_group": 19}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("any")[:24], time.Now().UnixMilli(), false) {
			t.Fatal("voChange unexpectedly cleared commConfGuardBroken")
		}
		if res := commSave(M{"webhook_url": "https://example.invalid/recovered"}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if !smsIMSCurrentEvent(commDigest("after-recover")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("expected smsIMSCurrentEvent to pass after commConf guard recovered")
		}

		voConfGuardBroken.Store(true)
		if res := commSave(M{"webhook_url": "https://example.invalid/still-broken"}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("any-2")[:24], time.Now().UnixMilli(), false) {
			t.Fatal("commSave unexpectedly cleared voConfGuardBroken")
		}
		if res := voChange("config_set", M{"dh_group": 20}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if !smsIMSCurrentEvent(commDigest("after-vo-recover")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("expected smsIMSCurrentEvent to pass after voConf guard recovered")
		}
	})

	t.Run("persistent pending marker fails closed across simulated restart and recovers on next save", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/new"})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		// Simulate crash between writing commConf and writing commPushStamp (no prior stamp).
		commFixture(t, commPushPending, "1")
		if smsIMSCurrentEvent(commDigest("after-crash")[:24], time.Now().UnixMilli(), false) {
			t.Fatal("missing stamp with pending marker must fail closed after restart")
		}
		// Failed edit must keep pending marker intact across restart.
		if res := commSave(M{"smtp_port": 70000}); truth(res["ok"]) {
			t.Fatal("expected invalid save to fail")
		}
		if smsIMSCurrentEvent(commDigest("still-pending")[:24], time.Now().UnixMilli(), false) {
			t.Fatal("aborted edit cleared pre-existing pending marker")
		}
		// Clean save establishes valid stamp and removes pending marker.
		if res := commSave(M{"webhook_url": "https://example.invalid/clean"}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if !smsIMSCurrentEvent(commDigest("after-clean")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("expected clean save to clear pending marker and recover")
		}
	})

	t.Run("corrupt or mismatched voPushStamp forces fresh snapshot on unrelated dh_group edit", func(t *testing.T) {
		commSandbox(t)
		commFixture(t, commConf, M{"enabled": true, "push_sms": true, "webhook_url": "https://example.invalid/hook"})
		commFixture(t, voConf, M{"push_sms": true})
		t0 := time.Now().Add(-time.Minute)
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		_ = os.Chtimes(pathFor(voConf), t0, t0)

		futureAt := time.Now().Add(60 * time.Second).UnixMilli()
		commFixture(t, voMessages, []M{{"id": "skewed-corrupt", "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "hello", "kind": "sms", "direction": "inbound", "push_at_ms": futureAt}})
		// Corrupt voPushStamp (invalid JSON) while voConfGuardBroken is false (post-restart state).
		commFixture(t, voPushStamp, "{corrupt")
		if smsIMSCurrentEvent(commDigest("skewed-corrupt")[:24], futureAt, false) {
			t.Fatal("corrupt voPushStamp must fail closed before recovery")
		}
		if res := voChange("config_set", M{"dh_group": 19}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("skewed-corrupt")[:24], futureAt, false) {
			t.Fatal("recovering from corrupt voPushStamp on unrelated edit must re-anchor and block pre-edit future SMS")
		}
		if !smsIMSCurrentEvent(commDigest("fresh-after-vo-stamp-repair")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("fresh post-repair SMS was falsely blocked")
		}

		// Valid conf_mtime_ms with missing/zero push_sms_at_ms must fail closed and re-anchor on unrelated edit.
		_ = os.Chtimes(pathFor(commConf), t0, t0)
		if err := saveJSON(commPushStamp, M{"cutoff_ms": t0.UnixMilli(), "conf_mtime_ms": t0.UnixMilli()}); err != nil {
			t.Fatal(err)
		}
		voInfo, err := os.Stat(pathFor(voConf))
		if err != nil {
			t.Fatal(err)
		}
		voMTime := voInfo.ModTime().UnixMilli()
		futureZero := time.Now().Add(60 * time.Second).UnixMilli()
		commFixture(t, voMessages, []M{{"id": "skewed-zero-cutoff", "slot": 2, "peer": "sender", "channel": "vowifi", "time": "fixture", "text": "hello", "kind": "sms", "direction": "inbound", "push_at_ms": futureZero}})
		if err := saveJSON(voPushStamp, M{"conf_mtime_ms": voMTime, "push_sms_at_ms": 0}); err != nil {
			t.Fatal(err)
		}
		if smsIMSCurrentEvent(commDigest("skewed-zero-cutoff")[:24], futureZero, false) {
			t.Fatal("voPushStamp with zero push_sms_at_ms must fail closed before recovery")
		}
		if res := voChange("config_set", M{"dh_group": 19}); !truth(res["ok"]) {
			t.Fatal(res)
		}
		if smsIMSCurrentEvent(commDigest("skewed-zero-cutoff")[:24], futureZero, false) {
			t.Fatal("recovering zero-cutoff voPushStamp on unrelated edit must re-anchor and block pre-edit future SMS")
		}
		if !smsIMSCurrentEvent(commDigest("fresh-after-zero-repair")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("fresh SMS after zero-cutoff stamp repair was falsely blocked")
		}
		if err := saveJSON(commPushStamp, M{"conf_mtime_ms": t0.UnixMilli(), "cutoff_ms": 0}); err != nil {
			t.Fatal(err)
		}
		if smsIMSCurrentEvent(commDigest("any-zero-comm")[:24], time.Now().Add(200*time.Millisecond).UnixMilli(), false) {
			t.Fatal("commPushStamp with zero cutoff_ms must fail closed")
		}
	})
}
