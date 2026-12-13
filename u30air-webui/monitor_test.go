package main

import (
	"errors"
	"fmt"
	"testing"
	"time"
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
