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

func voNetworkHints(st M) {
	delete(st, "network_hint")
	if lines := arr(st["lines"]); len(lines) > 0 {
		// The aggregate is copied from a line. Do not attribute that line's
		// endpoint to all registered numbers.
		for _, row := range lines {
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
