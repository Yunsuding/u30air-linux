package main

import (
	"context"
	"testing"
	"testing/synctest"
	"time"
)

func TestPowerTuningIndependentOfLogCleanup(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		commSandbox(t)
		t.Cleanup(cleanStats.Clear)
		const swap = "/proc/sys/vm/swappiness"
		const mask = "/sys/class/net/wlan0/queues/rx-0/rps_cpus"
		commFixture(t, logFile, M{"auto_clean": false})
		commFixture(t, perfFile, M{"swappiness": 31, "rps_mask": "c"})
		commFixture(t, swap, "5")
		commFixture(t, mask, "0")
		cleaned := 0
		commandMock = func(_ time.Duration, _ []byte, name string, _ ...string) (string, error) {
			if name == "journalctl" {
				cleaned++
			}
			return "", nil
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		powerStart(ctx)
		synctest.Wait()
		if readText(swap) != "31" || readText(mask) != "c" {
			t.Fatal("startup did not apply performance settings")
		}
		commFixture(t, swap, "6")
		commFixture(t, mask, "0")
		time.Sleep(15 * time.Minute)
		synctest.Wait()
		if cleaned != 0 || readText(swap) != "31" || readText(mask) != "c" {
			t.Fatal("automatic cleanup disabled, expected only performance settings to be restored")
		}
		commFixture(t, logFile, M{"auto_clean": true})
		commFixture(t, perfFile, M{"swappiness": 24})
		time.Sleep(15 * time.Minute)
		synctest.Wait()
		if cleaned != 1 || readText(swap) != "24" {
			t.Fatal("automatic cleanup enabled, expected cleanup and updated performance settings")
		}
	})
}

func TestPowerThresholdValidationAndBatteryThermalPeak(t *testing.T) {
	panelFixture(t, false)
	if err := writeAtomic("/etc/mu300/power.conf", []byte("CHARGE_TO=80\nRESUME_AT=75\n"), 0600); err != nil {
		t.Fatal(err)
	}
	var calls [][]string
	commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) {
		calls = append(calls, append([]string{name}, args...))
		return "", nil
	}
	for _, bad := range []struct {
		method string
		req    M
	}{
		{"power.control", M{"charge_to": 70}},
		{"power.control", M{"charge_to": 75}},
		{"power.control", M{"resume_at": 80}},
		{"power.control", M{"resume_at": 85}},
		{"power.control", M{"charge_to": 70, "resume_at": 70}},
		{"power.control", M{"charge_to": 70, "resume_at": 75}},
		{"power.control", M{"charge_to": 100, "resume_at": 100}},
		{"power.control", M{"charge_to": 49}},
		{"power.control", M{"charge_to": 101}},
		{"power.control", M{"resume_at": 100}},
		{"power.control", M{"saver_below": 4}},
		{"power.control", M{"saver_below": 51}},
		{"power.control", M{"power_on_charger": 2}},
		{"power.control", M{"battery_wifi_idle": 10000}},
		{"power.set", M{"key": "CHARGE_TO", "value": 70}},
		{"power.set", M{"key": "RESUME_AT", "value": 80}},
	} {
		calls = nil
		if res := powerAPI(bad.method, bad.req); truth(res["ok"]) || len(calls) != 0 {
			t.Fatalf("%s %v unexpectedly succeeded or ran commands: %v (%v)", bad.method, bad.req, res, calls)
		}
	}
	for _, good := range []struct {
		method string
		req    M
	}{
		{"power.control", M{"charge_to": 90}},
		{"power.control", M{"resume_at": 70}},
		{"power.control", M{"charge_to": 60, "resume_at": 50}},
		{"power.set", M{"key": "RESUME_AT", "value": 70}},
	} {
		if res := powerAPI(good.method, good.req); !truth(res["ok"]) {
			t.Fatalf("%s %v failed: %v", good.method, good.req, res)
		}
	}

	th := thermal(58.5)
	if th["battery"] != 58.5 || th["max_temp"] != 58.5 || th["level"] != "warm" {
		t.Fatalf("battery temp excluded from thermal peak: %v", th)
	}
	thNeg := thermal(-3.5)
	if thNeg["battery"] != -3.5 || thNeg["max_temp"] != nil || thNeg["level"] != "unknown" {
		t.Fatalf("non-positive battery temp polluted peak: %v", thNeg)
	}
}
