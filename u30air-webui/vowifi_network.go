package main

import "strings"

const voLebara = "lebara_uk"

func voShowTemplate(cfg M) {
	if cfg["preset"] == "auto" && cfg["preset_template"] == voLebara {
		cfg["preset"] = voLebara
	}
	delete(cfg, "preset_template")
}

// sim_check reads EF_AD and IMSI for the currently selected profile. Neither a
// carrier name nor a previous registration is proof of the SIM's current PLMN.
func voNetworkIdentity(r M) {
	delete(r, "network_identity")
	if !truth(r["ok"]) || truth(r["blank_seed"]) {
		return
	}
	switch {
	case r["mcc"] == "234" && r["mnc"] == "87":
		r["network_identity"] = "23487"
	case r["mcc"] == "204" && r["mnc"] == "04":
		r["network_identity"] = "20404"
	}
}

// TS 24.302 defines private Notify 8192 (PDN_CONNECTION_REJECTION) and 9003
// (AUTHORIZATION_REJECTED). Some gateways include a child-SA SPI. Preserve the
// IKE parser's refusal, while surfacing actionable hints for both rejections.
func voAuthorizationHint(row M) {
	raw := strings.ToLower(str(row["last_error"]))
	if truth(row["registered"]) {
		return
	}
	const (
		auth9003Suffix = "parsing notify: notify payload with spi requires existing child sa notify type, got 9003"
		pdn8192Suffix  = "parsing notify: notify payload with spi requires existing child sa notify type, got 8192"
	)
	hasFinal := strings.Contains(raw, "opening final ike_auth response:")
	switch {
	case hasFinal && strings.HasSuffix(raw, auth9003Suffix):
		if reg, ok := row["registration"].(M); ok {
			reg["failure_kind"] = "authorization"
		}
		row["last_error"] = "运营商网关返回 9003，拒绝 Wi-Fi Calling 授权。请确认号码已开通及运营商的使用条件。"
	case (hasFinal && strings.HasSuffix(raw, pdn8192Suffix)) ||
		strings.Contains(raw, "pdn_connection_rejection") ||
		strings.Contains(raw, "pdn connection rejected"):
		if reg, ok := row["registration"].(M); ok {
			reg["failure_kind"] = "pdn_rejected"
		}
		row["last_error"] = "运营商网关返回 8192 (PDN_CONNECTION_REJECTION)：SIM 鉴权已通过，但被拒绝建立 IMS PDN。若刚激活或新启用号码，请等待 24~48 小时生效、核对套餐/余额或出口网络。"
	}
}

func voNetworkHints(st M) {
	voAuthorizationHint(st)
	delete(st, "network_hint")
	if lines := arr(st["lines"]); len(lines) > 0 {
		// The aggregate is copied from a line. Do not attribute that line's
		// endpoint to all registered numbers.
		for _, row := range lines {
			voAuthorizationHint(obj(row))
			voGatewayHint(obj(row))
		}
		return
	}
	voGatewayHint(st)
}

func voGatewayHint(row M) {
	delete(row, "network_hint")
	if num(row["pid"], 0) <= 0 || row["preset"] != "auto" || row["state"] == "stopped" {
		return
	}
	switch strings.ToLower(str(row["epdg_host"])) {
	case "epdg.epc.mnc087.mcc234.pub.3gppnetwork.org":
		row["network_hint"] = "23487"
	case "epdg.epc.mnc004.mcc204.pub.3gppnetwork.org":
		row["network_hint"] = "20404"
	}
}
