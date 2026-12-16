package main

import (
	"strings"
	"time"
	"unicode"
)

type VoiceConfig struct {
	CallMode         string `json:"call_mode"`
	BusyCallMode     string `json:"busy_call_mode"`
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
	return VoiceConfig{BusyCallMode: "reject", VoiceMaxDuration: 35, Silence: 5, AutoDisarm: true, DTMFDelay: 3}
}

type voicePlan struct {
	VoiceConfig
	reject, record bool
	localOnly      bool
	slot           int
	iccid, lineID  string
	armedUntil     int64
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

// Keep the full digit string. Only + and 00 mark an international number.
// An invalid entry must never become a wildcard, including in old configs.
func voiceNumber(raw string) (string, bool) {
	s := strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) || r == '(' || r == ')' || r == '-' {
			return -1
		}
		return r
	}, raw)
	international := strings.HasPrefix(s, "+") || strings.HasPrefix(s, "00")
	if international {
		if s[0] == '+' {
			s = s[1:]
		} else {
			s = s[2:]
		}
	}
	if len(s) < 5 || strings.Trim(s, "0123456789") != "" || international && s[0] == '0' {
		return "", false
	}
	return s, international
}

// Only accept known full national forms. Never guess a country code by
// matching suffixes or compare two different international numbers locally.
func voiceLocalNumber(international string) string {
	switch {
	case len(international) == 11 && strings.HasPrefix(international, "1"):
		return international[1:]
	case len(international) == 12 && strings.HasPrefix(international, "44"):
		return "0" + international[2:]
	case len(international) == 13 && strings.HasPrefix(international, "861"):
		return international[2:]
	}
	return ""
}

func callerAllowed(list, caller string) bool {
	if strings.TrimSpace(list) == "" {
		return true
	}
	// Match the subscriber part only, never the operator domain.
	caller, _, _ = strings.Cut(caller, "@")
	if scheme, user, ok := strings.Cut(caller, ":"); ok {
		switch strings.ToLower(scheme) {
		case "tel", "sip", "sips":
			caller = user
		default:
			return false
		}
	}
	caller, _, _ = strings.Cut(caller, ";")
	number, intl := voiceNumber(caller)
	if number == "" {
		return false
	}
	for _, pat := range strings.FieldsFunc(list, func(r rune) bool { return strings.ContainsRune(",;，；\r\n", r) }) {
		entry, foreign := voiceNumber(pat)
		if entry == "" {
			continue
		}
		if entry == number || foreign && !intl && voiceLocalNumber(entry) == number ||
			intl && !foreign && voiceLocalNumber(number) == entry {
			return true
		}
	}
	return false
}

func (m *DaemonManager) inboundPlan(caller string) voicePlan {
	m.mu.Lock()
	cfg, until, iccid, lineID := m.cfg, m.voiceUntil, m.iccidMasked, m.lineID
	m.mu.Unlock()
	p := voicePlan{VoiceConfig: cfg.VoiceConfig, slot: cfg.Slot, iccid: iccid, lineID: lineID, armedUntil: until}
	allowed := callerAllowed(cfg.VoiceWhitelist, caller)
	p.record = allowed && (until > time.Now().Unix() || cfg.CallMode == "auto_answer")
	manual := cfg.CallMode == "manual" || (cfg.CallMode == "" && !cfg.RejectCalls)
	p.reject = !p.record && (!manual || !allowed)
	return p
}
