package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/damonto/ims-go"
)

func standbyFixture(t *testing.T, count int) *DaemonManager {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", dir)
	var ids []string
	for i := range count {
		ids = append(ids, fmt.Sprintf("890123%09d1111", i))
	}
	raw, _ := json.Marshal(map[string]any{"slot": 2, "multi_enabled": true, "multi_profiles": ids,
		"epdg_host": "not-for-all.invalid", "smsc": "999",
		"card_policies": map[string]any{ids[0]: map[string]any{"preset": "custom", "epdg_host": "line-a.invalid", "smsc": "555"}}})
	m := startupManager(t, string(raw), RunOptions{MessagesPath: filepath.Join(dir, "messages"), EventsPath: filepath.Join(dir, "events"), StatusPath: filepath.Join(dir, "status")})
	m.selector.marker = filepath.Join(dir, "marker")
	return m
}

func TestMultilineIsolationAndStartup(t *testing.T) {
	m := standbyFixture(t, 3)
	a, b, c := m.group.lines[0], m.group.lines[1], m.group.lines[2]
	if a != m || a.cfg.EPDGHost != "line-a.invalid" || a.cfg.SMSC != "555" || b.cfg.SMSC != "" || b.cfg.Preset != "auto" || b.cfg.EPDGHost != "" || b.cfg.BusyCallMode != "reject" {
		t.Fatal("carrier, SMSC or voice defaults crossed lines")
	}
	if b.applySessionIdentity(simIdentity{iccid: a.lineICCID}) == nil {
		t.Fatal("accepted other profile with identical mask")
	}
	if err := b.applySessionIdentity(simIdentity{iccid: b.lineICCID, mcc: "234", mnc: "15"}); err != nil {
		t.Fatal(err)
	}
	if a.iccidMasked != b.iccidMasked || a.lineID == b.lineID || b.cfg.EPDGHost == a.cfg.EPDGHost || b.underlay == a.underlay ||
		c.newReader(2).expectedICCID != c.lineICCID || a.newReader(2).selector != c.newReader(2).selector {
		t.Fatal("incorrect binding")
	}
	b.applyRegistrationLocked(ims.RegistrationInfo{Registered: true, MSISDN: "+12025550101"})
	b.voiceUntil = time.Now().Unix() + 60
	st := m.statusSnapshot()
	if !st.Registered || st.MSISDN != "" || st.ICCIDMasked != "" || st.VoiceUntil != b.voiceUntil || len(st.Lines) != 3 || st.Lines[1].MSISDN == "" {
		t.Fatal("incorrect aggregate status")
	}
	for _, line := range m.group.lines {
		if bytes, _ := json.Marshal(st); strings.Contains(string(bytes), line.lineICCID) {
			t.Fatal("full profile identifier in status")
		}
	}
	if err := m.selector.markPending(); err != nil || !m.statusSnapshot().MultiBlocked {
		t.Fatal("missing recovery state")
	}
	if !m.statusSnapshot().Lines[1].Registered {
		t.Fatal("unknown switch stopped a live client")
	}
}

func TestSingleLineMessageAndEventIdentity(t *testing.T) {
	dir := t.TempDir()
	m := startupManager(t, `{"slot":2}`, RunOptions{
		MessagesPath: filepath.Join(dir, "messages"), EventsPath: filepath.Join(dir, "events"), StatusPath: filepath.Join(dir, "status"),
	})
	for _, cid := range []string{"8901230000000001111", "8901230000000011111"} {
		if err := m.applySessionIdentity(simIdentity{iccid: cid + "f"}); err != nil {
			t.Fatal(err)
		}
		m.handleInboundSMS(ims.SMS{From: "service", Text: "code 123456"})
		m.handleInboundCall(t.Context(), ims.IncomingCall{FromNumber: "+12025550101"})
		rows := loadMessages(m.opts.MessagesPath)
		data, err := os.ReadFile(m.opts.EventsPath)
		if err != nil || len(rows) < 2 || strings.Contains(string(data), cid) {
			t.Fatal("missing records or exposed ICCID", err)
		}
		events := strings.Split(strings.TrimSpace(string(data)), "\n")
		if len(events) != len(rows) {
			t.Fatal("missing notification")
		}
		for _, raw := range events[len(events)-2:] {
			var ev PushEventRecord
			if json.Unmarshal([]byte(raw), &ev) != nil || ev.LineID != profileID(cid) || ev.ICCIDMasked != maskICCID(cid) {
				t.Errorf("missing or inconsistent single-line %s event identity", ev.Category)
			}
		}
		count := 0
		for _, row := range rows {
			if row.LineID == profileID(cid) && row.ICCIDMasked == maskICCID(cid) {
				count++
			}
		}
		if count != 2 {
			t.Errorf("got %d records for this line, want 2", count)
		}
	}
}

