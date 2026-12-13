package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"net"
	"regexp"
	"strings"
	"sync"
	"time"

	voice "github.com/damonto/ims-go/ims/voice"
)

const (
	audioTick   = 20 * time.Millisecond
	audioWindow = 200 * time.Millisecond
	audioIdle   = 3 * time.Second
)

var streamIDPattern = regexp.MustCompile(`^[0-9a-fA-F]{32}$`)

type rtpDialog interface {
	State() voice.CallState
	Media() voice.NegotiatedMedia
	ReadRTP(context.Context) ([]byte, net.Addr, error)
	WriteRTP(context.Context, []byte) error
}

// One stream owns the dialog's RTP reader and one codec pair. The queues
// retain at most 200 ms each, even when the browser or transport stalls.
type browserMedia struct {
	id                    string
	ctx                   context.Context
	cancel                context.CancelFunc
	codec                 *audioCodec
	mu                    sync.Mutex
	heartbeat, rxAt, txAt time.Time
	rx, tx                []int16
	rxPackets, txPackets  uint64
	quality               audioStats
}

func (c *managedCall) closeAudioLocked() {
	if c.audio != nil {
		c.audio.cancel()
		c.audio = nil
	}
}

func (m *DaemonManager) handleBrowserAudio(action, callID, streamID, pcm string) map[string]any {
	dialog, err := m.mediaCall(callID)
	if err != nil {
		return callError(err.Error())
	}
	return m.browserAudio(dialog, action, callID, streamID, pcm)
}

