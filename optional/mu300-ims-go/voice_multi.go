package main

import "sync"

// One hub per group of lines on the same eUICC. Each manager owns its
// dialog, RTP stream and lifecycle. A hub only controls admission. Lock
// order is manager.mu -> hub.mu. Never perform IO or call a manager here.
type voiceHub struct {
	mu         sync.Mutex
	switching  bool
	calls      map[*managedCall]struct{}
	foreground *managedCall
	connected  bool
}

func (h *voiceHub) busy() bool {
	if h == nil {
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.calls) != 0
}

// The profile scheduler must reserve the switch atomically with checking
// for calls. A ringing, dialing or recording call also blocks card changes.
func (h *voiceHub) beginSwitch() bool {
	if h == nil {
		return true
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.switching || len(h.calls) != 0 {
		return false
	}
	h.switching = true
	return true
}

func (h *voiceHub) endSwitch() {
	if h != nil {
		h.mu.Lock()
		h.switching = false
		h.mu.Unlock()
	}
}

// A nil plan requests a manual dial. Only a confirmed foreground dialog
// can trigger busy recording on another line. A concurrent ring must not
// trigger auto-answer before the user has accepted the first call.
func (h *voiceHub) reserve(c *managedCall, p *voicePlan) bool {
	if h == nil {
		return true
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.switching {
		return false
	}
	if h.foreground != nil {
		if p == nil || !h.connected || p.BusyCallMode != "record" || !callerAllowed(p.VoiceWhitelist, c.From) {
			return false
		}
		// Opting into busy recording does not authorize keypad tones,
		// cloud transcription, or consuming an armed OTP window.
		*p = voicePlan{
			VoiceConfig: VoiceConfig{VoiceMaxDuration: p.VoiceMaxDuration, Silence: p.Silence},
			slot:        p.slot, iccid: p.iccid, lineID: p.lineID, record: true, localOnly: true,
		}
	}
	if p != nil && p.reject {
		return false
	}
	if h.calls == nil {
		h.calls = make(map[*managedCall]struct{})
	}
	h.calls[c] = struct{}{}
	if p == nil || !p.record {
		h.foreground, h.connected = c, false
	}
	return true
}

func (h *voiceHub) markConnected(c *managedCall, connected bool) {
	if h != nil {
		h.mu.Lock()
		if h.foreground == c {
			h.connected = connected
		}
		h.mu.Unlock()
	}
}

func (h *voiceHub) release(c *managedCall) {
	if h != nil {
		h.mu.Lock()
		delete(h.calls, c)
		if h.foreground == c {
			h.foreground, h.connected = nil, false
		}
		h.mu.Unlock()
	}
}
