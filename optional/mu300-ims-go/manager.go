package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/damonto/ims-go"
	imssession "github.com/damonto/ims-go/ims/session"
	"github.com/damonto/ims-go/ims/sip"
	"github.com/damonto/ims-go/ims/sms"
	"github.com/damonto/ims-go/wfcsetup"
	ts43 "github.com/damonto/ts43-go"
	usim "github.com/damonto/wwan-go/sim"
)

type RuntimeConfig struct {
	MultiEnabled  bool     `json:"multi_enabled"`
	MultiProfiles []string `json:"multi_profiles"`
	VoiceConfig
	Engine            string `json:"engine"`
	Enabled           bool   `json:"enabled"`
	Slot              int    `json:"slot"`
	Preset            string `json:"preset"`
	RouteMode         string `json:"route_mode"`
	EPDGHost          string `json:"epdg_host"`
	IMSDomain         string `json:"ims_domain"`
	APN               string `json:"apn"`
	SMSC              string `json:"smsc"`
	EPDGPort          int    `json:"epdg_port"`
	ForceNATT         bool   `json:"force_natt"`
	IPFamily          string `json:"ip_family"`
	PDNType           string `json:"pdn_type,omitempty"`
	DHGroup           int    `json:"dh_group"`
	IPSec3GPP         string `json:"ipsec_3gpp"`
	SIPTransport      string `json:"sip_transport"`
	DPDInterval       int    `json:"dpd_interval"`
	NATKeepalive      int    `json:"nat_keepalive"`
	RegExpires        int    `json:"reg_expires"`
	SubscribeReg      bool   `json:"subscribe_reg"`
	RejectCalls       bool   `json:"reject_calls"`
	RejectCode        int    `json:"reject_code"`
	PushSMS           bool   `json:"push_sms"`
	PushCalls         bool   `json:"push_calls"`
	SOCKS5Host        string `json:"socks5_host"`
	SOCKS5Port        int    `json:"socks5_port"`
	SOCKS5User        string `json:"socks5_user"`
	SOCKS5Pass        string `json:"socks5_pass"`
	AutoStartOnSwitch bool   `json:"auto_start_on_switch"`
}

type RunOptions struct {
	ConfigPath   string
	StatusPath   string
	MessagesPath string
	EventsPath   string
	SockPath     string
	PIDPath      string
	CarrierDir   string
	CarrierName  string
	EPDGHost     string
	IMSDomain    string
	APN          string
	SIPTransport string
	EPDGPort     int
	RegExpires   int
	NATKeepalive int
	SMSC         string
	IMEI         string
}

var stateLabels = map[string]string{
	"waiting_line":         "排队等待鉴权",
	"profile_blocked":      "切换结果待核实",
	"stopped":              "已停止 (0 MB 零占内存)",
	"starting":             "正在启动 ims-go 引擎预检...",
	"waiting_sim":          "等待副卡写入/启用有效 eSIM",
	"suspended_sim_active": "已暂停 (目标卡槽当前正作主卡上网)",
	"entitlement_check":    "正在执行运营商 WFC / TS.43 资格检查...",
	"probing":              "正在选择可用传输路由...",
	"ike_connecting":       "正在与运营商 ePDG 建立 SWu/IPsec 隧道...",
	"ims_registering":      "隧道已通，正在向 IMS P-CSCF 鉴权注册...",
	"registered":           "VoWiFi 已在线待机 (ims-go 全栈就绪)",
	"backoff_wait":         "连接中断，退避等待自动重连...",
	"error":                "运行异常",
}

type DaemonManager struct {
	group             *standbyGroup
	lineID, lineICCID string
	voiceHub          *voiceHub
	selector          *profileSelector
	simCache          *simIdentityCache
	startup           *startupSettings
	statusMu          sync.Mutex
	voiceUntil        int64
	opts              RunOptions
	cfg               RuntimeConfig
	startedAt         string

	mu           sync.Mutex
	state        string
	lastError    string
	events       []StatusEvent
	carrier      string
	iccidMasked  string
	routeMode    string
	epdgHost     string
	epdgIP       string
	epdgPort     int
	innerIP4     string
	innerIP6     string
	pcscfIP      string
	msisdn       string
	sessionID    uint64
	registered   bool
	registration registrationStats
	activeCall   *CallSnapshot
	entitlement  *EntitlementSnapshot
	client       *ims.Client
	underlay     *u30Underlay
	reregCh      chan struct{}

	ussdMu      sync.Mutex
	ussdSession *ims.USSDSession

	smsMu  sync.Mutex
	smsOps map[string]*smsOperation

	call *managedCall
}

