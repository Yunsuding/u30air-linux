package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

const simTestCard = "8901234567890123456"

func simTrafficFixture(t *testing.T, conf, ledger string) string {
	t.Helper()
	oldRoot, oldFn := testRoot, simReadArchive
	testRoot = t.TempDir()
	t.Cleanup(func() { testRoot = oldRoot; simReadArchive = oldFn; simClearTraffic() })
	dir := pathFor(filepath.Join(simTrafficStore(), "by-iccid", simTestCard))
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	for name, data := range map[string]string{"conf": conf, "ledger": ledger} {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(p)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			raw, e := os.ReadFile(p)
			after, statErr := os.Stat(p)
			if e != nil || statErr != nil || string(raw) != data || !os.SameFile(info, after) || !after.ModTime().Equal(info.ModTime()) {
				t.Errorf("read modified %s", name)
			}
		})
	}
	return dir
}

func TestSIMArchiveCalendar(t *testing.T) {
	for day, want := range map[string]string{"2026-01-01": "2025-12-31", "2026-02-28": "2026-02-28", "2024-02-28": "2024-01-31", "2024-03-01": "2024-02-29", "2026-04-30": "2026-04-30"} {
		date, _ := time.Parse(time.DateOnly, day)
		if got := simCycleStart(date, 31); got != want {
			t.Errorf("%s start=%s expected %s", day, got, want)
		}
	}
}
func TestSIMArchiveTrust(t *testing.T) {
	const valid = "mu300-traffic 1\nd 2026-12-31 20 30\nd 2027-01-01 100 200\nadj 2026-12-31 -10\nyadj 2027-01-01 50\n"
	const conf = "RESET_DAY=31\nCOUNT=total\nCAP=1000\nYEARLY=5000\n"
	const native = `{"cycle":{"used":340},"daily":{"used":300,"bytes":0},"cap":{"bytes":1000},"yearly":{"bytes":5000,"used":350},"clock":1,"reset_day":31,"count":"total"}`
	for _, tc := range []struct {
		name, ledger, result string
		want, called         bool
	}{
		{"valid", valid, native, true, true},
		{"clock", valid, strings.Replace(native, `"clock":1`, `"clock":0`, 1), false, true},
		{"wrong year", valid, strings.Replace(native, "5000", "6000", 1), false, true},
		{"wrong count", valid, strings.Replace(native, "total", "rx", 1), false, true},
		{"negative reading", valid, strings.Replace(native, "340", "-10", 1), false, true},
		{"bad JSON", valid, "{", false, true},
		{"old", strings.Replace(valid, "mu300-traffic 1", "v 1", 1), native, false, false},
		{"damage", valid + "p abc 100 missing 2\n", native, false, false},
		{"invalid date", valid + "d 2026-02-30 100 0\n", native, false, false},
		{"unknown header", "broken\n" + valid, native, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := simTrafficFixture(t, conf, tc.ledger)
			seen := false
			simReadArchive = func(path string) (string, error) {
				if path != dir {
					t.Fatal("wrong ICCID archive")
				}
				seen = true
				return tc.result, nil
			}
			got := simArchiveSummary(simTestCard, time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC))
			if got["trusted"] != tc.want || seen != tc.called || got["cycle_bytes"] != 340 || got["today_bytes"] != 300 || tc.want && (got["yearly_bytes"] != 350 || got["warning"] != "") {
				t.Fatalf("unexpected archive summary %#v called=%v", got, seen)
			}
		})
	}
}

func TestSIMNativeArchiveReadOnly(t *testing.T) {
	shell := os.Getenv("TEST_POSIX_SHELL")
	if shell == "" {
		shell, _ = exec.LookPath("sh")
	}
	if shell == "" {
		t.Skip("set TEST_POSIX_SHELL to run the device shell against a temporary archive")
	}
	script, err := filepath.Abs("../standalone/device-runtime/opt-mu300/bin/mu300-traffic")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(script); err != nil {
		t.Skip("standalone runtime not packaged")
	}
	const ledger = "mu300-traffic 1\nd 2026-12-30 50 60\nd 2026-12-31 20 30\nd 2027-01-01 100 200\nadj 2026-12-31 -10\nyadj 2027-01-01 50\n"
	const conf = "DEVICE=sipa_eth0\nCLOCK=trust\nRESET_DAY=31\nCOUNT=total\nCAP=1000\nYEARLY=5000\nYEARLY_START=01-01\n"
	now := time.Date(2027, 1, 1, 12, 0, 0, 0, time.UTC)
	dir := simTrafficFixture(t, conf, ledger)
	root := filepath.ToSlash(testRoot)
	if err = os.MkdirAll(filepath.Join(testRoot, "runtime"), 0700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(testRoot, "runtime", "ledger"), []byte("mu300-traffic 1\nd 2027-01-01 9999 9999\n"), 0600); err != nil {
		t.Fatal(err)
	}
	simReadArchive = func(path string) (string, error) {
		if path != dir {
			t.Fatal("wrong ICCID archive")
		}
		cmd := exec.Command(shell, filepath.ToSlash(script), "archive-json")
		cmd.Env = append(os.Environ(), "MU300_SYSROOT="+root, "MU300_TRAFFIC_STORE="+filepath.ToSlash(path), "MU300_TRAFFIC_RUN="+root+"/runtime",
			"MU300_TRAFFIC_NOW="+strconv.FormatInt(now.Unix(), 10), "MU300_TRAFFIC_TZOFF=0")
		data, e := cmd.CombinedOutput()
		if e != nil {
			t.Fatalf("archive command: %v %s", e, data)
		}
		return string(data), nil
	}
	got := simArchiveSummary(simTestCard, now)
	if got["trusted"] != true || got["cycle_bytes"] != 340 || got["today_bytes"] != 300 || got["yearly_bytes"] != 350 {
		t.Fatalf("native archive differed %#v", got)
	}
}
