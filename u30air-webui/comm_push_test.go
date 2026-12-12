package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net"
	"net/mail"
	"strings"
	"testing"
	"time"
)

func TestCommPushRecipientRetry(t *testing.T) {
	commSandbox(t)
	cfg := M{"enabled": true, "tg_bot_token": "test_bot_token", "tg_chat_id": "123,456", "webhook_url": "https://test.invalid/hook", "webhook_secret": "webhook_key", "bark_url": "https://test.invalid/devicekey", "pushplus_token": "test_plus_token", "keyword_blocklist": "Mute,ignore"}
	if r := commSave(cfg); !truth(r["ok"]) || strings.Contains(string(commJSON(r)), "test_bot_token") || strings.Contains(string(commJSON(r)), "webhook_key") {
		t.Fatal(r)
	}
	n := map[string]int{}
	commHTTP = func(_ context.Context, endpoint string, data []byte, headers map[string]string, _ time.Duration) (int, M) {
		var req M
		if err := json.Unmarshal(data, &req); err != nil {
			t.Fatal(err)
		}
		switch {
		case strings.HasSuffix(endpoint, "/sendMessage"):
			id := str(req["chat_id"])
			if !strings.Contains(str(req["text"]), "&lt;OTP&gt;") {
				t.Fatal(req)
			}
			n[id]++
			if id == "456" && n[id] == 1 {
				return 503, nil
			}
			return 200, M{"ok": true}
		case endpoint == "https://test.invalid/hook":
			mac := hmac.New(sha256.New, []byte("webhook_key"))
			_, _ = mac.Write(data)
			if headers["X-Webhook-Signature-256"] != fmt.Sprintf("sha256=%x", mac.Sum(nil)) {
				t.Fatal("bad webhook signature")
			}
			n["hook"]++
		case endpoint == "https://test.invalid/push":
			if req["device_key"] != "devicekey" || req["copy"] != "001234" {
				t.Fatal(req)
			}
			n["bark"]++
		case strings.HasSuffix(endpoint, "pushplus.plus/send"):
			if req["token"] != "test_plus_token" {
				t.Fatal(req)
			}
			n["plus"]++
		default:
			t.Fatalf("unexpected channel")
		}
		return 200, M{"code": 200}
	}
	if r := commPush("muted", "no", "sms", "", nil, false); !truth(r["skipped"]) || len(n) != 0 {
		t.Fatal(r)
	}
	fire := func() M { return commPush("received", "<OTP>", "sms", "001234", nil, false) }
	if r := fire(); !truth(r["partial"]) || truth(r["ok"]) || pushStats()["pending"] != 1 {
		t.Fatal(r)
	}
	if r := fire(); !truth(r["dedup"]) {
		t.Fatal(r)
	}
	if got := pushDrain(false); got != 0 {
		t.Fatal(got)
	}
	if got := pushDrain(true); got != 1 || pushStats()["pending"] != 0 {
		t.Fatal(got, pushStats())
	}
	for _, k := range []string{"123", "456", "hook", "bark", "plus"} {
		want := 1
		if k == "456" {
			want = 2
		}
		if n[k] != want {
			t.Fatal(n)
		}
	}
	if list := pushTargets(M{"smtp_host": "example.invalid", "smtp_to": "one@x, two@x;one@x"}, pushJob{Channel: "smtp"}); len(list) != 2 || list[0].id == list[1].id {
		t.Fatal(list)
	}
}
func TestCommPushExpiredAndRetargeted(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "tg_bot_token": "old", "tg_chat_id": "1"})
	commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
		t.Fatal("stale notification delivered")
		return 0, nil
	}
	commPush("OTP", "old", "sms", "000111", nil, true)
	_ = commEdit(commQueue, func(doc M) error {
		commListOf(doc["items"])[0]["created_at"] = time.Now().Unix() - 301
		return nil
	})
	commPush("record", "deleted", "call", "", M{"voice_msg_id": "missing"}, true)
	if got := pushDrain(true); got != 0 || pushStats()["pending"] != 0 {
		t.Fatal(got, pushStats())
	}
	commPush("SMS", "old recipient", "sms", "", nil, true)
	if pushStats()["pending"] != 1 {
		t.Fatal(pushStats())
	}
	commSave(M{"tg_chat_id": "2"})
	if got := pushDrain(true); got != 0 || pushStats()["pending"] != 0 {
		t.Fatal(got, pushStats())
	}
}
func TestCommVoiceQueueRecovery(t *testing.T) {
	commSandbox(t)
	commFixture(t, commConf, M{"enabled": true, "tg_bot_token": "mock", "tg_chat_id": "1"})
	commFixture(t, voEvents, `{"category":"sms","created_at":1,"otp_code":"123456","title":"expired"}
{"category":"call","voice_msg_id":"old","title":"old"}
{"category":"call","voice_msg_id":"present","title":"new"}`)
	commFixture(t, voMessages, "malformed")
	commDrainVoice()
	if !commFile(voEvents+".draining") || pushStats()["pending"] != 0 {
		t.Fatal("must retry when inbox is unreadable")
	}
	commFixture(t, voMessages, []M{{"id": "present"}})
	commDrainVoice()
	rows := commListOf(readJSON(commQueue)["items"])
	if commFile(voEvents+".draining") || len(rows) != 1 || rows[0]["title"] != "new" {
		t.Fatal(rows)
	}
	commFixture(t, voConf, M{"push_calls": false})
	if n := pushDrain(true); n != 0 || pushStats()["pending"] != 1 {
		t.Fatal("disabled channel sent a notification")
	}
}

