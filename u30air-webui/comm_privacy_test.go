package main

import (
	"cmp"
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func TestCommMissingInheritedTokenStopsDelivery(t *testing.T) {
	commSandbox(t)
	id := voLineID(euTestA)
	commFixture(t, simSlotFile, M{"1": M{"iccid": euTestA}})
	if !truth(commSave(M{"enabled": true, "tg_bot_token": "fixture", "webhook_url": "https://global.invalid"})["ok"]) ||
		!truth(commCardRouteSave(M{"card_id": id, "enabled": true, "tg_chat_id": "99"})["ok"]) ||
		!truth(commSave(M{"clear_tg": true})["ok"]) {
		t.Fatal("setup failed")
	}
	hits := 0
	commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
		hits++
		return 200, M{"ok": true}
	}
	meta := M{"card_id": id}
	real := commPush("private", "code", "sms", "927361", meta, false)
	test := commTestCardPush(meta)
	if hits != 0 || truth(real["ok"]) || truth(test["ok"]) || !strings.Contains(str(real["error"]), "Token") ||
		real["error"] != test["error"] || !strings.Contains(readText(commEvents), "Token") {
		t.Errorf("incomplete card route: hits=%d real=%v test=%v", hits, real, test)
	}
	// Cellular dedup uses the original cache key, including SIM padding.
	commFixture(t, simSlotFile, M{"1": M{"iccid": euTestA + "F"}})
	job := commSMSJob(2, commSMSCard(2), M{"sender": "service"}, "sms", "")
	if targets, _ := pushPlan(commConfig(), job); len(targets) != 0 {
		t.Error("padded SIM identity bypassed the enabled independent route")
	}
	if truth(commCardRouteSave(M{"card_id": id, "clear_tg": true})["ok"]) {
		t.Error("clearing the last destination must require explicit disable or deletion")
	}
	if !truth(commCardRouteSave(M{"card_id": id, "enabled": false})["ok"]) ||
		!truth(commPush("normal", "body", "sms", "", meta, false)["ok"]) || hits != 1 {
		t.Error("explicit disable must restore global delivery")
	}
}

func TestCommAmbiguousIMSRecovery(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://global.invalid", "card_routes": M{
		euTestA: M{"enabled": true, "webhook_url": "https://a.invalid"},
	}})
	commFixture(t, simCardsFile, M{"cards": M{simOtherMaskOwner: M{}}})
	past := time.Now().Add(-time.Hour)
	if err := os.Chtimes(pathFor(commConf), past, past); err != nil {
		t.Fatal(err)
	}
	row := M{"id": "legacy", "direction": "inbound", "kind": "sms", "channel": "vowifi", "slot": 2,
		"iccid_masked": simMaskICCID(euTestA), "peer": "+12025550101", "time": "fixture", "text": "OTP 927361",
		"otp_code": "927361", "push_at_ms": time.Now().UnixMilli()}
	commFixture(t, voMessages, []M{row})
	smsRecoverSpool()
	if pushStats()["pending"] != 0 || !strings.Contains(readText(commEvents), "停止转发") || strings.Contains(readText(commEvents), "927361") {
		t.Fatal("ambiguous inbox row must stop with a redacted warning")
	}
	// A second observation after a cache change must never authorize a
	// previously rejected message under a different owner.
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{}}})
	smsRecoverSpool()
	if pushStats()["pending"] != 0 {
		t.Fatal("replayed an ambiguous message")
	}
}

func TestCommLegacyVoiceIdentity(t *testing.T) {
	for _, tc := range []struct {
		name, mask, line string
		want             bool
	}{
		{"changed", simMaskICCID(euTestB), "", false},
		{"missing", "", "", false},
		{"unknown", "unknown", "", false},
		{"suffix", voTail(euTestA), "", false},
		{"collision", simMaskICCID(euTestA), "", false},
		{"conflicting-id", simMaskICCID(euTestB), voLineID(euTestA), false},
		{"unique", simMaskICCID(euTestA), "", true},
		{"original-id", simMaskICCID(euTestB), voLineID(euTestB), true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			commSandbox(t)
			commFixture(t, "/proc/456", "")
			commFixture(t, voState, M{"pid": 456, "registered": true, "slot": 2, "line_id": voLineID(euTestA), "iccid_masked": simMaskICCID(euTestA)})
			routes := M{euTestA: M{"enabled": true, "webhook_url": "https://a.invalid"}, euTestB: M{"enabled": true, "webhook_url": "https://b.invalid"}}
			if tc.name == "collision" {
				routes[simOtherMaskOwner] = M{"enabled": true, "webhook_url": "https://clone.invalid"}
			}
			commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://global.invalid", "card_routes": routes})
			commFixture(t, voEvents, M{"slot": 2, "category": "call", "iccid_masked": tc.mask, "line_id": tc.line, "title": "private", "caller": "+12025550101"})
			commDrainVoice()
			rows := commListOf(readJSON(commQueue)["items"])
			if tc.want {
				if len(rows) != 1 || obj(rows[0]["meta"])["line_id"] != cmp.Or(tc.line, voLineID(euTestA)) {
					t.Fatalf("wrong identity: %v", rows)
				}
			} else if events := commListOf(readJSON(commEvents)["items"]); len(rows) != 0 || len(events) == 0 || truth(events[0]["ok"]) || strings.Contains(readText(commEvents), "private") {
				t.Fatalf("expected warning without delivery, queued=%d history=%v", len(rows), events)
			}
		})
	}
}

func TestCommHistoryRedaction(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "webhook_url": "https://global.invalid", "keyword_blocklist": "filtered"})
	var payloads string
	commHTTP = func(_ context.Context, _ string, body []byte, _ map[string]string, _ time.Duration) (int, M) {
		payloads += string(body)
		return 200, nil
	}
	const peer, otp = "+12025550101", "927361"
	commFixture(t, voEvents, M{"line_id": voLineID(euTestA), "category": "call", "caller": peer, "title": "voice " + peer, "body": "transcript " + otp, "otp_code": otp})
	commDrainVoice()
	pushDrain(true)
	job := commSMSJob(1, "", M{"sender": peer, "text": "code " + otp, "otp_code": otp}, "flash_sms", "")
	pushDispatch(job, false, false)
	commPush("filtered "+otp, peer, "sms", otp, M{"sender": peer}, false)
	(&commWatcher{rings: map[string]time.Time{}}).ring(1, peer, commConfig())
	history := readText(commEvents)
	if !strings.Contains(payloads, job.Title) || !strings.Contains(payloads, "transcript "+otp) || !strings.Contains(payloads, peer) {
		t.Fatal("original push payload lost")
	}
	if strings.Contains(history, peer) || strings.Contains(history, otp) || strings.Contains(history, "transcript") ||
		!strings.Contains(history, "0101") || !strings.Contains(history, "已识别验证码") || !strings.Contains(history, "已过滤") {
		t.Fatal(history)
	}
}

func TestVoiceWhitelistValidation(t *testing.T) {
	for _, raw := range []string{"1234", "+1 202 555 0101;12", "12345,abc", "12+345", "00123", "；,", strings.Repeat("12345,", 41)} {
		if err := voPatchFields(voDefaults(), M{"voice_whitelist": raw}); err == nil || !strings.Contains(err.Error(), "白名单") {
			t.Errorf("accepted invalid whitelist or missing prompt: %q", raw)
		}
	}
	for _, raw := range []string{"", "+1 (202) 555-0101；0012025550101\n01234,56789"} {
		if err := voPatchFields(voDefaults(), M{"voice_whitelist": raw}); err != nil {
			t.Fatal(err)
		}
	}
}
