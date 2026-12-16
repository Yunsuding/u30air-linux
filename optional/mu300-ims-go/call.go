package main

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/damonto/ims-go"
	"github.com/damonto/ims-go/ims/sip"
	voice "github.com/damonto/ims-go/ims/voice"
)

type callSignal interface {
	Direction() voice.CallDirection
	State() voice.CallState
	Answer(context.Context, voice.MediaOffer) error
	Reject(context.Context, int, string) error
	Hangup(context.Context) error
	SendDTMF(context.Context, voice.DTMFRequest) error
}

type audioDialog interface {
	callSignal
	rtpDialog
}

var _ audioDialog = (*voice.Call)(nil)

// m.mu protects both the public snapshot and its matching SIP dialog. Never
// hold it over an IMS operation: a Dial may wait for a final response.
type managedCall struct {
	CallSnapshot
	created         time.Time
	signal          callSignal
	cancelDial      context.CancelFunc
	cancelDTMF      context.CancelFunc
	cancelRecording context.CancelFunc
	mediaSend       sync.Mutex
	busy            string
	ending          bool
	recording       bool
	localOnly       bool
	audio           *browserMedia
}

func (c *managedCall) stopMediaLocked() {
	if c.cancelDTMF != nil {
		c.cancelDTMF()
	}
	if c.cancelRecording != nil {
		c.cancelRecording()
	}
	c.closeAudioLocked()
}

func (m *DaemonManager) startCallLocked(direction, peer string, signal callSignal) *managedCall {
	return m.startPlannedCallLocked(direction, peer, signal, nil)
}

func (m *DaemonManager) startPlannedCallLocked(direction, peer string, signal callSignal, plan *voicePlan) *managedCall {
	now := time.Now()
	c := &managedCall{created: now, signal: signal}
	// The control ID exists before INVITE and never depends on a remote SIP ID.
	c.CallID = randomHex(16)
	if m.group != nil {
		c.LineID = m.lineID
	}
	c.Direction = direction
	c.StartedAt = now.Format("2006-01-02 15:04:05")
	if direction == "outgoing" {
		c.To, c.State = peer, string(voice.CallStateDialing)
	} else {
		c.From, c.State = peer, string(voice.CallStateRinging)
	}
	if !m.voiceHub.reserve(c, plan) {
		return nil
	}
	if plan != nil {
		c.recording, c.localOnly = plan.record, plan.localOnly
	}
	m.call, m.activeCall = c, &c.CallSnapshot
	return c
}

func terminalCall(s voice.CallState) bool {
	return s == voice.CallStateEnded || s == voice.CallStateFailed
}

func establishedCall(s voice.CallState) bool {
	return s == voice.CallStateConfirmed || s == voice.CallStateActive
}

// Prefer the live dialog state over delayed or out-of-order event snapshots.
// During Answer the library can only send BYE once the remote ACK arrives.
func (m *DaemonManager) syncCallLocked(c *managedCall) {
	if m.call != c || c.signal == nil {
		return
	}
	state := c.signal.State()
	if terminalCall(state) || c.ending || state == voice.CallStateEnding {
		c.stopMediaLocked()
	}
	if terminalCall(state) {
		m.voiceHub.release(c)
		m.call, m.activeCall = nil, nil
		return
	}
	m.voiceHub.markConnected(c, !c.ending && establishedCall(state))
	c.State = string(state)
	if !c.ending {
		return
	}
	c.State = string(voice.CallStateEnding)
	if c.busy == "" && state != voice.CallStateAnswering && state != voice.CallStateEnding {
		c.busy = "hangup"
		go m.runCallAction(c, "hangup", "")
	}
}

func (m *DaemonManager) handleCallEvent(ce ims.CallEvent) {
	if ce.Call == nil || ce.CallID == "" || ce.CallID != ce.Call.ID() {
		return
	}
	m.onCallSignal(ce.Call, ce.At)
}

func (m *DaemonManager) onCallSignal(signal callSignal, at time.Time) {
	m.mu.Lock()
	c := m.call
	if c == nil || (c.signal != nil && c.signal != signal) ||
		(c.signal == nil && (signal.Direction() != voice.CallDirectionOutgoing || at.Before(c.created))) {
		m.mu.Unlock()
		return
	}
	if c.signal == nil {
		c.signal = signal
	}
	m.syncCallLocked(c)
	m.mu.Unlock()
	m.writeStatus()
}