func loadCarrierConfigs(carrierDir string) (*ims.CarrierProfiles, *ts43.WFCConfigs, bool, bool) {
	if strings.TrimSpace(carrierDir) == "" {
		return nil, nil, false, false
	}
	var profiles *ims.CarrierProfiles
	var wfc *ts43.WFCConfigs
	var hasIMS, hasWFC bool
	if data, err := os.ReadFile(filepath.Join(carrierDir, "ims.json")); err == nil && len(strings.TrimSpace(string(data))) > 0 {
		cp := new(ims.CarrierProfiles)
		if jerr := json.Unmarshal(data, cp); jerr == nil {
			profiles = cp
			hasIMS = true
		} else {
			imsLogger().Warn("跳过无效运营商配置 (ims.json)", "err", jerr)
		}
	}
	if data, err := os.ReadFile(filepath.Join(carrierDir, "wfc.json")); err == nil && len(strings.TrimSpace(string(data))) > 0 {
		wc := new(ts43.WFCConfigs)
		if jerr := json.Unmarshal(data, wc); jerr == nil {
			wfc = wc
			hasWFC = true
		} else {
			imsLogger().Warn("跳过无效运营商配置 (wfc.json)", "err", jerr)
		}
	}
	return profiles, wfc, hasIMS, hasWFC
}

func (m *DaemonManager) lineSnapshot() StatusPayload {
	m.mu.Lock()
	defer m.mu.Unlock()
	lbl := stateLabels[m.state]
	if lbl == "" {
		lbl = m.state
	}
	evCopy := make([]StatusEvent, len(m.events))
	copy(evCopy, m.events)
	var callCopy *CallSnapshot
	if m.activeCall != nil {
		cp := *m.activeCall
		callCopy = &cp
	}
	var entCopy *EntitlementSnapshot
	if m.entitlement != nil {
		ep := *m.entitlement
		entCopy = &ep
	}
	return StatusPayload{
		LineID:       m.lineID,
		State:        m.state,
		StateLabel:   lbl,
		Engine:       "ims-go",
		Netstack:     "gvisor",
		Capabilities: []string{"sms", "ussi", "ts43", "voice_signal", "voice_record", "call_id", "browser_audio"},
		PID:          os.Getpid(),
		StartedAt:    m.startedAt,
		UpdatedAt:    time.Now().Format("2006-01-02 15:04:05"),
		Slot:         m.cfg.Slot,
		Preset:       m.cfg.Preset,
		Carrier:      m.carrier,
		ICCIDMasked:  m.iccidMasked,
		RouteMode:    m.routeMode,
		EPDGHost:     m.epdgHost,
		EPDGIP:       m.epdgIP,
		EPDGPort:     m.epdgPort,
		InnerIP4:     m.innerIP4,
		InnerIP6:     m.innerIP6,
		PCSCFIP:      m.pcscfIP,
		MSISDN:       m.msisdn,
		Registered:   m.registered,
		Registration: m.registration,
		LastError:    redactLog(m.lastError),
		Events:       evCopy,
		ActiveCall:   callCopy,
		VoiceUntil:   m.voiceUntil,
		VoiceActive:  m.call != nil && m.call.recording,
		Entitlement:  entCopy,
	}
}

func (m *DaemonManager) writeStatus() {
	m = m.owner()
	m.statusMu.Lock()
	defer m.statusMu.Unlock()
	_ = atomicWriteJSON(m.opts.StatusPath, m.statusSnapshot(), 0o600, nil)
}

var (
	shortPeer = regexp.MustCompile(`^\+?[A-Za-z0-9]{1,11}$`)
	logNumber = regexp.MustCompile(`\+?[0-9]{5,}`)
	logOTP    = regexp.MustCompile(`(?i)(验证码|动态码|校验码|安全码|一次性密码|\b(?:otp(?:\s+code)?|passcode|pin|code)\b)(?:\s+for\s+[^:.\n]{1,40}?(?:\s+is\b|[:：]))?(?:\s*(?:是|为|is\b))?[\s:：=【\['"]*[a-z0-9]{4,}`)
)

func maskedPeer(peer string) string {
	peer = strings.TrimSpace(peer)
	digits := reNonDigits.ReplaceAllString(peer, "")
	if len(digits) > 4 {
		return "****" + digits[len(digits)-4:]
	}
	if peer == "" || shortPeer.MatchString(peer) {
		return peer
	}
	return "****"
}

func redactLog(msg string) string {
	msg = logOTP.ReplaceAllString(msg, "$1 ****")
	return logNumber.ReplaceAllStringFunc(msg, maskedPeer)
}

// ims-go 也会直接记录收发号码、注册身份和网络返回的原始错误。
func imsLogger() *slog.Logger {
	return slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{
		ReplaceAttr: func(_ []string, a slog.Attr) slog.Attr {
			switch a.Key {
			case slog.MessageKey:
				return slog.String(a.Key, redactLog(a.Value.String()))
			case "text", "body", "otp", "otp_code", "code":
				return slog.Attr{}
			case "from", "from_uri", "from_number", "to", "recipient", "service_center", "smsc", "public_identity", "msisdn":
				return slog.String(a.Key, maskedPeer(a.Value.String()))
			case slog.LevelKey, slog.TimeKey:
				return a
			}
			// 仅保留数值等诊断信息，不透传正文、URI、错误详情等自由文本。
			if a.Value.Kind() == slog.KindString || a.Value.Kind() == slog.KindAny {
				return slog.Attr{}
			}
			return a
		},
	}))
}

