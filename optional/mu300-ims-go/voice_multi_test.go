package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/damonto/ims-go"
	voice "github.com/damonto/ims-go/ims/voice"
)

func TestVoiceMultiAdmission(t *testing.T) {
	h := new(voiceHub)
	first, other := smsTestManager(t), smsTestManager(t)
	first.voiceHub, first.lineID = h, "first"
	other.voiceHub, other.lineID = h, "other"
	other.cfg.VoiceConfig = defaultVoiceConfig()
	other.cfg.CallMode = "manual"
	other.cfg.VoiceWhitelist = "100"
	rejected := func(caller string) {
		t.Helper()
		d := &testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging}
		other.receiveCall(t.Context(), d, caller, time.Now(), other.inboundPlan(caller))
		if d.rejects != 1 || d.answers != 0 || other.statusSnapshot().ActiveCall != nil {
			t.Fatal("unexpected second dialog")
		}
	}
	if !h.beginSwitch() || h.beginSwitch() {
		t.Fatal("switch reservation not exclusive")
	}
	if other.startCallLocked("outgoing", "test", nil) != nil {
		t.Fatal("dial accepted during switch")
	}
	rejected("100")
	h.endSwitch()
	dial := first.startCallLocked("outgoing", "test", nil)
	if dial == nil || !h.busy() || h.beginSwitch() || other.startCallLocked("outgoing", "test", nil) != nil {
		t.Fatal("pending dial did not reserve foreground")
	}
	other.cfg.BusyCallMode = "record"
	rejected("100") // no confirmed dialog yet
	first.finishDial(dial, nil, errors.New("test cancel"))
	if h.busy() {
		t.Fatal("failed dial still owns foreground")
	}
	d := &testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging}
	first.receiveCall(t.Context(), d, "test", time.Now(), first.inboundPlan("test"))
	rejected("100") // ringing
	if first.handlePublicCall("answer", "", "", first.call.CallID)["ok"] != 1 {
		t.Fatal("answer rejected")
	}
	rejected("100") // waiting for ACK
	d.set(voice.CallStateActive)
	first.onCallSignal(d, time.Now())
	rejected("sip:999@ims.mnc100.example") // domain must not satisfy whitelist
	rejected("sip:10001@example")          // partial number
	rejected("sip:alice100@example")       // same digits in an unrelated SIP user
	if !matchCaller("999, +123 (45)-6", "tel:123456;phone-context=ims.example", true) || !callerAllowed("100", "10001") {
		t.Fatal("busy number normalization or legacy matching regressed")
	}
	for _, mode := range []string{"", "reject", "invalid"} {
		other.cfg.BusyCallMode = mode
		rejected("100")
	}
	first.hangupActiveCall(t.Context())
	if h.busy() || !h.beginSwitch() {
		t.Fatal("disconnect left reservation")
	}
	h.endSwitch()
	for _, row := range loadMessages(other.opts.MessagesPath) {
		if row.LineID != other.lineID {
			t.Fatal("call record on wrong line")
		}
	}
	raw, err := os.ReadFile(other.opts.EventsPath)
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		var event PushEventRecord
		if json.Unmarshal([]byte(line), &event) != nil || event.LineID != other.lineID {
			t.Fatal("call event on wrong line")
		}
	}
}

func TestVoiceMultiConcurrentRingsAndSwitch(t *testing.T) {
	for range 20 {
		h := new(voiceHub)
		ready := make(chan struct{})
		winners := make(chan *managedCall, 9)
		var wg sync.WaitGroup
		for range 8 {
			wg.Go(func() {
				<-ready
				c := &managedCall{}
				if h.reserve(c, &voicePlan{VoiceConfig: VoiceConfig{BusyCallMode: "record"}}) {
					winners <- c
				}
			})
		}
		wg.Go(func() {
			<-ready
			if h.beginSwitch() {
				winners <- nil
			}
		})
		close(ready)
		wg.Wait()
		if len(winners) != 1 {
			t.Fatalf("accepted %d simultaneous owners", len(winners))
		}
		if c := <-winners; c != nil {
			h.release(c)
		} else {
			h.endSwitch()
		}
		if !h.beginSwitch() {
			t.Fatal("owner was not released")
		}
		h.endSwitch()
	}
}

// Simulate ACK and one distinct PCMU packet per line, then keep the
// calls alive together until the test hangs up the foreground.
type busyRecordingDialog struct {
	testDialog
	frames  chan []byte
	started chan struct{}
	sent    bool
}

