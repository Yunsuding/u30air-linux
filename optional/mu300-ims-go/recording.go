package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"sync"
	"time"

	voice "github.com/damonto/ims-go/ims/voice"
)

func (m *DaemonManager) waitForAudio(ctx context.Context, id string) audioDialog {
	timer := time.NewTimer(12 * time.Second)
	defer timer.Stop()
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	for {
		if c, err := m.recordingCall(id); err == nil {
			return c
		}
		m.mu.Lock()
		ended := m.activeCall == nil || m.activeCall.CallID != id
		m.mu.Unlock()
		if ended {
			return nil
		}
		select {
		case <-ctx.Done():
			return nil
		case <-timer.C:
			return nil
		case <-tick.C:
		}
	}
}

func (m *DaemonManager) answerRecording(ctx context.Context, id, caller string, p voicePlan) {
	rec := MessageRecord{ID: fmt.Sprintf("voice-%d-%s", time.Now().UnixMilli(), randomHex(8)), LineID: p.lineID,
		Direction: "inbound", Kind: "call", Slot: p.slot, ICCIDMasked: p.iccid, Channel: "vowifi", Unread: true,
		Peer: caller, Time: time.Now().Format("2006-01-02 15:04:05"), DeliveryStatus: "delivered",
		VoiceStatus: "no_audio", EndReason: "unsupported_codec"}
	if p.localOnly {
		rec.ID = "busy-" + rec.ID
	}
	var c audioDialog
	if ctx.Err() == nil && m.handleCallControl("record", "", "", id)["ok"] == 1 {
		c = m.waitForAudio(ctx, id)
	}
	if c == nil {
		// The remote may have cancelled or never sent an ACK. Keep the
		// missed-call record, but never terminate a subsequent call.
		m.handleCallControl("hangup", "", "", id)
		rec.VoiceStatus, rec.EndReason, rec.Text = "missed", "answer_unconfirmed", "来电未接通，自动接听未确认"
		m.logEvent("warn", rec.Text)
		m.persistRecording(ctx, p, rec, nil)
		return
	}
	if p.AutoDisarm && p.armedUntil > 0 {
		m.mu.Lock()
		if m.voiceUntil == p.armedUntil {
			m.voiceUntil = 0
		}
		m.mu.Unlock()
		m.writeStatus()
	}
	codec, err := newAudioCodec(c.Media())
	var data []byte
	if err == nil {
		rec.Codec = string(codec.media.Codec)
		pcm, reason := captureVoice(ctx, c, codec, p)
		rec.EndReason = reason
		if len(pcm) > 0 {
			rec.Duration = float64(len(pcm)) / float64(codec.rate)
			data = wavePCM(pcm, codec.rate)
		}
	}
	// Release this specific dialog before any disk or transcription work.
	if _, e := m.recordingCall(id); e == nil {
		if r := m.handleCallControl("hangup", "", "", id); r["ok"] != 1 {
			m.logEvent("warn", "录音结束，挂断未确认")
		}
	}
	rec.Text = "VoWiFi 已接听，未收到有效音频"
	if len(data) > 0 {
		name := rec.ID + ".wav"
		dir := os.Getenv("MU300_VOWIFI_VOICEMAIL_DIR")
		if dir == "" {
			dir = "/run/mu300/voicemail"
		}
		if err := saveRecording(dir, name, data); err != nil {
			rec.Text = "VoWiFi 录音保存失败"
			rec.VoiceStatus = "save_failed"
		} else {
			rec.AudioID, rec.VoiceStatus = name, "recorded"
			rec.Text = fmt.Sprintf("VoWiFi 来电录音（%.1f 秒 · %s）", rec.Duration, rec.Codec)
			if p.localOnly {
				rec.Text = fmt.Sprintf("忙时本机录音（%.1f 秒 · %s）", rec.Duration, rec.Codec)
			}
		}
	}
	m.persistRecording(ctx, p, rec, data)
}

