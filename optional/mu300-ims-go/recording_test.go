package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	voice "github.com/damonto/ims-go/ims/voice"
)

func TestLocalVoiceRTP(t *testing.T) {
	for _, codec := range []voice.AudioCodec{voice.CodecAMR, voice.CodecAMRWB, voice.CodecPCMU} {
		for _, align := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s-%t", codec, align), func(t *testing.T) {
				media := voice.NegotiatedMedia{AudioFormat: voice.AudioFormat{Codec: codec, PayloadType: 96, OctetAlign: align}}
				c, err := newAudioCodec(media)
				if err != nil {
					t.Fatal(err)
				}
				total := 0.0
				for k := 0; k < 12; k++ {
					pcm := make([]int16, c.rate/50)
					for i := range pcm {
						pcm[i] = int16(9000 * math.Sin(2*math.Pi*440*float64(k*len(pcm)+i)/float64(c.rate)))
					}
					payload, e := c.encode(pcm)
					if e != nil {
						t.Fatal(e)
					}
					raw, e := (voice.RTPPacket{PayloadType: 96, SequenceNumber: uint16(65530 + k), Payload: payload}).MarshalBinary()
					if e != nil {
						t.Fatal(e)
					}
					out, e := c.decode(raw)
					if e != nil || len(out) != len(pcm) {
						t.Fatalf("samples=%d err=%v", len(out), e)
					}
					for _, s := range out {
						total += float64(s) * float64(s)
					}
					if dup, e := c.decode(raw); e != nil || len(dup) > 0 {
						t.Fatal("duplicate RTP")
					}
					wav := wavePCM(out, c.rate)
					if len(wav) != 44+len(out)*2 || int(binary.LittleEndian.Uint32(wav[24:])) != c.rate || string(wav[8:12]) != "WAVE" {
						t.Fatal("WAV header")
					}
				}
				if total < 1e6 {
					t.Fatal("empty output")
				}
			})
		}
	}
}

func TestVoiceWhitelistWholeNumbers(t *testing.T) {
	for _, tc := range []struct {
		list, caller string
		want         bool
	}{
		{"+1 202 555 0101", "sip:+12025550101@ims.example", true},
		{"+1 202 555 0101", "sip:99199@ims.example", false},
		{"+1 202 555 0101", "2025550101", true},
		{"001 (202) 555-0101", "tel:+12025550101;user=phone", true},
		{"2025550101", "0012025550101", true},
		{"020 7946 0123", "+442079460123", true},
		{"01234,12345;56789\n65432", "65432", true},
		{"01234", "01234", true},
		{"1234", "1234", false},
		{"12345", "9123456", false},
		{"12345", "sip:alice12345@ims.example", false},
		{"12345", "sip:99999@ims.12345.example", false},
		{"+1 202 555 0101", "+442025550101", false},
		{"", "anonymous", true},
	} {
		if callerAllowed(tc.list, tc.caller) != tc.want {
			t.Errorf("callerAllowed(%q, %q) want %t", tc.list, tc.caller, tc.want)
		}
	}
}

func TestVoicePolicies(t *testing.T) {
	m := &DaemonManager{opts: RunOptions{StatusPath: filepath.Join(t.TempDir(), "status")}, cfg: RuntimeConfig{VoiceConfig: defaultVoiceConfig(), RejectCalls: true}}
	if !m.inboundPlan("12345").reject {
		t.Fatal("unexpected pickup")
	}
	m.cfg.CallMode = "manual"
	if p := m.inboundPlan("12345"); p.reject || p.record {
		t.Fatal("manual")
	}
	m.cfg.CallMode = "otp_window"
	m.cfg.VoiceWhitelist = "12345,45678"
	if !m.inboundPlan("12345").reject {
		t.Fatal("closed window")
	}
	m.armVoice(60)
	if !m.inboundPlan("sip:12345@example.org").record || !m.inboundPlan("sip:999@ims.mnc123.org").reject {
		t.Fatal("whitelist")
	}
	m.armVoice(0)
	if !m.inboundPlan("12345").reject {
		t.Fatal("disarm")
	}
	m.cfg.CallMode = "auto_answer"
	if !m.inboundPlan("12345").record {
		t.Fatal("auto answer")
	}
}

