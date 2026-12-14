package main

import (
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

func TestOverviewPanelPoll(t *testing.T) {
	panelFixture(t, false)
	for _, c := range []*snapshot{&home, &simTrafficCache, &tailCache, &carrierCache, &signalCache} {
		c.clear()
		t.Cleanup(c.clear)
	}
	// Avoid all real hardware and network queries.
	for _, name := range []string{"power", "vpn", "sim"} {
		old := backends[name]
		t.Cleanup(func() { backends[name] = old })
		backends[name] = backend{handle: func(method string, _ M) M {
			if method == "traffic.set" {
				return nil
			}
			return M{"data": M{"capacity": 77}, "count": 1}
		}}
	}
	simTestWrite(t, "/proc/uptime", "2234.71 4.10")
	simTestWrite(t, "/proc/meminfo", "MemTotal:    2048000 kB\nMemAvailable:  12345 kB\n")
	var full, traffic int
	fail := false
	device := "sipa_eth0"
	commandMock = func(_ time.Duration, body []byte, bin string, args ...string) (string, error) {
		if bin != "/usr/local/bin/mu300-api" || len(args) != 1 {
			t.Fatalf("unexpected %s %v", bin, args)
		}
		switch args[0] {
		case "overview":
			if string(body) != "{}" {
				t.Fatalf("private flag leaked: %s", body)
			}
			full++
			return `{"ok":1,"device":"test","uptime":2230,"memory":{"avail_kb":100},"storage":{"root":{"size":2048}},"signal":{"rsrp":-123},"data":{"address":"old"},"traffic":{"today":{"rx":1}}}`, nil
		case "traffic.get":
			traffic++
			if fail {
				return "", errors.New("unavailable")
			}
			return fmt.Sprintf(`{"ok":1,"traffic":{"device":%q,"today":{"rx":123},"cycle":{"used":456},"cap":{"bytes":789},"history":[1]}}`, device), nil
		case "traffic.set":
			return `{"ok":1}`, nil
		}
		t.Fatalf("unexpected method %s", args[0])
		return "", nil
	}
	age := func(seconds int) {
		home.mu.Lock()
		home.at = time.Now().Add(-time.Duration(seconds) * time.Second)
		home.mu.Unlock()
	}
	panel := M{"panel": true}
	overview(panel)
	age(4)
	if r := overview(panel); r["uptime"] != 2234 || obj(r["memory"])["avail_kb"] != 12345 {
		t.Fatal("a second client must still get current uptime and memory")
	}
	if r := overview(nil); r["uptime"] != float64(2230) || obj(r["memory"])["avail_kb"] != float64(100) {
		t.Fatal("panel refresh modified the shared snapshot")
	}
	if full != 1 || traffic != 0 {
		t.Fatal("cold and immediate requests must share a full sample")
	}
	age(5)
	for range 2 {
		r := overview(panel)
		if r["device"] != "test" || r["uptime"] != 2234 || obj(r["memory"])["avail_kb"] != 12345 ||
			obj(obj(r["storage"])["root"])["size"] != float64(2048) || obj(obj(r["traffic"])["today"])["rx"] != float64(123) ||
			obj(r["traffic"])["history"] != nil || r["signal"] != nil || obj(r["data"])["address"] == "old" ||
			obj(r["battery_details"])["capacity"] != 77 {
			t.Fatalf("incorrect panel refresh: %v", r)
		}
	}
	simActiveSummary(false)
	if traffic != 1 || full != 1 {
		t.Fatalf("shared sampling: %d %d", full, traffic)
	}
	if overview(nil)["signal"] == nil || full != 2 {
		t.Fatal("legacy response changed")
	}
	age(31)
	overview(panel)
	if full != 3 {
		t.Fatal("never refreshed storage")
	}
	age(6)
	overview(M{"panel": true, "force": 1})
	if full != 4 {
		t.Fatal("manual refresh skipped")
	}
	age(6)
	simTestWrite(t, "/run/mu300/sim-slot", "1")
	device = "sipa_eth8"
	overview(panel)
	if full != 5 {
		t.Fatal("reused facts across SIM slots")
	}
	age(6)
	fail = true
	overview(panel)
	if full != 6 || traffic != 2 {
		t.Fatal("missing full fallback after traffic failure")
	}
	fail = false
	age(6)
	overview(panel)
	if !truth(dispatch("traffic.set", M{"key": "warn", "value": 80})["ok"]) {
		t.Fatal("traffic setting failed")
	}
	overview(panel)
	if full != 7 || traffic != 3 {
		t.Fatalf("traffic settings did not invalidate cached readings: full=%d traffic=%d", full, traffic)
	}
	age(6)
	simTestWrite(t, "/proc/meminfo", "MemTotal: 4096 kB\n")
	overview(panel)
	if full != 8 {
		t.Fatal("invalid memory sample must fall back")
	}
	simTestWrite(t, "/proc/meminfo", "MemTotal: 4096 kB\nMemAvailable: 1234 kB\n")
	for _, nic := range []string{"sipa_eth0", "", "sipa_eth8"} {
		device = nic
		simClearTraffic()
		age(6)
		before := full
		r := overview(panel)
		rx := num(obj(obj(r["traffic"])["today"])["rx"], 0)
		if nic == "sipa_eth8" {
			if full != before || rx != 123 {
				t.Fatal("SIM 2 did not reuse its own traffic sample")
			}
		} else if full != before+1 || rx != 1 {
			t.Fatalf("did not reject unconfirmed SIM 2 traffic on %q", nic)
		}
	}
	simTestWrite(t, "/run/mu300/sim-switching", "1")
	age(6)
	before := full
	overview(panel)
	if full != before+1 {
		t.Fatal("SIM transition must bypass panel shortcut")
	}
}

func TestDistinctOverviewRate(t *testing.T) {
	panelFixture(t, false)
	simTestWrite(t, "/proc/net/dev", "sipa_eth0: 100 0 0 0 0 0 0 0 50\n")
	rate.sample()
	before := rate.at
	simTestWrite(t, "/proc/net/dev", "sipa_eth0: 300 0 0 0 0 0 0 0 90\n")
	overviewRate.sample()
	if rate.rx != 100 || !rate.at.Equal(before) || rate.sample()["rx_rate"].(float64) <= 0 {
		t.Fatal("overview reset the independent chart sample")
	}
}

func TestCellHealth4GLTEWithoutSINR(t *testing.T) {
	panelFixture(t, false)
	signalCache.clear()
	carrierCache.clear()
	t.Cleanup(func() { signalCache.clear(); carrierCache.clear() })
	oldSim := backends["sim"]
	t.Cleanup(func() { backends["sim"] = oldSim })
	backends["sim"] = backend{handle: func(method string, q M) M {
		if method != "_at_read" {
			return nil
		}
		switch str(q["cmd"]) {
		case "AT+CESQ":
			return M{"text": "+CESQ: 99,99,255,255,20,55,255,255,255"}
		case "AT+COPS?":
			return M{"text": `+COPS: 0,2,"46000",7`}
		case "AT+CPIN?":
			return M{"text": "+CPIN: READY"}
		case "AT+CEREG?":
			return M{"text": "+CEREG: 0,1"}
		case "AT+CAVIMS?":
			return M{"text": "+CAVIMS: 1"}
		}
		return M{"text": ""}
	}}
	res := cellHealth()
	var sigStep M
	for _, st := range arr(res["steps"]) {
		if m := obj(st); m["id"] == "signal" {
			sigStep = m
			break
		}
	}
	if sigStep["status"] != "ok" || sigStep["summary"] != "RSRP -85 dBm" {
		t.Fatalf("4G LTE cellHealth unexpected signal step: %v", sigStep)
	}
}

func TestServicesTrimLogUTF8AndJournalConf(t *testing.T) {
	panelFixture(t, false)
	t.Cleanup(cleanStats.Clear)
	logPath := "/var/log/test-utf8.log"
	content := strings.Repeat("中文日志前缀abcdef1234\n", 4) + "最后完整一行\n"
	if err := writeAtomic(logPath, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	if err := trimLog(logPath, 60); err != nil {
		t.Fatal(err)
	}
	trimmed, err := os.ReadFile(pathFor(logPath))
	if err != nil {
		t.Fatal(err)
	}
	if len(trimmed) > 30 || !utf8.Valid(trimmed) || !strings.HasSuffix(string(trimmed), "最后完整一行\n") {
		t.Fatalf("unexpected trimmed log: %q", trimmed)
	}
	if len(trimmed) > 0 {
		firstLine, _, _ := strings.Cut(string(trimmed), "\n")
		if !strings.HasPrefix(firstLine, "中文") && firstLine != "最后完整一行" {
			t.Fatalf("expected clean line boundary after trim, got %q", trimmed)
		}
	}

	singleLinePath := "/var/log/test-single-long-line.log"
	if err := writeAtomic(singleLinePath, []byte(strings.Repeat("日志", 30)+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := trimLog(singleLinePath, 60); err != nil {
		t.Fatal(err)
	}
	singleTrimmed, err := os.ReadFile(pathFor(singleLinePath))
	if err != nil {
		t.Fatal(err)
	}
	if len(singleTrimmed) == 0 || len(singleTrimmed) > 30 || !utf8.Valid(singleTrimmed) || !strings.HasSuffix(string(singleTrimmed), "日志\n") {
		t.Fatalf("single long line ending in newline was corrupted or emptied: %q", singleTrimmed)
	}

	commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) {
		return "", nil
	}
	oldVPN := backends["vpn"]
	t.Cleanup(func() { backends["vpn"] = oldVPN })
	backends["vpn"] = backend{handle: func(method string, _ M) M { return M{"ok": 1} }}
	res := updateLogs(M{"max_journal_mb": 8, "retention_days": 3})
	if !truth(res["ok"]) {
		t.Fatalf("updateLogs failed: %v", res)
	}
	conf := readText("/etc/systemd/journald.conf.d/10-mu300.conf")
	if !strings.Contains(conf, "RuntimeMaxFileSize=2M") || !strings.Contains(conf, "SystemMaxFileSize=2M") {
		t.Fatalf("missing RuntimeMaxFileSize in journald conf: %s", conf)
	}
}

func TestAuthSessionCapAndIPv6ClientKey(t *testing.T) {
	p := panelFixture(t, false)
	if clientKey("[2409:8900:1234:5678:aaaa::1]:44321") != "2409:8900:1234:5678::/64" ||
		clientKey("[2409:8900:1234:5678:bbbb::9]:1111") != "2409:8900:1234:5678::/64" {
		t.Fatal("IPv6 /64 aggregation mismatch")
	}
	if clientKey("[fe80::1%wlan0]:1234") != "fe80::/64" || clientKey("[::ffff:192.0.2.1]:99") != "192.0.2.1" {
		t.Fatal("IPv6 zone/mapped normalization mismatch")
	}
	for i := range 5 {
		req := httptest.NewRequest("POST", "http://127.0.0.1:8080/api/login", strings.NewReader(`{"username":"test","password":"wrong"}`))
		req.RemoteAddr = fmt.Sprintf("[2409:8900:1234:5678::%x]:%d", i+1, 5000+i)
		w := httptest.NewRecorder()
		code, _ := p.auth.auth(w, req, M{"username": "test", "password": "wrong"})
		if code != 401 {
			t.Fatalf("expected 401 on attempt %d, got %d", i, code)
		}
	}
	reqBlocked := httptest.NewRequest("POST", "http://127.0.0.1:8080/api/login", strings.NewReader(`{"username":"test","password":"wrong"}`))
	reqBlocked.RemoteAddr = "[2409:8900:1234:5678:9999::1]:6000"
	if code, _ := p.auth.auth(httptest.NewRecorder(), reqBlocked, M{"username": "test", "password": "wrong"}); code != 429 {
		t.Fatalf("expected 429 for rotated SLAAC address in same /64, got %d", code)
	}

	now := time.Now().Unix()
	p.auth.mu.Lock()
	p.auth.sessions = M{}
	for i := range 64 {
		p.auth.sessions[fmt.Sprintf("tok-%02d", i)] = M{"user": "test", "expire": now + int64(100+i)}
	}
	p.auth.mu.Unlock()
	w := panelRequest(p, "/api/login", `{"username":"test","password":"mock-pass"}`, "", "")
	if w.Code != 200 {
		t.Fatalf("login failed: %d", w.Code)
	}
	if len(p.auth.sessions) != 64 || p.auth.user("tok-00") != "" || p.auth.user("tok-01") != "test" {
		t.Fatalf("session cap did not evict earliest-expiring session: len=%d tok00=%q tok01=%q", len(p.auth.sessions), p.auth.user("tok-00"), p.auth.user("tok-01"))
	}

	tied := M{}
	for i := range 66 {
		tied[fmt.Sprintf("tie-%02d", i)] = M{"user": "test", "expire": now + 500}
	}
	tied["expired-old"] = M{"user": "test", "expire": now - 10}
	if err := saveJSON(sessionsFile, tied); err != nil {
		t.Fatal(err)
	}
	shadowStore := newAuth(true)
	if len(shadowStore.sessions) != 64 {
		t.Fatalf("shadow newAuth did not prune sessions in memory: %d", len(shadowStore.sessions))
	}
	if raw := readJSON(sessionsFile); len(raw) != 67 {
		t.Fatalf("shadow newAuth must not persist session pruning, got %d", len(raw))
	}
	diskStore := newAuth(false)
	if len(diskStore.sessions) != 64 || diskStore.user("tie-00") != "" || diskStore.user("tie-01") != "" || diskStore.user("tie-02") != "test" {
		t.Fatalf("deterministic tie-break eviction failed: len=%d", len(diskStore.sessions))
	}
	if persisted := readJSON(sessionsFile); len(persisted) != 64 || persisted["tie-00"] != nil || persisted["tie-01"] != nil || persisted["expired-old"] != nil {
		t.Fatalf("newAuth(false) did not persist pruned sessions: len=%d", len(persisted))
	}
}