func (m *DaemonManager) mediaCall(callID string) (audioDialog, error) {
	return m.confirmedCall(callID, false)
}

func (m *DaemonManager) recordingCall(callID string) (audioDialog, error) {
	return m.confirmedCall(callID, true)
}

func (m *DaemonManager) confirmedCall(callID string, recording bool) (audioDialog, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	c := m.call
	if c == nil || callID == "" || c.CallID != callID || c.ending {
		return nil, errors.New("通话已结束或通话 ID 不匹配")
	}
	if c.recording != recording {
		return nil, errors.New("当前通话由其他音频会话占用")
	}
	if dialog, ok := c.signal.(audioDialog); ok && establishedCall(dialog.State()) {
		return dialog, nil
	}
	return nil, errors.New("通话尚未确认")
}

func callMediaOffer() voice.MediaOffer {
	return voice.MediaOffer{PTime: 20 * time.Millisecond, Codecs: []voice.AudioCodec{
		voice.CodecAMRWB, voice.CodecAMR, voice.CodecPCMU, voice.CodecTelephoneEvent,
	}}
}

var (
	dialNumber = regexp.MustCompile(`^\+?[0-9*#]{2,24}$`)
	dtmfDigits = regexp.MustCompile(`^[0-9*#A-Da-d]{1,16}$`)
)

func callError(msg string) map[string]any {
	return map[string]any{"ok": 0, "error": msg}
}

func callResult(c *managedCall, pending bool, msg string) map[string]any {
	return map[string]any{"ok": 1, "call_id": c.CallID, "pending": pending, "msg": msg}
}

func (m *DaemonManager) handlePublicCall(action, to, digits, callID string) map[string]any {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "dial", "answer", "reject", "hangup", "dtmf":
		return m.handleCallControl(action, to, digits, callID)
	default:
		return callError("不支持的通话操作")
	}
}