func (m *DaemonManager) logEvent(level, msg string) {
	msg = redactLog(msg)
	ev := StatusEvent{
		Time:  time.Now().Format("2006-01-02 15:04:05"),
		Level: level,
		Msg:   msg,
	}
	m.mu.Lock()
	m.events = append([]StatusEvent{ev}, m.events...)
	if len(m.events) > maxLogEvents {
		m.events = m.events[:maxLogEvents]
	}
	m.mu.Unlock()
	fmt.Fprintf(os.Stderr, "[%s] [%s] %s\n", ev.Time, level, msg)
	m.writeStatus()
}

func (m *DaemonManager) Run(ctx context.Context) error {
	// Acquire the control endpoint before publishing our PID or touching the SIM.
	stopCtl, err := m.startCtlSocket(ctx)
	if err != nil {
		return fmt.Errorf("无法独占通信服务控制通道: %w", err)
	}
	defer stopCtl()
	if err = atomicWriteFile(m.opts.PIDPath, []byte(fmt.Sprintf("%d\n", os.Getpid())), 0600); err != nil {
		return err
	}
	defer os.Remove(m.opts.PIDPath)

	m.logEvent("info", fmt.Sprintf("已启动 Wi-Fi Calling 服务 (SIM %d, 路由=%s)", m.cfg.Slot, m.routeMode))
	if m.group == nil {
		m.runLine(ctx, func() {})
	} else {
		m.group.run(ctx, func(ctx context.Context, l *DaemonManager, next func()) { l.runLine(ctx, next) })
	}
	return nil
}

func (m *DaemonManager) slotAvailable() bool {
	if m.selector != nil {
		return m.newReader(2).profileSlotReady()
	}
	return activeSimSlotNum() == 3-m.cfg.Slot
}

func (m *DaemonManager) runLine(ctx context.Context, next func()) {
	defer m.setStopped()

	backoffSteps := []time.Duration{5 * time.Second, 15 * time.Second, 30 * time.Second, 60 * time.Second, 120 * time.Second}
	backoffIdx := 0

	for {
		if ctx.Err() != nil {
			return
		}
		if m.selector != nil && m.selector.blocked() {
			next()
			if !m.waitForProfile(ctx) {
				return
			}
			continue
		}
		if !m.slotAvailable() {
			next()
			m.mu.Lock()
			m.state = "suspended_sim_active"
			m.setRegisteredLocked(false)
			m.lastError = fmt.Sprintf("SIM %d 当前正处于主流量上网状态或切卡中，已让出通道", m.cfg.Slot)
			m.mu.Unlock()
			m.writeStatus()
			if !waitInterruptible(ctx, m.reregCh, 25*time.Second) {
				return
			}
			continue
		}

		m.mu.Lock()
		m.registration.Attempts++
		m.mu.Unlock()
		sessErr := m.runSingleSession(ctx, next)
		next()
		if ctx.Err() != nil {
			return
		}
		if sessErr == nil {
			backoffIdx = 0
			continue
		}
		m.mu.Lock()
		m.state = "backoff_wait"
		m.setRegisteredLocked(false)
		m.lastError = sessErr.Error()
		m.registration.failure(sessErr)
		fk := m.registration.FailureKind
		m.epdgIP = ""
		m.innerIP4 = ""
		m.innerIP6 = ""
		m.pcscfIP = ""
		m.mu.Unlock()
		m.logEvent("error", fmt.Sprintf("ims-go 会话异常: %v", sessErr))

		waitDur := backoffSteps[min(backoffIdx, len(backoffSteps)-1)]
		backoffIdx++
		if m.group != nil {
			waitDur = max(waitDur, 30*time.Second)
		}
		if fk == "pdn_rejected" || fk == "authorization" {
			waitDur = max(waitDur, 5*time.Minute)
		}
		if !waitInterruptible(ctx, m.reregCh, waitDur) {
			return
		}
	}
}

func waitInterruptible(ctx context.Context, reregCh <-chan struct{}, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-reregCh:
		return true
	case <-t.C:
		return true
	}
}

func (m *DaemonManager) setStopped() {
	m.hangupActiveCall(context.Background())
	m.mu.Lock()
	m.state = "stopped"
	m.setRegisteredLocked(false)
	m.epdgIP = ""
	m.innerIP4 = ""
	m.innerIP6 = ""
	m.pcscfIP = ""
	m.activeCall = nil
	m.client = nil
	m.mu.Unlock()
	m.writeStatus()
}

