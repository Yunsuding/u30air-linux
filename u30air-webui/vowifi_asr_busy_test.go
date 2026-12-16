package main

import (
	"context"
	"strings"
	"testing"
	"time"
)

func TestVoASRLimitsDistinctRecordings(t *testing.T) {
	commSandbox(t)
	commFixture(t, voConf, M{"gemini_api_key": "offline_key"})
	commFixture(t, voMessages, []M{{"id": "one", "audio_id": "voice_1.wav"}, {"id": "two", "audio_id": "voice_2.wav"}})
	for _, name := range []string{"voice_1.wav", "voice_2.wav"} {
		commFixture(t, voAudio+"/"+name, "mock")
	}
	recognize := func(id string) M { return voRecognize("voice_retranscribe", M{"id": id}) }
	calls := 0
	commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
		calls++
		if calls == 1 {
			if r := recognize("one"); !truth(r["pending"]) {
				t.Error("duplicate was not deduplicated", r)
			}
			if r := recognize("two"); truth(r["ok"]) || !strings.Contains(str(r["error"]), "稍后") || calls != 1 {
				t.Error("second recording reached upload", calls, r)
			}
		}
		return 503, nil
	}
	recognize("one")
	recognize("two")
	if calls != 2 {
		t.Fatal("expected a single upload and a retry after failure", calls)
	}
}

func TestVoGoBusyRecordingStaysLocal(t *testing.T) {
	commSandbox(t)
	commFixture(t, voConf, M{"gemini_api_key": "offline_key"})
	commFixture(t, voAudio+"/busy-voice-1.wav", "mock")
	commFixture(t, voMessages, []M{{"id": "busy-voice-1", "audio_id": "busy-voice-1.wav"}})
	commHTTP = func(context.Context, string, []byte, map[string]string, time.Duration) (int, M) {
		t.Fatal("uploaded local-only audio")
		return 0, nil
	}
	if r := voRecognize("voice_retranscribe", M{"id": "busy-voice-1"}); truth(r["ok"]) || !strings.Contains(str(r["error"]), "忙时录音") {
		t.Fatal(r)
	}
}
