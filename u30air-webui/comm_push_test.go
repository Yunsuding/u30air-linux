package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"mime/quotedprintable"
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

func TestPushDeliverIncludesCardAttribution(t *testing.T) {
	commSandbox(t)
	cfg := M{
		"enabled":        true,
		"tg_bot_token":   "test_bot_token",
		"tg_chat_id":     "123",
		"webhook_url":    "https://test.invalid/hook",
		"bark_url":       "https://test.invalid/devicekey",
		"pushplus_token": "test_plus_token",
	}
	if r := commSave(cfg); !truth(r["ok"]) {
		t.Fatal(r)
	}
	got := map[string]M{}
	commHTTP = func(_ context.Context, endpoint string, data []byte, _ map[string]string, _ time.Duration) (int, M) {
		var req M
		if err := json.Unmarshal(data, &req); err != nil {
			t.Fatal(err)
		}
		switch {
		case strings.HasSuffix(endpoint, "/sendMessage"):
			got["tg"] = req
			return 200, M{"ok": true}
		case endpoint == "https://test.invalid/push":
			got["bark"] = req
		case strings.HasSuffix(endpoint, "pushplus.plus/send"):
			got["plus"] = req
		case endpoint == "https://test.invalid/hook":
			got["hook"] = req
		default:
			t.Fatalf("unexpected endpoint %s", endpoint)
		}
		return 200, M{"code": 200}
	}
	meta := M{"card_label": "Carrier A", "card_phone": "****1111", "iccid_masked": "890100••••1111"}
	if r := commPush("Carrier A SMS", "Your OTP is 001234", "sms", "001234", meta, false); !truth(r["ok"]) {
		t.Fatal(r)
	}
	barkBody := str(got["bark"]["body"])
	if barkBody != "接收号码: Carrier A ****1111\nYour OTP is 001234" {
		t.Fatalf("unexpected bark body: %q", barkBody)
	}
	plusContent := str(got["plus"]["content"])
	if plusContent != "验证码: 001234\n\n接收号码: Carrier A ****1111\nYour OTP is 001234" {
		t.Fatalf("unexpected pushplus content: %q", plusContent)
	}
	tgText := str(got["tg"]["text"])
	if !strings.Contains(tgText, "<i>Carrier A ****1111</i>") || strings.Contains(tgText, "接收号码:") || !strings.Contains(tgText, "<blockquote>Your OTP is 001234</blockquote>") {
		t.Fatalf("unexpected telegram text: %q", tgText)
	}
	emailJob := pushJob{Title: "Carrier B SMS", Body: "Code 778899", OTP: "778899", Meta: M{"card_label": "Carrier B", "card_phone": "****2222"}}
	if want := "验证码: 778899\n\n接收号码: Carrier B ****2222\nCode 778899"; emailJob.content() != want {
		t.Fatalf("unexpected email content: got %q want %q", emailJob.content(), want)
	}
	if got := (pushJob{Body: "plain"}).displayBody(); got != "plain" {
		t.Fatalf("nil meta changed body: %q", got)
	}
	if got := (pushJob{Body: "ok", Meta: M{"card_label": "****1111", "card_phone": "****1111"}}).displayBody(); got != "接收号码: ****1111\nok" {
		t.Fatalf("duplicate label/phone not collapsed: %q", got)
	}
	if got := (pushJob{Body: "接收号码: Carrier A\nok", Meta: M{"card_label": "Carrier A"}}).displayBody(); got != "接收号码: Carrier A\nok" {
		t.Fatalf("existing exact prefix duplicated: %q", got)
	}
	if got := (pushJob{Body: "请确认接收号码: 9999", Meta: M{"card_label": "Carrier A"}}).displayBody(); got != "接收号码: Carrier A\n请确认接收号码: 9999" {
		t.Fatalf("inline phrase suppressed card attribution: %q", got)
	}
	m1 := smsIMSMeta(M{"id": "msg-1", "slot": 2, "direction": "inbound", "kind": "sms", "channel": "vowifi", "peer": "Bank", "time": "2026-12-14 01:00:00", "text": "Your code is 1234", "otp_code": "1234", "iccid_masked": "890100••••1111", "line_id": "aaaaaaaaaaaaaaaaaaaaaaaa"})
	m2 := smsIMSMeta(M{"id": "msg-1", "slot": 2, "direction": "inbound", "kind": "sms", "channel": "vowifi", "peer": "Bank", "time": "2026-12-14 01:00:00", "text": "Your code is 1234", "otp_code": "1234", "iccid_masked": "890100••••1111", "line_id": "bbbbbbbbbbbbbbbbbbbbbbbb"})
	k1Before := smsIMSKey(m1)
	m1["card_label"], m1["card_phone"] = "Carrier A", "****1111"
	m2["card_label"], m2["card_phone"] = "Carrier B", "****2222"
	if k1After := smsIMSKey(m1); k1Before != k1After || k1After == smsIMSKey(m2) || strings.Contains(str(m1["body"]), "接收号码:") {
		t.Fatalf("smsIMSKey attribution coupling or cross-line collision: before=%s after=%s m2=%s body=%q", k1Before, k1After, smsIMSKey(m2), m1["body"])
	}
	smtpClientConn, smtpServerConn := net.Pipe()
	smtpDone := make(chan string, 1)
	go func() {
		defer smtpServerConn.Close()
		var raw strings.Builder
		defer func() { smtpDone <- raw.String() }()
		reader := bufio.NewReader(smtpServerConn)
		_ = smtpServerConn.SetDeadline(time.Now().Add(3 * time.Second))
		_, _ = fmt.Fprint(smtpServerConn, "220 localhost ready\r\n")
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				return
			}
			raw.WriteString(line)
			switch strings.Fields(line)[0] {
			case "EHLO":
				_, _ = fmt.Fprint(smtpServerConn, "250-localhost\r\n250 OK\r\n")
			case "MAIL", "RCPT":
				_, _ = fmt.Fprint(smtpServerConn, "250 OK\r\n")
			case "DATA":
				_, _ = fmt.Fprint(smtpServerConn, "354 continue\r\n")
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
				_, _ = fmt.Fprint(smtpServerConn, "250 accepted\r\n")
			case "QUIT":
				_, _ = fmt.Fprint(smtpServerConn, "221 bye\r\n")
				return
			}
		}
	}()
	if err := pushSMTP(smtpClientConn, M{"smtp_host": "localhost", "smtp_tls": "none"}, &mail.Address{Address: "panel@test.invalid"}, &mail.Address{Address: "relay@test.invalid"}, pushJob{Title: "Carrier A", Body: "hello", OTP: "001234", Meta: M{"card_label": "Carrier A", "card_phone": "****1111"}}); err != nil {
		t.Fatal(err)
	}
	smtpClientConn.Close()
	wire := <-smtpDone
	_, afterHdr, ok := strings.Cut(wire, "\r\n\r\n")
	if !ok {
		t.Fatalf("missing SMTP DATA headers: %q", wire)
	}
	bodyQP, _, _ := strings.Cut(afterHdr, "\r\n.\r\n")
	decoded, derr := io.ReadAll(quotedprintable.NewReader(strings.NewReader(bodyQP)))
	normBody := strings.ReplaceAll(string(decoded), "\r\n", "\n")
	if derr != nil || !strings.Contains(normBody, "验证码: 001234\n\n接收号码: Carrier A ****1111\nhello") {
		t.Fatalf("unexpected decoded SMTP body: err=%v body=%q", derr, string(decoded))
	}
	if got := str(got["hook"]["body"]); got != "Your OTP is 001234" {
		t.Fatalf("webhook body unexpectedly mutated: %q", got)
	}
	if got := (pushJob{Body: "ok", Meta: M{"card_label": "Carrier A ****1111", "card_phone": "****1111"}}).displayBody(); got != "接收号码: Carrier A ****1111\nok" {
		t.Fatalf("label containing phone duplicated: %q", got)
	}
	if got := (pushJob{Body: "", Meta: M{"card_label": "Carrier A"}}).displayBody(); got != "接收号码: Carrier A" {
		t.Fatalf("empty body failed attribution: %q", got)
	}
	if tg := tgFormat(pushJob{Title: "SMS", Body: "hi", Meta: M{"card_label": "****1111", "card_phone": "****1111"}}); !strings.Contains(tg, "<i>****1111</i>") || strings.Contains(tg, "****1111 ****1111") {
		t.Fatalf("tgFormat duplicated identical card label/phone: %q", tg)
	}
}