func validIMEI(s string) bool {
	s = strings.TrimSpace(s)
	if len(s) < 14 || len(s) > 16 || strings.Trim(s, "0") == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func (m *DaemonManager) resolveIMEI(ctx context.Context) string {
	if s := strings.TrimSpace(m.opts.IMEI); validIMEI(s) {
		return s
	}
	m.mu.Lock()
	slot := m.cfg.Slot
	m.mu.Unlock()
	reader := m.newReader(slot)
	qCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	if imei, err := reader.ReadIMEI(qCtx); err == nil && validIMEI(imei) {
		return imei
	}
	// Fallback from slot 1 if secondary slot AT returns empty or all-zero IMEI
	if slot == 2 && m.selector == nil {
		r1 := newATFIFOReader(1)
		if imei, err := r1.ReadIMEI(qCtx); err == nil && validIMEI(imei) {
			return imei
		}
	}
	return ""
}

func (m *DaemonManager) buildIMSConfig(imei string, profiles *ims.CarrierProfiles, wfc *ts43.WFCConfigs, hasIMS bool) *ims.Config {
	m.mu.Lock()
	cfg, underlay := m.cfg, m.underlay
	m.mu.Unlock()
	transport := strings.ToLower(strings.TrimSpace(cfg.SIPTransport))
	if transport != "udp" && transport != "tcp" {
		transport = "tcp"
	}
	regExp := time.Duration(max(120, cfg.RegExpires)) * time.Second

	svc := ims.ServiceConfig{
		Transport:       transport,
		HomeDomain:      strings.TrimSpace(cfg.IMSDomain),
		ServiceCenter:   strings.TrimSpace(cfg.SMSC),
		RegisterExpires: regExp,
	}
	if !hasIMS {
		svc.IPSecIntegrityAlgorithms = []string{"hmac-sha-1-96", "hmac-md5-96"}
		svc.IPSecEncryptionAlgorithms = []string{"aes-cbc", "null"}
		svc.IPSecModes = []string{"trans"}
	}

	epdgHost := strings.TrimSpace(cfg.EPDGHost)
	if epdgHost != "" && !strings.Contains(epdgHost, ":") {
		svc.IMEI = imei
	}
	return &ims.Config{
		Carriers: profiles,
		WFC:      wfc,
		Logger:   imsLogger(),
		Terminal: ims.TerminalInfo{
			ID:     imei,
			Vendor: "U30Air",
			Model:  "mu300",
		},
		Access: ims.VoWiFi(ims.VoWiFiConfig{
			EPDG:     epdgHost,
			Underlay: underlay,
			Tunnel:   cfg.tunnelConfig(hasIMS),
		}),
		IMS: svc,
	}
}

func (m *DaemonManager) runSingleSession(ctx context.Context, next func()) error {
	release, err := m.registrationLease(ctx)
	if err != nil {
		return err
	}
	defer release()
	imei := m.resolveIMEI(ctx)
	if imei == "" {
		return errors.New("无法读取设备 IMEI（请检查 SIM 通道或传入 --imei）")
	}

	profiles, wfc, hasIMS, _ := loadCarrierConfigs(m.opts.CarrierDir)
	atReader := m.newReader(m.cfg.Slot)
	reader := newCachedSIMReader(atReader, m.identityCache(), m.cfg.Slot, func() string { return atReader.expectedICCID }, func(id string) { atReader.expectedICCID = id }, m.selector != nil)
	if err := m.prepareSessionConfig(ctx, reader); err != nil {
		return err
	}
	cfg := m.buildIMSConfig(imei, profiles, wfc, hasIMS)

	client, err := ims.New(reader, cfg)
	if err != nil {
		return fmt.Errorf("初始化 ims-go 客户端失败: %w", err)
	}
	m.mu.Lock()
	m.client = client
	sessionID := m.sessionID
	m.state = "ike_connecting"
	m.lastError = ""
	m.mu.Unlock()
	m.writeStatus()

	defer func() {
		m.hangupActiveCall(context.Background())
		m.mu.Lock()
		if m.client == client {
			m.client = nil
		}
		m.setRegisteredLocked(false)
		m.mu.Unlock()
		_ = client.Close()
	}()

	sessCtx, cancelSess := context.WithCancel(ctx)
	defer cancelSess()

	ev := client.Events()
	defer ev.Close()
	smsEv := client.SMS().Events()
	defer smsEv.Close()
	voiceEv := client.Voice().Events()
	defer voiceEv.Close()

	var wg sync.WaitGroup
	errCh := make(chan error, 1)

	wg.Add(1)
	go func() {
		defer wg.Done()
		m.consumeEvents(sessCtx, client, ev, smsEv, voiceEv, errCh)
	}()

	connCtx, cancelConn := context.WithTimeout(sessCtx, 90*time.Second)
	connErr := client.Connect(connCtx)
	cancelConn()
	if connErr != nil {
		if setupErr, ok := errors.AsType[*wfcsetup.Error](connErr); ok {
			m.recordEntitlementResult(setupErr.Result, connErr.Error(), sessionID)
		}
		cancelSess()
		wg.Wait()
		return connErr
	}

	m.syncTunnelAndReg(client)
	m.logEvent("info", "ims-go VoWiFi 隧道与 IMS 注册已就绪")
	release()
	next()

	var retErr error
	select {
	case <-ctx.Done():
	case <-m.reregCh:
		m.logEvent("info", "收到重连注册请求，重建 ims-go 会话")
	case retErr = <-errCh:
	}

	cancelSess()
	wg.Wait()
	return retErr
}

func (m *DaemonManager) consumeEvents(
	ctx context.Context,
	client *ims.Client,
	ev *ims.Events,
	smsEv *ims.SMSEvents,
	voiceEv *ims.VoiceEvents,
	errCh chan<- error,
) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-ev.RegistrationChanged:
			m.syncTunnelAndReg(client)
		case <-ev.ConnectionProgressChanged:
			m.syncProgress(client)
		case st, ok := <-ev.State:
			if !ok {
				return
			}
			m.handleClientState(client, st, errCh)
		case e, ok := <-ev.Errors:
			if !ok {
				return
			}
			if e != nil {
				m.logEvent("warn", fmt.Sprintf("ims-go 通道提示: %v", e))
			}
		case s, ok := <-smsEv.Incoming:
			if !ok {
				return
			}
			m.handleInboundSMS(s)
		case ic, ok := <-voiceEv.Incoming:
			if !ok {
				return
			}
			m.handleInboundCall(ctx, ic)
		case ce, ok := <-voiceEv.Events:
			if !ok {
				return
			}
			m.handleCallEvent(ce)
		}
	}
}

