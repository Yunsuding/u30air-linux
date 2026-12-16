package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"strings"
	"sync"
	"time"
)

// One control endpoint and one shared card. Everything above the reader
// (carrier, underlay, tunnel, registrar, SMS and voice) belongs to a line.
type standbyGroup struct {
	lines   []*DaemonManager // immutable after construction, in user-selected order
	connect chan struct{}
}

func profileID(cid string) string {
	sum := sha256.Sum256([]byte("u30air/ims-line/v1\x00" + cid))
	return fmt.Sprintf("%x", sum[:12])
}

func (m *DaemonManager) configureLines() error {
	if !m.cfg.MultiEnabled {
		return nil
	}
	ids := m.cfg.MultiProfiles
	if m.cfg.Slot != 2 || len(ids) < 2 || len(ids) > 8 ||
		(m.cfg.BusyCallMode != "" && m.cfg.BusyCallMode != "reject" && m.cfg.BusyCallMode != "record") {
		return errors.New("多号码待机仅支持 SIM 2 上的 2 至 8 份已授权配置，请检查忙时策略")
	}
	if raw := m.startup.fields["slot"]; raw != nil && string(raw) != "2" {
		return errors.New("多号码待机的卡槽设置无效")
	}
	unique := make(map[string]bool)
	normIDs := make([]string, len(ids))
	for i, cid := range ids {
		norm := strings.TrimRight(cid, "F")
		key := profileID(norm)
		if !validProfileID(cid) || unique[key] {
			return errors.New("多号码待机包含重复或无效的配置")
		}
		unique[key] = true
		normIDs[i] = norm
	}
	ids = normIDs
	// Global carrier/SMSC and proxy overrides for a single SIM cannot safely be
	// inherited by unrelated subscriptions. Use per-card policy or PLMN.
	settings := *m.startup
	settings.multi = true
	settings.fields = maps.Clone(m.startup.fields)
	for _, key := range strings.Fields("epdg_host ims_domain apn smsc epdg_port force_natt ip_family pdn_type dh_group ipsec_3gpp sip_transport dpd_interval nat_keepalive reg_expires route_mode socks5_host socks5_port socks5_user socks5_pass") {
		delete(settings.fields, key)
	}
	settings.fields["preset"] = json.RawMessage(`"auto"`)
	settings.fields["route_mode"] = json.RawMessage(`"auto"`)
	o := m.opts
	if o.CarrierName != "" || o.EPDGHost != "" || o.IMSDomain != "" || o.APN != "" || o.SIPTransport != "" || o.EPDGPort != 0 || o.RegExpires != 0 || o.NATKeepalive != 0 || o.SMSC != "" {
		return errors.New("多号码模式请使用分卡运营商策略，不能共用命令行运营商参数")
	}
	g := &standbyGroup{connect: make(chan struct{}, 1)}
	hub := &voiceHub{}
	selector := newProfileSelector(ids, hub)
	sharedCache := newSIMIdentityCache()
	for i, cid := range ids {
		line := m
		if i > 0 {
			line = &DaemonManager{opts: o, startedAt: m.startedAt, reregCh: make(chan struct{}, 1)}
		}
		line.startup, line.group, line.voiceHub, line.selector, line.simCache = &settings, g, hub, selector, sharedCache
		line.lineICCID, line.lineID, line.state = cid, profileID(cid), "waiting_line"
		if err := line.applySessionIdentity(simIdentity{iccid: cid}); err != nil {
			return err
		}
		g.lines = append(g.lines, line)
	}
	return nil
}

func (m *DaemonManager) newReader(slot int) *atFifoReader {
	r := newATFIFOReader(slot)
	r.selector, r.expectedICCID = m.selector, m.lineICCID
	return r
}

func (m *DaemonManager) identityCache() *simIdentityCache {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.simCache == nil {
		m.simCache = newSIMIdentityCache()
	}
	return m.simCache
}

