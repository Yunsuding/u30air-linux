package main

import (
	"context"
	"fmt"
	"maps"
	"net"
	"net/netip"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

func init()                        { registerBackend("monitor", monitorAPI, monitorStart) }
func filePresent(path string) bool { _, e := os.Stat(pathFor(path)); return e == nil }
func firstNonempty(args ...any) string {
	for _, x := range args {
		if s := str(x); s != "" {
			return s
		}
	}
	return ""
}

type snapshot struct {
	mu    sync.Mutex
	at    time.Time
	slot  int
	value M
}

func (s *snapshot) clear() { s.mu.Lock(); s.at = time.Time{}; s.mu.Unlock() }
func (s *snapshot) get(ttl time.Duration, refresh func(int) M) M {
	s.mu.Lock()
	defer s.mu.Unlock()
	slot := activeSlot()
	if slot != s.slot || time.Since(s.at) >= ttl || s.value == nil {
		v := refresh(slot)
		if ok, present := v["ok"]; present && !truth(ok) {
			return v
		}
		s.slot, s.at, s.value = slot, time.Now(), v
	}
	return maps.Clone(s.value)
}

var home, signalCache, carrierCache, tailCache snapshot

// The 5 s overview and 1.5 s chart must not reset each other's baseline.
var rate, overviewRate trafficRate

type trafficRate struct {
	sync.Mutex
	dev    string
	rx, tx int
	at     time.Time
}

func (rate *trafficRate) sample() M {
	rate.Lock()
	defer rate.Unlock()
	slot := activeSlot()
	dev := simInterface(slot)
	all := map[string][]string{}
	for _, line := range strings.Split(readText("/proc/net/dev"), "\n") {
		if k, v, ok := strings.Cut(line, ":"); ok {
			all[strings.TrimSpace(k)] = strings.Fields(v)
		}
	}
	now := time.Now()
	var rx, tx int
	var down, up float64
	for _, name := range []string{dev, "sipa_eth0", "sipa_eth8"} {
		f := all[name]
		if len(f) < 9 {
			continue
		}
		dev = name
		rx, tx = num(f[0], 0), num(f[8], 0)
		if dev == rate.dev && rate.rx > 0 && rx >= rate.rx && tx >= rate.tx {
			dt := max(.2, now.Sub(rate.at).Seconds())
			down, up = float64(rx-rate.rx)/dt, float64(tx-rate.tx)/dt
		}
		break
	}
	rate.dev, rate.rx, rate.tx, rate.at = dev, rx, tx, now
	return M{"ok": 1, "iface": dev, "sim_slot": slot, "rx_rate": down, "tx_rate": up, "rx_bytes": rx, "tx_bytes": tx}
}

var pub struct {
	sync.Mutex
	ip      string
	slot    int
	at      time.Time
	busy    bool
	enabled bool
}

func publicAddress(slot int) string {
	pub.Lock()
	defer pub.Unlock()
	if slot <= 0 {
		return ""
	}
	if pub.slot != slot {
		pub.ip = ""
		pub.at = time.Time{}
		pub.slot = slot
	}
	if pub.enabled && !pub.busy && time.Since(pub.at) > 5*time.Minute {
		pub.busy = true
		go func() {
			ip := ""
			for _, url := range []string{"https://api.ipify.org", "https://myip.ipip.net"} {
				out, err := runCmd(4*time.Second, "curl", "-fsS", "--max-time", "3", "--max-filesize", "4096", "-4", "--interface", simInterface(slot), url)
				if err != nil {
					continue
				}
				s := regexp.MustCompile(`\b(?:\d{1,3}\.){3}\d{1,3}\b`).FindString(out)
				if a, e := netip.ParseAddr(s); e == nil && a.IsGlobalUnicast() && !a.IsPrivate() && !netip.MustParsePrefix("100.64.0.0/10").Contains(a) {
					ip = s
					break
				}
			}
			pub.Lock()
			defer pub.Unlock()
			pub.busy = false
			if pub.slot == slot && activeSlot() == slot {
				pub.at = time.Now()
				pub.ip = ip
				if ip == "" {
					pub.at = pub.at.Add(-4 * time.Minute)
				}
			}
		}()
	}
	return pub.ip
}
func cellIP() M {
	slot := activeSlot()
	dev := simInterface(slot)
	info := M{"sim_slot": slot, "iface": dev, "ipv4": "", "ipv6": "", "public_ipv4": publicAddress(slot)}
	names := []string{"sipa_eth0", "sipa_eth8", "sipa_eth1", "br-lan"}
	if slot == 2 {
		names[0], names[1] = names[1], names[0]
	}
	for _, name := range names {
		if info["ipv4"] != "" && info["ipv6"] != "" {
			break
		}
		nic, e := net.InterfaceByName(name)
		if e != nil {
			continue
		}
		addrs, _ := nic.Addrs()
		for _, a := range addrs {
			p, e := netip.ParsePrefix(a.String())
			if e != nil || !p.Addr().IsGlobalUnicast() {
				continue
			}
			if p.Addr().Is4() && info["ipv4"] == "" && name != "br-lan" {
				info["ipv4"] = p.Addr().String()
				info["iface"] = name
			}
			if p.Addr().Is6() && !p.Addr().IsPrivate() && info["ipv6"] == "" {
				info["ipv6"] = p.Addr().String()
			}
		}
	}
	return info
}
func monitorAT(slot int, cmd string) string {
	if slot < 1 || slot != activeSlot() || filePresent("/run/mu300/sim-switching") {
		return ""
	}
	return str(callBackend("sim", "_at_read", M{"slot": slot, "cmd": cmd})["text"])
}
func atFields(out, tag string) []string {
	for _, l := range strings.Split(out, "\n") {
		if v, ok := strings.CutPrefix(strings.TrimSpace(l), tag+":"); ok {
			return strings.Split(strings.TrimSpace(v), ",")
		}
	}
	return nil
}
func speedText(v int) string {
	if v >= 1000000 {
		if v%1000000 == 0 {
			return str(v/1000000) + " Gbps"
		}
		return fmt.Sprintf("%.1f Gbps", float64(v)/1e6)
	}
	if v >= 1000 {
		return fmt.Sprintf("%.0f Mbps", float64(v)/1000)
	}
	return str(v) + " kbps"
}
func carrierData(slot int) M {
	data := M{"sim_slot": slot, "iface": simInterface(slot)}
	for _, tag := range []string{"+C5GQOSRDP", "+CGEQOSRDP"} {
		a := atFields(monitorAT(slot, "AT"+tag+"=1"), tag)
		if len(a) >= 8 {
			data["qci"] = num(a[1], 0)
			for i, k := range []string{"dl", "ul"} {
				n := num(a[6+i], 0)
				data[k+"_kbps"] = n
				data[k+"_rate_str"] = speedText(n)
			}
			break
		}
	}
	if a := atFields(monitorAT(slot, "AT+COPS?"), "+COPS"); len(a) >= 3 {
		op := strings.Trim(a[2], "\" ")
		name := op
		switch op {
		case "46000", "46002", "46007", "46008":
			name = "中国移动"
		case "46001", "46006", "46009":
			name = "中国联通"
		case "46011", "46003", "46005":
			name = "中国电信"
		case "46015":
			name = "中国广电"
		}
		data["operator"] = op
		data["operator_name"] = name
		if len(a) > 3 {
			data["rat"] = map[string]string{"7": "4G LTE", "13": "5G NSA", "11": "5G SA", "12": "5G SA"}[strings.TrimSpace(a[3])]
		}
	}
	return data
}
func readQoS(slot int) M {
	if slot == 0 || filePresent("/run/mu300/sim-switching") {
		return M{"sim_slot": slot, "connected": false}
	}
	f := atFields(monitorAT(slot, "AT+CESQ"), "+CESQ")
	data := carrierCache.get(300*time.Second, carrierData)
	for _, spec := range []struct {
		key           string
		idx           int
		offset, scale float64
	}{{"rsrp", 5, -140, 1}, {"rsrq", 4, -19.5, .5}, {"rsrp", 7, -156, 1}, {"rsrq", 6, -43, .5}, {"sinr", 8, -23, .5}} {
		if len(f) > spec.idx {
			if n := num(f[spec.idx], 255); n >= 0 && n < 255 {
				data[spec.key] = spec.offset + float64(n)*spec.scale
			}
		}
	}
	data["connected"] = data["rsrp"] != nil
	locks := readJSON("/var/run/unisoc-modem/lock.json")
	tech, prefix := "nr", "n"
	if data["rat"] == "4G LTE" {
		tech, prefix = "lte", "B"
	}
	reg, serving := obj(locks[tech]), obj(locks["serving"])
	band := firstNonempty(reg["band"], serving[tech+"_band"], serving["band"], reg["locked"])
	if band != "" && !strings.Contains(band, ",") {
		data["band"] = prefix + strings.TrimLeft(band, "nNbB")
	}
	return data
}

const overviewTTL = 4500 * time.Millisecond

// Only the built-in panel opts in. Reuse slow-changing host and filesystem
// facts for up to 30 s. Never carry an old signal, address or battery forward.
func panelOverview(slot int) M {
	home.mu.Lock()
	age := time.Since(home.at)
	base := home.value
	valid := slot >= 1 && slot <= 2 && home.slot == slot && age < 30*time.Second
	home.mu.Unlock()
	if !valid || base == nil || filePresent("/run/mu300/sim-switching") {
		return nil
	}
	up, _, _ := strings.Cut(readText("/proc/uptime"), ".")
	uptime := num(up, -1)
	total, avail := memoryKB()
	if uptime < 0 || total <= 0 || avail < 0 || avail > total {
		return nil
	}
	memory := M{"total_kb": total, "avail_kb": avail}
	if age < overviewTTL {
		// A second client can refresh the full snapshot just before this
		// poll. Never let that reset the displayed uptime to an older sample.
		v := maps.Clone(base)
		v["uptime"], v["memory"] = uptime, memory
		return v
	}
	raw := simLiveTraffic(false)
	tr := obj(raw["traffic"])
	if !truth(raw["ok"]) || tr["device"] != simInterface(slot) ||
		len(obj(tr["today"])) == 0 || len(obj(tr["cycle"])) == 0 || len(obj(tr["cap"])) == 0 {
		return nil
	}
	if activeSlot() != slot || filePresent("/run/mu300/sim-switching") {
		return nil
	}
	v := M{"ok": 1, "uptime": uptime, "memory": memory,
		"traffic": M{"today": tr["today"], "cycle": tr["cycle"], "cap": tr["cap"]}}
	for _, key := range []string{"device", "hostname", "kernel", "storage", "release", "lan_ip", "mgmt_ip", "tailscale_ip"} {
		if val, ok := base[key]; ok {
			v[key] = val
		}
	}
	return v
}

func overview(q M) M {
	q = maps.Clone(q)
	force := truth(q["force"])
	delete(q, "force")
	panel := q["panel"] == true
	if panel {
		delete(q, "panel")
	}
	if force {
		home.clear()
	}
	var v M
	if len(q) > 0 {
		v = muAPI("overview", q)
	} else {
		if panel && !force {
			v = panelOverview(activeSlot())
		}
		if v == nil {
			v = home.get(overviewTTL, func(int) M { return muAPI("overview", nil) })
		}
	}
	if !truth(v["ok"]) {
		return v
	}
	v["panel_version"] = panelVersion
	v["system_version"] = firstNonempty(readText("/etc/mu300/image-version"), readText("/etc/mu300/release"), "unknown")
	v["realtime"] = overviewRate.sample()
	v["active_sim_slot"] = activeSlot()
	v["cellular_qos"] = signalCache.get(12*time.Second, readQoS)
	v["tailscale"] = tailCache.get(30*time.Second, func(int) M { return callBackend("vpn", "tailscale.status", M{}) })
	bat := obj(callBackend("power", "/api/battery", M{})["data"])
	v["battery_details"] = bat
	v["thermal_details"] = bat["thermal"]
	v["wifi_clients_count"] = callBackend("vpn", "lan.count", M{})["count"]
	ip := cellIP()
	v["cellular_ip"] = ip
	data := maps.Clone(obj(v["data"]))
	attachIP(data, ip)
	v["data"] = data
	return v
}
func cellHealth() M {
	slot := activeSlot()
	if slot == 0 {
		return failure("未确认当前数据卡")
	}
	q := signalCache.get(12*time.Second, readQoS)
	ip := cellIP()
	steps := []M{}
	score := 0
	add := func(id, title, detail string, ok, warn bool) {
		status := "error"
		if ok {
			status = "ok"
			score++
		} else if warn {
			status = "warn"
		}
		steps = append(steps, M{"id": id, "title": title, "status": status, "summary": detail})
	}
	pin := atFields(monitorAT(slot, "AT+CPIN?"), "+CPIN")
	ready := len(pin) > 0 && pin[0] == "READY"
	add("sim", "1. SIM 触点与鉴权", fmt.Sprintf("SIM %d %s", slot, strings.Join(pin, " ")), ready, false)
	registered := false
	roaming := false
	for _, tag := range []string{"+C5GREG", "+CEREG"} {
		if f := atFields(monitorAT(slot, "AT"+tag+"?"), tag); len(f) > 1 {
			registered = registered || f[1] == "1" || f[1] == "5"
			roaming = roaming || f[1] == "5"
		}
	}
	reg := "未驻网"
	if registered {
		reg = firstNonempty(q["operator_name"], "已驻网") + " " + str(q["rat"]) + " " + str(q["band"])
		if roaming {
			reg += " 漫游"
		}
	}
	add("reg", "2. 运营商驻网", reg, registered, false)
	addr := strings.TrimSpace(str(ip["ipv4"]) + " " + str(ip["ipv6"]))
	add("data", "3. 数据承载与双栈", firstNonempty(addr, "无地址"), addr != "", filePresent("/run/mu300/wan-user-down"))
	ims := strings.Contains(monitorAT(slot, "AT+CAVIMS?"), "+CAVIMS: 1")
	add("ims", "4. IMS 短信/语音域", map[bool]string{true: "IMS 已激活", false: "IMS 未激活"}[ims], ims, true)
	signal := num(q["rsrp"], -140)
	sinrStr := strings.TrimSpace(str(q["sinr"]))
	sigSummary := "RSRP " + str(q["rsrp"]) + " dBm"
	sigOK := signal >= -98
	if sinrStr != "" {
		sn, _ := strconv.ParseFloat(sinrStr, 64)
		sigSummary += " / SINR " + sinrStr + " dB"
		sigOK = sigOK && sn >= 3
	}
	add("signal", "5. 射频信号质量", sigSummary, sigOK, signal >= -108)
	state := "offline"
	if ready && registered {
		state = "degraded"
		if addr != "" {
			state = "healthy"
		}
	}
	return M{"ok": 1, "slot": slot, "iface": ip["iface"], "overall": state, "steps": steps, "score": score}
}

var redialMu sync.Mutex

func redial() M {
	if !redialMu.TryLock() {
		return failure("重拨进行中")
	}
	defer redialMu.Unlock()
	if !simChangeLock.TryLock() {
		return failure("SIM 操作中，请稍后重试")
	}
	defer simChangeLock.Unlock()
	if simVoiceBusy() {
		return failure("通话或自动接听窗口内不能重拨")
	}
	if activeSlot() == 0 || filePresent("/run/mu300/sim-switching") {
		return failure("正在切换 SIM")
	}
	old := cellIP()
	start := time.Now()
	path := "/run/mu300/wan-user-down"
	saved := filePresent(path)
	if saved {
		if e := os.Remove(pathFor(path)); e != nil {
			return failure(e.Error())
		}
	}
	if _, e := runCmd(45*time.Second, "systemctl", "restart", "mu300-mobile-data.service"); e != nil {
		if saved {
			writeAtomic(path, []byte("1\n"), 0644)
		}
		return failure("重拨失败")
	}
	home.clear()
	signalCache.clear()
	carrierCache.clear()
	pub.Lock()
	pub.at = time.Time{}
	pub.ip = ""
	pub.Unlock()
	now := cellIP()
	return M{"ok": 1, "elapsed_s": time.Since(start).Seconds(), "old_ipv4": firstNonempty(old["public_ipv4"], old["ipv4"]), "new_ipv4": now["ipv4"], "new_ipv6": now["ipv6"], "iface": now["iface"], "msg": "数据承载已刷新"}
}
func monitorAPI(method string, q M) M {
	switch method {
	case "overview", "/api/overview":
		return overview(q)
	case "/api/realtime_net":
		return rate.sample()
	case "/api/cellular/ip", "/api/cellular_ip":
		return M{"ok": 1, "data": cellIP()}
	case "_ip":
		return cellIP()
	case "/api/cellular_qos":
		return M{"ok": 1, "data": signalCache.get(12*time.Second, readQoS)}
	case "cellular.health":
		return cellHealth()
	case "cellular.redial":
		return redial()
	case "nfc.status", "nfc.toggle", "nfc.write", "_sync_wifi":
		return nfcAPI(method, q)
	}
	return nil
}
func monitorStart(ctx context.Context) {
	pub.Lock()
	pub.enabled = true
	pub.Unlock()
	publicAddress(activeSlot())
	go func() {
		if !filePresent("/dev/i2c-2") {
			runCmd(5*time.Second, "modprobe", "i2c-dev")
		}
	}()
}
