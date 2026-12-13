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
