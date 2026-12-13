package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	voice "github.com/damonto/ims-go/ims/voice"
)

type testDialog struct {
	mu                               sync.Mutex
	direction                        voice.CallDirection
	state                            voice.CallState
	hangups, answers, rejects, tones int
	hangupDone                       <-chan struct{}
	fail                             bool
	offer                            voice.MediaOffer
}

func (d *testDialog) Direction() voice.CallDirection { return d.direction }
func (d *testDialog) State() voice.CallState {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.state
}
func (d *testDialog) set(state voice.CallState) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.state = state
}
func (d *testDialog) Answer(_ context.Context, offer voice.MediaOffer) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.offer, d.state = offer, voice.CallStateAnswering
	d.answers++
	return nil
}
func (d *testDialog) Reject(context.Context, int, string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.rejects++
	if d.fail {
		return errors.New("reject failed")
	}
	d.state = voice.CallStateEnded
	return nil
}
func (d *testDialog) Hangup(ctx context.Context) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.hangups++
	d.hangupDone = ctx.Done()
	if d.fail {
		return errors.New("hangup failed")
	}
	d.state = voice.CallStateEnded
	return nil
}
func (d *testDialog) SendDTMF(context.Context, voice.DTMFRequest) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.tones++
	return nil
}

func waitForRelease(t *testing.T, m *DaemonManager, d *testDialog) {
	t.Helper()
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		// Another action can already have published an idle snapshot. The
		// hangup action defers cancel until its own status write has finished.
		d.mu.Lock()
		done, count := d.hangupDone, d.hangups
		d.mu.Unlock()
		select {
		case <-done:
			if count != 1 {
				t.Fatalf("got %d hangups, want one", count)
			}
			var st StatusPayload
			raw, err := os.ReadFile(m.opts.StatusPath)
			if err != nil || json.Unmarshal(raw, &st) != nil || st.ActiveCall != nil || m.statusSnapshot().ActiveCall != nil {
				t.Fatal("released call did not publish idle status")
			}
			return
		default:
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("deferred hangup did not complete")
}

func TestEarlyCancelIsScopedToPendingDial(t *testing.T) {
	m := smsTestManager(t)
	c := m.startCallLocked("outgoing", "+44123", nil)
	if len(c.CallID) != 32 {
		t.Fatalf("bad ID %q", c.CallID)
	}
	if r := m.handlePublicCall("hangup", "", "", c.CallID); r["pending"] != true {
		t.Fatalf("hangup before first event = %v", r)
	}
	prior := &testDialog{direction: voice.CallDirectionOutgoing, state: voice.CallStateConfirmed}
	m.onCallSignal(prior, c.created.Add(-time.Second))
	if c.signal != nil {
		t.Fatal("bound stale dialog")
	}
	d := &testDialog{direction: voice.CallDirectionOutgoing, state: voice.CallStateDialing}
	m.onCallSignal(d, time.Now())
	waitForRelease(t, m, d)
	next := m.startCallLocked("outgoing", "+44234", nil)
	m.finishDial(c, nil, errors.New("cancelled"))
	m.onCallSignal(d, c.created)
	if next.CallID == c.CallID || m.statusSnapshot().ActiveCall.CallID != next.CallID {
		t.Fatal("old cancellation cleared a new call")
	}
}

func TestEarlyCancelBeforeDialDoesNotSendInvite(t *testing.T) {
	m := smsTestManager(t)
	c := m.startCallLocked("outgoing", "+44123", nil)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c.cancelDial = cancel
	if r := m.handlePublicCall("hangup", "", "", c.CallID); r["pending"] != true {
		t.Fatalf("pending cancellation: %v", r)
	}
	m.dialCall(ctx, nil, c)
	if ctx.Err() == nil || m.statusSnapshot().ActiveCall != nil {
		t.Fatal("cancelled reservation still active")
	}
}

func TestCallControlsRequireExactIDAndWaitForACK(t *testing.T) {
	m := smsTestManager(t)
	d := &testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging}
	c := m.startCallLocked("incoming", "test", d)
	for _, action := range []string{"answer", "reject", "hangup", "dtmf", "record"} {
		for _, id := range []string{"", c.CallID + " ", "stale"} {
			if r := m.handlePublicCall(action, "", "1", id); r["ok"] != 0 {
				t.Fatalf("%s accepted wrong ID: %v", action, r)
			}
		}
	}
	r := m.handlePublicCall("answer", "", "", c.CallID)
	if r["pending"] != true || c.State != "answering" || d.answers != 1 {
		t.Fatalf("before ACK: %v, %s", r, c.State)
	}
	if !slices.Equal(d.offer.Codecs, []voice.AudioCodec{voice.CodecAMRWB, voice.CodecAMR, voice.CodecPCMU, voice.CodecTelephoneEvent}) {
		t.Fatalf("unexpected offer %v", d.offer)
	}
	if r := m.handlePublicCall("dtmf", "", "4", c.CallID); r["ok"] != 0 {
		t.Fatal("DTMF before ACK")
	}
	if r := m.handlePublicCall("hangup", "", "", c.CallID); r["pending"] != true || d.hangups != 0 {
		t.Fatalf("attempted BYE before ACK: %v", r)
	}
	d.set(voice.CallStateActive)
	m.onCallSignal(d, time.Now())
	waitForRelease(t, m, d)
}

