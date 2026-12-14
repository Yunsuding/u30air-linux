package main

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	profileA = "8900000000000010001"
	profileB = "8900000000000020001" // same masked prefix and suffix
	profileC = "89000000000000300010"
)

type cardFixture struct {
	*profileSelector
	active               string
	writes, reads, lists int
	fault                string
}

func mockSelector(t *testing.T) *cardFixture {
	t.Helper()
	s := newProfileSelector([]string{profileA, profileB, profileC}, &voiceHub{})
	s.marker = filepath.Join(t.TempDir(), "pending.json")
	return &cardFixture{profileSelector: s, active: profileA}
}

func (f *cardFixture) exclusiveProfile(_ context.Context, fn func() error) error {
	if f.fault == "lock" {
		return errProfileGuard
	}
	return fn()
}
func (f *cardFixture) activeProfile(context.Context) (string, error) {
	f.reads++
	if f.fault == "stale" && f.writes > 0 {
		return profileA, nil
	}
	if f.fault == "missing" {
		return "", errProfileGuard
	}
	return f.active, nil
}
func (f *cardFixture) profileList(context.Context) (profileInventory, error) {
	f.lists++
	v := profileInventory{eid: "chip", enabled: f.active, selectable: map[string]string{profileA: "a", profileB: "b", profileC: "c"}}
	switch f.fault {
	case "wrong_status":
		v.enabled = profileB
	case "no_target":
		delete(v.selectable, profileB)
	case "eid":
		if f.writes != 0 {
			v.eid = "other"
		}
	case "aid":
		if f.writes != 0 {
			v.selectable[profileB] = "other"
		}
	case "missing_status":
		if f.writes != 0 {
			return profileInventory{}, errProfileGuard
		}
	}
	return v, nil
}
func (f *cardFixture) enableProfile(_ context.Context, eid, id string) error {
	// Verify the durable barrier and mutual exclusion at the mutation boundary.
	if _, err := os.Stat(f.marker); err != nil || f.blocked() || f.hub.beginSwitch() || eid != "chip" || f.active == id {
		return errProfileGuard
	}
	f.writes++
	prev := f.active
	f.active = id
	switch f.fault {
	case "lost":
		return context.DeadlineExceeded
	case "refused":
		f.active = prev
		return fmt.Errorf("%w (5)", errProfileRefused)
	case "wrong":
		f.active = profileC
	}
	return nil
}

func (f *cardFixture) selectLine(ctx context.Context, id string) error {
	return f.withProfile(ctx, 2, id, f, func() error {
		if f.active != id {
			return errors.New("wrong identity")
		}
		return nil
	})
}