func captureVoice(parent context.Context, c audioDialog, codec *audioCodec, p voicePlan) ([]int16, string) {
	limit := max(10, min(p.VoiceMaxDuration, 90))
	ctx, cancel := context.WithTimeout(parent, time.Duration(limit)*time.Second)
	defer cancel()
	earliest := time.Now()
	if !p.localOnly && dtmfDigits.MatchString(p.AutoDTMF) {
		earliest = earliest.Add(time.Duration(max(1, min(15, p.DTMFDelay)))*time.Second + time.Duration(len(p.AutoDTMF))*250*time.Millisecond)
		go func() {
			select {
			case <-ctx.Done():
				return
			case <-time.After(time.Duration(max(1, min(15, p.DTMFDelay))) * time.Second):
				_ = c.SendDTMF(ctx, voice.DTMFRequest{Digits: p.AutoDTMF})
			}
		}()
	}
	maxSamples := codec.rate * limit
	pcm := make([]int16, 0, maxSamples)
	var quietBy time.Time
	if p.localOnly && p.Silence > 0 {
		quietBy = earliest.Add(time.Duration(min(15, p.Silence)) * time.Second)
	}
	for len(pcm) < maxSamples {
		readCtx := ctx
		var stop context.CancelFunc
		if !quietBy.IsZero() {
			readCtx, stop = context.WithDeadline(ctx, quietBy)
		}
		raw, _, err := c.ReadRTP(readCtx)
		if stop != nil {
			stop()
		}
		if ctx.Err() == nil && !quietBy.IsZero() && !time.Now().Before(quietBy) {
			return pcm, "silence"
		}
		if parent.Err() != nil {
			return pcm, "closed"
		}
		if ctx.Err() != nil {
			return pcm, "timeout"
		}
		if err != nil {
			return pcm, "closed"
		}
		audio, err := codec.decode(raw)
		if err != nil || len(audio) == 0 {
			continue
		}
		audio = audio[:min(len(audio), maxSamples-len(pcm))]
		pcm = append(pcm, audio...)
		if p.Silence > 0 {
			for _, v := range audio {
				if v > 300 || v < -300 {
					last := time.Now()
					if last.Before(earliest) {
						last = earliest
					}
					quietBy = last.Add(time.Duration(min(15, p.Silence)) * time.Second)
					break
				}
			}
		}
	}
	return pcm, "limit"
}

func wavePCM(samples []int16, rate int) []byte {
	b := make([]byte, 44+len(samples)*2)
	copy(b, "RIFF")
	copy(b[8:], "WAVEfmt ")
	copy(b[36:], "data")
	put := binary.LittleEndian.PutUint32
	put(b[4:], uint32(len(b)-8))
	put(b[16:], 16)
	put(b[20:], 0x00010001) // PCM, mono
	put(b[24:], uint32(rate))
	put(b[28:], uint32(rate*2))
	put(b[32:], 0x00100002) // two bytes per sample, 16 bits
	put(b[40:], uint32(len(b)-44))
	for i, s := range samples {
		binary.LittleEndian.PutUint16(b[44+2*i:], uint16(s))
	}
	return b
}

var recordingName = regexp.MustCompile("^[A-Za-z0-9_-]{4,80}\\.(wav|amr|awb)$")
var recordingMu sync.Mutex

func saveRecording(dir, name string, data []byte) error {
	if !recordingName.MatchString(name) || len(data) > 8<<20 {
		return os.ErrInvalid
	}
	// All lines share one tmpfs quota. Serialize the entire accounting,
	// write and eviction sequence when multiple calls finish together.
	recordingMu.Lock()
	defer recordingMu.Unlock()
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	files := []os.FileInfo{}
	total := int64(len(data))
	for _, e := range entries {
		if !recordingName.MatchString(e.Name()) || !e.Type().IsRegular() {
			continue
		}
		if item, err := e.Info(); err == nil {
			files = append(files, item)
			total += item.Size()
		}
	}
	sort.Slice(files, func(i, j int) bool { return files[i].ModTime().Before(files[j].ModTime()) })
	if err := atomicWriteFile(filepath.Join(dir, name), data, 0600); err != nil {
		return err
	}
	for len(files) > 0 && (len(files) >= 10 || total > 8<<20) {
		if err := os.Remove(filepath.Join(dir, files[0].Name())); err == nil || os.IsNotExist(err) {
			total -= files[0].Size()
		}
		files = files[1:]
	}
	return nil
}
