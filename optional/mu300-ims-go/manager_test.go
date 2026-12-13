package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/damonto/ims-go"
	"github.com/damonto/ims-go/ims/sip"
	"github.com/damonto/ims-go/ims/sms"
	"github.com/damonto/ims-go/ims/voice"
)

func smsTestManager(t *testing.T) *DaemonManager {
	dir := t.TempDir()
	return &DaemonManager{
		opts: RunOptions{
			StatusPath:   filepath.Join(dir, "status.json"),
			MessagesPath: filepath.Join(dir, "messages.json"),
			EventsPath:   filepath.Join(dir, "push.jsonl"),
		},
		cfg: RuntimeConfig{Slot: 2, PushSMS: true, PushCalls: true},
	}
}

func TestLocalEventSpoolIndependentOfStartupSwitches(t *testing.T) {
	m := smsTestManager(t)
	m.cfg.PushSMS, m.cfg.PushCalls = false, false
	m.handleInboundSMS(ims.SMS{From: "mock", Text: "hello"})
	m.handleInboundCall(t.Context(), ims.IncomingCall{FromNumber: "+12345"})
	m.persistRecording(t.Context(), m.inboundPlan("+12345"), MessageRecord{ID: "voice", Kind: "call", Peer: "+12345"}, nil)
	raw, err := os.ReadFile(m.opts.EventsPath)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(lines) != 3 {
		t.Fatalf("missing local events: %d", len(lines))
	}
	for i, line := range lines {
		var event PushEventRecord
		if json.Unmarshal([]byte(line), &event) != nil || event.CreatedAt <= 0 || i == 2 && event.VoiceID != "voice" {
			t.Fatalf("invalid local event %d", i)
		}
		if i == 0 {
			rows := loadMessages(m.opts.MessagesPath)
			if len(rows) == 0 || event.VoiceID == "" || event.VoiceID != rows[len(rows)-1].ID || rows[len(rows)-1].QueuedAtMS <= 0 {
				t.Fatal("SMS notification must reference the persisted message")
			}
		}
	}
}

func TestInboundSMSWithoutDurableHistory(t *testing.T) {
	m := smsTestManager(t)
	if err := os.WriteFile(m.opts.MessagesPath, []byte("invalid"), 0600); err != nil {
		t.Fatal(err)
	}
	m.handleInboundSMS(ims.SMS{From: "fixture", Text: "hello"})
	data, err := os.ReadFile(m.opts.EventsPath)
	var ev PushEventRecord
	if err != nil || json.Unmarshal(data, &ev) != nil || ev.VoiceID != "" || ev.Category != "sms" {
		t.Fatal("lost immediate fallback")
	}
}

func TestPrivateEvents(t *testing.T) {
	m := smsTestManager(t)
	stderr, err := os.CreateTemp(t.TempDir(), "stderr")
	if err != nil {
		t.Fatal(err)
	}
	old, writer := os.Stderr, log.Writer()
	os.Stderr = stderr
	log.SetOutput(stderr)
	defer func() {
		os.Stderr = old
		log.SetOutput(writer)
		stderr.Close()
	}()

	const phone, caller, body = "+447000123456", "+447111987654", "Private code is 849201"
	m.handleInboundSMS(ims.SMS{From: phone, Text: body})
	m.handleInboundSMS(ims.SMS{From: "VOXI", Text: "hello"})
	m.handleInboundCall(t.Context(), ims.IncomingCall{From: "<sip:" + caller + "@ims.example>"})
	m.cfg.RejectCalls, m.cfg.RejectCode = true, 486
	m.handleInboundCall(t.Context(), ims.IncomingCall{FromNumber: "+447444119988", Call: &voice.Call{}})
	m.logEvent("warn", "历史提示 +447000123456 (验证码 3B1AH) OTP for your request is '7C4YX'")

	// 依赖库会绕过 logEvent，直接向所配置的 Logger 写注册和收发信令。
	logger := m.buildIMSConfig("", nil, nil, false).Logger
	logger.Info("IMS registration established", "public_identity", "sip:+447222333888@ims.example")
	logger.Info("sending SMS", "to", "+447333222999")
	logger.Info("incoming SMS", "from", phone, "from_uri", "tel:"+phone, "text", body, "otp_code", 849201)
	logger.Warn("submit report", "smsc", phone, "err", errors.New(body))

	raw, err := os.ReadFile(m.opts.StatusPath)
	var status StatusPayload
	if err != nil || json.Unmarshal(raw, &status) != nil {
		t.Fatalf("invalid status: %s, %v", raw, err)
	}
	logged, err := os.ReadFile(stderr.Name())
	if err != nil {
		t.Fatal(err)
	}
	for name, output := range map[string]string{"stderr": string(logged), "events": fmt.Sprint(status.Events)} {
		for _, secret := range []string{"44700012", "44711198", "44744411", "44722233", "44733322", "849201", "3B1AH", "7C4YX", "Private", "hello"} {
			if strings.Contains(output, secret) {
				t.Errorf("%s leaked %q", name, secret)
			}
		}
		for _, want := range []string{"****3456", "****7654", "****9988", "已识别验证码", "VOXI"} {
			if !strings.Contains(output, want) {
				t.Errorf("%s missing %q", name, want)
			}
		}
	}
	messages := loadMessages(m.opts.MessagesPath)
	if len(messages) != 4 || messages[3].Peer != phone || messages[3].Text != body ||
		messages[3].OTPCode != "849201" || !strings.Contains(messages[1].Peer, caller) {
		t.Fatal("inbox content changed")
	}
	push, err := os.ReadFile(m.opts.EventsPath)
	if err != nil || !strings.Contains(string(push), phone) || !strings.Contains(string(push), body) ||
		!strings.Contains(string(push), caller) {
		t.Fatal("push content changed")
	}
}

