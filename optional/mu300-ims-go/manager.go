package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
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
	imsvoice "github.com/damonto/ims-go/ims/voice"
	"github.com/damonto/ims-go/swu/tunnel"
	"github.com/damonto/ims-go/wfcsetup"
	ts43 "github.com/damonto/ts43-go"
	usim "github.com/damonto/wwan-go/sim"
)

type RuntimeConfig struct {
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
	opts      RunOptions
	cfg       RuntimeConfig
	startedAt string

	mu          sync.Mutex
	state       string
	lastError   string
	events      []StatusEvent
	carrier     string
	iccidMasked string
	routeMode   string
	epdgHost    string
	epdgIP      string
	epdgPort    int
	innerIP4    string
	innerIP6    string
	pcscfIP     string
	msisdn      string
	registered  bool
	activeCall  *CallSnapshot
	entitlement *EntitlementSnapshot
	client      *ims.Client
	underlay    *u30Underlay
	reregCh     chan struct{}

	ussdMu      sync.Mutex
	ussdSession *ims.USSDSession

	callMu      sync.Mutex
	currentCall *imsvoice.Call
}

func loadRuntimeConfig(path string) (RuntimeConfig, error) {
	cfg := RuntimeConfig{
		Engine:       "ims-go",
		Slot:         2,
		Preset:       "vodafone_nl",
		RouteMode:    "auto",
		APN:          "ims",
		EPDGPort:     500,
		ForceNATT:    true,
		IPFamily:     "ipv4",
		SIPTransport: "tcp",
		NATKeepalive: 25,
		RegExpires:   3600,
		RejectCalls:  true,
		RejectCode:   486,
		PushSMS:      true,
		PushCalls:    true,
		SOCKS5Port:   1080,
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return cfg, err
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return cfg, err
	}
	if cfg.Slot != 1 && cfg.Slot != 2 {
		cfg.Slot = 2
	}
	if cfg.RejectCode < 400 || cfg.RejectCode > 699 {
		cfg.RejectCode = 486
	}
	return cfg, nil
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
		}
	}
	if data, err := os.ReadFile(filepath.Join(carrierDir, "wfc.json")); err == nil && len(strings.TrimSpace(string(data))) > 0 {
		wc := new(ts43.WFCConfigs)
		if jerr := json.Unmarshal(data, wc); jerr == nil {
			wfc = wc
			hasWFC = true
		}
	}
	return profiles, wfc, hasIMS, hasWFC
}

func newDaemonManager(opts RunOptions) (*DaemonManager, error) {
	cfg, err := loadRuntimeConfig(opts.ConfigPath)
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	if opts.EPDGHost != "" {
		cfg.EPDGHost = opts.EPDGHost
	}
	if opts.IMSDomain != "" {
		cfg.IMSDomain = opts.IMSDomain
	}
	if opts.APN != "" {
		cfg.APN = opts.APN
	}
	if opts.SIPTransport != "" {
		cfg.SIPTransport = opts.SIPTransport
	}
	if opts.EPDGPort > 0 {
		cfg.EPDGPort = opts.EPDGPort
	}
	if opts.RegExpires > 0 {
		cfg.RegExpires = opts.RegExpires
	}
	if opts.NATKeepalive > 0 {
		cfg.NATKeepalive = opts.NATKeepalive
	}
	if opts.SMSC != "" {
		cfg.SMSC = opts.SMSC
	}
	carrierName := strings.TrimSpace(opts.CarrierName)
	if carrierName == "" {
		carrierName = cfg.Preset
	}
	rm := strings.ToLower(strings.TrimSpace(cfg.RouteMode))
	if rm == "" || rm == "auto" {
		if strings.TrimSpace(cfg.SOCKS5Host) != "" {
			rm = "socks5"
		} else {
			rm = "default"
		}
	}
	return &DaemonManager{
		opts:      opts,
		cfg:       cfg,
		startedAt: time.Now().Format("2006-01-02 15:04:05"),
		state:     "starting",
		carrier:   carrierName,
		routeMode: rm,
		epdgHost:  cfg.EPDGHost,
		epdgPort:  cfg.EPDGPort,
		underlay:  newUnderlay(rm, cfg.SOCKS5Host, cfg.SOCKS5Port, cfg.SOCKS5User, cfg.SOCKS5Pass),
		reregCh:   make(chan struct{}, 1),
	}, nil
}