// Serialize initial registration (including reconnects), not the lifetime
// of a tunnel. Renewals from a running client only use the card on demand.
func (m *DaemonManager) registrationLease(ctx context.Context) (func(), error) {
	if m.group == nil {
		return func() {}, nil
	}
	select {
	case m.group.connect <- struct{}{}:
		return sync.OnceFunc(func() { <-m.group.connect }), nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (g *standbyGroup) run(ctx context.Context, run func(context.Context, *DaemonManager, func())) {
	var wg sync.WaitGroup
	for _, line := range g.lines {
		if ctx.Err() != nil {
			break
		}
		ready := make(chan struct{})
		next := sync.OnceFunc(func() { close(ready) })
		wg.Go(func() {
			defer next()
			run(ctx, line, next)
		})
		select {
		case <-ctx.Done():
		case <-ready:
		}
	}
	wg.Wait()
}

func (m *DaemonManager) owner() *DaemonManager {
	if m.group == nil {
		return m
	}
	return m.group.lines[0]
}

func (m *DaemonManager) statusSnapshot() StatusPayload {
	if m.group == nil {
		return m.lineSnapshot()
	}
	var out StatusPayload
	var lines []StatusPayload
	var active *CallSnapshot
	var recording bool
	var until int64
	var online int
	for i, line := range m.group.lines {
		p := line.lineSnapshot()
		if i == 0 || (online == 0 && p.Registered) {
			out = p
		}
		if p.Registered {
			online++
		}
		if p.ActiveCall != nil && (active == nil || recording && !p.VoiceActive) {
			active, recording = p.ActiveCall, p.VoiceActive
		}
		until = max(until, p.VoiceUntil)
		// Keep the status file bounded. Never duplicate TS.43 credentials.
		p.Entitlement = nil
		p.Events = p.Events[:min(len(p.Events), 4)]
		lines = append(lines, p)
	}
	out.Lines, out.MultiBlocked = lines, m.selector.blocked()
	out.ActiveCall, out.VoiceActive, out.VoiceUntil = active, recording, until
	out.LineID, out.MSISDN, out.ICCIDMasked, out.Entitlement = "", "", "", nil
	out.Capabilities = append(out.Capabilities, "multi_standby")
	out.StateLabel = fmt.Sprintf("多号码待机 · %d/%d 已注册", online, len(lines))
	if out.MultiBlocked {
		out.StateLabel += " · 切换结果待核实"
	}
	return out
}

// Keep one idempotency namespace even when a retry names a different SIM.
func (m *DaemonManager) submitSMS(req ctlRequest, query bool, send func(string, string) map[string]any) map[string]any {
	if m.group != nil && req.OperationID == "" {
		return ctlFailure("多号码短信需要操作编号")
	}
	// Single-line control requests do not carry a line ID.
	line := ""
	if m.group != nil {
		line = m.lineID
	}
	return m.owner().smsOnceForLine(line, req.OperationID, req.To, req.Text, query, send)
}

func ctlFailure(reason string) map[string]any { return map[string]any{"ok": 0, "error": reason} }

func (m *DaemonManager) controlLine(req ctlRequest) *DaemonManager {
	if m.group == nil {
		if req.LineID != "" {
			return nil
		}
		return m
	}
	var target *DaemonManager
	for _, line := range m.group.lines {
		if req.LineID != "" && req.LineID != line.lineID {
			continue
		}
		if req.CallID != "" {
			line.mu.Lock()
			match := line.activeCall != nil && line.activeCall.CallID == req.CallID
			line.mu.Unlock()
			if !match {
				continue
			}
		} else if req.LineID == "" {
			return nil
		}
		if target != nil {
			return nil
		}
		target = line
	}
	return target
}

func (m *DaemonManager) command(req ctlRequest) any {
	cmd := strings.ToLower(strings.TrimSpace(req.Cmd))
	if cmd == "status" {
		return map[string]any{"ok": 1, "status": m.statusSnapshot()}
	}
	if cmd != "audio" && cmd != "call" && req.CallID != "" || cmd == "call" && strings.EqualFold(strings.TrimSpace(req.Action), "dial") && req.CallID != "" {
		return ctlFailure("通话编号不能代替号码选择")
	}
	if m.group != nil && req.LineID == "" && (cmd == "reregister" || cmd == "disarm_voice_otp") {
		if cmd == "reregister" && m.voiceHub.busy() {
			return ctlFailure("通话中不能重新注册")
		}
		var resp any
		for _, line := range m.group.lines {
			req.LineID = line.lineID
			resp = line.command(req)
		}
		return resp
	}
	line := m.controlLine(req)
	if line == nil {
		return ctlFailure("请刷新并明确选择对应的待机号码，未执行操作")
	}
	switch cmd {
	case "arm_voice_otp":
		return line.armVoice(max(30, min(1800, req.Seconds)))
	case "disarm_voice_otp":
		return line.armVoice(0)
	case "reregister":
		if line.voiceHub.busy() {
			return ctlFailure("通话中不能重新注册")
		}
		select {
		case line.reregCh <- struct{}{}:
		default:
		}
		return map[string]any{"ok": 1, "msg": "已触发 ims-go 重连/重新注册"}
	case "send_sms", "sms_status":
		return line.submitSMS(req, req.QueryOnly || cmd == "sms_status", line.handleSendSMS)
	case "ussd":
		return line.handleUSSD(req.Action, req.Code)
	case "entitlement":
		return line.handleEntitlement()
	case "call":
		return line.handlePublicCall(req.Action, req.To, req.Digits, req.CallID)
	case "audio":
		return line.handleBrowserAudio(req.Action, req.CallID, req.StreamID, req.PCM)
	default:
		return ctlFailure("未知控制指令")
	}
}

// An interrupted switch cannot be retried, including on daemon restart.
// Leave established clients alone; a disconnected line waits for recovery.
func (m *DaemonManager) waitForProfile(ctx context.Context) bool {
	m.mu.Lock()
	m.state = "profile_blocked"
	m.lastError = "上次副卡切换结果不明确，需停止服务并核对后解锁"
	m.mu.Unlock()
	m.writeStatus()
	return waitInterruptible(ctx, m.reregCh, 30*time.Second)
}

type ctlRequest struct {
	LineID      string `json:"line_id"`
	OperationID string `json:"operation_id"`
	QueryOnly   bool   `json:"query_only"`
	Seconds     int    `json:"seconds"`
	Cmd         string `json:"cmd"`
	To          string `json:"to"`
	Text        string `json:"text"`
	Action      string `json:"action"`
	CallID      string `json:"call_id"`
	StreamID    string `json:"stream_id"`
	PCM         string `json:"pcm"`
	Code        string `json:"code"`
	Digits      string `json:"digits"`
}
