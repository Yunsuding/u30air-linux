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
	"os"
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

func TestCommPerCardForwardRoutingAndFallback(t *testing.T) {
	commSandbox(t)
	cidA := "8901001234567890123"
	cidB := "8944109876543210987"
	ridA, ridB := commRouteID(cidA), commRouteID(cidB)
	commFixture(t, simSlotFile, M{"0": M{"iccid": cidA, "carrier": "Card Alpha"}})
	commFixture(t, euCachePath(2), M{"ok": 1, "slot": 2, "profiles_ok": true, "profiles": []M{
		{"iccid": cidB, "iccid_masked": simMaskICCID(cidB), "enabled": true, "nickname": "Card Beta"},
	}})
	commFixture(t, simCardsFile, M{"cards": M{
		cidA: M{"phone": "+12025550111", "nickname": "Card Alpha"},
		cidB: M{"phone": "+447700900222", "nickname": "Card Beta"},
	}})

	globalCfg := M{
		"enabled":        true,
		"tg_bot_token":   "global_tg_tok_secret",
		"tg_chat_id":     "9001",
		"webhook_url":    "https://global.invalid/hook/global_secret_path",
		"webhook_secret": "global_wh_sec",
		"bark_url":       "https://bark.invalid/global_bark_key",
		"pushplus_token": "global_pp_tok",
	}
	if r := commSave(globalCfg); !truth(r["ok"]) {
		t.Fatal(r)
	}

	// 1. Card A gets independent Webhook only; saving must redact all secrets & full ICCIDs.
	rSaveA := commAPI("comm.card_route_set", M{
		"card_id":        ridA,
		"enabled":        true,
		"webhook_url":    "https://card-a.invalid/wh/card_a_secret_path",
		"webhook_secret": "card_a_wh_secret",
	})
	if !truth(rSaveA["ok"]) {
		t.Fatal(rSaveA)
	}
	rawJSON := string(commJSON(rSaveA))
	for _, secret := range []string{cidA, cidB, "global_tg_tok_secret", "global_wh_sec", "global_secret_path", "card_a_wh_secret", "card_a_secret_path"} {
		if strings.Contains(rawJSON, secret) {
			t.Fatalf("leaked secret %q in commView response: %s", secret, rawJSON)
		}
	}
	routesPub := obj(obj(rSaveA["config"])["card_routes"])
	if len(routesPub) != 1 || !truth(obj(routesPub[ridA])["active"]) || obj(rSaveA["config"])["card_route_count"] != 1 {
		t.Fatalf("unexpected public card_routes: %v", rSaveA["config"])
	}

	var hits []M
	commHTTP = func(_ context.Context, endpoint string, data []byte, headers map[string]string, _ time.Duration) (int, M) {
		var body M
		_ = json.Unmarshal(data, &body)
		hits = append(hits, M{"endpoint": endpoint, "body": body, "sig": headers["X-Webhook-Signature-256"], "sec": headers["X-Webhook-Secret"]})
		return 200, M{"ok": true, "code": 200}
	}

	// Card A must route ONLY to Card A Webhook (with Card A HMAC signature), never global.
	hits = nil
	resA := commPush("Card A SMS", "Code 111222", "sms", "111222", M{"card_id": ridA, "card_label": "Card Alpha"}, false)
	if !truth(resA["ok"]) || !truth(resA["scoped"]) || len(hits) != 1 || hits[0]["endpoint"] != "https://card-a.invalid/wh/card_a_secret_path" {
		t.Fatalf("unexpected Card A routing: res=%v hits=%v", resA, hits)
	}
	if hits[0]["sec"] != "card_a_wh_secret" {
		t.Fatalf("expected Card A webhook secret header, got %v", hits[0])
	}

	// Card B has no independent route yet -> falls back to all global channels.
	hits = nil
	resB := commPush("Card B SMS", "Code 333444", "sms", "333444", M{"card_id": ridB, "card_label": "Card Beta"}, false)
	if !truth(resB["ok"]) || truth(resB["scoped"]) || len(hits) != 4 {
		t.Fatalf("expected Card B fallback to 4 global channels, got res=%v hits=%v", resB, hits)
	}

	// Explicit card test on unconfigured Card B must fail cleanly and NEVER leak to global.
	hits = nil
	resTestUnconf := commAPI("comm.push_test", M{"card_id": ridB})
	if truth(resTestUnconf["ok"]) || len(hits) != 0 {
		t.Fatalf("unconfigured card test must fail without hitting global: res=%v hits=%v", resTestUnconf, hits)
	}

	// 2. Configure Card B with Telegram Chat ID only (inherits global TG Bot Token).
	rSaveB := commAPI("comm.card_route_set", M{
		"card_id":    ridB,
		"enabled":    true,
		"tg_chat_id": "777888",
	})
	if !truth(rSaveB["ok"]) {
		t.Fatal(rSaveB)
	}
	pubB := obj(obj(obj(rSaveB["config"])["card_routes"])[ridB])
	if !truth(pubB["tg_uses_global_token"]) || truth(pubB["tg_token_set"]) || !truth(pubB["active"]) {
		t.Fatalf("expected Card B to inherit global TG token: %v", pubB)
	}
	hits = nil
	resB2 := commPush("Card B TG Only", "Code 555666", "sms", "555666", M{"line_id": ridB, "card_label": "Card Beta"}, false)
	if !truth(resB2["ok"]) || !truth(resB2["scoped"]) || len(hits) != 1 ||
		hits[0]["endpoint"] != "https://api.telegram.org/botglobal_tg_tok_secret/sendMessage" ||
		str(obj(hits[0]["body"])["chat_id"]) != "777888" {
		t.Fatalf("unexpected Card B global-token TG delivery: res=%v hits=%v", resB2, hits)
	}

	// 3. Upgrade Card B to independent TG token + custom API base + independent Webhook.
	rSaveB2 := commAPI("comm.card_route_set", M{
		"card_id":      ridB,
		"enabled":      true,
		"tg_bot_token": "card_b_own_token",
		"tg_api_base":  "https://tg-proxy-b.invalid",
		"webhook_url":  "https://card-b.invalid/hook",
	})
	if !truth(rSaveB2["ok"]) || strings.Contains(string(commJSON(rSaveB2)), "card_b_own_token") {
		t.Fatalf("card route save failed or leaked token: %v", rSaveB2)
	}
	hits = nil
	resTestB := commAPI("comm.push_test", M{"card_id": ridB})
	if !truth(resTestB["ok"]) || len(hits) != 2 {
		t.Fatalf("expected Card B test push to hit both independent TG and Webhook: res=%v hits=%v", resTestB, hits)
	}
	seenEndpoints := map[string]bool{}
	for _, h := range hits {
		seenEndpoints[str(h["endpoint"])] = true
	}
	if !seenEndpoints["https://tg-proxy-b.invalid/botcard_b_own_token/sendMessage"] || !seenEndpoints["https://card-b.invalid/hook"] {
		t.Fatalf("unexpected Card B endpoints: %v", hits)
	}

	// 4. Even if all global channels are cleared, enabled Card A still delivers independently.
	if r := commSave(M{"clear_bark": true, "clear_tg": true, "clear_webhook": true, "clear_pushplus": true}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	hits = nil
	if r := commPush("Card A Solo", "Code 999000", "sms", "999000", M{"card_id": ridA}, false); !truth(r["ok"]) || len(hits) != 1 || hits[0]["endpoint"] != "https://card-a.invalid/wh/card_a_secret_path" {
		t.Fatalf("expected Card A solo delivery with no global channels: res=%v hits=%v", r, hits)
	}

	// 5. Disabling or deleting Card A route restores global fallback.
	if r := commSave(globalCfg); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := commAPI("comm.card_route_set", M{"card_id": ridA, "enabled": false}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	hits = nil
	if r := commPush("Card A Disabled", "Fallback", "sms", "", M{"card_id": ridA}, false); !truth(r["ok"]) || truth(r["scoped"]) || len(hits) != 4 {
		t.Fatalf("disabled route must fall back to global: res=%v hits=%v", r, hits)
	}
	if r := commAPI("comm.card_route_delete", M{"card_id": ridA}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if len(obj(obj(commView()["config"])["card_routes"])) != 1 {
		t.Fatalf("expected Card A route removed")
	}
}

func TestCommPerCardRoutingAcrossSourcesAndAmbiguity(t *testing.T) {
	commSandbox(t)
	// Hex-letter SIM 1 ICCID + two SIM 2 eSIMs sharing the exact same masked ICCID.
	cidSim1 := "898600D123456789012A"
	cidEsim1 := euTestA
	cidEsim2 := simOtherMaskOwner
	ridSim1 := commRouteID(cidSim1)
	ridEsim1 := voLineID(cidEsim1)
	if ridSim1 == "" || ridEsim1 == "" {
		t.Fatalf("expected non-empty route IDs: sim1=%q esim1=%q", ridSim1, ridEsim1)
	}

	commFixture(t, simSlotFile, M{"0": M{"iccid": cidSim1, "carrier": "China Mobile"}})
	commFixture(t, euCachePath(2), M{"ok": 1, "slot": 2, "profiles_ok": true, "profiles": []M{
		{"iccid": cidEsim1, "iccid_masked": simMaskICCID(cidEsim1), "enabled": true, "nickname": "Line Alpha"},
		{"iccid": cidEsim2, "iccid_masked": simMaskICCID(cidEsim2), "enabled": false, "nickname": "Line Clone"},
	}})
	commFixture(t, simCardsFile, M{"cards": M{
		cidSim1:  M{"phone": "+8613800001111", "nickname": "Main SIM 1"},
		cidEsim1: M{"phone": "+447700900111", "nickname": "Line Alpha"},
		cidEsim2: M{"phone": "+447700900222", "nickname": "Line Clone"},
	}})
	commFixture(t, voKeepPath, M{"cards": M{
		cidSim1: M{"label": "Main SIM 1", "cycle_days": 30, "last_activity": time.Now().AddDate(0, 0, -29).Format(time.DateOnly), "enabled": true},
	}})

	if r := commSave(M{"enabled": true, "webhook_url": "https://global.invalid/hook"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := commAPI("comm.card_route_set", M{"card_id": ridSim1, "enabled": true, "webhook_url": "https://sim1.invalid/hook"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := commAPI("comm.card_route_set", M{"card_id": ridEsim1, "enabled": true, "webhook_url": "https://esim1.invalid/hook"}); !truth(r["ok"]) {
		t.Fatal(r)
	}

	// Ensure commPushStamp/voPushStamp pre-date our upcoming VoWiFi message.
	past := time.Now().Add(-time.Hour)
	_ = os.Chtimes(pathFor(commConf), past, past)
	_ = saveJSON(commPushStamp, M{"cutoff_ms": past.UnixMilli(), "conf_mtime_ms": past.UnixMilli()})

	var sent []M
	var failSim1 bool
	commHTTP = func(_ context.Context, endpoint string, data []byte, _ map[string]string, _ time.Duration) (int, M) {
		var body M
		_ = json.Unmarshal(data, &body)
		sent = append(sent, M{"endpoint": endpoint, "body": body})
		if failSim1 && endpoint == "https://sim1.invalid/hook" {
			return 503, nil
		}
		return 200, M{"ok": true, "code": 200}
	}

	// 1. SIM 1 cellular SMS (commTrackSMS) + cellular incoming call (ring) + keepalive reminder (voRemind) all route to sim1.invalid.
	card1Key := commSMSCard(1)
	commTrackSMS(1, card1Key, []M{}, "sms")
	commTrackSMS(1, card1Key, []M{{"id": 1, "sender": "10086", "time": "2026-12-15 01:00:00", "text": "Your code is 456789"}}, "sms")
	(&commWatcher{rings: map[string]time.Time{}}).ring(1, "+8613800138000", commConfig())
	voRemind()
	if got := pushDrain(true); got != 3 {
		t.Fatalf("expected 3 SIM 1 events drained (SMS+call+keepalive), got %d sent=%v", got, sent)
	}
	for _, s := range sent {
		if s["endpoint"] != "https://sim1.invalid/hook" {
			t.Fatalf("SIM 1 event misrouted to %v", s)
		}
	}

	// 2. VoWiFi inbound SMS with line_id routes to esim1.invalid; ambiguous mask-only event falls back to global.
	sent = nil
	msgTime := time.Now().UnixMilli()
	imsRow := M{
		"id": "ims-1", "slot": 2, "direction": "inbound", "kind": "sms", "channel": "vowifi",
		"peer": "Bank", "time": "2026-12-15 01:05:00", "text": "OTP 987654", "otp_code": "987654",
		"iccid_masked": simMaskICCID(cidEsim1), "line_id": ridEsim1, "push_at_ms": msgTime,
	}
	commFixture(t, voMessages, []M{imsRow})
	evMeta := smsIMSMeta(imsRow)
	evMeta["created_at"] = msgTime / 1000
	commFixture(t, voEvents, string(commJSON(evMeta))+"\n")
	commDrainVoice()
	if got := pushDrain(true); got != 1 || len(sent) != 1 || sent[0]["endpoint"] != "https://esim1.invalid/hook" {
		t.Fatalf("expected VoWiFi SMS routed to esim1.invalid: got=%d sent=%v", got, sent)
	}

	sent = nil
	rAmb := commPush("Ambiguous Mask", "hello", "sms", "", M{"iccid_masked": simMaskICCID(cidEsim1)}, false)
	if !truth(rAmb["ok"]) || truth(rAmb["scoped"]) || len(sent) != 1 || sent[0]["endpoint"] != "https://global.invalid/hook" {
		t.Fatalf("ambiguous masked card must fall back to global, got res=%v sent=%v", rAmb, sent)
	}

	// 3. Queued retry item for SIM 1 is discarded cleanly if SIM 1's route changes before drain.
	failSim1 = true
	sent = nil
	commPush("Retry Test", "hello", "sms", "", M{"card_id": ridSim1}, true)
	if got := pushDrain(true); got != 1 || pushStats()["pending"] != 1 {
		t.Fatalf("expected failed attempt queued: got=%d stats=%v", got, pushStats())
	}
	failSim1 = false
	sent = nil
	if r := commAPI("comm.card_route_set", M{"card_id": ridSim1, "enabled": true, "webhook_url": "https://sim1-new.invalid/hook"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if got := pushDrain(true); got != 0 || pushStats()["pending"] != 0 || len(sent) != 0 {
		t.Fatalf("stale queued item after card route retarget should be dropped cleanly: got=%d stats=%v sent=%v", got, pushStats(), sent)
	}
}