func (m *DaemonManager) statusSnapshot() StatusPayload {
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
		State:        m.state,
		StateLabel:   lbl,
		Engine:       "ims-go",
		Netstack:     "gvisor",
		Capabilities: []string{"sms", "ussi", "ts43", "voice_signal"},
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
		LastError:    redactLog(m.lastError),
		Events:       evCopy,
		ActiveCall:   callCopy,
		Entitlement:  entCopy,
	}
}

func (m *DaemonManager) writeStatus() {
	_ = atomicWriteJSON(m.opts.StatusPath, m.statusSnapshot(), 0o600)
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
	if err := os.MkdirAll(filepath.Dir(m.opts.PIDPath), 0o755); err == nil {
		_ = atomicWriteFile(m.opts.PIDPath, []byte(fmt.Sprintf("%d\n", os.Getpid())), 0o644)
	}
	defer os.Remove(m.opts.PIDPath)

	stopCtl, err := m.startCtlSocket(ctx)
	if err != nil {
		m.logEvent("warn", fmt.Sprintf("控制 Socket 初始化异常: %v", err))
	} else {
		defer stopCtl()
	}

	m.logEvent("info", fmt.Sprintf("已启用外置 ims-go 引擎 (gVisor netstack, SIM %d, 路由=%s)", m.cfg.Slot, m.routeMode))
	defer func() {
		m.setStopped()
	}()

	backoffSteps := []time.Duration{5 * time.Second, 15 * time.Second, 30 * time.Second, 60 * time.Second, 120 * time.Second}
	backoffIdx := 0

	for {
		if ctx.Err() != nil {
			return nil
		}
		if _, err := os.Stat("/run/mu300/sim-switching"); err == nil || activeSimSlotNum() == m.cfg.Slot {
			m.mu.Lock()
			m.state = "suspended_sim_active"
			m.registered = false
			m.lastError = fmt.Sprintf("SIM %d 当前正处于主流量上网状态或切卡中，已让出通道", m.cfg.Slot)
			m.mu.Unlock()
			m.writeStatus()
			if !waitInterruptible(ctx, m.reregCh, 25*time.Second) {
				return nil
			}
			continue
		}

		sessErr := m.runSingleSession(ctx)
		if ctx.Err() != nil {
			return nil
		}
		if sessErr == nil {
			backoffIdx = 0
			continue
		}
		m.mu.Lock()
		m.state = "backoff_wait"
		m.registered = false
		m.lastError = sessErr.Error()
		m.epdgIP = ""
		m.innerIP4 = ""
		m.innerIP6 = ""
		m.pcscfIP = ""
		m.msisdn = ""
		m.mu.Unlock()
		m.logEvent("error", fmt.Sprintf("ims-go 会话异常: %v", sessErr))

		waitDur := backoffSteps[min(backoffIdx, len(backoffSteps)-1)]
		backoffIdx++
		if !waitInterruptible(ctx, m.reregCh, waitDur) {
			return nil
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
	m.registered = false
	m.epdgIP = ""
	m.innerIP4 = ""
	m.innerIP6 = ""
	m.pcscfIP = ""
	m.activeCall = nil
	m.client = nil
	m.mu.Unlock()
	m.writeStatus()
}

func (m *DaemonManager) resolveIMEI(ctx context.Context) string {
	if s := strings.TrimSpace(m.opts.IMEI); len(s) >= 14 {
		return s
	}
	reader := newATFIFOReader(m.cfg.Slot)
	qCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	if imei, err := reader.ReadIMEI(qCtx); err == nil && imei != "" {
		return imei
	}
	// Fallback from slot 1 if secondary slot AT returns empty IMEI
	if m.cfg.Slot == 2 {
		r1 := newATFIFOReader(1)
		if imei, err := r1.ReadIMEI(qCtx); err == nil && imei != "" {
			return imei
		}
	}
	return ""
}

func (m *DaemonManager) buildIMSConfig(imei string, profiles *ims.CarrierProfiles, wfc *ts43.WFCConfigs, hasIMS bool) *ims.Config {
	apn := strings.TrimSpace(m.cfg.APN)
	if apn == "" {
		apn = "ims"
	}
	port := m.cfg.EPDGPort
	if port <= 0 || port > 65535 {
		port = tunnel.DefaultIKEPort
	}
	transport := strings.ToLower(strings.TrimSpace(m.cfg.SIPTransport))
	if transport != "udp" && transport != "tcp" {
		transport = "tcp"
	}
	natKA := time.Duration(max(5, m.cfg.NATKeepalive)) * time.Second
	regExp := time.Duration(max(120, m.cfg.RegExpires)) * time.Second

	svc := ims.ServiceConfig{
		Transport:       transport,
		HomeDomain:      strings.TrimSpace(m.cfg.IMSDomain),
		ServiceCenter:   strings.TrimSpace(m.cfg.SMSC),
		RegisterExpires: regExp,
	}
	if !hasIMS {
		svc.IPSecIntegrityAlgorithms = []string{"hmac-sha-1-96", "hmac-md5-96"}
		svc.IPSecEncryptionAlgorithms = []string{"aes-cbc", "null"}
		svc.IPSecModes = []string{"trans"}
	}

	epdgHost := strings.TrimSpace(m.cfg.EPDGHost)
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
			Underlay: m.underlay,
			Tunnel: tunnel.Config{
				APN:                  apn,
				InitialPort:          port,
				NATKeepaliveInterval: natKA,
			},
		}),
		IMS: svc,
	}
}