func TestVoiceFilesAndRecognition(t *testing.T) {
	dir := t.TempDir()
	for i := 0; i < 12; i++ {
		if e := saveRecording(dir, fmt.Sprintf("test%02d.wav", i), []byte("wav")); e != nil {
			t.Fatal(e)
		}
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 10 {
		t.Fatalf("files=%d", len(entries))
	}
	if saveRecording(dir, "../outside.wav", nil) == nil {
		t.Fatal("path traversal")
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("x-goog-api-key") != "fixture" || r.URL.Path != "/v1beta/models/test:generateContent" {
			t.Error("request")
		}
		parts := []map[string]string{{"text": "{\"transcript\":\"hello\",\"translation\":\"你好\",\"otp_code\":\"12 34\"}"}}
		_ = json.NewEncoder(w).Encode(map[string]any{"candidates": []any{map[string]any{"content": map[string]any{"parts": parts}}}})
	}))
	defer srv.Close()
	m := &DaemonManager{opts: RunOptions{MessagesPath: filepath.Join(dir, "messages"), EventsPath: filepath.Join(dir, "events")}}
	p := voicePlan{VoiceConfig: VoiceConfig{GeminiEnabled: true, GeminiKey: "fixture", GeminiBase: srv.URL, GeminiModel: "test"}}
	rec := MessageRecord{ID: "test", AudioID: "test11.wav", VoiceStatus: "recorded", Kind: "call"}
	m.persistRecording(context.Background(), p, rec, []byte("wav"))
	rows := loadMessages(m.opts.MessagesPath)
	if len(rows) != 1 || rows[0].VoiceStatus != "transcribed" || rows[0].Translation != "你好" || rows[0].OTPCode != "1234" {
		t.Fatalf("recognition %+v", rows)
	}
	if err := os.Remove(m.opts.MessagesPath); err != nil {
		t.Fatal(err)
	}
	if !os.IsNotExist(finishRecognition(m.opts.MessagesPath, rec)) {
		t.Fatal("deleted recording restored")
	}

	t.Run("explicit empty otp_code respected", func(t *testing.T) {
		var body string
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			parts := []map[string]string{{"text": body}}
			_ = json.NewEncoder(w).Encode(map[string]any{"candidates": []any{map[string]any{"content": map[string]any{"parts": parts}}}})
		}))
		defer s.Close()
		cfg := VoiceConfig{GeminiEnabled: true, GeminiKey: "fixture", GeminiBase: s.URL, GeminiModel: "test"}
		body = `{"transcript":"Your order 882910 arrived today","translation":"你的订单882910已送达","otp_code":""}`
		got, err := transcribe(context.Background(), cfg, []byte("wav"))
		if err != nil || got.OTP != "" {
			t.Fatalf("expected explicit empty otp_code to stay empty, got %+v err=%v", got, err)
		}
		body = `{"transcript":"Verification code is 456789","translation":"验证码为 456789"}`
		got, err = transcribe(context.Background(), cfg, []byte("wav"))
		if err != nil || got.OTP != "456789" {
			t.Fatalf("expected fallback OTP when field omitted, got %+v err=%v", got, err)
		}
	})
}

func TestArmExpires(t *testing.T) {
	m := &DaemonManager{voiceUntil: time.Now().Unix() - 1, cfg: RuntimeConfig{VoiceConfig: VoiceConfig{CallMode: "otp_window"}}}
	if !m.inboundPlan("12345").reject {
		t.Fatal("expired window")
	}
}

func TestFailedPickupSavedOnce(t *testing.T) {
	m := &DaemonManager{opts: RunOptions{MessagesPath: filepath.Join(t.TempDir(), "calls")}}
	m.answerRecording(t.Context(), "gone", "caller", voicePlan{slot: 2})
	recorded := loadMessages(m.opts.MessagesPath)
	if len(recorded) != 1 || recorded[0].VoiceStatus != "missed" || recorded[0].AudioID != "" {
		t.Fatal(recorded)
	}
}

func TestRTPSenderChange(t *testing.T) {
	c, err := newAudioCodec(voice.NegotiatedMedia{AudioFormat: voice.AudioFormat{Codec: voice.CodecPCMU}})
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range []voice.RTPPacket{{SSRC: 1, SequenceNumber: 30000}, {SSRC: 2, SequenceNumber: 100}} {
		p.Payload = []byte{0x80}
		raw, e := p.MarshalBinary()
		if e != nil {
			t.Fatal(e)
		}
		out, e := c.decode(raw)
		if e != nil || len(out) != 1 {
			t.Fatal("valid SSRC change discarded")
		}
	}
}
