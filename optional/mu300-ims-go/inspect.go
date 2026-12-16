package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	usim "github.com/damonto/wwan-go/sim"
	simcard "github.com/damonto/wwan-go/sim/card"
)

// inspect is a one-shot, private JSON interface used while the IMS daemon is
// stopped as well as during normal operation. No SIM authentication or login.
type inspection struct {
	Action       string
	Slot         int
	ForPolicy    bool
	Host, Family string
	Modes        []string
	Ports        []int
	Group        int
	Timeout      float64
}

func cmdInspect() int {
	var in inspection
	out := map[string]any{"ok": 0, "error": "诊断请求无效"}
	if json.NewDecoder(io.LimitReader(os.Stdin, 8192)).Decode(&in) == nil {
		switch in.Action {
		case "describe":
			out = describeEngine()
		case "sim_check":
			out = inspectSIM(in)
		case "probe":
			out = probeCarrier(in)
		}
	}
	if json.NewEncoder(os.Stdout).Encode(out) != nil {
		return 1
	}
	return 0
}

func describeEngine() map[string]any {
	out := engineInfo()
	var items []map[string]any
	for _, p := range loadPresets(envOr("MU300_VOWIFI_PROFILES_DIR", "/etc/mu300/vowifi-profiles.d")) {
		cfg := p.defaults
		items = append(items, map[string]any{
			"id": p.id, "name": p.name, "mcc": p.mcc, "mnc": p.mnc, "mnc_len": len(p.mnc), "external": p.external,
			"epdg_host": cfg.EPDGHost, "ims_domain": cfg.IMSDomain, "apn": cfg.APN, "epdg_port": cfg.EPDGPort, "force_natt": cfg.ForceNATT,
			"ip_family": cfg.IPFamily, "pdn_type": cfg.PDNType, "dh_group": cfg.DHGroup, "ipsec_3gpp": cfg.IPSec3GPP, "sip_transport": cfg.SIPTransport,
			"dpd_interval": cfg.DPDInterval, "nat_keepalive": cfg.NATKeepalive, "reg_expires": cfg.RegExpires,
		})
	}
	out["presets"] = items
	return out
}

type inspector struct {
	simcard.Reader
	usimAID, isimAID string
}

func (r *inspector) ListApplications(ctx context.Context) ([]simcard.Application, error) {
	apps, err := r.Reader.ListApplications(ctx)
	for _, a := range apps {
		id := fmt.Sprintf("%X", a.AID)
		if strings.HasPrefix(id, "A0000000871002") {
			r.usimAID = id
		}
		if strings.HasPrefix(id, "A0000000871004") {
			r.isimAID = id
		}
	}
	return apps, err
}

func inspectSIM(in inspection) map[string]any {
	if in.Slot != 1 && in.Slot != 2 {
		return map[string]any{"ok": 0, "error": "卡槽无效"}
	}
	active := activeSimSlotNum()
	if err := checkATSlot(in.Slot, active, false); err != nil {
		return map[string]any{"ok": 0, "error": err.Error(), "active_data_slot": active}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 24*time.Second)
	defer cancel()
	r := &inspector{Reader: newATFIFOReader(in.Slot)}
	c, err := usim.New(ctx, r, imsLogger())
	if err != nil {
		return map[string]any{"ok": 0, "error": "读取副卡资料失败，请确认卡片已启用并重试"}
	}
	defer c.Close()
	epdg, domain := plmnDomains(c.MCC(), c.MNC())
	masked := ""
	if id := c.IMSI(); len(id) >= 10 {
		masked = id[:5] + "••••••" + id[len(id)-4:]
	}
	blank := blankSIM(c.ICCID(), c.IMSI())
	out := map[string]any{"ok": 1, "slot": in.Slot, "active_data_slot": active, "usim_aid": r.usimAID, "isim_aid": r.isimAID,
		"iccid_masked": maskICCID(c.ICCID()), "imsi_masked": masked, "mcc": c.MCC(), "mnc": c.MNC(), "epdg_fqdn": epdg, "ims_domain": domain,
		"blank_seed": blank, "ready_for_vowifi": !blank, "reason": "已读取副卡资料"}
	if blank {
		out["reason"] = "请先启用有效的卡片号码"
	}
	if in.ForPolicy && !blank {
		out["iccid"] = c.ICCID()
	}
	return out
}