func (m *DaemonManager) runSingleSession(ctx context.Context) error {
	imei := m.resolveIMEI(ctx)
	if imei == "" {
		return errors.New("无法读取设备 IMEI（请检查 SIM 通道或传入 --imei）")
	}

	profiles, wfc, hasIMS, _ := loadCarrierConfigs(m.opts.CarrierDir)
	reader := newATFIFOReader(m.cfg.Slot)
	cfg := m.buildIMSConfig(imei, profiles, wfc, hasIMS)

	// Read ICCID once for status masking and local message correlation
	if simCard, cerr := usim.New(ctx, reader, cfg.Logger); cerr == nil {
		masked := maskICCID(simCard.ICCID())
		m.mu.Lock()
		m.iccidMasked = masked
		m.mu.Unlock()
		_ = simCard.Close()
	}

	client, err := ims.New(reader, cfg)
	if err != nil {
		return fmt.Errorf("初始化 ims-go 客户端失败: %w", err)
	}
	m.mu.Lock()
	m.client = client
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
		m.registered = false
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
			m.recordEntitlementResult(setupErr.Result, connErr.Error())
		}
		cancelSess()
		wg.Wait()
		return connErr
	}

	m.syncTunnelAndReg(client)
	m.logEvent("info", "ims-go VoWiFi 隧道与 IMS 注册已就绪")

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
	m.mu.Lock()
	m.state = mapped
	m.registered = st.Status == ims.StatusRegistered && st.Active
	if st.LastError != nil {
		m.lastError = st.LastError.Error()
	}
	m.mu.Unlock()
	m.syncTunnelAndReg(client)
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
	msisdn := extractMSISDNFromReg(reg)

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
	if reg.Registered {
		m.registered = true
		m.state = "registered"
	}
	if msisdn != "" {
		m.msisdn = msisdn
	}
	m.mu.Unlock()
	m.writeStatus()
}