func TestMultilineConfigurationGuard(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	a, b := "8901230000000001111", "8901230000000011111"
	for _, tc := range []struct {
		slot int
		ids  []string
		busy string
	}{
		{1, []string{a, b}, "reject"}, {3, []string{a, b}, "record"}, {2, []string{a}, "reject"},
		{2, []string{a, b}, "unknown"}, {2, []string{a, a}, "reject"}, {2, []string{a, maskICCID(b)}, "reject"},
		{2, []string{a, b, a, b, a, b, a, b, a}, "reject"},
	} {
		data, _ := json.Marshal(map[string]any{"slot": tc.slot, "multi_enabled": true, "multi_profiles": tc.ids, "busy_call_mode": tc.busy})
		if _, err := newDaemonManager(RunOptions{ConfigPath: startupFile(t, t.TempDir(), "settings", string(data))}); err == nil {
			t.Fatal("invalid setup accepted")
		}
	}
	m := startupManager(t, `{"multi_enabled":false,"multi_profiles":["old"]}`, RunOptions{})
	if m.group != nil || m.selector != nil || m.voiceHub != nil || m.controlLine(ctlRequest{LineID: profileID(a)}) != nil {
		t.Fatal("single line accepted stale routing")
	}
}

// Exercise the production event consumers, durable inbox and push spool.
// Force equal timestamps, sender, body and masked ICCID on all eight lines.
func TestMultilineConcurrentInbound(t *testing.T) {
	m := standbyFixture(t, 8)
	const perLine = 3
	var seen atomic.Int32
	ready := make(chan struct{})
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	m.group.run(ctx, func(ctx context.Context, line *DaemonManager, next func()) {
		lease, err := line.registrationLease(ctx)
		if err != nil {
			t.Error(err)
			return
		}
		line.mu.Lock()
		line.setRegisteredLocked(true)
		line.state = "registered"
		line.mu.Unlock()
		lease()
		next()
		if int(seen.Add(1)) == len(m.group.lines) {
			close(ready)
		}
		select {
		case <-ctx.Done():
			t.Error(ctx.Err())
			return
		case <-ready:
		}
		in := make(chan ims.SMS, perLine)
		for range perLine {
			in <- ims.SMS{From: "service", Text: "code 123456", ReceivedAt: time.Unix(100000, 0)}
		}
		close(in)
		line.consumeEvents(ctx, nil, &ims.Events{}, &ims.SMSEvents{Incoming: in}, &ims.VoiceEvents{}, nil)
	})
	rows := loadMessages(m.opts.MessagesPath)
	if len(rows) != perLine*len(m.group.lines) {
		t.Fatalf("got %d messages", len(rows))
	}
	counts := map[string]int{}
	events := map[string]string{}
	for _, row := range rows {
		if row.OTPCode != "123456" || !row.Unread || row.ICCIDMasked != m.iccidMasked || row.ID == "" || events[row.ID] != "" {
			t.Fatal("corrupt or duplicate row")
		}
		counts[row.LineID]++
		events[row.ID] = row.LineID
	}
	for _, line := range m.group.lines {
		if counts[line.lineID] != perLine {
			t.Fatal("wrong inbox destination")
		}
	}
	f, err := os.Open(m.opts.EventsPath)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		var ev PushEventRecord
		if json.Unmarshal(sc.Bytes(), &ev) != nil || ev.LineID == "" || events[ev.VoiceID] != ev.LineID {
			t.Fatal("wrong push source")
		}
		delete(events, ev.VoiceID)
	}
	if sc.Err() != nil || len(events) != 0 {
		t.Fatal("lost events")
	}
	var st StatusPayload
	if raw, err := os.ReadFile(m.opts.StatusPath); err != nil || json.Unmarshal(raw, &st) != nil || len(st.Lines) != 8 {
		t.Fatal("partial status")
	}
	for _, line := range st.Lines {
		if !line.Registered {
			t.Fatal("registration lost")
		}
	}
}