func TestDialCompletionCannotRewindOrReopen(t *testing.T) {
	m := smsTestManager(t)
	d := &testDialog{direction: voice.CallDirectionOutgoing, state: voice.CallStateConfirmed}
	c := m.startCallLocked("outgoing", "test", nil)
	m.onCallSignal(d, time.Now())
	m.finishDial(c, d, nil)
	if m.statusSnapshot().ActiveCall.State != "confirmed" {
		t.Fatal("rewound confirmed dialog")
	}
	if r := m.handlePublicCall("dtmf", "", "4#", c.CallID); r["ok"] != 1 || d.tones != 1 {
		t.Fatalf("DTMF: %v", r)
	}
	d.set(voice.CallStateEnded)
	m.onCallSignal(d, time.Now())
	m.finishDial(c, d, nil)
	if m.statusSnapshot().ActiveCall != nil {
		t.Fatal("late Dial revived a terminated call")
	}
}

func TestCallFailuresAndBusyIncoming(t *testing.T) {
	m := smsTestManager(t)
	d := &testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging, fail: true}
	m.receiveCall(t.Context(), d, "test", time.Now(), voicePlan{reject: true})
	st := m.statusSnapshot()
	items := loadMessages(m.opts.MessagesPath)
	if st.ActiveCall == nil || len(st.Events) == 0 || st.Events[0].Level != "warn" ||
		len(items) != 1 || !strings.Contains(items[0].Text, "拒接失败") {
		t.Fatalf("unconfirmed rejection lost: %+v", st)
	}
	id := st.ActiveCall.CallID
	other := &testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging}
	m.receiveCall(t.Context(), other, "other", time.Now(), voicePlan{})
	if m.statusSnapshot().ActiveCall.CallID != id || other.rejects != 1 {
		t.Fatal("incoming collision stole current call")
	}
	for _, action := range []string{"reject", "hangup"} {
		if r := m.handlePublicCall(action, "", "", id); r["ok"] != 0 || m.statusSnapshot().ActiveCall == nil {
			t.Fatalf("%s failure cleared call: %v", action, r)
		}
	}
	d.fail = false
	if r := m.handlePublicCall("hangup", "", "", id); r["ok"] != 1 || m.statusSnapshot().ActiveCall != nil {
		t.Fatalf("hangup retry failed: %v", r)
	}
}

func TestRecordingExcludesManualAnswerAndMedia(t *testing.T) {
	m := smsTestManager(t)
	d := &testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging}
	c := m.startCallLocked("incoming", "test", d)
	c.recording = true
	for _, action := range []string{"record", " RECORD ", "answer"} {
		if r := m.handlePublicCall(action, "", "", c.CallID); r["ok"] != 0 {
			t.Fatalf("manual action %s accepted", action)
		}
	}
	if r := m.handleCallControl("record", "", "", c.CallID); r["ok"] != 1 || d.answers != 1 {
		t.Fatalf("recording answer failed: %v", r)
	}
	if _, err := m.mediaCall(c.CallID); err == nil || !strings.Contains(err.Error(), "占用") {
		t.Fatal("manual audio opened during recording")
	}
}

func TestConcurrentHangupOnlyReleasesMatchedDialogOnce(t *testing.T) {
	m := smsTestManager(t)
	d := &testDialog{direction: voice.CallDirectionOutgoing, state: voice.CallStateActive}
	c := m.startCallLocked("outgoing", "test", d)
	var wg sync.WaitGroup
	for range 20 {
		wg.Go(func() { m.handlePublicCall("hangup", "", "", c.CallID) })
	}
	wg.Wait()
	if d.hangups != 1 || m.statusSnapshot().ActiveCall != nil {
		t.Fatalf("hangups = %d", d.hangups)
	}
}
