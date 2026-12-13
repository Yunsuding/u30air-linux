package main

import (
	"context"
	"strings"
	"testing"
	"time"
)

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