func TestMultilineControlAndIdempotency(t *testing.T) {
	m := standbyFixture(t, 3)
	a, b := m.group.lines[0], m.group.lines[1]
	for _, req := range []ctlRequest{{Cmd: "send_sms"}, {Cmd: "ussd"}, {Cmd: "call", Action: "dial"}, {Cmd: "arm_voice_otp"}, {Cmd: "send_sms", LineID: "bad"}, {Cmd: "send_sms", LineID: a.lineID, CallID: "unexpected"}} {
		if m.command(req).(map[string]any)["ok"] != 0 {
			t.Fatal("implicit or incorrect line accepted")
		}
	}
	if target := m.controlLine(ctlRequest{LineID: b.lineID}); target != b {
		t.Fatal("incorrect route")
	}
	var n atomic.Int32
	var wg sync.WaitGroup
	req := ctlRequest{OperationID: "once-only", To: "123", Text: "test"}
	for i := range 48 {
		wg.Go(func() {
			line := m.group.lines[i%len(m.group.lines)]
			line.submitSMS(req, false, func(string, string) map[string]any { n.Add(1); return smsUnknown("unconfirmed") })
		})
	}
	wg.Wait()
	for _, line := range m.group.lines {
		line.submitSMS(req, true, func(string, string) map[string]any { t.Fatal("resend on query"); return nil })
	}
	if n.Load() != 1 {
		t.Fatal("same operation submitted on multiple lines")
	}
	if resp := m.command(ctlRequest{Cmd: "reregister", LineID: b.lineID}).(map[string]any); resp["ok"] != 1 || len(b.reregCh) != 1 || len(a.reregCh) != 0 {
		t.Fatal("reregister affected wrong client")
	}
	release, err := a.registrationLease(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err = b.registrationLease(ctx); err == nil {
		t.Fatal("grant despite cancellation")
	}
	release()
	release()
}

func TestMultilineResetsGlobalProxyAndRouteMode(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", dir)
	a := "894450123456789012FF"
	b := "8944501234567890134"
	raw, _ := json.Marshal(map[string]any{
		"slot": 2, "multi_enabled": true, "multi_profiles": []string{a, b},
		"route_mode": "socks5", "socks5_host": "global.proxy", "socks5_port": 1080, "socks5_user": "guser", "socks5_pass": "gpass",
		"card_policies": map[string]any{
			"894450123456789012": map[string]any{"route_mode": "direct"},
		},
	})
	m := startupManager(t, string(raw), RunOptions{MessagesPath: filepath.Join(dir, "messages"), EventsPath: filepath.Join(dir, "events"), StatusPath: filepath.Join(dir, "status")})
	lineA, lineB := m.group.lines[0], m.group.lines[1]
	if lineA.lineICCID != "894450123456789012" || lineA.cfg.RouteMode != "direct" || lineA.underlay.socks5Host != "" || lineA.underlay.socks5Pass != "" {
		t.Fatalf("unexpected lineA config: iccid=%q cfg=%+v underlay=%+v", lineA.lineICCID, lineA.cfg, lineA.underlay)
	}
	if lineB.cfg.RouteMode != "auto" || lineB.routeMode != "default" || lineB.underlay.socks5Host != "" || lineB.underlay.socks5User != "" || lineB.underlay.socks5Pass != "" {
		t.Fatalf("lineB inherited global socks5/route settings: cfg=%+v underlay=%+v", lineB.cfg, lineB.underlay)
	}
}

func TestMultilineSharedSocks5PasswordAuthorization(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", dir)
	cids := []string{
		"894450123456789001",
		"894450123456789002",
		"894450123456789003",
		"894450123456789004",
		"894450123456789005",
		"894450123456789006",
	}
	raw, _ := json.Marshal(map[string]any{
		"slot": 2, "multi_enabled": true, "multi_profiles": cids,
		"route_mode": "socks5", "socks5_host": "proxy.example", "socks5_port": 1080, "socks5_user": "u1", "socks5_pass": "shared-secret",
		"card_policies": map[string]any{
			cids[0]: map[string]any{"route_mode": "socks5", "socks5_host": "PROXY.EXAMPLE", "socks5_port": 1080, "socks5_user": "u1", "socks5_pass": "evil"},
			cids[1]: map[string]any{"route_mode": "auto", "socks5_host": "proxy.example", "socks5_port": 1080, "socks5_user": "u1"},
			cids[2]: map[string]any{"route_mode": "socks5", "socks5_host": "proxy.example", "socks5_port": 1081, "socks5_user": "u1"},
			cids[3]: map[string]any{"route_mode": "socks5", "socks5_host": "proxy.example", "socks5_port": 1080, "socks5_user": "other"},
			cids[4]: map[string]any{"route_mode": "direct", "socks5_host": "proxy.example", "socks5_port": 1080, "socks5_user": "u1"},
		},
	})
	m := startupManager(t, string(raw), RunOptions{MessagesPath: filepath.Join(dir, "messages"), EventsPath: filepath.Join(dir, "events"), StatusPath: filepath.Join(dir, "status")})
	l1, l2, l3, l4, l5, l6 := m.group.lines[0], m.group.lines[1], m.group.lines[2], m.group.lines[3], m.group.lines[4], m.group.lines[5]
	if l1.underlay.socks5Pass != "shared-secret" || l1.routeMode != "socks5" {
		t.Fatalf("line1 failed shared socks5 pass injection: %+v", l1.underlay)
	}
	if l2.underlay.socks5Pass != "shared-secret" || l2.routeMode != "socks5" {
		t.Fatalf("line2 auto mode failed shared socks5 pass injection: %+v routeMode=%s", l2.underlay, l2.routeMode)
	}
	if l3.underlay.socks5Pass != "" {
		t.Fatalf("line3 port mismatch leaked shared socks5 pass: %+v", l3.underlay)
	}
	if l4.underlay.socks5Pass != "" {
		t.Fatalf("line4 user mismatch leaked shared socks5 pass: %+v", l4.underlay)
	}
	if l5.underlay.socks5Pass != "" || l5.routeMode != "direct" {
		t.Fatalf("line5 direct mode leaked shared socks5 pass: %+v routeMode=%s", l5.underlay, l5.routeMode)
	}
	if l6.underlay.socks5Host != "" || l6.underlay.socks5User != "" || l6.underlay.socks5Pass != "" {
		t.Fatalf("line6 unconfigured policy inherited global socks5 settings: %+v", l6.underlay)
	}
}