func (m *DaemonManager) handleClientState(client *ims.Client, st ims.ClientState, errCh chan<- error) {
	m.mu.Lock()
	mapped := m.state
	switch st.Status {
	case ims.StatusConnecting, ims.StatusAuthenticating:
		mapped = "ims_registering"
	case ims.StatusRegistered:
		mapped = "registered"
	case ims.StatusReconnecting:
		mapped = "backoff_wait"
	case ims.StatusFailed:
		mapped = "error"
	case ims.StatusClosed:
		mapped = "stopped"
	}
	m.state = mapped
	m.setRegisteredLocked(st.Status == ims.StatusRegistered && st.Active)
	if st.LastError != nil {
		if !m.registered {
			m.lastError = st.LastError.Error()
			m.registration.failure(st.LastError)
		}
	}
	m.mu.Unlock()
	if st.Status == ims.StatusRegistered && st.Active {
		m.syncTunnelAndReg(client)
	} else {
		m.writeStatus()
	}
	if st.Status == ims.StatusFailed && st.LastError != nil {
		select {
		case errCh <- st.LastError:
		default:
		}
	}
}

func (m *DaemonManager) syncProgress(client *ims.Client) {
	prog := client.ConnectionProgress()
	m.mu.Lock()
	switch string(prog.Stage) {
	case "wfc_entitlement":
		m.state = "entitlement_check"
	case "epdg_resolve", "epdg_ike_init":
		m.state = "ike_connecting"
	case "ims_transport", "ims_starting", "ims_registration_slot":
		if !m.registered {
			m.state = "ims_registering"
		}
	}
	m.mu.Unlock()
	m.writeStatus()
}

func (m *DaemonManager) syncTunnelAndReg(client *ims.Client) {
	tun := client.Tunnel()
	reg := client.Registration()

	m.mu.Lock()
	if tun.InnerIPv4 != nil {
		m.innerIP4 = tun.InnerIPv4.String()
	}
	if tun.InnerIPv6.IP != nil {
		m.innerIP6 = tun.InnerIPv6.IP.String()
	}
	if len(tun.PCSCFIPs) > 0 && tun.PCSCFIPs[0] != nil {
		m.pcscfIP = tun.PCSCFIPs[0].String()
	}
	if m.epdgIP == "" && m.epdgHost != "" {
		m.epdgIP = m.epdgHost
	}
	m.applyRegistrationLocked(reg)
	m.mu.Unlock()
	m.writeStatus()
}

func (m *DaemonManager) applyRegistrationLocked(reg ims.RegistrationInfo) {
	// An empty snapshot can precede the active registrar. Client state events
	// signal a loss of service. A completed refresh replaces the old identity.
	if !reg.Registered {
		return
	}
	m.setRegisteredLocked(true)
	m.state = "registered"
	m.msisdn = extractMSISDNFromReg(reg)
}

func extractMSISDNFromReg(reg ims.RegistrationInfo) string {
	// ims-go validates global numbers and rejects local contexts, extensions
	// and ambiguous identities. Never pick the first numeric SIP user.
	if !reg.Registered || reg.MSISDNAmbiguous {
		return ""
	}
	return strings.TrimSpace(reg.MSISDN)
}

func (m *DaemonManager) handleInboundSMS(s ims.SMS) {
	sender := strings.TrimSpace(s.From)
	if sender == "" {
		sender = strings.TrimSpace(s.FromURI)
	}
	if sender == "" {
		sender = "未知号码"
	}
	otp := extractOTPCode(s.Text)
	ts := s.ReceivedAt
	if ts.IsZero() {
		ts = time.Now()
	}
	tsStr := ts.Local().Format("2006-01-02 15:04:05")

	m.mu.Lock()
	iccidM, lineID := m.iccidMasked, m.lineID
	slot := m.cfg.Slot
	m.mu.Unlock()

	rec := MessageRecord{
		LineID:         lineID,
		ID:             newMessageID("inbound"),
		QueuedAtMS:     time.Now().UnixMilli(),
		Direction:      "inbound",
		Kind:           "sms",
		Slot:           slot,
		ICCIDMasked:    iccidM,
		Channel:        "vowifi",
		Unread:         true,
		DeliveryStatus: "delivered",
		Peer:           sender,
		Text:           s.Text,
		OTPCode:        otp,
		Time:           tsStr,
	}
	if err := appendMessage(m.opts.MessagesPath, rec); err != nil {
		// Without a durable row, keep the existing immediate notification.
		rec.ID = ""
		m.logEvent("warn", "短信历史写入失败，本次通知无法从历史恢复")
	}

	otpHint := ""
	if otp != "" {
		otpHint = " (已识别验证码)"
	}
	m.logEvent("info", fmt.Sprintf("收到 VoWiFi 短信来自 %s%s", maskedPeer(sender), otpHint))
	title := fmt.Sprintf("[SIM %d VoWiFi 短信] 来自 %s", slot, sender)
	if otp != "" {
		title = fmt.Sprintf("[SIM %d VoWiFi 短信] 验证码 %s", slot, otp)
	}
	if err := appendEventJSONL(m.opts.EventsPath, PushEventRecord{
		LineID:      lineID,
		VoiceID:     rec.ID,
		Category:    "sms",
		Title:       title,
		Body:        fmt.Sprintf("发件人: %s\n通道: VoWiFi IMS\n时间: %s\n内容: %s", sender, tsStr, s.Text),
		OTPCode:     otp,
		Slot:        slot,
		ICCIDMasked: iccidM,
		Sender:      sender,
	}); err != nil {
		m.logEvent("warn", "短信事件入队失败")
	}
}

