package main

import (
	"strings"
	"time"
	"unicode"
)

type VoiceConfig struct {
	CallMode         string `json:"call_mode"`
	VoiceMaxDuration int    `json:"voice_max_duration"`
	Silence          int    `json:"voice_silence_hangup"`
	AutoDTMF         string `json:"voice_auto_dtmf"`
	DTMFDelay        int    `json:"voice_auto_dtmf_delay"`
	VoiceWhitelist   string `json:"voice_whitelist"`
	AutoDisarm       bool   `json:"voice_auto_disarm"`
	GeminiEnabled    bool   `json:"gemini_enabled"`
	GeminiKey        string `json:"gemini_api_key"`
	GeminiModel      string `json:"gemini_model"`
	GeminiBase       string `json:"gemini_api_base"`
	TargetLang       string `json:"gemini_target_lang"`
}

func defaultVoiceConfig() VoiceConfig {
	return VoiceConfig{VoiceMaxDuration: 35, Silence: 5, AutoDisarm: true, DTMFDelay: 3}
}

type voicePlan struct {
	VoiceConfig
	reject, record, push bool
	slot                 int
	iccid                string
	armedUntil           int64
}

func (m *DaemonManager) armVoice(seconds int) map[string]any {
	var until int64
	if seconds > 0 {
		until = time.Now().Unix() + int64(seconds)
	}
	m.mu.Lock()
	m.voiceUntil = until
	m.mu.Unlock()
	m.writeStatus()
	return map[string]any{"ok": 1, "voice_otp_until": until, "remaining_sec": seconds}
}

func callerAllowed(list, caller string) bool {
	if strings.TrimSpace(list) == "" {
		return true
	}
	// Match the subscriber part only, never the operator domain.
	caller, _, _ = strings.Cut(caller, "@")
	if _, user, ok := strings.Cut(caller, ":"); ok {
		caller = user
	}
	caller, _, _ = strings.Cut(caller, ";")
	digits := func(s string) string {
		return strings.Map(func(r rune) rune {
			if r >= '0' && r <= '9' {
				return r
			}
			return -1
		}, s)
	}
	number := digits(caller)
	for _, pat := range strings.FieldsFunc(list, func(r rune) bool { return r == ',' || r == ';' || unicode.IsSpace(r) }) {
		if strings.Contains(strings.ToLower(caller), strings.ToLower(pat)) {
			return true
		}
		if n := digits(pat); n != "" && strings.Contains(number, n) {
			return true
		}
	}
	return false
}

func (m *DaemonManager) inboundPlan(caller string) voicePlan {
	m.mu.Lock()
	cfg, until, iccid := m.cfg, m.voiceUntil, m.iccidMasked
	m.mu.Unlock()
	p := voicePlan{VoiceConfig: cfg.VoiceConfig, slot: cfg.Slot, iccid: iccid, push: cfg.PushCalls, armedUntil: until}
	allowed := callerAllowed(cfg.VoiceWhitelist, caller)
	p.record = allowed && (until > time.Now().Unix() || cfg.CallMode == "auto_answer")
	manual := cfg.CallMode == "manual" || (cfg.CallMode == "" && !cfg.RejectCalls)
	p.reject = !p.record && (!manual || !allowed)
	return p
}