func (m *DaemonManager) handleCallControl(action, to, digits, callID string) map[string]any {
	action = strings.ToLower(strings.TrimSpace(action))
	to, digits = strings.TrimSpace(to), strings.TrimSpace(digits)
	m.mu.Lock()
	c := m.call
	if action == "dial" {
		if c != nil || !m.registered || m.client == nil || !dialNumber.MatchString(to) || callID != "" {
			m.mu.Unlock()
			return callError("无法拨号，请确认号码、IMS 注册状态及当前无其他通话")
		}
		client := m.client
		c = m.startCallLocked("outgoing", to, nil)
		if c == nil {
			m.mu.Unlock()
			return callError("其他号码正在通话或卡片正在切换，无法拨号")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		c.cancelDial = cancel
		m.mu.Unlock()
		m.writeStatus()
		go m.dialCall(ctx, client, c)
		return callResult(c, true, "已发起拨号，等待对方响应")
	}
	if c == nil || callID == "" || c.CallID != callID {
		m.mu.Unlock()
		return callError("通话已结束或通话 ID 不匹配，请刷新状态")
	}
	var state voice.CallState
	if c.signal != nil {
		state = c.signal.State()
		if terminalCall(state) {
			m.syncCallLocked(c)
			m.mu.Unlock()
			m.writeStatus()
			return callError("通话已结束")
		}
	}
	if action == "hangup" {
		if c.ending || state == voice.CallStateEnding {
			m.mu.Unlock()
			return callResult(c, true, "正在等待通话结束")
		}
		c.ending, c.State = true, string(voice.CallStateEnding)
		m.voiceHub.markConnected(c, false)
		c.stopMediaLocked()
		if c.signal == nil || c.busy != "" || state == voice.CallStateAnswering {
			m.mu.Unlock()
			m.writeStatus()
			return callResult(c, true, "已请求挂断，等待信令确认")
		}
	} else {
		canAnswer := (action == "answer" && !c.recording) || (action == "record" && c.recording)
		allowed := (canAnswer || action == "reject") && c.Direction == "incoming" && state == voice.CallStateRinging
		if action == "dtmf" {
			allowed = !c.localOnly && establishedCall(state) && dtmfDigits.MatchString(digits)
		}
		if !allowed || c.busy != "" || c.ending {
			m.mu.Unlock()
			return callError("当前通话状态、按键或操作无效")
		}
	}
	c.busy = action
	m.mu.Unlock()
	return m.runCallAction(c, action, digits)
}

func (m *DaemonManager) dialCall(ctx context.Context, client *ims.Client, c *managedCall) {
	defer c.cancelDial()
	// The user can cancel immediately after we publish the reservation.
	m.mu.Lock()
	aborted := m.call != c || c.ending || ctx.Err() != nil
	m.mu.Unlock()
	if aborted {
		m.finishDial(c, nil, context.Canceled)
		return
	}
	// A context timeout alone would abandon the SIP transaction. Explicitly
	// request CANCEL first so a late 2xx is ACKed and released with BYE.
	timer := time.AfterFunc(20*time.Second, func() {
		m.mu.Lock()
		if m.call == c && (c.signal == nil || !establishedCall(c.signal.State())) {
			c.ending, c.State = true, string(voice.CallStateEnding)
			m.syncCallLocked(c)
		}
		m.mu.Unlock()
		m.writeStatus()
	})
	defer timer.Stop()
	dialog, err := client.Voice().Dial(ctx, voice.DialRequest{To: c.To, Media: callMediaOffer()})
	var signal callSignal
	if dialog != nil {
		signal = dialog
	}
	m.finishDial(c, signal, err)
}

func (m *DaemonManager) finishDial(c *managedCall, signal callSignal, err error) {
	m.mu.Lock()
	if err != nil || signal == nil {
		cancelled := c.ending
		if m.call == c && (c.signal == nil || c.signal.State() != voice.CallStateEnding) {
			c.stopMediaLocked()
			m.voiceHub.release(c)
			m.call, m.activeCall = nil, nil
		}
		m.mu.Unlock()
		if cancelled {
			m.logEvent("info", "外拨已请求取消")
		} else if resp, ok := errors.AsType[*sip.ResponseError](err); ok {
			m.logEvent("warn", fmt.Sprintf("外拨未接通 (SIP %d)", resp.StatusCode))
		} else {
			m.logEvent("warn", "外拨未接通，请检查网络及运营商返回状态")
		}
		return
	}
	if m.call != c {
		m.mu.Unlock()
		if establishedCall(signal.State()) {
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			if err := signal.Hangup(ctx); err != nil {
				m.logEvent("warn", "迟到的外拨响应未确认释放")
			}
		}
		return
	}
	if c.signal == nil {
		c.signal = signal
	}
	m.syncCallLocked(c)
	m.mu.Unlock()
	m.writeStatus()
}

func (m *DaemonManager) runCallAction(c *managedCall, action, digits string) map[string]any {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	var err error
	msg := "通话操作已提交"
	switch action {
	case "answer", "record":
		err = c.signal.Answer(ctx, callMediaOffer())
		msg = "已发送接听响应"
	case "reject":
		err = c.signal.Reject(ctx, 486, "Busy Here")
		msg = "已发送拒接响应"
	case "hangup":
		err = c.signal.Hangup(ctx)
		msg = "已发送挂断请求"
	case "dtmf":
		// ims-go owns the RTP writer for the entire digit sequence. Keep
		// microphone writes out of that queue, but leave RX and polling live.
		c.mediaSend.Lock()
		m.mu.Lock()
		if m.call != c || c.ending {
			cancel()
		}
		c.cancelDTMF = cancel
		if s := c.audio; s != nil {
			s.mu.Lock()
			s.tx = s.tx[:0]
			s.mu.Unlock()
		}
		m.mu.Unlock()
		if err = ctx.Err(); err == nil {
			err = c.signal.SendDTMF(ctx, voice.DTMFRequest{Digits: strings.ToUpper(digits)})
		}
		c.mediaSend.Unlock()
		msg = "已发送 DTMF 按键"
	}
	m.mu.Lock()
	if action == "dtmf" {
		c.cancelDTMF = nil
	}
	if action != "hangup" || err != nil {
		c.busy = ""
	}
	if err != nil && action == "hangup" {
		c.ending = false
	}
	m.syncCallLocked(c)
	pending := m.call == c && (action == "hangup" || action == "reject" ||
		((action == "answer" || action == "record") && !establishedCall(c.signal.State())))
	m.mu.Unlock()
	if err != nil {
		msg = "通话操作未确认，请刷新状态后检查"
		m.logEvent("warn", action+" "+msg)
		return callError(msg)
	}
	m.writeStatus()
	return callResult(c, pending, msg)
}

func (m *DaemonManager) hangupActiveCall(ctx context.Context) {
	m.mu.Lock()
	m.registered = false
	c := m.call
	shouldHangup := c != nil && c.signal != nil && c.busy != "hangup" && c.busy != "reject"
	if c != nil {
		c.stopMediaLocked()
		m.voiceHub.markConnected(c, false)
		defer m.voiceHub.release(c)
	}
	m.call, m.activeCall = nil, nil
	m.mu.Unlock()
	if c == nil {
		return
	}
	if c.cancelDial != nil {
		defer c.cancelDial()
	}
	if shouldHangup {
		hCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
		defer cancel()
		if err := c.signal.Hangup(hCtx); err != nil {
			m.logEvent("warn", "断开会话时未确认通话结束")
		}
	}
}

func (m *DaemonManager) handleInboundCall(ctx context.Context, ic ims.IncomingCall) {
	caller := strings.TrimSpace(ic.FromNumber)
	if caller == "" {
		caller = strings.TrimSpace(ic.From)
	}
	if caller == "" {
		caller = "未知来电"
	}
	ts := ic.ReceivedAt
	if ts.IsZero() {
		ts = time.Now()
	}
	var signal callSignal
	if ic.Call != nil {
		signal = ic.Call
	}
	m.receiveCall(ctx, signal, caller, ts, m.inboundPlan(caller))
}

func (m *DaemonManager) receiveCall(ctx context.Context, signal callSignal, caller string, ts time.Time, plan voicePlan) {
	tsStr := ts.Local().Format("2006-01-02 15:04:05")
	m.mu.Lock()
	iccid, slot := plan.iccid, plan.slot
	code := m.cfg.RejectCode
	if signal != nil && m.call != nil && m.call.signal == signal {
		m.mu.Unlock()
		return
	}
	busy := m.call != nil
	var c *managedCall
	if !busy && signal != nil && signal.State() == voice.CallStateRinging {
		c = m.startPlannedCallLocked("incoming", caller, signal, &plan)
		if c == nil {
			busy = !plan.reject
		} else {
			c.StartedAt = tsStr
			if c.localOnly {
				// Cancel a pending RTP read immediately on local hangup or
				// a terminal event, even if the endpoint sends no more media.
				ctx, c.cancelRecording = context.WithCancel(ctx)
			}
			if plan.reject {
				c.busy = "reject"
			}
		}
	}
	m.mu.Unlock()

	level, detail := "info", "来电已结束或无法控制"
	switch {
	case signal != nil && (plan.reject || busy):
		if busy || code < 400 || code > 699 {
			code = 486
		}
		rejCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
		err := signal.Reject(rejCtx, code, "Busy Here")
		cancel()
		if c != nil {
			m.mu.Lock()
			c.busy = ""
			m.syncCallLocked(c)
			m.mu.Unlock()
		}
		if err != nil {
			level, detail = "warn", "拒接失败，请检查通话状态"
		} else {
			detail = fmt.Sprintf("已发送拒接响应 (%d)", code)
		}
	case c != nil && plan.record:
		m.writeStatus()
		go m.answerRecording(ctx, c.CallID, caller, plan)
		return
	case c != nil:
		detail = "来电振铃中（可在 WebUI 接听或挂断）"
	}
	_ = appendMessage(m.opts.MessagesPath, MessageRecord{
		LineID:    plan.lineID,
		Direction: "inbound", Kind: "call", Slot: slot, ICCIDMasked: iccid,
		Channel: "vowifi", Unread: true, DeliveryStatus: "delivered",
		Peer: caller, Text: "VoWiFi " + detail, Time: tsStr,
	})
	m.logEvent(level, fmt.Sprintf("收到 VoWiFi 来电 %s，%s", maskedPeer(caller), detail))
	if err := appendEventJSONL(m.opts.EventsPath, PushEventRecord{
		LineID:   plan.lineID,
		Category: "call",
		Title:    fmt.Sprintf("[SIM %d VoWiFi 来电提醒] %s", slot, caller),
		Body:     fmt.Sprintf("来电号码: %s\n处理状态: %s\n时间: %s", caller, detail, tsStr),
		Slot:     slot, ICCIDMasked: iccid, Caller: caller,
	}); err != nil {
		m.logEvent("warn", "来电事件入队失败")
	}
}