func TestSMSResult(t *testing.T) {
	ack := ims.SMSSubmissionUpdate{State: ims.SMSAcceptedBySMSC}
	delivered := ims.SMSSubmissionUpdate{State: ims.SMSDelivered}
	reject := ims.SMSSubmissionUpdate{State: ims.SMSRejectedBySMSC}
	failed := ims.SMSSubmissionUpdate{State: ims.SMSDeliveryFailed}
	const phone, body = "+447000123456", "Private OTP 849201"
	for _, tc := range []struct {
		name    string
		count   int
		updates []ims.SMSSubmissionUpdate
		err     error
		want    string
	}{
		{"SIP only", 1, []ims.SMSSubmissionUpdate{{State: ims.SMSSubmittedToIMS}}, nil, "accepted"},
		{"no report", 1, nil, nil, "accepted"},
		{"unconfirmed completion", 1, []ims.SMSSubmissionUpdate{{State: ims.SMSDeliveryCompleted}}, nil, "accepted"},
		{"SMSC", 1, []ims.SMSSubmissionUpdate{ack}, nil, "ack"},
		{"delivered", 1, []ims.SMSSubmissionUpdate{delivered}, nil, "ack"},
		{"duplicate", 2, []ims.SMSSubmissionUpdate{ack, delivered}, nil, "accepted"},
		{"all parts", 2, []ims.SMSSubmissionUpdate{ack, {SegmentIndex: 1, State: ims.SMSDelivered}}, nil, "ack"},
		{"RP error", 1, []ims.SMSSubmissionUpdate{reject, ack}, nil, "failed"},
		{"delivery failure", 1, []ims.SMSSubmissionUpdate{failed}, nil, "failed"},
		{"failure after ACK", 1, []ims.SMSSubmissionUpdate{ack, failed}, nil, "failed"},
		{"second part rejected", 2, []ims.SMSSubmissionUpdate{ack, {SegmentIndex: 1, State: ims.SMSRejectedBySMSC}}, nil, "failed"},
		{"send error", 1, nil, errors.New(phone + " " + body), "failed"},
		{"SIP rejection", 1, nil, &sip.ResponseError{StatusCode: 403, ReasonPhrase: body}, "failed"},
		{"immediate RP error", 1, nil, &sms.RPError{Cause: 21}, "failed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := smsTestManager(t)
			updates := make(chan ims.SMSSubmissionUpdate, len(tc.updates))
			for _, u := range tc.updates {
				updates <- u
			}
			close(updates)
			sub := ims.SMSSubmission{SegmentCount: tc.count, Updates: updates}
			resp := m.finishSendSMS(t.Context(), MessageRecord{Peer: phone, Text: body}, sub, tc.err)
			items := loadMessages(m.opts.MessagesPath)
			if len(items) != 1 || items[0].Peer != phone || items[0].Text != body || items[0].DeliveryStatus != tc.want {
				t.Errorf("wrong outbound record, want %s", tc.want)
			}
			output := fmt.Sprint(resp)
			if resp["delivery_status"] != tc.want || strings.Contains(output, "44700012") ||
				strings.Contains(output, "849201") || strings.Contains(output, "Private") {
				t.Errorf("incorrect or unredacted response, want %s", tc.want)
			}
			if tc.want == "failed" {
				if resp["ok"] != 0 || resp["msg"] != nil || resp["error"] == nil || resp["error"] == "" ||
					len(items) != 1 || items[0].Error == "" {
					t.Error("failure must return and store an error without a success message")
				}
				return
			}
			label := map[string]string{"ack": "短信中心已确认", "accepted": "网关已受理"}[tc.want]
			msg, _ := resp["msg"].(string)
			if resp["ok"] != 1 || !strings.Contains(msg, "****3456") || !strings.Contains(msg, label) || strings.Contains(msg, "已送达") {
				t.Error("incorrect success message")
			}
		})
	}
}

func TestSMSDeadline(t *testing.T) {
	m := smsTestManager(t)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	updates := make(chan ims.SMSSubmissionUpdate, 2)
	sub := ims.SMSSubmission{SegmentCount: 1, Updates: updates}
	if resp := m.finishSendSMS(ctx, MessageRecord{}, sub, nil); resp["delivery_status"] != "accepted" {
		t.Fatal("timeout without a report must not count as ACK")
	}
	updates <- ims.SMSSubmissionUpdate{State: ims.SMSAcceptedBySMSC}
	updates <- ims.SMSSubmissionUpdate{State: ims.SMSDeliveryFailed}
	if resp := m.finishSendSMS(ctx, MessageRecord{}, sub, nil); resp["ok"] != 0 {
		t.Fatal("queued failure lost at deadline")
	}
}
