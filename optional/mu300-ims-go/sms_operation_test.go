package main

import (
	"context"
	"testing"
	"time"

	"github.com/damonto/ims-go"
	"github.com/damonto/ims-go/ims/sip"
	"github.com/damonto/ims-go/ims/sms"
)

func TestSMSOperationReplaysResultOnly(t *testing.T) {
	m := smsTestManager(t)
	const id = "operation-01"
	calls := 0
	send := func(to, body string) map[string]any {
		calls++
		for _, query := range []bool{false, true} {
			if r := m.smsOnce(id, to, body, query, nil); r["pending"] != true {
				t.Fatal("concurrent operation was not reported as pending")
			}
		}
		return map[string]any{"ok": 1, "delivery_status": "ack"}
	}
	first := m.smsOnce(id, "123", "test", false, send)
	first["delivery_status"] = "changed"
	for _, query := range []bool{false, true} {
		r := m.smsOnce(id, "123", "test", query, send)
		if r["delivery_status"] != "ack" {
			t.Fatal("cached response corrupted")
		}
		r["delivery_status"] = "changed"
	}
	if m.smsOnce(id, "123", "other", false, send)["ok"] != 0 ||
		m.smsOnce("bad", "123", "test", false, send)["ok"] != 0 {
		t.Fatal("invalid or conflicting operation accepted")
	}
	m.smsOps[id].expires = time.Now().Add(-time.Second)
	if m.smsOnce(id, "123", "test", true, send)["pending"] != true || calls != 1 {
		t.Fatal("expired status check must never resubmit")
	}
}

func TestSMSDeliveryRequiresEverySegment(t *testing.T) {
	delivered := ims.SMSSubmissionUpdate{State: ims.SMSDelivered}
	for _, tc := range []struct {
		name      string
		second    ims.SMSSubmissionUpdate
		status    string
		confirmed bool
	}{
		{"complete", ims.SMSSubmissionUpdate{SegmentIndex: 1, State: ims.SMSDelivered}, "ack", true},
		{"partial", ims.SMSSubmissionUpdate{SegmentIndex: 1, State: ims.SMSAcceptedBySMSC}, "ack", false},
		{"wrong segment", ims.SMSSubmissionUpdate{SegmentIndex: 2, State: ims.SMSDelivered}, "accepted", false},
		{"wrong count", ims.SMSSubmissionUpdate{SegmentIndex: 1, SegmentCount: 3, State: ims.SMSDelivered}, "accepted", false},
		{"wrong submission", ims.SMSSubmissionUpdate{SubmissionID: "other", SegmentIndex: 1, State: ims.SMSDelivered}, "accepted", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := smsTestManager(t)
			updates := make(chan ims.SMSSubmissionUpdate, 3)
			updates <- delivered
			updates <- delivered
			updates <- tc.second
			close(updates)
			sub := ims.SMSSubmission{ID: "test", SegmentCount: 2, Updates: updates}
			resp := m.finishSendSMS(t.Context(), MessageRecord{}, sub, nil)
			items := loadMessages(m.opts.MessagesPath)
			want := 1
			if tc.confirmed {
				want = 2
			}
			if resp["delivery_status"] != tc.status || resp["delivery_confirmed"] != tc.confirmed ||
				resp["parts"] != 2 || resp["delivered_parts"] != want || len(items) != 1 ||
				items[0].DeliveryConfirmed != tc.confirmed || items[0].Parts != 2 || items[0].DeliveredParts != want {
				t.Fatal("inconsistent segment confirmation or stored result")
			}
		})
	}
}

func TestSMSUnknownSubmission(t *testing.T) {
	for _, err := range []error{context.DeadlineExceeded, context.Canceled, &sip.ResponseError{StatusCode: 408},
		&sip.ResponseError{StatusCode: 504}, &sms.PartialSubmissionError{Err: &sms.RPError{Cause: 21}}} {
		m := smsTestManager(t)
		resp := m.finishSendSMS(t.Context(), MessageRecord{}, ims.SMSSubmission{}, err)
		items := loadMessages(m.opts.MessagesPath)
		if resp["pending"] != true || resp["delivery_status"] != "unknown" || resp["ok"] != 0 ||
			len(items) != 1 || items[0].DeliveryStatus != "unknown" || items[0].DeliveryConfirmed {
			t.Fatal("ambiguous submission advertised as a definitive outcome")
		}
	}
}
