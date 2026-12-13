package main

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	voice "github.com/damonto/ims-go/ims/voice"
)

type audioTestDialog struct {
	testDialog
	media                   voice.NegotiatedMedia
	in, out                 chan []byte
	tonesStarted, tonesDone chan struct{}
}

func (d *audioTestDialog) SendDTMF(ctx context.Context, _ voice.DTMFRequest) error {
	close(d.tonesStarted)
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-d.tonesDone:
		return nil
	}
}

func (d *audioTestDialog) Media() voice.NegotiatedMedia { return d.media }
func (d *audioTestDialog) ReadRTP(ctx context.Context) ([]byte, net.Addr, error) {
	select {
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	case raw := <-d.in:
		return raw, nil, nil
	}
}
func (d *audioTestDialog) WriteRTP(ctx context.Context, raw []byte) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case d.out <- raw:
		return nil
	}
}

const browserStream = "0123456789abcdef0123456789abcdef"

func audioTestCall(t *testing.T) (*DaemonManager, *managedCall, *audioTestDialog) {
	m := smsTestManager(t)
	d := &audioTestDialog{
		testDialog: testDialog{direction: voice.CallDirectionOutgoing, state: voice.CallStateConfirmed},
		media:      voice.NegotiatedMedia{AudioFormat: voice.AudioFormat{Codec: voice.CodecPCMU, ClockRate: 8000}, PTime: 20 * time.Millisecond},
		in:         make(chan []byte, 4), out: make(chan []byte, 4),
	}
	c := m.startCallLocked("outgoing", "test", d)
	t.Cleanup(func() { m.mu.Lock(); c.closeAudioLocked(); m.mu.Unlock() })
	return m, c, d
}

func TestBrowserAudioRoundTrip(t *testing.T) {
	m, c, d := audioTestCall(t)
	open := m.browserAudio(d, "open", c.CallID, browserStream, "")
	if open["ok"] != 1 || open["rate"] != 8000 {
		t.Fatalf("open: %v", open)
	}
	input := make([]byte, 640)
	for i := 0; i < len(input); i += 2 {
		binary.LittleEndian.PutUint16(input[i:], 1000)
	}
	if res := m.browserAudio(d, "exchange", c.CallID, browserStream, base64.StdEncoding.EncodeToString(input)); res["ok"] != 1 {
		t.Fatalf("exchange: %v", res)
	}
	var prev voice.RTPPacket
	for i := 0; i < 2; i++ {
		select {
		case raw := <-d.out:
			var pkt voice.RTPPacket
			if err := pkt.UnmarshalBinary(raw); err != nil || len(pkt.Payload) != 160 || pkt.PayloadType != 0 {
				t.Fatalf("RTP frame: %v", err)
			}
			if i == 1 && (pkt.SequenceNumber != prev.SequenceNumber+1 || pkt.Timestamp != prev.Timestamp+160 || pkt.SSRC != prev.SSRC) {
				t.Fatal("RTP timing or sequence discontinuity")
			}
			prev = pkt
			d.in <- raw
		case <-time.After(2 * time.Second):
			t.Fatal("no outgoing RTP")
		}
	}
	var out []byte
	for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); {
		res := m.browserAudio(d, "exchange", c.CallID, browserStream, "")
		if res["ok"] != 1 {
			t.Fatalf("poll: %v", res)
		}
		data, err := base64.StdEncoding.DecodeString(res["pcm"].(string))
		if err != nil {
			t.Fatal(err)
		}
		out = append(out, data...)
		if res["rx_packets"] == uint64(2) && res["tx_packets"] == uint64(2) {
			if res["codec"] != string(voice.CodecPCMU) || res["rx_gaps"] != uint64(0) || res["jitter_ms"] == nil {
				t.Fatal("missing audio diagnostics")
			}
			break
		}
		time.Sleep(time.Millisecond)
	}
	if len(out) != len(input) || binary.LittleEndian.Uint16(out[:2]) < 900 || binary.LittleEndian.Uint16(out[:2]) > 1100 {
		t.Fatalf("PCM loopback failed, %d bytes", len(out))
	}
}

func TestBrowserAudioOwnerAndExpiry(t *testing.T) {
	m, c, d := audioTestCall(t)
	run := func(action, id, sid, pcm string) bool {
		return m.browserAudio(d, action, id, sid, pcm)["ok"] == 1
	}
	if run("open", "other", browserStream, "") || run("open", c.CallID, "short", "") {
		t.Fatal("bad IDs accepted")
	}
	c.recording = true
	if run("open", c.CallID, browserStream, "") {
		t.Fatal("recording stream stolen")
	}
	c.recording = false
	if !run("open", c.CallID, browserStream, "") {
		t.Fatal("open failed")
	}
	s := c.audio
	if !run("open", c.CallID, browserStream, "") || c.audio != s {
		t.Fatal("reopened same stream")
	}
	other := strings.Repeat("a", 32)
	for _, action := range []string{"open", "close", "exchange"} {
		if run(action, c.CallID, other, "") {
			t.Fatalf("foreign %s accepted", action)
		}
	}
	for _, pcm := range []string{"AA==", "***", "AA\n==", base64.StdEncoding.EncodeToString(make([]byte, 3202))} {
		if run("exchange", c.CallID, browserStream, pcm) {
			t.Fatalf("bad input accepted, length %d", len(pcm))
		}
	}
	s.mu.Lock()
	s.heartbeat = time.Now().Add(-4 * time.Second)
	s.mu.Unlock()
	select {
	case <-s.ctx.Done():
	case <-time.After(time.Second):
		t.Fatal("idle stream did not expire")
	}
	if run("exchange", c.CallID, browserStream, "") || !run("open", c.CallID, other, "") {
		t.Fatal("expired session retained ownership")
	}
	s = c.audio
	d.set(voice.CallStateEnded)
	m.onCallSignal(d, time.Now())
	if s.ctx.Err() == nil || m.statusSnapshot().ActiveCall != nil {
		t.Fatal("terminal dialog retained audio")
	}
}