func (m *DaemonManager) recordEntitlementResult(res wfcsetup.Result, detail string, sessionID uint64) bool {
	snap := EntitlementSnapshot{
		Scheme:    string(res.Scheme),
		Carrier:   res.Carrier,
		Entitled:  res.Entitled,
		Pending:   res.Pending,
		Action:    strconv.Itoa(int(res.Action)),
		MSISDN:    res.MSISDN,
		Detail:    detail,
		CheckedAt: time.Now().Format("2006-01-02 15:04:05"),
	}
	if res.Websheet != nil {
		if u, err := url.Parse(res.Websheet.URL); err == nil && strings.EqualFold(u.Scheme, "https") {
			snap.WebsheetURL = res.Websheet.URL
			snap.WebsheetPostData = res.Websheet.Data
		}
	}
	m.mu.Lock()
	if sessionID != m.sessionID {
		m.mu.Unlock()
		return false
	}
	// Entitlement data is separate from the active REGISTER identity.
	m.entitlement = &snap
	m.mu.Unlock()
	m.writeStatus()
	return true
}

// Control handlers

type smsOperation struct {
	fingerprint [32]byte
	expires     time.Time
	result      map[string]any
}

var smsOperationID = regexp.MustCompile("^[a-zA-Z0-9_-]{8,80}$")

func smsUnknown(reason string) map[string]any {
	return map[string]any{"ok": 0, "pending": true, "delivery_status": "unknown", "error": reason}
}

// Keep only a fingerprint and the redacted response. Never send on a status request.
func (m *DaemonManager) smsOnce(id, to, text string, queryOnly bool, send func(string, string) map[string]any) map[string]any {
	return m.smsOnceForLine("", id, to, text, queryOnly, send)
}

func (m *DaemonManager) smsOnceForLine(lineID, id, to, text string, queryOnly bool, send func(string, string) map[string]any) map[string]any {
	if id == "" && !queryOnly {
		return send(to, text)
	}
	if !smsOperationID.MatchString(id) {
		return map[string]any{"ok": 0, "error": "短信操作编号无效"}
	}
	fp := sha256.Sum256([]byte(lineID + "\x00" + to + "\x00" + text))
	now := time.Now()
	m.smsMu.Lock()
	for key, op := range m.smsOps {
		if !op.expires.IsZero() && now.After(op.expires) {
			delete(m.smsOps, key)
		}
	}
	if op := m.smsOps[id]; op != nil {
		defer m.smsMu.Unlock()
		if op.fingerprint != fp {
			return map[string]any{"ok": 0, "error": "短信操作编号与内容不匹配"}
		}
		if op.result == nil {
			return smsUnknown("正在提交短信，请稍后查询")
		}
		return maps.Clone(op.result)
	}
	if queryOnly {
		m.smsMu.Unlock()
		return smsUnknown("已无本次短信的提交记录，请核对收件方，勿重复发送")
	}
	if len(m.smsOps) >= 256 {
		m.smsMu.Unlock()
		return map[string]any{"ok": 0, "error": "短信操作过多，请稍后重试"}
	}
	if m.smsOps == nil {
		m.smsOps = make(map[string]*smsOperation)
	}
	op := &smsOperation{fingerprint: fp}
	m.smsOps[id] = op
	m.smsMu.Unlock()

	result := send(to, text)
	m.smsMu.Lock()
	op.result, op.expires = maps.Clone(result), time.Now().Add(10*time.Minute)
	m.smsMu.Unlock()
	return result
}