func TestCommSMTPInMemory(t *testing.T) {
	commSandbox(t)
	panel, relay := net.Pipe()
	defer panel.Close()
	defer relay.Close()
	done := make(chan string, 1)
	go func() {
		defer relay.Close()
		var raw strings.Builder
		defer func() { done <- raw.String() }()
		reader := bufio.NewReader(relay)
		_ = relay.SetDeadline(time.Now().Add(3 * time.Second))
		_, _ = fmt.Fprint(relay, "220 localhost ready\r\n")
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				return
			}
			raw.WriteString(line)
			switch strings.Fields(line)[0] {
			case "EHLO":
				_, _ = fmt.Fprint(relay, "250-localhost\r\n250 AUTH LOGIN\r\n")
			case "AUTH":
				_, _ = fmt.Fprint(relay, "334 VXNlcm5hbWU6\r\n")
			case "c2FtcGxl":
				_, _ = fmt.Fprint(relay, "334 UGFzc3dvcmQ6\r\n")
			case "bW9jaw==":
				_, _ = fmt.Fprint(relay, "235 login OK\r\n")
			case "MAIL", "RCPT":
				_, _ = fmt.Fprint(relay, "250 OK\r\n")
			case "DATA":
				_, _ = fmt.Fprint(relay, "354 continue\r\n")
				for {
					line, err = reader.ReadString('\n')
					if err != nil {
						return
					}
					raw.WriteString(line)
					if line == ".\r\n" {
						break
					}
				}
				_, _ = fmt.Fprint(relay, "250 accepted\r\n")
			case "QUIT":
				_, _ = fmt.Fprint(relay, "221 bye\r\n")
				return
			default:
				t.Error("unexpected SMTP command")
				return
			}
		}
	}()
	cfg := M{"smtp_host": "localhost", "smtp_tls": "none", "smtp_user": "sample", "smtp_pass": "mock"}
	sender, dest := &mail.Address{Address: "panel@test.invalid"}, &mail.Address{Address: "relay@test.invalid"}
	if err := pushSMTP(panel, cfg, sender, dest, pushJob{Title: "模拟通知", Body: "hello", OTP: "001234"}); err != nil {
		t.Fatal(err)
	}
	raw := <-done
	for _, part := range []string{"AUTH LOGIN", "RCPT TO:<relay@test.invalid>", "Subject:", "001234", "hello"} {
		if !strings.Contains(raw, part) {
			t.Fatalf("missing %s", part)
		}
	}
}