func TestBrowserAudioBoundedBuffers(t *testing.T) {
	if got := newestSamples([]int16{1, 2, 3}, []int16{4, 5}, 4); !slices.Equal(got, []int16{2, 3, 4, 5}) {
		t.Fatal(got)
	}
	if got := newestSamples([]int16{1}, []int16{2, 3, 4, 5}, 2); !slices.Equal(got, []int16{4, 5}) {
		t.Fatal(got)
	}
	m, c, d := audioTestCall(t)
	d.media.AudioFormat = voice.AudioFormat{Codec: voice.CodecAMRWB, PayloadType: 104, ClockRate: 16000}
	if res := m.browserAudio(d, "open", c.CallID, browserStream, ""); res["rate"] != 16000 {
		t.Fatalf("wideband open: %v", res)
	}
	s := c.audio
	s.mu.Lock()
	s.rx = []int16{1, 2, 3}
	s.rxAt = time.Now().Add(-time.Second)
	s.mu.Unlock()
	if res := m.browserAudio(d, "exchange", c.CallID, browserStream, ""); res["pcm"] != "" {
		t.Fatal("stale audio was returned")
	}
	if res := m.browserAudio(d, "close", c.CallID, browserStream, ""); res["ok"] != 1 || s.ctx.Err() == nil {
		t.Fatal("close failed")
	}
}

func (d *audioTestDialog) startDTMF(t *testing.T, m *DaemonManager, c *managedCall) <-chan map[string]any {
	t.Helper()
	d.tonesStarted, d.tonesDone = make(chan struct{}), make(chan struct{})
	done := make(chan map[string]any, 1)
	go func() { done <- m.handlePublicCall("dtmf", "", "12#", c.CallID) }()
	select {
	case <-d.tonesStarted:
	case <-time.After(time.Second):
		t.Fatal("DTMF did not start")
	}
	return done
}

func TestBrowserAudioDuringDTMF(t *testing.T) {
	m, c, d := audioTestCall(t)
	if m.browserAudio(d, "open", c.CallID, browserStream, "")["ok"] != 1 {
		t.Fatal("open failed")
	}
	done := d.startDTMF(t, m, c)
	defer func() {
		select {
		case <-d.tonesDone:
		default:
			close(d.tonesDone)
			<-done
		}
	}()
	mic := base64.StdEncoding.EncodeToString(make([]byte, 320))
	exchange := func(input string) map[string]any {
		return m.browserAudio(d, "exchange", c.CallID, browserStream, input)
	}
	if exchange(mic)["ok"] != 1 {
		t.Fatal("heartbeat failed during DTMF")
	}
	raw, err := (voice.RTPPacket{Payload: make([]byte, 160)}).MarshalBinary()
	if err != nil {
		t.Fatal(err)
	}
	d.in <- raw
	for deadline := time.Now().Add(time.Second); ; {
		if r := exchange(""); r["ok"] == 1 && r["rx_packets"] == uint64(1) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("downlink stopped during DTMF")
		}
		time.Sleep(time.Millisecond)
	}
	select {
	case <-d.out:
		t.Fatal("microphone sent during DTMF")
	case <-time.After(180 * time.Millisecond):
	}
	close(d.tonesDone)
	if r := <-done; r["ok"] != 1 {
		t.Fatalf("DTMF failed: %v", r)
	}
	select {
	case <-d.out:
		t.Fatal("microphone replayed stale samples after DTMF")
	case <-time.After(2 * audioTick):
	}
	if exchange(mic)["ok"] != 1 {
		t.Fatal("stream disconnected after DTMF")
	}
	select {
	case <-d.out:
	case <-time.After(time.Second):
		t.Fatal("uplink did not resume")
	}
}

func TestBrowserAudioHangupCancelsDTMF(t *testing.T) {
	m, c, d := audioTestCall(t)
	done := d.startDTMF(t, m, c)
	if r := m.handlePublicCall("hangup", "", "", c.CallID); r["pending"] != true {
		t.Fatalf("hangup during DTMF: %v", r)
	}
	select {
	case r := <-done:
		if r["ok"] != 0 {
			t.Fatalf("interrupted DTMF reported success: %v", r)
		}
	case <-time.After(time.Second):
		close(d.tonesDone)
		t.Fatal("hangup did not interrupt DTMF")
	}
	waitForRelease(t, m, &d.testDialog)
}