func extractMSISDNFromReg(reg ims.RegistrationInfo) string {
	if s := strings.TrimSpace(reg.MSISDN); s != "" {
		return s
	}
	reNum := regexp.MustCompile(`^(?:tel|sips?):(\+?[0-9]{4,20})(?:[@;>]|$)`)
	for _, uri := range reg.AssociatedURIs {
		if match := reNum.FindStringSubmatch(strings.TrimSpace(uri)); len(match) >= 2 {
			return match[1]
		}
	}
	return ""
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
	iccidM := m.iccidMasked
	slot := m.cfg.Slot
	pushSMS := m.cfg.PushSMS
	m.mu.Unlock()

	rec := MessageRecord{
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
	_ = appendMessage(m.opts.MessagesPath, rec)

	otpHint := ""
	if otp != "" {
		otpHint = " (已识别验证码)"
	}
	m.logEvent("info", fmt.Sprintf("收到 VoWiFi 短信来自 %s%s", maskedPeer(sender), otpHint))
	if pushSMS {
		title := fmt.Sprintf("[SIM %d VoWiFi 短信] 来自 %s", slot, sender)
		if otp != "" {
			title = fmt.Sprintf("[SIM %d VoWiFi 短信] 验证码 %s", slot, otp)
		}
		_ = appendEventJSONL(m.opts.EventsPath, PushEventRecord{
			Category:    "sms",
			Title:       title,
			Body:        fmt.Sprintf("发件人: %s\n通道: VoWiFi IMS\n时间: %s\n内容: %s", sender, tsStr, s.Text),
			OTPCode:     otp,
			Slot:        slot,
			ICCIDMasked: iccidM,
			Sender:      sender,
		})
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
	tsStr := ts.Local().Format("2006-01-02 15:04:05")

	m.mu.Lock()
	iccidM := m.iccidMasked
	slot := m.cfg.Slot
	rejectCalls := m.cfg.RejectCalls
	rejectCode := m.cfg.RejectCode
	pushCalls := m.cfg.PushCalls
	m.mu.Unlock()

	if rejectCalls && ic.Call != nil {
		rejCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
		_ = ic.Call.Reject(rejCtx, rejectCode, "Busy Here")
		cancel()

		_ = appendMessage(m.opts.MessagesPath, MessageRecord{
			Direction:      "inbound",
			Kind:           "call",
			Slot:           slot,
			ICCIDMasked:    iccidM,
			Channel:        "vowifi",
			Unread:         true,
			DeliveryStatus: "delivered",
			Peer:           caller,
			Text:           fmt.Sprintf("VoWiFi 来电已按策略回绝 (%d)", rejectCode),
			Time:           tsStr,
		})
		m.logEvent("info", fmt.Sprintf("收到 VoWiFi 来电 %s，已返回 %d 拒接", maskedPeer(caller), rejectCode))
		if pushCalls {
			_ = appendEventJSONL(m.opts.EventsPath, PushEventRecord{
				Category:    "call",
				Title:       fmt.Sprintf("[SIM %d VoWiFi 来电提醒] %s", slot, caller),
				Body:        fmt.Sprintf("来电号码: %s\n处理状态: 已自动拒接 (%d)\n时间: %s", caller, rejectCode, tsStr),
				Slot:        slot,
				ICCIDMasked: iccidM,
				Caller:      caller,
			})
		}
		return
	}

	callID := ""
	if ic.Call != nil {
		callID = ic.Call.ID()
	}
	m.callMu.Lock()
	m.currentCall = ic.Call
	m.callMu.Unlock()

	m.mu.Lock()
	m.activeCall = &CallSnapshot{
		CallID:    callID,
		From:      caller,
		Direction: "incoming",
		State:     string(imsvoice.CallStateRinging),
		StartedAt: tsStr,
	}
	m.mu.Unlock()

	_ = appendMessage(m.opts.MessagesPath, MessageRecord{
		Direction:      "inbound",
		Kind:           "call",
		Slot:           slot,
		ICCIDMasked:    iccidM,
		Channel:        "vowifi",
		Unread:         true,
		DeliveryStatus: "delivered",
		Peer:           caller,
		Text:           "VoWiFi 来电振铃中（可在 WebUI 接听或挂断）",
		Time:           tsStr,
	})
	m.logEvent("info", fmt.Sprintf("收到 VoWiFi 来电 %s（振铃等待信令操作）", maskedPeer(caller)))
	if pushCalls {
		_ = appendEventJSONL(m.opts.EventsPath, PushEventRecord{
			Category:    "call",
			Title:       fmt.Sprintf("[SIM %d VoWiFi 来电振铃] %s", slot, caller),
			Body:        fmt.Sprintf("来电号码: %s\n处理状态: 振铃待接听\n时间: %s", caller, tsStr),
			Slot:        slot,
			ICCIDMasked: iccidM,
			Caller:      caller,
		})
	}
}

func (m *DaemonManager) handleCallEvent(ce ims.CallEvent) {
	m.mu.Lock()
	if m.activeCall != nil && (m.activeCall.CallID == "" || m.activeCall.CallID == ce.CallID) {
		m.activeCall.State = string(ce.State)
		if ce.State == imsvoice.CallStateEnded || ce.State == imsvoice.CallStateFailed {
			m.activeCall = nil
		}
	}
	m.mu.Unlock()
	if ce.State == imsvoice.CallStateEnded || ce.State == imsvoice.CallStateFailed {
		m.callMu.Lock()
		if m.currentCall == ce.Call {
			m.currentCall = nil
		}
		m.callMu.Unlock()
	}
	m.writeStatus()
}

func (m *DaemonManager) hangupActiveCall(ctx context.Context) {
	m.callMu.Lock()
	c := m.currentCall
	m.currentCall = nil
	m.callMu.Unlock()
	if c != nil {
		hCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
		_ = c.Hangup(hCtx)
		cancel()
	}
}

func (m *DaemonManager) recordEntitlementResult(res wfcsetup.Result, detail string) {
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
	m.entitlement = &snap
	if res.MSISDN != "" && m.msisdn == "" {
		m.msisdn = res.MSISDN
	}
	m.mu.Unlock()
	m.writeStatus()
}

// Control handlers

func (m *DaemonManager) handleSendSMS(to, text string) map[string]any {
	m.mu.Lock()
	client := m.client
	registered := m.registered
	slot := m.cfg.Slot
	iccidM := m.iccidMasked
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
waitLoop:
	for {
		select {
		case upd, ok := <-sub.Updates:
			if !ok {
				break waitLoop
			}
			switch upd.State {
			case ims.SMSRejectedBySMSC:
				return fail("短信中心拒绝 (RP-ERROR)")
			case ims.SMSDeliveryFailed:
				return fail("短信送达失败")
			// SMSDeliveryCompleted 也可能表示转发未确认，不能单独视为送达。
			case ims.SMSAcceptedBySMSC, ims.SMSDelivered:
				if upd.SegmentIndex >= 0 && upd.SegmentIndex < count {
					acked[upd.SegmentIndex] = true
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
	_ = appendMessage(m.opts.MessagesPath, rec)
	return map[string]any{
		"ok":              1,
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

	reader := newATFIFOReader(m.cfg.Slot)
	logger := imsLogger()
	card, err := usim.New(ctx, reader, logger)
	if err != nil {
		return map[string]any{"ok": 0, "error": fmt.Sprintf("读取 SIM 卡信息失败: %v", err)}
	}
	defer card.Close()

	imei := m.resolveIMEI(ctx)
	httpClient := &http.Client{
		Transport: &http.Transport{
			Proxy:       nil,
			DialContext: m.underlay.DialContext,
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
	m.recordEntitlementResult(res, detail)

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

func (m *DaemonManager) handleCallControl(action, to, digits string) map[string]any {
	action = strings.ToLower(strings.TrimSpace(action))
	m.mu.Lock()
	client := m.client
	registered := m.registered
	m.mu.Unlock()
	if client == nil || !registered {
		return map[string]any{"ok": 0, "error": "当前 ims-go 尚未注册就绪，无法执行通话信令"}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	switch action {
	case "dial":
		target := strings.TrimSpace(to)
		if target == "" {
			return map[string]any{"ok": 0, "error": "请填写被叫号码"}
		}
		call, err := client.Voice().Dial(ctx, imsvoice.DialRequest{To: target})
		if err != nil {
			return map[string]any{"ok": 0, "error": err.Error()}
		}
		nowStr := time.Now().Format("2006-01-02 15:04:05")
		m.callMu.Lock()
		m.currentCall = call
		m.callMu.Unlock()
		m.mu.Lock()
		m.activeCall = &CallSnapshot{
			CallID:    call.ID(),
			To:        target,
			Direction: "outgoing",
			State:     string(imsvoice.CallStateDialing),
			StartedAt: nowStr,
		}
		m.mu.Unlock()
		m.writeStatus()
		return map[string]any{"ok": 1, "call_id": call.ID(), "msg": fmt.Sprintf("已通过 ims-go 发起通话信令至 %s", maskedPeer(target))}

	case "answer":
		m.callMu.Lock()
		c := m.currentCall
		m.callMu.Unlock()
		if c == nil {
			return map[string]any{"ok": 0, "error": "当前没有等待接听的来电"}
		}
		if err := c.Answer(ctx, imsvoice.MediaOffer{}); err != nil {
			return map[string]any{"ok": 0, "error": err.Error()}
		}
		m.mu.Lock()
		if m.activeCall != nil {
			m.activeCall.State = string(imsvoice.CallStateActive)
		}
		m.mu.Unlock()
		m.writeStatus()
		return map[string]any{"ok": 1, "msg": "已接听 VoWiFi 通话（注：当前版本仅含信令通道，浏览器实时音频桥规划于 P3-2b）"}

	case "reject", "hangup":
		m.callMu.Lock()
		c := m.currentCall
		m.currentCall = nil
		m.callMu.Unlock()
		if c == nil {
			m.mu.Lock()
			m.activeCall = nil
			m.mu.Unlock()
			m.writeStatus()
			return map[string]any{"ok": 1, "msg": "当前无活动通话"}
		}
		if err := c.Hangup(ctx); err != nil {
			return map[string]any{"ok": 0, "error": err.Error()}
		}
		m.mu.Lock()
		m.activeCall = nil
		m.mu.Unlock()
		m.writeStatus()
		return map[string]any{"ok": 1, "msg": "已挂断/拒接 VoWiFi 通话"}

	case "dtmf":
		d := strings.TrimSpace(digits)
		if d == "" {
			return map[string]any{"ok": 0, "error": "请填写要发送的 DTMF 按键（如 1#）"}
		}
		m.callMu.Lock()
		c := m.currentCall
		m.callMu.Unlock()
		if c == nil {
			return map[string]any{"ok": 0, "error": "当前无活动通话，无法发送 DTMF"}
		}
		if err := c.SendDTMF(ctx, imsvoice.DTMFRequest{Digits: d}); err != nil {
			return map[string]any{"ok": 0, "error": err.Error()}
		}
		return map[string]any{"ok": 1, "msg": fmt.Sprintf("已发送 DTMF 按键: %s", d)}

	default:
		return map[string]any{"ok": 0, "error": fmt.Sprintf("不支持的通话操作: %s", action)}
	}
}

// Keep reference for compile-time check of imssession.TransactionTimers compatibility.
var _ = imssession.TransactionTimers{}
var _ = io.EOF