func (m *DaemonManager) handleSendSMS(to, text string) map[string]any {
	m.mu.Lock()
	client := m.client
	registered := m.registered
	slot := m.cfg.Slot
	iccidM, lineID := m.iccidMasked, m.lineID
	m.mu.Unlock()

	if client == nil || !registered {
		return map[string]any{"ok": 0, "delivery_status": "failed", "error": "当前 ims-go VoWiFi 尚未注册就绪，无法发送短信"}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	sub, err := client.SMS().Send(ctx, to, text)
	defer sub.Close() // 部分提交失败也可能已经开始跟踪回执。
	waitCtx, cancelWait := context.WithTimeout(ctx, 8*time.Second)
	defer cancelWait()
	return m.finishSendSMS(waitCtx, MessageRecord{
		LineID:      lineID,
		Direction:   "outbound",
		Kind:        "sms",
		Slot:        slot,
		ICCIDMasked: iccidM,
		Channel:     "vowifi",
		Peer:        to,
		Text:        text,
		Time:        time.Now().Format("2006-01-02 15:04:05"),
	}, sub, err)
}

func (m *DaemonManager) finishSendSMS(ctx context.Context, rec MessageRecord, sub ims.SMSSubmission, err error) map[string]any {
	fail := func(reason string) map[string]any {
		rec.DeliveryStatus, rec.Error = "failed", reason
		_ = appendMessage(m.opts.MessagesPath, rec)
		return map[string]any{"ok": 0, "delivery_status": "failed", "error": reason}
	}
	if err != nil {
		// 只回传协议错误码，网关的原因短语可能回显号码或正文。
		var timeout interface{ Timeout() bool }
		var partial *sms.PartialSubmissionError
		var sipErr *sip.ResponseError
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) ||
			(errors.As(err, &timeout) && timeout.Timeout()) || errors.As(err, &partial) ||
			(errors.As(err, &sipErr) && (sipErr.StatusCode == 408 || sipErr.StatusCode == 504)) {
			rec.DeliveryStatus, rec.Error = "unknown", "短信可能已部分或全部提交，请核对收件方，勿重复发送"
			_ = appendMessage(m.opts.MessagesPath, rec)
			return smsUnknown(rec.Error)
		}
		if resp, ok := errors.AsType[*sip.ResponseError](err); ok {
			return fail(fmt.Sprintf("短信提交失败 (SIP %d)", resp.StatusCode))
		}
		if rp, ok := errors.AsType[*sms.RPError](err); ok {
			return fail(fmt.Sprintf("短信中心拒绝 (RP-ERROR %d)", rp.Cause))
		}
		return fail("ims-go 短信提交失败")
	}

	// 同一段可以先收到 RP-ACK 再收到送达报告。按段去重，等待窗口内失败优先。
	count := max(1, sub.SegmentCount)
	acked := make(map[int]bool, count)
	delivered := make(map[int]bool, count)
waitLoop:
	for {
		select {
		case upd, ok := <-sub.Updates:
			if !ok {
				break waitLoop
			}
			if upd.SegmentIndex < 0 || upd.SegmentIndex >= count ||
				(upd.SegmentCount != 0 && upd.SegmentCount != count) ||
				(sub.ID != "" && upd.SubmissionID != "" && sub.ID != upd.SubmissionID) {
				continue
			}
			switch upd.State {
			case ims.SMSRejectedBySMSC:
				return fail("短信中心拒绝 (RP-ERROR)")
			case ims.SMSDeliveryFailed:
				return fail("短信送达失败")
			// SMSDeliveryCompleted 也可能表示转发未确认，不能单独视为送达。
			case ims.SMSAcceptedBySMSC, ims.SMSDelivered:
				acked[upd.SegmentIndex] = true
				if upd.State == ims.SMSDelivered {
					delivered[upd.SegmentIndex] = true
				}
			}
		case <-ctx.Done():
			// 截止时仍需处理已排队的失败回执。
			if len(sub.Updates) == 0 {
				break waitLoop
			}
		}
	}

	rec.DeliveryStatus = "accepted"
	stLbl := "网关已受理，未收齐短信中心回执"
	if len(acked) == count {
		rec.DeliveryStatus = "ack"
		stLbl = "短信中心已确认"
	}
	// Keep the legacy ACK status. A delivery report must cover every distinct segment.
	rec.Parts, rec.AckedParts, rec.DeliveredParts = sub.SegmentCount, len(acked), len(delivered)
	rec.DeliveryConfirmed = rec.Parts > 0 && rec.Parts == rec.DeliveredParts
	_ = appendMessage(m.opts.MessagesPath, rec)
	return map[string]any{
		"ok":    1,
		"parts": rec.Parts, "acked_parts": rec.AckedParts, "delivered_parts": rec.DeliveredParts, "delivery_confirmed": rec.DeliveryConfirmed,
		"delivery_status": rec.DeliveryStatus,
		"msg":             fmt.Sprintf("已通过 ims-go 发送短信至 %s（%d 段 · %s）", maskedPeer(rec.Peer), count, stLbl),
	}
}

