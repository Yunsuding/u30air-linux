package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"os"
	"strings"
	"time"

	"github.com/damonto/ims-go/swu/tunnel"
	usim "github.com/damonto/wwan-go/sim"
	simcard "github.com/damonto/wwan-go/sim/card"
)

func envOr(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func defaultRuntimeConfig() RuntimeConfig {
	return RuntimeConfig{
		VoiceConfig: defaultVoiceConfig(),
		Engine:      "ims-go", Slot: 2, Preset: "vodafone_nl", RouteMode: "auto",
		APN: "ims", EPDGPort: 500, ForceNATT: true, IPFamily: "ipv4", PDNType: "auto", DHGroup: 14,
		IPSec3GPP: "auto", SIPTransport: "udp", DPDInterval: 120,
		NATKeepalive: 25, RegExpires: 3600, SubscribeReg: true,
		RejectCalls: true, RejectCode: 486, PushSMS: true, PushCalls: true, SOCKS5Port: 1080,
	}
}

// One immutable snapshot per daemon start. Each session (including a retry
// after replacing the SIM) starts from the global settings, not the last card.
type sharedSocksAuth struct {
	host string
	port int
	user string
	pass json.RawMessage
}

type startupSettings struct {
	fields     map[string]json.RawMessage
	policies   map[string]json.RawMessage
	profiles   []carrierPreset
	sharedAuth sharedSocksAuth
	multi      bool
}

func readStartupSettings(path string) (*startupSettings, error) {
	raw, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	s := &startupSettings{
		fields:   make(map[string]json.RawMessage),
		profiles: loadPresets(envOr("MU300_VOWIFI_PROFILES_DIR", "/etc/mu300/vowifi-profiles.d")),
	}
	if err == nil {
		if err = json.Unmarshal(raw, &s.fields); err != nil || s.fields == nil {
			return nil, errors.New("VoWiFi 配置不是有效的 JSON 对象")
		}
		if data := s.fields["card_policies"]; data != nil {
			var policies map[string]json.RawMessage
			if err = json.Unmarshal(data, &policies); err != nil {
				return nil, errors.New("VoWiFi 卡策略格式无效")
			}
			s.policies = make(map[string]json.RawMessage, len(policies))
			for key, policy := range policies {
				id := normalizeCacheICCID(key)
				if id == "" {
					continue
				}
				if _, exists := s.policies[id]; exists {
					// Keep conflicts quarantined regardless of map iteration order.
					imsLogger().Warn("VoWiFi 卡策略键规范化后冲突，已拒绝使用该卡策略")
					policy = nil
				}
				s.policies[id] = policy
			}
			delete(s.fields, "card_policies")
		}
		var gHost, gUser, gPass string
		var gPort int
		_ = json.Unmarshal(s.fields["socks5_host"], &gHost)
		_ = json.Unmarshal(s.fields["socks5_port"], &gPort)
		_ = json.Unmarshal(s.fields["socks5_user"], &gUser)
		_ = json.Unmarshal(s.fields["socks5_pass"], &gPass)
		if gPort <= 0 {
			gPort = 1080
		}
		if gPass != "" {
			s.sharedAuth = sharedSocksAuth{
				host: strings.TrimSpace(gHost),
				port: gPort,
				user: gUser,
				pass: s.fields["socks5_pass"],
			}
		}
	}
	return s, nil
}

func (s *startupSettings) selectedFields(iccid string) (map[string]json.RawMessage, error) {
	raw, found := s.policies[normalizeCacheICCID(iccid)]
	if !found {
		return s.fields, nil
	}
	if raw == nil {
		return nil, errors.New("当前 SIM 的 VoWiFi 卡策略键冲突，请检查配置")
	}
	var policy map[string]json.RawMessage
	if json.Unmarshal(raw, &policy) != nil {
		return nil, errors.New("当前 SIM 的 VoWiFi 策略格式无效")
	}
	fields := maps.Clone(s.fields)
	if policy["preset"] != nil && policy["pdn_type"] == nil {
		// A legacy per-card preset inherits its own PDN, not the global template.
		delete(fields, "pdn_type")
	}
	// CARD_POLICY_KEYS from mu300-vowifi. Never pick the slot, passwords or
	// call/recording permissions from a card profile. The sole engine is Go.
	for _, k := range []string{
		"preset", "route_mode", "epdg_host", "ims_domain", "apn", "smsc", "epdg_port", "force_natt",
		"ip_family", "pdn_type", "dh_group", "ipsec_3gpp", "sip_transport", "dpd_interval", "nat_keepalive", "reg_expires",
		"socks5_host", "socks5_port", "socks5_user", "auto_start_on_switch",
	} {
		if v, ok := policy[k]; ok {
			fields[k] = v
		}
	}
	var policyHost, policyUser, policyMode string
	var policyPort int
	_ = json.Unmarshal(fields["socks5_host"], &policyHost)
	_ = json.Unmarshal(fields["socks5_port"], &policyPort)
	_ = json.Unmarshal(fields["socks5_user"], &policyUser)
	_ = json.Unmarshal(fields["route_mode"], &policyMode)
	policyHost = strings.TrimSpace(policyHost)
	policyMode = strings.ToLower(strings.TrimSpace(policyMode))
	if policyPort <= 0 {
		policyPort = 1080
	}
	if s.multi {
		usesSocks := policyHost != "" && (policyMode == "" || policyMode == "auto" || policyMode == "socks5")
		hostOK := s.sharedAuth.host == "" || (strings.EqualFold(s.sharedAuth.host, policyHost) && s.sharedAuth.port == policyPort)
		userOK := s.sharedAuth.user == "" || s.sharedAuth.user == policyUser
		if len(s.sharedAuth.pass) > 0 && usesSocks && hostOK && userOK {
			fields["socks5_pass"] = s.sharedAuth.pass
		}
	} else {
		if (s.sharedAuth.host != "" && policy["socks5_host"] != nil && !strings.EqualFold(s.sharedAuth.host, policyHost)) ||
			(s.sharedAuth.host != "" && policy["socks5_port"] != nil && s.sharedAuth.port != policyPort) ||
			(s.sharedAuth.user != "" && policy["socks5_user"] != nil && s.sharedAuth.user != policyUser) {
			delete(fields, "socks5_pass")
		}
	}
	return fields, nil
}

func (s *startupSettings) resolve(sim simIdentity, opts RunOptions) (RuntimeConfig, string, error) {
	fields, err := s.selectedFields(sim.iccid)
	if err != nil {
		return RuntimeConfig{}, "", err
	}
	var id string
	if raw := fields["preset"]; raw != nil && json.Unmarshal(raw, &id) != nil {
		return RuntimeConfig{}, "", errors.New("VoWiFi 运营商预设格式无效")
	}
	id = strings.ToLower(strings.TrimSpace(id))
	profile := s.profiles[0]
	for _, p := range s.profiles {
		if p.id == id {
			profile = p
			break
		}
	}
	cfg := profile.defaults
	raw, err := json.Marshal(fields)
	if err != nil || json.Unmarshal(raw, &cfg) != nil {
		return RuntimeConfig{}, "", errors.New("VoWiFi 参数格式无效")
	}
	cfg.Engine = "ims-go"
	cfg.Preset = profile.id
	cfg.PDNType = normalizePDNType(cfg.PDNType)
	if cfg.Slot != 1 && cfg.Slot != 2 {
		cfg.Slot = 2
	}
	if cfg.RejectCode < 400 || cfg.RejectCode > 699 {
		cfg.RejectCode = 486
	}
	host, domain := plmnDomains(sim.mcc, sim.mnc)
	domain = cmp.Or(sim.homeDomain, domain)
	if profile.id == "auto" && host != "" {
		if matched, ok := matchPreset(s.profiles, sim); ok {
			// The UI serializes the complete auto template. A value still at
			// its template default must not suppress a carrier-specific one.
			inheritAuto(&cfg, profile.defaults, matched.defaults)
			profile = matched
			host = cmp.Or(profile.defaults.EPDGHost, host)
			domain = cmp.Or(profile.defaults.IMSDomain, domain)
		}
		cfg.EPDGHost, cfg.IMSDomain = host, domain
	}
	// Explicit arguments passed by older launchers always win over JSON.
	cfg.EPDGHost = cmp.Or(opts.EPDGHost, cfg.EPDGHost, profile.defaults.EPDGHost, host)
	cfg.IMSDomain = cmp.Or(opts.IMSDomain, cfg.IMSDomain, profile.defaults.IMSDomain, domain)
	cfg.APN = cmp.Or(opts.APN, cfg.APN, profile.defaults.APN)
	cfg.SIPTransport = cmp.Or(opts.SIPTransport, cfg.SIPTransport, profile.defaults.SIPTransport)
	cfg.SMSC = cmp.Or(opts.SMSC, cfg.SMSC)
	cfg.EPDGPort = cmp.Or(max(0, opts.EPDGPort), cfg.EPDGPort, profile.defaults.EPDGPort)
	cfg.RegExpires = cmp.Or(max(0, opts.RegExpires), cfg.RegExpires, profile.defaults.RegExpires)
	cfg.NATKeepalive = cmp.Or(max(0, opts.NATKeepalive), cfg.NATKeepalive, profile.defaults.NATKeepalive)
	return cfg, cmp.Or(strings.TrimSpace(opts.CarrierName), profile.name), nil
}

func inheritAuto(cfg *RuntimeConfig, base, target RuntimeConfig) {
	if cfg.APN == base.APN {
		cfg.APN = target.APN
	}
	if cfg.DHGroup == base.DHGroup {
		cfg.DHGroup = target.DHGroup
	}
	if cfg.SIPTransport == base.SIPTransport {
		cfg.SIPTransport = target.SIPTransport
	}
	if cfg.EPDGPort == base.EPDGPort {
		cfg.EPDGPort = target.EPDGPort
	}
	if cfg.ForceNATT == base.ForceNATT {
		cfg.ForceNATT = target.ForceNATT
	}
	if cfg.IPFamily == base.IPFamily {
		cfg.IPFamily = target.IPFamily
	}
	if cfg.PDNType == base.PDNType {
		cfg.PDNType = target.PDNType
	}
	if cfg.IPSec3GPP == base.IPSec3GPP {
		cfg.IPSec3GPP = target.IPSec3GPP
	}
	if cfg.DPDInterval == base.DPDInterval {
		cfg.DPDInterval = target.DPDInterval
	}
	if cfg.NATKeepalive == base.NATKeepalive {
		cfg.NATKeepalive = target.NATKeepalive
	}
	if cfg.RegExpires == base.RegExpires {
		cfg.RegExpires = target.RegExpires
	}
}

func sessionUnderlay(cfg RuntimeConfig) *u30Underlay {
	mode := strings.ToLower(strings.TrimSpace(cfg.RouteMode))
	if mode == "" || mode == "auto" {
		mode = "default"
		if strings.TrimSpace(cfg.SOCKS5Host) != "" {
			mode = "socks5"
		}
	}
	u := newUnderlay(mode, cfg.SOCKS5Host, cfg.SOCKS5Port, cfg.SOCKS5User, cfg.SOCKS5Pass)
	switch cfg.IPFamily {
	case "ipv4":
		u.epdgNetwork = "ip4"
	case "ipv6":
		u.epdgNetwork = "ip6"
	}
	return u
}

func (cfg RuntimeConfig) tunnelConfig(hasIMS bool) tunnel.Config {
	port := cfg.EPDGPort
	if port <= 0 || port > 65535 {
		port = tunnel.DefaultIKEPort
	}
	t := tunnel.Config{
		APN:                  cmp.Or(strings.TrimSpace(cfg.APN), "ims"),
		InitialPort:          port,
		NATKeepaliveInterval: time.Duration(max(5, cfg.NATKeepalive)) * time.Second,
	}
	switch normalizePDNType(cfg.PDNType) {
	case "ipv4":
		t.PDNType = tunnel.PDNTypeIPv4
	case "ipv6":
		t.PDNType = tunnel.PDNTypeIPv6
	case "ipv4v6":
		t.PDNType = tunnel.PDNTypeIPv4v6
	}
	// Leave template defaults unset when ims.json provides the operator policy.
	if cfg.DPDInterval > 0 && (!hasIMS || cfg.DPDInterval != 120) {
		t.LivenessTimeout = time.Duration(cfg.DPDInterval) * time.Second
	}
	switch cfg.DHGroup {
	case 2, 5, 14, 15, 16, 19, 20, 21:
		if !hasIMS || cfg.DHGroup != 14 {
			t.DHGroups = []uint16{uint16(cfg.DHGroup)}
		}
	}
	return t
}

func newDaemonManager(opts RunOptions) (*DaemonManager, error) {
	settings, err := readStartupSettings(opts.ConfigPath)
	if err != nil {
		return nil, err
	}
	m := &DaemonManager{
		opts: opts, startup: settings, state: "starting",
		startedAt: time.Now().Format("2006-01-02 15:04:05"),
		reregCh:   make(chan struct{}, 1),
	}
	if err := m.applySessionIdentity(simIdentity{}); err != nil {
		return nil, err
	}
	if err := m.configureLines(); err != nil {
		return nil, err
	}
	return m, nil
}

func (m *DaemonManager) applySessionIdentity(sim simIdentity) error {
	if m.lineICCID != "" && sim.iccid != m.lineICCID {
		return errors.New("副卡与待机号码不匹配")
	}
	cfg, carrier, err := m.startup.resolve(sim, m.opts)
	if err != nil {
		return err
	}
	underlay := sessionUnderlay(cfg)
	m.mu.Lock()
	// Even two different SIMs can have the same masked ICCID. Clear all
	// session-specific identity data before publishing the new card.
	m.sessionID++
	m.setRegisteredLocked(false)
	m.entitlement = nil
	m.innerIP4, m.innerIP6, m.pcscfIP, m.epdgIP = "", "", "", ""
	cid := normalizeCacheICCID(sim.iccid)
	m.cfg, m.carrier, m.iccidMasked = cfg, carrier, maskICCID(cid)
	if m.group == nil {
		m.lineID = ""
		if len(cid) >= 15 && len(cid) <= 22 {
			m.lineID = profileID(cid)
		}
	}
	m.routeMode, m.underlay = underlay.routeMode, underlay
	m.epdgHost, m.epdgPort = cfg.EPDGHost, cfg.EPDGPort
	m.mu.Unlock()
	return nil
}

func cardIdentity(card *usim.Card) simIdentity {
	gid := card.GID1()
	for strings.HasSuffix(gid, "FF") {
		gid = strings.TrimSuffix(gid, "FF")
	}
	return simIdentity{
		iccid: normalizeCacheICCID(card.ICCID()), mcc: card.MCC(), mnc: card.MNC(), spn: card.SPN(),
		gid1: gid, homeDomain: card.HomeDomain(),
	}
}

func blankSIM(iccid, imsi string) bool {
	repeated := func(v string) bool { return len(v) > 0 && strings.Trim(v, v[:1]) == "" }
	return iccid == "" || imsi == "" || (len(iccid) >= 16 && repeated(iccid[2:])) ||
		(len(imsi) >= 10 && repeated(imsi)) || imsi == "001010123456063" || imsi == "001010000000001"
}

func (m *DaemonManager) prepareSessionConfig(ctx context.Context, reader simcard.Reader) error {
	// Bound the whole SIM discovery sequence independently of client.Connect.
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	inv, _ := reader.(simCacheInvalidator)
	card, err := usim.New(ctx, reader, imsLogger())
	if err != nil {
		if inv != nil {
			inv.invalidateSIMCache(true)
		}
		return errors.New("读取 SIM 卡资料失败，等待重试")
	}
	defer card.Close()
	if err := ctx.Err(); err != nil {
		if inv != nil {
			inv.invalidateSIMCache(true)
		}
		return err
	}
	id := cardIdentity(card)
	if blankSIM(id.iccid, card.IMSI()) {
		if inv != nil {
			inv.invalidateSIMCache(true)
		}
		return errors.New("SIM 尚未启用有效号码，等待重试")
	}
	if m.lineICCID != "" && m.lineICCID != id.iccid {
		if inv != nil {
			inv.invalidateSIMCache(true)
		}
		return errors.New("副卡与待机号码不匹配")
	}
	if setter, ok := reader.(simExpectedBinder); ok {
		setter.setExpectedICCID(id.iccid)
	}
	return m.applySessionIdentity(id)
}
