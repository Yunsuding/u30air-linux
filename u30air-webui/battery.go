package main

import (
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const supplyDir = "/sys/class/power_supply/"
const regPath = supplyDir + "bq2560x_charger/device/registers"
const drainDisabled = "/etc/mu300/hiz-drain-disabled"

var batteryCache snapshot
var thermalLast = M{}

func writeKnob(path string, v any) error {
	f, e := os.OpenFile(pathFor(path), os.O_WRONLY|os.O_TRUNC, 0)
	if e != nil {
		return e
	}
	_, e = fmt.Fprintln(f, v)
	if err := f.Close(); e == nil {
		e = err
	}
	return e
}
func checkedRegs() (map[int]int, error) {
	raw, _, _ := strings.Cut(readText(regPath), "SLAVE Reg:")
	r := map[int]int{}
	for _, m := range regexp.MustCompile(`(?im)^Reg\[([0-9a-f]{2})\] = 0x([0-9a-f]{2})$`).FindAllStringSubmatch(raw, -1) {
		i, _ := strconv.ParseInt(m[1], 16, 32)
		v, _ := strconv.ParseInt(m[2], 16, 32)
		r[int(i)] = int(v)
	}
	for _, idx := range []int{0, 1, 5, 11} {
		if _, ok := r[idx]; !ok || r[11]>>3&15 != 2 {
			return r, errors.New("unrecognized primary charger")
		}
	}
	return r, nil
}
func powerConfig() M {
	cfg := M{"PROFILE": "auto", "CHARGE_TO": 100, "RESUME_AT": 0, "SAVER_BELOW": 20, "CHARGE_PAUSE": 0, "FULL_ONCE": 0, "POWER_ON_CHARGER": 0,
		"plugged_WIFI_IDLE": 0, "battery_WIFI_IDLE": 10, "saver_WIFI_IDLE": 5, "plugged_CPU": "full", "battery_CPU": "full", "saver_CPU": "eco",
		"plugged_RADIO_IDLE": "keep", "battery_RADIO_IDLE": "off", "saver_RADIO_IDLE": "off", "plugged_LEDS_IDLE": "on", "battery_LEDS_IDLE": "off", "saver_LEDS_IDLE": "off"}
	for _, line := range strings.Split(readText("/etc/mu300/power.conf"), "\n") {
		k, v, _ := strings.Cut(line, "=")
		switch cfg[k].(type) {
		case int:
			limit := 1
			switch k {
			case "CHARGE_TO", "SAVER_BELOW":
				limit = 100
			case "RESUME_AT":
				limit = 99
			}
			if strings.HasSuffix(k, "_WIFI_IDLE") {
				limit = 9999
			}
			if n := num(v, -1); n >= 0 && n <= limit && str(n) == v {
				cfg[k] = n
			}
		case string:
			if k == "PROFILE" && (v == "auto" || v == "plugged" || v == "battery" || v == "saver") || strings.HasSuffix(k, "_CPU") && (v == "eco" || v == "full") || strings.HasSuffix(k, "_LEDS_IDLE") && (v == "on" || v == "off") || strings.HasSuffix(k, "_RADIO_IDLE") && (v == "keep" || v == "lte" || v == "off") {
				cfg[k] = v
			}
		}
	}
	return cfg
}
func thermal(bat any) M {
	zones := map[string]float64{}
	paths, _ := filepath.Glob(pathFor("/sys/class/thermal/thermal_zone*"))
	for _, p := range paths {
		t := num(readText(filepath.Join(p, "temp")), 0)
		if t >= 5000 && t <= 125000 {
			zones[readText(filepath.Join(p, "type"))] = math.Round(float64(t)/100) / 10
		}
	}
	now := time.Now().Unix()
	data := M{"sampled_at": now}
	var sensors []M
	peak := 0.
	for _, s := range [][4]string{
		{"soc", "SoC 核心总温", "Unisoc T760 Die", "soc big7mid4"}, {"cpu_big", "CPU 大核集群", "Cortex-A76", "big7 mid6 mid5 mid4 apcpu1"}, {"cpu_lit", "CPU 小核集群", "Cortex-A55", "lit0 lit1 lit2 lit3 apcpu0"},
		{"modem", "5G NR 基带", "NR / LTE", "nr nr0 nr1 lte"}, {"pa", "5G 射频功放", "RF Power Amplifier", "pa"}, {"battery", "内置锂电池", "电芯", ""}, {"charger", "充电管理芯片", "TI BQ2560X / SC2730", "chg"}, {"board", "主板环境温度", "PCB Board Sensor", "board"}, {"gpu", "GPU", "GPU", "gpu mm"}} {
		k := s[0]
		var value, source any
		high := 0.
		for _, zone := range strings.Fields(s[3]) {
			z := zone + "-thmzone"
			if v := zones[z]; v > high {
				high, value, source = v, v, z
			}
		}
		if k == "battery" && bat != nil {
			value, source = bat, "power_supply"
			switch v := bat.(type) {
			case float64:
				if v > 0 {
					high = max(high, v)
				}
			case int:
				if v > 0 {
					high = max(high, float64(v))
				}
			}
		}
		data[k] = value
		if k == "gpu" {
			continue
		}
		peak = max(peak, high)
		if value != nil {
			thermalLast[k] = now
		}
		sensors = append(sensors, M{"id": k, "name": s[1], "sub": s[2], "temp": value, "source": source, "last_valid_at": thermalLast[k]})
	}
	level, label := "unknown", "未知"
	if peak > 0 {
		data["max_temp"] = peak
		switch {
		case peak < 43:
			level, label = "cool", "清凉"
		case peak < 55:
			level, label = "normal", "良好"
		case peak < 68:
			level, label = "warm", "偏热"
		default:
			level, label = "hot", "高温预警"
		}
	} else {
		data["max_temp"] = nil
	}
	data["sensors"] = sensors
	data["level"] = level
	data["level_text"] = label
	return data
}
func battery(force bool) M {
	if force {
		batteryCache.clear()
	}
	return batteryCache.get(8*time.Second, func(int) M {
		var plugged any
		for _, name := range []string{"ac", "usb", "bq2560x_charger"} {
			online := readText(supplyDir + name + "/online")
			if online == "1" {
				plugged = true
				break
			}
			if online == "0" {
				plugged = false
			}
		}
		conf := powerConfig()
		limit := num(conf["CHARGE_TO"], 100)
		resume := num(conf["RESUME_AT"], 0)
		if resume <= 0 || resume >= limit {
			resume = max(0, limit-5)
		}
		raw := firstNonempty(readText(supplyDir+"bq2560x_charger/status"), "Unknown")
		b := M{"plugged": plugged, "raw_charger": raw, "full_once": truth(conf["FULL_ONCE"]), "charge_limit": limit, "resume_below": resume, "saver_below": conf["SAVER_BELOW"], "manual_pause": truth(conf["CHARGE_PAUSE"]), "auto_drain_enabled": !filePresent(drainDisabled)}
		for k, file := range map[string]string{"capacity": "capacity", "voltage_v": "voltage_now", "current_ma": "current_now", "charge_full_mah": "charge_full", "charge_design_mah": "charge_full_design", "temperature_c": "temp"} {
			s := readText(supplyDir + "battery/" + file)
			if file == "temp" && s == "" {
				s = readText(supplyDir + "sc27xx-fgu/temp")
			}
			n, e := strconv.Atoi(s)
			if e != nil {
				b[k] = nil
				continue
			}
			switch k {
			case "capacity":
				b[k] = n
			case "temperature_c":
				if n >= -400 && n <= 1000 {
					b[k] = float64(n) / 10
				}
			case "voltage_v":
				b[k] = math.Round(float64(n)/10000) / 100
			default:
				b[k] = n / 1000
			}
		}
		if full, design := num(b["charge_full_mah"], 0), num(b["charge_design_mah"], 0); full > 0 && design > 0 {
			b["soh_pct"] = min(105., math.Round(float64(full)*1000/float64(design))/10)
		}
		ma := num(b["current_ma"], 0)
		if volts, ok := b["voltage_v"].(float64); ok && b["current_ma"] != nil {
			b["power_mw"] = math.Round(volts * float64(ma))
		}
		regs, e := checkedRegs()
		enabled := chargeObserve()
		b["hiz_active"] = nil
		b["switch_enabled"] = nil
		verified := false
		if e == nil {
			hiz := regs[0]&128 != 0
			b["hiz_active"] = hiz
			b["input_limit_ma"] = 100 + 100*(regs[0]&31)
			if hiz {
				b["input_limit_ma"] = 0
			}
			if value, ok := regs[2]; ok {
				b["charge_current_limit_ma"] = 60 * (value & 63)
			}
			verified = enabled >= 0 && enabled == regs[1]>>4&1
			if verified {
				b["switch_enabled"] = enabled == 1
			}
		}
		reason := readText("/run/mu300/power/charge-off")
		state, label := "unknown", "充电状态未知"
		detail := "硬件开关未核实"
		if verified {
			detail = fmt.Sprintf("硬件开关已核实，上限 %d%%，低于 %d%% 恢复", limit, resume)
		}
		switch {
		case plugged == false:
			state, label = "discharging", "电池供电"
		case plugged == true && verified && enabled == 0:
			if truth(b["hiz_active"]) {
				state, label = "draining", "免拔线放电回落"
			} else {
				state, label = "paused", firstNonempty(map[string]string{"temp": "温度保护暂停", "manual": "手动暂停", "limit": "限充暂停"}[reason], "充电已关闭")
			}
		case plugged == true && verified:
			switch {
			case strings.EqualFold(raw, "full"):
				state, label = "full", "已充满"
			case strings.EqualFold(raw, "charging") || ma > 20:
				state, label = "charging", "充电中"
			default:
				state, label = "enabled", "充电已允许"
			}
		}
		b["pause_reason"] = reason
		b["control_verified"] = verified
		b["charging"] = state == "charging"
		b["state"] = state
		b["status_text"] = label
		b["detail_text"] = detail
		b["thermal"] = thermal(b["temperature_c"])
		b["temp_c"] = b["temperature_c"]
		return b
	})
}