func (m *DaemonManager) handleUSSD(action, code string) map[string]any {
	action = strings.ToLower(strings.TrimSpace(action))
	if action == "" {
		action = "send"
	}
	m.mu.Lock()
	client := m.client
	registered := m.registered
	m.mu.Unlock()
	if client == nil || !registered {
		return map[string]any{"ok": 0, "error": "当前 ims-go 尚未注册就绪，无法发起 USSI 会话"}
	}

	m.ussdMu.Lock()
	defer m.ussdMu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	var res ims.USSDResult
	var err error
	switch action {
	case "send":
		if strings.TrimSpace(code) == "" {
			return map[string]any{"ok": 0, "error": "请输入 USSI / USSD 指令（如 *100#）"}
		}
		if m.ussdSession != nil {
			cCtx, cCancel := context.WithTimeout(context.Background(), 4*time.Second)
			_, _ = m.ussdSession.Close(cCtx)
			cCancel()
			m.ussdSession = nil
		}
		sess, serr := client.USSD().Start()
		if serr != nil {
			return map[string]any{"ok": 0, "error": serr.Error()}
		}
		res, err = sess.Send(ctx, strings.TrimSpace(code))
		if err == nil && !res.Closed {
			m.ussdSession = sess
		}
	case "reply":
		if m.ussdSession == nil {
			return map[string]any{"ok": 0, "error": "当前没有进行中的 USSI 交互会话，请先使用 send 发起"}
		}
		res, err = m.ussdSession.Reply(ctx, strings.TrimSpace(code))
		if err == nil && res.Closed {
			m.ussdSession = nil
		}
	case "close":
		if m.ussdSession == nil {
			return map[string]any{"ok": 1, "closed": true, "message": "USSI 会话已处于关闭状态"}
		}
		res, err = m.ussdSession.Close(ctx)
		m.ussdSession = nil
	default:
		return map[string]any{"ok": 0, "error": fmt.Sprintf("不支持的 USSI 操作: %s", action)}
	}

	if err != nil {
		return map[string]any{"ok": 0, "error": err.Error()}
	}
	msgText := res.Message.Text
	if res.Closed && msgText == "" {
		msgText = "USSI 会话已结束"
	}
	return map[string]any{
		"ok":         1,
		"message":    msgText,
		"closed":     res.Closed,
		"request":    res.Message.Request,
		"notify":     res.Message.Notify,
		"error_code": res.Message.ErrorCode,
	}
}

func (m *DaemonManager) handleEntitlement() map[string]any {
	_, wfc, _, hasWFC := loadCarrierConfigs(m.opts.CarrierDir)
	if !hasWFC || wfc == nil {
		return map[string]any{
			"ok":    0,
			"error": fmt.Sprintf("未在 %s/wfc.json 找到运营商 TS.43 发现配置；可按 ims-go wfc.json 格式放置后重试", m.opts.CarrierDir),
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	m.mu.Lock()
	slot, sessionID := m.cfg.Slot, m.sessionID
	m.mu.Unlock()
	release, err := m.registrationLease(ctx)
	if err != nil {
		return ctlFailure("卡片忙，未能完成资格检查")
	}
	defer release()
	reader := m.newReader(slot)
	logger := imsLogger()
	card, err := usim.New(ctx, reader, logger)
	if err != nil {
		return map[string]any{"ok": 0, "error": fmt.Sprintf("读取 SIM 卡信息失败: %v", err)}
	}
	defer card.Close()

	if m.lineICCID != "" && m.lineICCID != card.ICCID() {
		return ctlFailure("副卡身份不匹配")
	}
	reader.expectedICCID = card.ICCID()
	cfg, _, err := m.startup.resolve(cardIdentity(card), m.opts)
	if err != nil {
		return map[string]any{"ok": 0, "error": err.Error()}
	}
	imei := m.resolveIMEI(ctx)
	httpClient := &http.Client{
		Transport: &http.Transport{
			Proxy:       nil,
			DialContext: sessionUnderlay(cfg).DialContext,
		},
		Timeout: 25 * time.Second,
	}
	res, err := wfcsetup.Check(ctx, wfcsetup.Request{
		Card:            card,
		WFC:             wfc,
		AuthenticateAKA: card.EAPAKA,
		Device: wfcsetup.Device{
			IMEI:   imei,
			Vendor: "U30Air",
			Model:  "mu300",
		},
		Purpose:    wfcsetup.PurposeActivation,
		Logger:     logger,
		HTTPClient: httpClient,
	})
	detail := ""
	if err != nil {
		detail = err.Error()
	}
	if !m.recordEntitlementResult(res, detail, sessionID) {
		return map[string]any{"ok": 0, "error": "通信会话已切换，已忽略本次资格检查结果"}
	}

	out := map[string]any{
		"ok":       1,
		"scheme":   string(res.Scheme),
		"carrier":  res.Carrier,
		"entitled": res.Entitled,
		"pending":  res.Pending,
		"action":   actionName(res.Action),
		"msisdn":   res.MSISDN,
		"detail":   detail,
	}
	if res.Websheet != nil {
		if u, uerr := url.Parse(res.Websheet.URL); uerr == nil && strings.EqualFold(u.Scheme, "https") {
			out["websheet_url"] = res.Websheet.URL
			out["websheet_post_data"] = res.Websheet.Data
		}
	}
	return out
}

func actionName(a wfcsetup.Action) string {
	switch a {
	case wfcsetup.ActionAllowActivation:
		return "allow_activation"
	case wfcsetup.ActionOpenWebsheet:
		return "open_websheet"
	case wfcsetup.ActionWait:
		return "wait"
	case wfcsetup.ActionDenied:
		return "denied"
	case wfcsetup.ActionDisableWFC:
		return "disable_wfc"
	default:
		return "none"
	}
}

// Keep reference for compile-time check of imssession.TransactionTimers compatibility.
var _ = imssession.TransactionTimers{}
var _ = io.EOF
