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

func TestSIMArchiveUnactivatedBackupCard(t *testing.T) {
	now := time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)
	resetEnv := func(t *testing.T) string {
		t.Helper()
		oldRoot, oldFn := testRoot, simReadArchive
		testRoot = t.TempDir()
		simReadArchive = func(string) (string, error) {
			t.Fatal("simReadArchive must not run when ledger does not exist yet")
			return "", nil
		}
		t.Cleanup(func() { testRoot = oldRoot; simReadArchive = oldFn; simClearTraffic() })
		dir := pathFor(filepath.Join(simTrafficStore(), "by-iccid", simTestCard))
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		return dir
	}

	t.Run("valid conf without ledger", func(t *testing.T) {
		dir := resetEnv(t)
		if err := os.WriteFile(filepath.Join(dir, "conf"), []byte("RESET_DAY=15\nCOUNT=total\nCAP=2147483648\nDAILY=1073741824\nPLAN=Backup\n"), 0600); err != nil {
			t.Fatal(err)
		}
		got := simArchiveSummary(simTestCard, now)
		if got["trusted"] != true || got["cycle_bytes"] != 0 || got["today_bytes"] != 0 || got["yearly_bytes"] != 0 || got["cap_bytes"] != 2147483648 || got["daily_cap_bytes"] != 1073741824 || got["plan"] != "Backup" {
			t.Fatalf("unexpected fresh backup summary: %#v", got)
		}
	})

	t.Run("card archive record without conf or ledger", func(t *testing.T) {
		_ = resetEnv(t)
		commFixture(t, simCardsFile, M{"cards": M{simTestCard: M{"nickname": "Spare", "cap_gb": 5, "daily_gb": 1, "reset_day": 10, "warn_pct": 80}}})
		got := simArchiveSummary(simTestCard, now)
		if got["trusted"] != true || got["cycle_bytes"] != 0 || got["today_bytes"] != 0 || got["cap_bytes"] != 5*(1<<30) || got["daily_cap_bytes"] != 1<<30 || got["reset_day"] != 10 {
			t.Fatalf("unexpected fresh card summary: %#v", got)
		}
	})

	t.Run("corrupt conf or present empty ledger rejected", func(t *testing.T) {
		dir := resetEnv(t)
		if err := os.WriteFile(filepath.Join(dir, "conf"), []byte("CAP=bad\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if got := simArchiveSummary(simTestCard, now); got["trusted"] != false {
			t.Fatalf("corrupt conf must stay untrusted: %#v", got)
		}
		if err := os.WriteFile(filepath.Join(dir, "conf"), []byte("RESET_DAY=1\nCOUNT=total\nCAP=1000\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "ledger"), []byte(""), 0600); err != nil {
			t.Fatal(err)
		}
		if got := simArchiveSummary(simTestCard, now); got["trusted"] != false {
			t.Fatalf("existing empty/corrupt ledger must stay untrusted: %#v", got)
		}
	})

	t.Run("extra leftover archive or backup file prevents trusted-zero", func(t *testing.T) {
		dir := resetEnv(t)
		if err := os.WriteFile(filepath.Join(dir, "conf"), []byte("RESET_DAY=1\nCOUNT=total\nCAP=1000\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "ledger.bak"), []byte("mu300-traffic 1\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if got := simArchiveSummary(simTestCard, now); got["trusted"] != false {
			t.Fatalf("extra leftover archive file must prevent trusted-zero: %#v", got)
		}
	})
}

func TestMu300TrafficLiveDeviceAndSlotFallback(t *testing.T) {
	shell := os.Getenv("TEST_POSIX_SHELL")
	if shell == "" {
		shell, _ = exec.LookPath("sh")
	}
	if shell == "" {
		t.Skip("set TEST_POSIX_SHELL to run device traffic script")
	}
	script, err := filepath.Abs("../standalone/device-runtime/opt-mu300/bin/mu300-traffic")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(script); err != nil {
		t.Skip("standalone runtime not packaged")
	}

	setupSys := func(t *testing.T, oper8, ipStub, simStub string) (string, string, string) {
		t.Helper()
		root := t.TempDir()
		binDir := filepath.Join(root, "bin")
		store := filepath.Join(root, "store")
		runDir := filepath.Join(root, "run")
		for _, p := range []string{
			binDir,
			store,
			runDir,
			filepath.Join(root, "sys", "class", "net", "sipa_eth0", "statistics"),
			filepath.Join(root, "sys", "class", "net", "sipa_eth8", "statistics"),
			filepath.Join(root, "proc", "sys", "kernel", "random"),
		} {
			if err := os.MkdirAll(p, 0700); err != nil {
				t.Fatal(err)
			}
		}
		_ = os.WriteFile(filepath.Join(root, "proc", "sys", "kernel", "random", "boot_id"), []byte("boot-1\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "proc", "uptime"), []byte("100.00 100.00\n"), 0600)
		_ = os.WriteFile(filepath.Join(store, "conf"), []byte("DEVICE=auto\nCLOCK=trust\n"), 0600)
		_ = os.WriteFile(filepath.Join(store, "ledger"), []byte("mu300-traffic 1\nbase boot-1 2 100 sipa_eth0 0 0\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth0", "operstate"), []byte("down\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth0", "ifindex"), []byte("2\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth0", "statistics", "rx_bytes"), []byte("10\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth0", "statistics", "tx_bytes"), []byte("20\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth8", "operstate"), []byte(oper8+"\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth8", "ifindex"), []byte("8\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth8", "statistics", "rx_bytes"), []byte("30\n"), 0600)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth8", "statistics", "tx_bytes"), []byte("40\n"), 0600)
		_ = os.WriteFile(filepath.Join(binDir, "ip"), []byte(ipStub), 0700)
		_ = os.WriteFile(filepath.Join(binDir, "mu300-sim"), []byte(simStub), 0700)
		return root, binDir, store
	}

	t.Run("operstate unknown with inet IPv4 selected", func(t *testing.T) {
		ipStub := "#!/bin/sh\nif [ \"$*\" = \"addr show dev sipa_eth8 scope global\" ]; then echo '    inet 10.1.2.3/32 scope global sipa_eth8'; fi\n"
		simStub := "#!/bin/sh\necho 0\n"
		root, binDir, store := setupSys(t, "unknown", ipStub, simStub)
		cmd := exec.Command(shell, filepath.ToSlash(script), "json")
		cmd.Env = []string{
			"PATH=" + filepath.ToSlash(binDir) + ":" + os.Getenv("PATH"),
			"MU300_SYSROOT=" + filepath.ToSlash(root),
			"MU300_TRAFFIC_STORE=" + filepath.ToSlash(store),
			"MU300_TRAFFIC_RUN=" + filepath.ToSlash(filepath.Join(root, "run")),
			"MU300_TRAFFIC_NOW=1798761600",
			"MU300_TRAFFIC_TZOFF=0",
		}
		out, err := cmd.CombinedOutput()
		if err != nil || !strings.Contains(string(out), `"device":"sipa_eth8"`) {
			t.Fatalf("expected sipa_eth8 via unknown+inet, err=%v out=%s", err, out)
		}
	})

	t.Run("operstate up beats unknown and link-local fe80 ignored", func(t *testing.T) {
		ipStub := "#!/bin/sh\nif [ \"$*\" = \"addr show dev sipa_eth0\" ]; then echo '    inet6 fe80::1/64 scope link'; elif [ \"$*\" = \"addr show dev sipa_eth0 scope global\" ] && [ \"${SIPA0_GLOBAL:-0}\" = 1 ]; then echo '    inet 10.0.0.1/32 scope global sipa_eth0'; fi\n"
		simStub := "#!/bin/sh\necho 1\n"
		root, binDir, store := setupSys(t, "up", ipStub, simStub)
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth0", "operstate"), []byte("unknown\n"), 0600)
		env := []string{
			"PATH=" + filepath.ToSlash(binDir) + ":" + os.Getenv("PATH"),
			"MU300_SYSROOT=" + filepath.ToSlash(root),
			"MU300_TRAFFIC_STORE=" + filepath.ToSlash(store),
			"MU300_TRAFFIC_RUN=" + filepath.ToSlash(filepath.Join(root, "run")),
			"MU300_TRAFFIC_NOW=1798761600",
			"MU300_TRAFFIC_TZOFF=0",
		}
		cmd := exec.Command(shell, filepath.ToSlash(script), "json")
		cmd.Env = append(append([]string{}, env...), "SIPA0_GLOBAL=1")
		out, err := cmd.CombinedOutput()
		if err != nil || !strings.Contains(string(out), `"device":"sipa_eth8"`) {
			t.Fatalf("expected up sipa_eth8 to beat unknown sipa_eth0 even with global IP, err=%v out=%s", err, out)
		}

		// When sipa_eth8 is down and sipa_eth0 only has fe80:: link-local, scope global returns empty -> fallback to active slot 1 (sipa_eth8).
		_ = os.WriteFile(filepath.Join(root, "sys", "class", "net", "sipa_eth8", "operstate"), []byte("down\n"), 0600)
		cmd2 := exec.Command(shell, filepath.ToSlash(script), "json")
		cmd2.Env = env
		out, err = cmd2.CombinedOutput()
		if err != nil || !strings.Contains(string(out), `"device":"sipa_eth8"`) {
			t.Fatalf("expected link-local fe80 on sipa_eth0 ignored, err=%v out=%s", err, out)
		}
	})

	t.Run("mu300-sim active overrides stale ledger base", func(t *testing.T) {
		ipStub := "#!/bin/sh\nexit 0\n"
		simStub := "#!/bin/sh\necho 1\n"
		root, binDir, store := setupSys(t, "down", ipStub, simStub)
		cmd := exec.Command(shell, filepath.ToSlash(script), "json")
		cmd.Env = []string{
			"PATH=" + filepath.ToSlash(binDir) + ":" + os.Getenv("PATH"),
			"MU300_SYSROOT=" + filepath.ToSlash(root),
			"MU300_TRAFFIC_STORE=" + filepath.ToSlash(store),
			"MU300_TRAFFIC_RUN=" + filepath.ToSlash(filepath.Join(root, "run")),
			"MU300_TRAFFIC_NOW=1798761600",
			"MU300_TRAFFIC_TZOFF=0",
		}
		out, err := cmd.CombinedOutput()
		if err != nil || !strings.Contains(string(out), `"device":"sipa_eth8"`) {
			t.Fatalf("expected sipa_eth8 from mu300-sim active over stale ledger base, err=%v out=%s", err, out)
		}
	})
}