func (m *DaemonManager) browserAudio(dialog rtpDialog, action, callID, streamID, pcm string) map[string]any {
	if !streamIDPattern.MatchString(streamID) || (action != "exchange" && pcm != "") {
		return callError("音频会话参数无效")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	// The call may have ended between mediaCall and taking this lock.
	c := m.call
	if c == nil || callID == "" || c.CallID != callID || c.ending || c.recording || !establishedCall(dialog.State()) {
		return callError("通话已结束或音频不可用")
	}
	s := c.audio
	if s != nil {
		s.mu.Lock()
		expired := time.Since(s.heartbeat) >= audioIdle || s.ctx.Err() != nil
		s.mu.Unlock()
		if expired {
			c.closeAudioLocked()
			s = nil
		}
	}
	if s != nil && s.id != streamID {
		return callError("音频已由其他浏览器会话占用")
	}
	if s != nil && action != "close" && !s.sameFormat(dialog.Media()) {
		c.closeAudioLocked()
		return callError("通话音频格式已切换，请重新连接")
	}
	switch action {
	case "open":
		if s == nil {
			media := dialog.Media()
			if media.PTime != 0 && media.PTime != audioTick {
				return callError("当前音频封包时长不支持 20 毫秒语音帧")
			}
			codec, err := newAudioCodec(media)
			if err != nil || media.Channels > 1 || (media.ClockRate != 0 && media.ClockRate != codec.rate) {
				return callError("当前协商的通话编码不支持浏览器语音")
			}
			ctx, cancel := context.WithCancel(context.Background())
			s = &browserMedia{id: streamID, ctx: ctx, cancel: cancel, codec: codec, heartbeat: time.Now()}
			c.audio = s
			go s.receive(dialog)
			go func() {
				s.transmit(dialog, &c.mediaSend)
				m.mu.Lock()
				if c.audio == s {
					c.audio = nil
				}
				m.mu.Unlock()
			}()
		} else {
			s.mu.Lock()
			s.heartbeat = time.Now()
			s.mu.Unlock()
		}
		return map[string]any{"ok": 1, "rate": s.codec.rate}
	case "close":
		c.closeAudioLocked()
		return map[string]any{"ok": 1}
	case "exchange":
		if s != nil {
			return s.exchange(pcm, c.busy != "dtmf")
		}
	}
	return callError("音频会话已关闭，请重新连接")
}

func (s *browserMedia) sameFormat(next voice.NegotiatedMedia) bool {
	prev := s.codec.media
	return prev.Codec == next.Codec && prev.PayloadType == next.PayloadType &&
		prev.ClockRate == next.ClockRate && prev.Channels == next.Channels &&
		prev.PTime == next.PTime && prev.OctetAlign == next.OctetAlign && prev.ModeSet == next.ModeSet
}

func newestSamples(queue, incoming []int16, limit int) []int16 {
	if len(incoming) >= limit {
		queue = queue[:0]
		incoming = incoming[len(incoming)-limit:]
	} else if excess := len(queue) + len(incoming) - limit; excess > 0 {
		queue = queue[:copy(queue, queue[excess:])]
	}
	return append(queue, incoming...)
}

func (s *browserMedia) exchange(encoded string, allowTX bool) map[string]any {
	limit := s.codec.rate / 5
	if len(encoded) > base64.StdEncoding.EncodedLen(limit*2) || strings.ContainsAny(encoded, "\r\n") {
		return callError("单次音频数据超过 200 毫秒或格式错误")
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(raw)%2 != 0 || len(raw) > limit*2 {
		return callError("需要 Base64 编码的小端 16 位单声道音频")
	}
	samples := make([]int16, len(raw)/2)
	for i := range samples {
		samples[i] = int16(binary.LittleEndian.Uint16(raw[2*i:]))
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	if now.Sub(s.heartbeat) >= audioIdle || s.ctx.Err() != nil {
		s.cancel()
		return callError("音频会话超时，请重新连接")
	}
	s.heartbeat = now
	if allowTX && len(samples) > 0 {
		if now.Sub(s.txAt) > audioWindow {
			s.tx = s.tx[:0]
		}
		s.tx = newestSamples(s.tx, samples, limit)
		s.txAt = now
	}
	if now.Sub(s.rxAt) > audioWindow {
		s.rx = s.rx[:0]
	}
	out := make([]byte, 2*len(s.rx))
	for i, v := range s.rx {
		binary.LittleEndian.PutUint16(out[2*i:], uint16(v))
	}
	s.rx = s.rx[:0]
	reply := map[string]any{"ok": 1, "rate": s.codec.rate, "pcm": base64.StdEncoding.EncodeToString(out),
		"codec": string(s.codec.media.Codec), "rx_gaps": s.quality.gaps,
		"rx_packets": s.rxPackets, "tx_packets": s.txPackets}
	if s.quality.samples > 0 {
		reply["jitter_ms"] = float64(int(s.quality.jitter*10+0.5)) / 10
	}
	return reply
}

func (s *browserMedia) receive(dialog rtpDialog) {
	defer s.cancel()
	for s.ctx.Err() == nil {
		raw, _, err := dialog.ReadRTP(s.ctx)
		if err != nil {
			return
		}
		arrival := time.Now()
		pcm, err := s.codec.decode(raw)
		if err != nil || len(pcm) == 0 {
			continue
		}
		s.mu.Lock()
		now := time.Now()
		if now.Sub(s.rxAt) > audioWindow {
			s.rx = s.rx[:0]
		}
		s.rx = newestSamples(s.rx, pcm, s.codec.rate/5)
		s.rxAt = now
		s.rxPackets++
		s.quality.observe(arrival, s.codec.ssrc, s.codec.last, binary.BigEndian.Uint32(raw[4:8]), s.codec.rate)
		s.mu.Unlock()
	}
}

func (s *browserMedia) transmit(dialog rtpDialog, mediaSend *sync.Mutex) {
	defer s.cancel()
	tick := time.NewTicker(audioTick)
	defer tick.Stop()
	var seed [10]byte
	rand.Read(seed[:])
	packet := voice.RTPPacket{PayloadType: s.codec.media.PayloadType, Marker: true,
		SSRC: binary.BigEndian.Uint32(seed[:]), SequenceNumber: binary.BigEndian.Uint16(seed[4:]),
		Timestamp: binary.BigEndian.Uint32(seed[6:])}
	frame := make([]int16, s.codec.rate/50)
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-tick.C:
		}
		if s.ctx.Err() != nil || !establishedCall(dialog.State()) {
			return
		}
		s.mu.Lock()
		now := time.Now()
		if now.Sub(s.heartbeat) >= audioIdle {
			s.mu.Unlock()
			return
		}
		if now.Sub(s.txAt) > audioWindow {
			s.tx = s.tx[:0]
		}
		if len(s.tx) < len(frame) {
			s.mu.Unlock()
			continue
		}
		copy(frame, s.tx)
		s.tx = s.tx[:copy(s.tx, s.tx[len(frame):])]
		s.mu.Unlock()
		if !s.sameFormat(dialog.Media()) {
			return
		}
		payload, err := s.codec.encode(frame)
		if err != nil || s.ctx.Err() != nil {
			return
		}
		packet.Payload = payload
		wire, err := packet.MarshalBinary()
		if err != nil {
			return
		}
		if !mediaSend.TryLock() {
			continue
		}
		ctx, cancel := context.WithTimeout(s.ctx, 150*time.Millisecond)
		err = dialog.WriteRTP(ctx, wire)
		cancel()
		mediaSend.Unlock()
		if err != nil {
			return
		}
		packet.Marker = false
		packet.SequenceNumber++
		packet.Timestamp += uint32(len(frame))
		s.mu.Lock()
		s.txPackets++
		s.mu.Unlock()
	}
}