func TestProfileConcurrentReaders(t *testing.T) {
	f := mockSelector(t)
	// Read current configuration twice. The fast path checks EF_ICCID on
	// each read without enumerating every installed profile.
	for range 2 {
		if err := f.selectLine(t.Context(), profileA); err != nil {
			t.Fatal(err)
		}
	}
	if f.writes != 0 || f.reads != 2 || f.lists != 1 {
		t.Fatal("unexpected preflight")
	}
	var wg sync.WaitGroup
	for _, id := range []string{profileA, profileB, profileC, profileB, profileC, profileA} {
		wg.Go(func() {
			err := f.withProfile(t.Context(), 2, id, f, func() error {
				time.Sleep(time.Millisecond)
				if f.active != id {
					return errProfileGuard
				}
				return nil
			})
			if err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	if f.blocked() || f.writes < 2 || f.writes > 6 {
		t.Fatalf("writes=%d", f.writes)
	}
}

func TestProfileBoundedSwitches(t *testing.T) {
	f := mockSelector(t)
	for range 3 {
		for _, id := range []string{profileB, profileA} {
			if err := f.selectLine(t.Context(), id); err != nil {
				t.Fatal(err)
			}
		}
	}
	if f.selectLine(t.Context(), profileB) == nil || f.writes != 6 || f.blocked() {
		t.Fatal("retry storm")
	}
	if err := f.selectLine(t.Context(), profileA); err != nil {
		t.Fatal("active profile denied", err)
	}
	f.recent[0] = time.Now().Add(-6 * time.Minute)
	if err := f.selectLine(t.Context(), profileB); err != nil || f.writes != 7 {
		t.Fatal("window did not reopen", err)
	}
}

func TestProfileGuard(t *testing.T) {
	for _, fault := range []string{"missing", "lock", "wrong_status", "no_target", "unknown", "busy", "manual", "cancel", "disk"} {
		t.Run(fault, func(t *testing.T) {
			f := mockSelector(t)
			f.fault = fault
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			switch fault {
			case "unknown":
				f.active = "8900000000000040001"
			case "busy":
				if !f.hub.reserve(&managedCall{}, nil) {
					t.Fatal("reserve")
				}
			case "manual":
				f.current = profileC
			case "cancel":
				cancel()
			case "disk":
				f.marker = filepath.Join(t.TempDir(), "missing", "pending")
			}
			if f.selectLine(ctx, profileB) == nil || f.writes != 0 {
				t.Fatal("switch was not gated")
			}
		})
	}
	f := mockSelector(t)
	for _, id := range []string{"", "****0001", "8900000000000040001", profileB} {
		slot := 2
		if id == profileB {
			slot = 1
		}
		if f.withProfile(t.Context(), slot, id, f, func() error { return nil }) == nil || f.reads != 0 {
			t.Fatal("invalid identity or slot read the card")
		}
	}
}

func TestProfileUncertainSurvivesRestart(t *testing.T) {
	for _, fault := range []string{"lost", "wrong", "eid", "aid", "missing_status", "stale"} {
		t.Run(fault, func(t *testing.T) {
			f := mockSelector(t)
			f.fault = fault
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			if fault == "stale" {
				ctx, cancel = context.WithTimeout(ctx, 75*time.Millisecond)
				defer cancel()
			}
			if !errors.Is(f.selectLine(ctx, profileB), errProfileUncertain) || f.writes != 1 || !f.blocked() {
				t.Fatal("uncertain mutation did not latch")
			}
			if !f.hub.beginSwitch() {
				t.Fatal("voice lock leaked")
			}
			f.hub.endSwitch()
			b, err := os.ReadFile(f.marker)
			if err != nil || strings.Contains(string(b), profileB) {
				t.Fatal("unsafe marker")
			}
			g := mockSelector(t)
			g.marker = f.marker
			if g.selectLine(t.Context(), profileA) == nil || g.reads != 0 || g.writes != 0 {
				t.Fatal("retried after restart")
			}
		})
	}
}

func TestProfileJournal(t *testing.T) {
	for _, phase := range []string{"starting", "unconfirmed", "submitting", "broken", "failed", "checked", "done"} {
		if profileDownloadIdle([]byte(`{"ID":"x","Phase":"`+phase+`"}`)) != (phase == "failed" || phase == "done" || phase == "checked") {
			t.Fatal(phase)
		}
	}
	if profileDownloadIdle([]byte(`{"Phase":"done"}`)) || profileDownloadIdle([]byte("bad")) {
		t.Fatal("invalid journal")
	}
}

func fixtureBytes(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestProfileProtocol(t *testing.T) {
	for _, id := range []string{profileA, profileC} {
		b, err := profileEnableRequest(id)
		if err != nil || decodeProfileID(b[7:17]) != id || hex.EncodeToString(b[:7]) != "bf3111a00c5a0a" || hex.EncodeToString(b[17:]) != "8101ff" {
			t.Fatal("enable request mismatch")
		}
	}
	for _, id := range []string{profileA + "f", profileB[:17], "****0001", ""} {
		if _, err := profileEnableRequest(id); err == nil {
			t.Fatal("invalid enable accepted")
		}
	}
	if _, err := parseProfileEID(fixtureBytes(t, "BF3E125A1089012345678999999999999999999999")); err != nil {
		t.Fatal(err)
	}
	if _, err := parseProfileEID(fixtureBytes(t, "BF3E125A108901234567899999999999999999999F")); err == nil {
		t.Fatal("non-digit EID accepted")
	}
	// Independently encoded BER responses, including duplicated identifiers
	// and policy restrictions. No real subscription or chip identifiers.
	a := "E3255A0A980000000000000100F14F10A0000005591010FFFFFFFF89000010009F700101950102"
	b := "E3255A0A980000000000000200F14F10A0000005591010FFFFFFFF89000010019F700100950102"
	valid := "BF2D50A04E" + a + b
	v, err := parseProfileList(fixtureBytes(t, valid))
	if err != nil || v.enabled != profileA || len(v.selectable) != 2 || v.selectable[profileB] == "" {
		t.Fatal("valid response rejected", err)
	}
	for _, bad := range []string{
		valid[:len(valid)-2], valid + "00", "BF2D03810101", "BF2D50A04E" + a + a,
		strings.Replace(valid, "9F700100", "9F700101", 1), strings.Replace(valid, "9F700101", "9F700100", 1),
		strings.Replace(valid, "9F700101", "9F700102", 1), strings.Replace(valid, "980000000000000200F1", "980000000000000200FA", 1),
	} {
		if _, err := parseProfileList(fixtureBytes(t, bad)); err == nil {
			t.Fatal("ambiguous response accepted")
		}
	}
	for _, tc := range []struct {
		ppr     string
		allowed bool
	}{
		{"0540", false}, // PPR1, cannot disable
		{"0520", true},  // PPR2, deletion forbidden
		{"0410", false}, // unknown policy
		{"0521", false}, // nonzero padding
	} {
		restricted := "BF2D54A052" + a + "E329" + b[4:] + "9902" + tc.ppr
		if v, err := parseProfileList(fixtureBytes(t, restricted)); err != nil || (v.selectable[profileB] != "") != tc.allowed {
			t.Fatal("wrong profile policy handling", tc.ppr, err)
		}
	}
	for _, class := range []string{"00", "01"} {
		if v, err := parseProfileList(fixtureBytes(t, valid[:len(valid)-2]+class)); err != nil || v.selectable[profileB] != "" {
			t.Fatal("test or provisioning profile selectable", err)
		}
	}
}

func TestProfileTransport(t *testing.T) {
	var cmds []string
	send := func(_ context.Context, cmd string, _ int) (string, error) {
		cmds = append(cmds, cmd)
		if len(cmds) == 1 {
			return "+CGLA: 8,\"BF316104\"\nOK", nil
		}
		return "+CGLA: 12,038001009000\nOK", nil
	}
	data, err := profileStore(t.Context(), 4, []byte(profileGetList), send)
	if err != nil || hex.EncodeToString(data) != "bf3103800100" || len(cmds) != 2 ||
		cmds[0] != `AT+CGLA=4,34,"C0E291000BBF2D085C065A4F9F70959900"` || cmds[1] != `AT+CGLA=4,10,"40C0000004"` {
		t.Fatal(cmds, err)
	}
	for _, bad := range []string{"+CGLA: 4,6C01", "+CGLA: 9,9000", "ERROR", "+CGLA: 4,9000\n+CGLA: 4,9000"} {
		count := 0
		_, err := profileStore(t.Context(), 1, []byte(profileGetEID), func(context.Context, string, int) (string, error) { count++; return bad, nil })
		if err == nil || count != 1 {
			t.Fatal("unsafe frame replay")
		}
	}
}

func TestProfileChannels(t *testing.T) {
	for _, tc := range []struct {
		out  string
		want int
	}{
		{"+CCHO: 1\nOK", 1}, {"19\nOK", 19}, {"20", -1}, {"0", -1},
		{"+CCHO: 1\n+CCHO: 2", -1}, {"1\nERROR", -1}, {"unexpected 4", -1},
	} {
		got, err := parseProfileChannel(tc.out)
		if got != tc.want || (err != nil) != (tc.want < 0) {
			t.Error(tc.out, got, err)
		}
	}
}

func TestProfile18DigitWithFFAndExplicitRefusalCleanup(t *testing.T) {
	const id18 = "894450123456789012"
	if !validProfileID(id18) || !validProfileID(id18+"FF") || validProfileID("89445012345678901FFF") {
		t.Fatal("unexpected validProfileID outcome")
	}
	reqFF, err := profileEnableRequestWithRefresh(id18+"FF", true)
	if err != nil || decodeProfileID(reqFF[7:17]) != id18 || hex.EncodeToString(reqFF[17:]) != "8101ff" {
		t.Fatalf("unexpected 18-digit enable request: %x err=%v", reqFF, err)
	}
	reqNoRef, err := profileEnableRequestWithRefresh(id18, false)
	if err != nil || hex.EncodeToString(reqNoRef[17:]) != "810100" {
		t.Fatalf("unexpected no-refresh enable request: %x err=%v", reqNoRef, err)
	}
	if code, err := parseProfileEnableReply(fixtureBytes(t, "BF3103800100")); err != nil || code != 0 {
		t.Fatalf("expected code=0, got code=%d err=%v", code, err)
	}
	if code, err := parseProfileEnableReply(fixtureBytes(t, "BF3103800105")); err != nil || code != 5 {
		t.Fatalf("expected code=5, got code=%d err=%v", code, err)
	}
	if _, err := parseProfileEnableReply(fixtureBytes(t, "BF3E035A0100")); err == nil {
		t.Fatal("accepted non-BF31 reply")
	}
	for _, bad := range []string{
		"BF3106800101800100",   // duplicate 0x80
		"BF3106800100810100",   // unexpected trailing tag
		"BF3103810100",         // missing 0x80
		"BF3100",               // empty BF31
		"BF31028000",           // empty value
		"BF310780050000000001", // >4 byte integer
		"BF310480010080",       // malformed trailing ASN.1
		"BF310380010000",       // trailing byte after BF31
	} {
		if _, err := parseProfileEnableReply(fixtureBytes(t, bad)); !errors.Is(err, errProfileUncertain) {
			t.Fatalf("expected errProfileUncertain for %s, got %v", bad, err)
		}
	}

	// Explicit ES10c refusal with verified unchanged card state cleans pending marker.
	f := mockSelector(t)
	f.fault = "refused"
	err = f.withProfile(t.Context(), 2, profileB, f, func() error {
		t.Fatal("fn ran after refusal")
		return nil
	})
	if !errors.Is(err, errProfileRefused) || f.blocked() {
		t.Fatalf("expected errProfileRefused with marker removed, err=%v blocked=%v", err, f.blocked())
	}
	// Uncertain enable failure must keep the pending marker locked.
	f.fault = "lost"
	err = f.withProfile(t.Context(), 2, profileB, f, func() error { return nil })
	if !errors.Is(err, errProfileUncertain) || !f.blocked() {
		t.Fatalf("expected errProfileUncertain with marker kept, err=%v blocked=%v", err, f.blocked())
	}
}
