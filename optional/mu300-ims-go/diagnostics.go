package main

import (
	"context"
	"errors"
	"math"
	"net"
	"strings"
	"time"

	"github.com/damonto/ims-go/ims/sip"
	"github.com/damonto/ims-go/wfcsetup"
)

// Process lifetime only. Distinguish outer session attempts from completed
// reconnections (including those managed internally by the IMS client).
type registrationStats struct {
	Attempts    int    `json:"attempts"`
	Reconnects  int    `json:"reconnects"`
	LastSuccess int64  `json:"last_success,omitempty"`
	LastFailure int64  `json:"last_failure,omitempty"`
	FailureKind string `json:"failure_kind,omitempty"`
}

func (m *DaemonManager) setRegisteredLocked(active bool) {
	if !active {
		m.msisdn = ""
	}
	if active && !m.registered {
		if m.registration.LastSuccess != 0 {
			m.registration.Reconnects++
		}
		m.registration.LastSuccess = time.Now().Unix()
		m.lastError = ""
	}
	m.registered = active
}

func (r *registrationStats) failure(err error) {
	var dns *net.DNSError
	var response *sip.ResponseError
	var entitlement *wfcsetup.Error
	var network net.Error
	msg := strings.ToLower(err.Error())
	r.LastFailure = time.Now().Unix()
	switch {
	case errors.As(err, &entitlement):
		r.FailureKind = "entitlement"
	case errors.As(err, &dns):
		r.FailureKind = "dns"
	case errors.As(err, &response):
		r.FailureKind = "sip"
	case errors.Is(err, context.DeadlineExceeded) || errors.As(err, &network) && network.Timeout():
		r.FailureKind = "timeout"
	case strings.Contains(msg, "sim "), strings.Contains(msg, "iccid"), strings.Contains(msg, "imei"), strings.Contains(msg, "卡槽"):
		r.FailureKind = "sim"
	case strings.Contains(msg, "notify type, got 8192"),
		strings.Contains(msg, "pdn_connection_rejection"),
		strings.Contains(msg, "pdn connection rejected"):
		r.FailureKind = "pdn_rejected"
	case strings.Contains(msg, "notify type, got 9003"),
		strings.Contains(msg, "authorization_rejected"),
		strings.Contains(msg, "authorization rejected"):
		r.FailureKind = "authorization"
	case strings.Contains(msg, "ike"), strings.Contains(msg, "epdg"):
		r.FailureKind = "tunnel"
	case network != nil:
		r.FailureKind = "network"
	default:
		r.FailureKind = "other"
	}
}

// Report gaps in the decoded audio sequence, not an end-to-end loss rate.
// A payload change (e.g. telephone-event) can also create a gap.
type audioStats struct {
	last            time.Time
	ssrc, timestamp uint32
	sequence        uint16
	gaps            uint64
	jitter          float64
	samples         int
}

func (a *audioStats) observe(now time.Time, ssrc uint32, seq uint16, stamp uint32, rate int) {
	delta := seq - a.sequence
	if !a.last.IsZero() && a.ssrc == ssrc && delta > 0 && delta < 3000 {
		a.gaps += uint64(delta - 1)
		ticks := float64(int32(stamp - a.timestamp))
		if ticks > 0 && ticks <= float64(rate)*2 && now.Sub(a.last) < 2*time.Second {
			d := now.Sub(a.last).Seconds()*1000 - ticks*1000/float64(rate)
			a.jitter += (math.Abs(d) - a.jitter) / 16
			a.samples++
		}
	} else {
		a.jitter, a.samples = 0, 0
	}
	a.last, a.ssrc, a.sequence, a.timestamp = now, ssrc, seq, stamp
}