func (d *busyRecordingDialog) Answer(ctx context.Context, offer voice.MediaOffer) error {
	if err := d.testDialog.Answer(ctx, offer); err != nil {
		return err
	}
	d.set(voice.CallStateConfirmed)
	return nil
}

func (d *busyRecordingDialog) Media() voice.NegotiatedMedia {
	return voice.NegotiatedMedia{AudioFormat: voice.AudioFormat{Codec: voice.CodecPCMU, ClockRate: 8000}, PTime: audioTick}
}

func (d *busyRecordingDialog) ReadRTP(ctx context.Context) ([]byte, net.Addr, error) {
	if d.sent {
		// The first frame was decoded. A manual hangup can now interrupt
		// the second read without racing the first PCM sample.
		close(d.started)
	}
	select {
	case raw, ok := <-d.frames:
		if !ok {
			return nil, nil, io.EOF
		}
		d.sent = true
		return raw, nil, nil
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	}
}

func (d *busyRecordingDialog) WriteRTP(context.Context, []byte) error {
	return errors.New("recording is receive-only")
}

func TestVoiceMultiLocalRecording(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("MU300_VOWIFI_VOICEMAIL_DIR", dir)
	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("busy recording reached ASR")
	}))
	defer server.Close()
	h := new(voiceHub)
	first, b, c := smsTestManager(t), smsTestManager(t), smsTestManager(t)
	// Put the foreground last so the aggregate status must choose the
	// interactive call over the first recording it encounters.
	g := &standbyGroup{lines: []*DaemonManager{b, c, first}}
	armed := time.Now().Unix() + 120
	for i, m := range []*DaemonManager{first, b, c} {
		m.opts = first.opts
		m.group, m.voiceHub, m.lineID = g, h, []string{"A", "B", "C"}[i]
		m.cfg.VoiceConfig = VoiceConfig{CallMode: "manual", BusyCallMode: "record", VoiceMaxDuration: 15,
			Silence: 4, AutoDisarm: true, AutoDTMF: "12", VoiceWhitelist: "100", GeminiEnabled: true,
			GeminiBase: server.URL, GeminiKey: "offline"}
		if m == b {
			m.voiceUntil = armed
		}
	}
	firstDialog := &audioTestDialog{
		testDialog: testDialog{direction: voice.CallDirectionOutgoing, state: voice.CallStateConfirmed},
		media:      voice.NegotiatedMedia{AudioFormat: voice.AudioFormat{Codec: voice.CodecPCMU, ClockRate: 8000}, PTime: audioTick},
		in:         make(chan []byte), out: make(chan []byte),
	}
	foreground := first.startCallLocked("outgoing", "test", firstDialog)
	first.onCallSignal(firstDialog, time.Now())
	if first.handleBrowserAudio("open", foreground.CallID, browserStream, "")["ok"] != 1 {
		t.Fatal("could not open primary browser stream")
	}
	defer first.hangupActiveCall(t.Context())
	var recordings []*busyRecordingDialog
	for i, m := range []*DaemonManager{b, c} {
		p := m.inboundPlan("100")
		d := &busyRecordingDialog{
			testDialog: testDialog{direction: voice.CallDirectionIncoming, state: voice.CallStateRinging},
			frames:     make(chan []byte, 1), started: make(chan struct{}),
		}
		packet, err := (voice.RTPPacket{SequenceNumber: 1, Payload: []byte{byte(i * 128)}}).MarshalBinary()
		if err != nil {
			t.Fatal(err)
		}
		d.frames <- packet
		m.receiveCall(t.Context(), d, "100", time.Now(), p)
		select {
		case <-d.started:
		case <-time.After(2 * time.Second):
			t.Fatal("busy line did not receive RTP")
		}
		st := m.lineSnapshot()
		if !st.VoiceActive || st.VoiceUntil != []int64{armed, 0}[i] || st.ActiveCall == nil || st.ActiveCall.LineID != m.lineID {
			t.Fatalf("incorrect call state %+v", st.ActiveCall)
		}
		id := st.ActiveCall.CallID
		if m.handleBrowserAudio("open", id, browserStream, "")["ok"] != 0 ||
			m.handlePublicCall("dtmf", "", "1", id)["ok"] != 0 ||
			first.handlePublicCall("hangup", "", "", id)["ok"] != 0 {
			t.Fatal("busy recording used browser audio, tones, or wrong-line control")
		}
		recordings = append(recordings, d)
	}
	if st := b.statusSnapshot(); st.ActiveCall == nil || st.ActiveCall.LineID != "A" || st.VoiceActive ||
		len(st.Lines) != 3 || !st.Lines[0].VoiceActive || !st.Lines[1].VoiceActive {
		t.Fatal("aggregate status did not preserve the foreground and both recording lines")
	}
	if resp := b.command(ctlRequest{Cmd: "reregister"}).(map[string]any); resp["ok"] != 0 {
		t.Fatal("reregistration during a call")
	}
	invalid := ctlRequest{Cmd: "call", Action: "hangup", LineID: b.lineID, CallID: foreground.CallID}
	if resp := b.command(invalid).(map[string]any); resp["ok"] != 0 {
		t.Fatal("mismatched call and line IDs were accepted")
	}
	// While the microphone and both recorders are active, all SMS paths
	// must still drain into the same durable inbox with separate ownership.
	var texts sync.WaitGroup
	for _, line := range g.lines {
		texts.Go(func() { line.handleInboundSMS(ims.SMS{From: "synthetic", Text: "same"}) })
	}
	texts.Wait()
	got := map[string]bool{}
	for _, row := range loadMessages(first.opts.MessagesPath) {
		got[row.LineID] = true
	}
	if len(got) != 3 || !got["A"] || !got["B"] || !got["C"] {
		t.Fatal("incoming SMS blocked during voice")
	}
	if first.handleBrowserAudio("exchange", foreground.CallID, browserStream, "")["ok"] != 1 {
		t.Fatal("recording stole foreground stream")
	}
	first.hangupActiveCall(t.Context())
	if !h.busy() || h.beginSwitch() {
		t.Fatal("background recordings must block card switching")
	}
	hangup := ctlRequest{Cmd: "call", Action: "hangup", LineID: b.lineID, CallID: b.lineSnapshot().ActiveCall.CallID}
	if resp := b.command(hangup).(map[string]any); resp["ok"] != 1 || !h.busy() || h.beginSwitch() {
		t.Fatal("ending one recording affected the other")
	}
	close(recordings[1].frames)
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		if len(loadMessages(first.opts.MessagesPath)) == 5 {
			break
		}
		time.Sleep(time.Millisecond * 5)
	}
	var rows []MessageRecord
	for _, row := range loadMessages(first.opts.MessagesPath) {
		if row.Kind == "call" {
			rows = append(rows, row)
		}
	}
	if h.busy() || len(rows) != 2 || rows[0].LineID == rows[1].LineID || rows[0].AudioID == rows[1].AudioID {
		t.Fatal("incomplete or overlapping mailbox rows")
	}
	for _, row := range rows {
		if row.VoiceStatus != "recorded" || !strings.HasPrefix(row.AudioID, "busy-voice-") {
			t.Fatalf("unexpected recording: %+v", row)
		}
		wav, err := os.ReadFile(filepath.Join(dir, row.AudioID))
		if err != nil || len(wav) != 46 {
			t.Fatalf("bad WAV: %d bytes, %v", len(wav), err)
		}
		sample := int16(binary.LittleEndian.Uint16(wav[44:]))
		if !(row.LineID == "B" && sample < 0 || row.LineID == "C" && sample > 0) {
			t.Fatal("recording crossed lines")
		}
	}
	for _, d := range recordings {
		d.mu.Lock()
		if d.answers != 1 || d.hangups != 1 || d.tones != 0 {
			t.Error("unexpected recording signaling")
		}
		d.mu.Unlock()
	}
	raw, err := os.ReadFile(first.opts.EventsPath)
	if err != nil || strings.Count(string(raw), "\n") != 3 {
		t.Fatal("incorrect spool size")
	}
	for _, data := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		var event PushEventRecord
		if json.Unmarshal([]byte(data), &event) != nil || event.Category != "sms" || !got[event.LineID] {
			t.Fatal("unexpected event during local-only recording")
		}
		delete(got, event.LineID)
	}
}

func TestVoiceMultiRecordingQuota(t *testing.T) {
	dir := t.TempDir()
	data := make([]byte, 1<<20)
	var wg sync.WaitGroup
	for i := range 12 {
		wg.Go(func() {
			if err := saveRecording(dir, fmt.Sprintf("busy-voice-%d.wav", i), data); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	if files, err := os.ReadDir(dir); err != nil || len(files) != 8 {
		t.Fatal("concurrent recordings exceeded 8 MiB quota")
	}
}
