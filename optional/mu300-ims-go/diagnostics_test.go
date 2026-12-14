package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/damonto/ims-go/ims/sip"
)

func TestRegistrationDiagnostics(t *testing.T) {
	m := &DaemonManager{}
	for _, tc := range []struct {
		err  error
		kind string
	}{
		{context.DeadlineExceeded, "timeout"},
		{&net.DNSError{Err: "private", IsTimeout: true}, "dns"},
		{&sip.ResponseError{StatusCode: 403, ReasonPhrase: "private"}, "sip"},
		{errors.New("IKE negotiation failed private"), "tunnel"},
		{errors.New("opening final ike_auth response: parsing notify: notify payload with spi requires existing child sa notify type, got 8192"), "pdn_rejected"},
		{errors.New("opening final ike_auth response: parsing notify: notify payload with spi requires existing child sa notify type, got 9003"), "authorization"},
		{errors.New("ICCID private"), "sim"},
		{errors.New("private"), "other"},
	} {
		m.registration.failure(tc.err)
		if m.registration.FailureKind != tc.kind {
			t.Fatal(m.registration)
		}
	}
	m.lastError = "private"
	m.setRegisteredLocked(true)
	m.setRegisteredLocked(true)
	if m.registration.Reconnects != 0 || m.lastError != "" {
		t.Fatal(m.registration)
	}
	m.setRegisteredLocked(false)
	m.setRegisteredLocked(true)
	r := m.statusSnapshot().Registration
	raw, _ := json.Marshal(r)
	if r.LastSuccess == 0 || r.LastFailure == 0 || r.Reconnects != 1 || strings.Contains(string(raw), "private") {
		t.Fatal(r)
	}
}

func TestAudioJitterAndSequenceWrap(t *testing.T) {
	var a audioStats
	now := time.Now()
	a.observe(now, 1, 65535, 0xffffff60, 8000)
	a.observe(now.Add(20*time.Millisecond), 1, 0, 0, 8000)
	if a.gaps != 0 || a.jitter != 0 || a.samples != 1 {
		t.Fatal(a)
	}
	a.observe(now.Add(76*time.Millisecond), 1, 2, 320, 8000)
	if a.jitter != 1 || a.gaps != 1 {
		t.Fatal(a)
	}
	a.observe(now.Add(time.Second), 2, 1300, 0, 8000)
	if a.gaps != 1 || a.jitter != 0 || a.samples != 0 {
		t.Fatal(a)
	}
}

func TestValidIMEI(t *testing.T) {
	for _, tc := range []struct {
		imei string
		want bool
	}{
		{"355113215251978", true},
		{" 35511321525197 ", true},
		{"000000000000000", false},
		{"35511321525197a", false},
		{"1234567890123", false},
		{"12345678901234567", false},
	} {
		if got := validIMEI(tc.imei); got != tc.want {
			t.Fatalf("validIMEI(%q) = %v, want %v", tc.imei, got, tc.want)
		}
	}
}
