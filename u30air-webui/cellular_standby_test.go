package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func standbyFixture(t *testing.T) {
	t.Helper()
	simSandbox(t)
	simTestWrite(t, "/etc/os-release", "NAME=Ubuntu\nID=ubuntu\n")
	simTestWrite(t, "/opt/mu300/bin/mu300-sim-boot-prep", standbyMode)
	simTestWrite(t, "/etc/systemd/system/mu300-vowifi.service", "ConditionPathExists=|"+standbyIMS)
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == "/opt/mu300/bin/mu300-device" {
			return "u30air", nil
		}
		t.Fatalf("unexpected command %s %v", bin, args)
		return "", errors.New("unexpected")
	}
}
func TestStandbyScheduleDoesNotTouchLiveRadio(t *testing.T) {
	standbyFixture(t)
	set := func(v any) M { return dispatch("sim.standby_set", M{"enabled": v}) }
	for _, v := range []any{nil, "1", 1, "true", M{}} {
		if truth(set(v)["ok"]) {
			t.Fatal(v)
		}
	}
	for _, tc := range [][2]string{{"/run/mu300/sim-slot", "1"}, {"/etc/mu300/sim-slot", "1"}, {"/etc/mu300/sim-radio", "1 0"}, {voConf, "{\"multi_enabled\":true}"}, {"/run/mu300/sim-active-unknown", ""}, {simFlashMarker, ""}, {voPendingSwitch, ""}, {"/etc/os-release", "ID=openwrt"}} {
		name := tc[0]
		orig, err := os.ReadFile(pathFor(name))
		simTestWrite(t, name, tc[1])
		if r := set(true); truth(r["ok"]) || simStandbyProtected() {
			t.Fatalf("unsafe enable at %s: %v", name, r)
		}
		if err != nil {
			_ = simRemove(name)
		} else {
			simTestWrite(t, name, string(orig))
		}
	}
	res := set(true)
	st := obj(res["sim2_standby"])
	if !truth(res["ok"]) || st["active"] != false || st["enabled"] != true || st["state"] != "pending" || readText(standbyPref) != "1" || euExists(pathFor(standbyMode)) {
		t.Fatal(res)
	}
	if r := voChange("start", M{"confirm_standby_activation": true}); truth(r["ok"]) {
		t.Fatal(r)
	}
	for _, method := range []string{"sim.switch", "sim.select", "sim.set", "sim.flash_switch", "sim.probe_slot", "sim.enable_live", "radio.set", "voice.set", "data.set", "at.send"} {
		if r := dispatch(method, M{"slot": 2}); str(r["error"]) != standbyBlocked {
			t.Fatal(method, r)
		}
	}
	if r := dispatch("radio.set", M{"slot": "all"}); str(r["error"]) != standbyBlocked {
		t.Fatal(r)
	}
	if simSwitch(2, 1, true, true) == nil {
		t.Fatal("low-level switch bypass")
	}
	if err := voPatch(voConfig(), M{"multi_enabled": true}); err == nil {
		t.Fatal("multi enabled while armed")
	}
	if !truth(set(false)["ok"]) || simStandbyProtected() {
		t.Fatal("pending cancellation failed")
	}
}
func TestStandbyBootRetainsGuardsUntilReboot(t *testing.T) {
	standbyFixture(t)
	simTestWrite(t, standbyMode, "1")
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	simTestWrite(t, standbyState, "ready")
	st := obj(simStandbySet(M{"enabled": false})["sim2_standby"])
	if st["active"] != true || st["enabled"] != false || st["protected"] != true || st["ims_held"] != true {
		t.Fatal(st)
	}
	for _, v := range []string{"sim_reset", "download", "enable", "delete", "disable", "set_nickname", "send_notifications"} {
		if r := simAPI("euicc."+v, M{"slot": 2}); truth(r["ok"]) || !strings.Contains(str(r["error"]), standbyBlocked) {
			t.Fatal(v, r)
		}
	}
	if r := euStartDownload(2, M{}, false); truth(r["ok"]) {
		t.Fatal("CLI download bypass")
	}
	if r := simAPI("euicc.overview", M{"slot": 2, "force": true}); obj(r["sim2_standby"])["active"] != true || truth(r["sim_reset_recovered"]) {
		t.Fatal(r)
	}
	if truth(voChange("start", M{})["ok"]) || truth(voChange("restart", M{"confirm_standby_activation": "true"})["ok"]) {
		t.Fatal("unconfirmed IMS")
	}
	simTestWrite(t, standbyState, "primary_only")
	confirm := M{"confirm_standby_activation": true}
	if truth(voChange("start", confirm)["ok"]) {
		t.Fatal("degraded mode started IMS")
	}
	simTestWrite(t, standbyState, "ready")
	serviceErr := errors.New("systemctl failed")
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin != "systemctl" || args[0] != "start" || !euExists(pathFor(standbyIMS)) {
			t.Fatalf("unexpected command %s %v", bin, args)
		}
		return "", serviceErr
	}
	if r := voChange("start", confirm); truth(r["ok"]) || euExists(pathFor(standbyIMS)) {
		t.Fatal("left bypass on failure", r)
	}
	serviceErr = nil
	if r := voChange("start", confirm); !truth(r["ok"]) || readText(standbyIMS) != "1" {
		t.Fatal(r)
	}
}
func TestStandbyRegistrationNeedsCompleteSolicitedReply(t *testing.T) {
	for _, tc := range []struct {
		data       string
		registered bool
	}{
		{"+CEREG: 2,5,\"cafe\",\"abcd\"\nOK", true}, {"+CEREG: 0,6\nOK", false},
		{"+CEREG: 0,7\nOK", false}, {"+CEREG: 1,3\nOK", false}, {"+CEREG: 1\nOK", false},
		{"+CEREG: 1,5\nERROR", false}, {"+CEREG: 1,5", false}, {"+CEREG: 1,50\nOK", false},
		{"+CEREG: 1,5\n+CEREG: 1,3\nOK", false}, {"+CEREG: 1,5\nERROR\nOK", false},
	} {
		s := standbyRead(func(cmd string) string {
			switch cmd {
			case "AT+CFUN?":
				return "+CFUN: 1\nOK"
			case "AT+CEREG?":
				return tc.data
			}
			return ""
		})
		if s.registered != tc.registered || strings.Contains(s.registration, "cafe") {
			t.Fatalf("reply %q: %+v", tc.data, s)
		}
	}
	for _, dom := range []string{"C5GREG", "CREG"} {
		s := standbyRead(func(cmd string) string {
			switch cmd {
			case "AT+CFUN?":
				return "+CFUN: 1\nOK"
			case "AT+" + dom + "?":
				return "+" + dom + ": 2,1\nOK"
			}
			return ""
		})
		if !s.registered {
			t.Fatal(dom, s)
		}
	}
	s := standbyRead(func(cmd string) string {
		if cmd != "AT+CFUN?" {
			t.Fatal("queried with radio off")
		}
		return "+CFUN: 0\nOK"
	})
	if s.radio != "off" || s.registered {
		t.Fatal(s)
	}
}

func TestStandbyQuotaNeverProbesBackupSIM(t *testing.T) {
	for _, guard := range []string{standbyMode, standbyPref} {
		t.Run(filepath.Base(guard), func(t *testing.T) {
			simSandbox(t)
			simTestWrite(t, guard, "1")
			store := simTrafficStore()
			simTestWrite(t, filepath.Join(store, "active-iccid"), euTestA)
			simTestWrite(t, filepath.Join(store, "conf"), "DEVICE=sipa_eth0\n")
			simTestWrite(t, cellBrokerDir(1)+"/cmd", "")
			simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
			commFixture(t, simSlotFile, M{"0": M{"iccid": euTestA}, "1": M{"iccid": euTestB}})
			commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"over_limit_action": "switch_sim"}}})
			n := 0
			commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
				if bin != simATBin || args[len(args)-1] != "AT+CCID" {
					t.Fatalf("unexpected side effect %s %v", bin, args)
				}
				n++
				return "+CCID: " + euTestA, nil
			}
			q := simQuota{switched: map[string]bool{}, cooldown: map[string]time.Time{}}
			q.check(time.Now())
			if n != 1 || len(q.switched) > 0 {
				t.Fatal(n, q)
			}
		})
	}
}

func TestStandbyPollExpiresAndDoesNotBlockUI(t *testing.T) {
	standbyFixture(t)
	standbyReading.Lock()
	old := standbyReading.sample
	standbyReading.sample = standbySample{}
	standbyReading.Unlock()
	t.Cleanup(func() { standbyReading.Lock(); standbyReading.sample = old; standbyReading.Unlock() })
	simTestWrite(t, standbyMode, "1")
	simTestWrite(t, standbyState, "ready")
	if r := simStandbyStatus(); r["state"] != "broker_missing" || truth(r["registered"]) {
		t.Fatal(r)
	}
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	_ = simStandbyStatus()
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == "/opt/mu300/bin/mu300-device" {
			return "u30air", nil
		}
		if bin != simATBin {
			t.Fatal(bin)
		}
		switch args[len(args)-1] {
		case "AT+CFUN?":
			return "+CFUN: 1\nOK", nil
		case "AT+CEREG?":
			return "+CEREG: 2,5\nOK", nil
		default:
			t.Fatal(args)
		}
		return "", nil
	}
	standbyPoll()
	if r := simStandbyStatus(); r["registered"] != true || r["radio"] != "on" || r["ims_held"] != true {
		t.Fatal(r)
	}
	standbyReading.Lock()
	standbyReading.sample.at = time.Now().Add(-time.Minute)
	standbyReading.Unlock()
	if r := simStandbyStatus(); truth(r["registered"]) || r["radio"] != "unknown" {
		t.Fatal(r)
	}
}

func TestStandbyLimitedService(t *testing.T) {
	for _, tc := range []struct {
		lte, nr, cs string
		want        string
		registered  bool
	}{
		{"8", "4", "8", "仅限紧急服务", false},
		{"8", "4", "0", "仅限紧急服务", false},
		{"0", "4", "0", "未驻网", false},
		{"0", "4", "8", "仅限紧急服务", false},
		{"4", "4", "4", "注册状态未知", false},
		{"3", "4", "8", "注册被拒绝", false},
		{"8", "4", "3", "注册被拒绝", false},
		{"8", "4", "5", "已驻网（漫游）", true},
		{"1", "4", "8", "已驻网（本地）", true},
		{"2", "4", "8", "正在搜网", false},
	} {
		r := standbyRead(func(cmd string) string {
			switch cmd {
			case "AT+CFUN?":
				return "+CFUN: 1\nOK"
			case "AT+CEREG?":
				return "+CEREG: 2," + tc.lte + "\nOK"
			case "AT+C5GREG?":
				return "+C5GREG: 0," + tc.nr + "\nOK"
			case "AT+CREG?":
				return "+CREG: 2," + tc.cs + "\nOK"
			}
			return ""
		})
		if r.registration != tc.want || r.registered != tc.registered || r.radio != "on" {
			t.Errorf("domains %+v: %+v", tc, r)
		}
	}
}

func TestStandbyCSRequiresLTEForSMSOnly(t *testing.T) {
	for _, tc := range []struct {
		line  string
		label string
	}{
		{"+CREG: 2,6,\"1234\",\"12AB\",7", "已驻网（仅短信）"},
		{"+CREG: 2,7,,,7", "已驻网（漫游，仅短信）"},
		{"+CREG: 2,9,,,13", "已驻网（本地）"},
		{"+CREG: 2,10,,,7", "已驻网（漫游）"},
		{"+CREG: 2,6", ""},
		{"+CREG: 2,7,,,0", ""},
		{"+CREG: 2,7,,,70", ""},
		{"+CREG: 2,7,,,7\n+CREG: 2,3", ""},
		{"+CREG: 2,10,,,11", ""},
	} {
		got := standbyRead(func(cmd string) string {
			switch cmd {
			case "AT+CFUN?":
				return "+CFUN: 1\nOK"
			case "AT+CREG?":
				return tc.line + "\nOK"
			}
			return ""
		})
		if got.registered != (tc.label != "") || got.registered && got.registration != tc.label {
			t.Errorf("%q: %+v", tc.line, got)
		}
	}
}

func TestStandbyRejectHistory(t *testing.T) {
	standbyFixture(t)
	const log = "/run/mu300-at4/urc/stty_nr3.log"
	simTestWrite(t, "/run/mu300-at/urc/stty_nr0.log", "+SPERROR: 1,11,00101\n")
	if got := standbyRejections(); got != "" {
		t.Fatal(got)
	}
	simTestWrite(t, log, "+SPERROR: 2,11,00101\n+SPERROR: 1,15,00101\r\n+SPERROR: 1, 14, 001002\n+SPERROR: 1,15,00101\n+SPERROR: 1,11,00101,private\n+SPERROR: 1,11,00101")
	if got := standbyRejections(); got != "14、15" {
		t.Fatal(got)
	}
	simTestWrite(t, standbyMode, "1")
	simTestWrite(t, standbyState, "ready")
	simTestWrite(t, cellBrokerDir(2)+"/cmd", "")
	standbyReading.Lock()
	old := standbyReading.sample
	standbyReading.sample = standbySample{}
	standbyReading.Unlock()
	t.Cleanup(func() { standbyReading.Lock(); standbyReading.sample = old; standbyReading.Unlock() })
	reg := "0"
	commandMock = func(_ time.Duration, _ []byte, bin string, args ...string) (string, error) {
		if bin == "/opt/mu300/bin/mu300-device" {
			return "u30air", nil
		}
		switch args[len(args)-1] {
		case "AT+CFUN?":
			return "+CFUN: 1\nOK", nil
		case "AT+CEREG?":
			return "+CEREG: 2," + reg + "\nOK", nil
		default:
			return "ERROR", nil
		}
	}
	standbyPoll()
	if r := simStandbyStatus(); truth(r["registered"]) || r["registration"] != "未驻网（本次开机曾收到网络拒绝，原因码 14、15）" {
		t.Fatal(r)
	}
	reg = "5"
	standbyPoll()
	if r := simStandbyStatus(); !truth(r["registered"]) || r["registration"] != "已驻网（漫游）" {
		t.Fatal(r)
	}
}

func TestStandbyRejectFields(t *testing.T) {
	standbyFixture(t)
	const log = "/run/mu300-at4/urc/stty_nr3.log"
	for _, tc := range []struct{ urc, want string }{
		{"+SPERROR: 1,14,\"00101\"\r\n", "14"},
		{" +SPERROR: 1 , 15 , 001001 \n", "15"},
		{"+SPERROR:\t1 ,11 , \"001002\" \r\n+SPERROR: 1,14,00101\n+SPERROR: 1,11,00101\n", "11、14"},
		{"+SPERROR: 1,14,\"00101\n", ""},
		{"+SPERROR: 1,15,00101\"\n", ""},
		{"+SPERROR: 1,11,\"001002\",extra\n", ""},
		{"+SPERROR: 1,15,\"0010020\"\n", ""},
		{"+SPERROR: 2,14,\"00101\"\n+SPERROR: 1,19,\"00101\"\n", ""},
		{"+SPERROR: 1,14,\"00101\"", ""},
		{"payload +SPERROR: 1,14,\"00101\"\n", ""},
	} {
		simTestWrite(t, log, tc.urc)
		if got := standbyRejections(); got != tc.want {
			t.Errorf("rejects = %q, want %q for %q", got, tc.want, tc.urc)
		}
	}
}

func TestStandbyDeferredStatus(t *testing.T) {
	standbyFixture(t)
	simTestWrite(t, standbyMode, "1")
	simTestWrite(t, standbyState, "deferred")
	st := simStandbyStatus()
	if st["state"] != "deferred" || st["radio"] != "off" || st["registration"] != "等待主卡上线后启动" || truth(st["registered"]) {
		t.Fatalf("unexpected deferred standby status: %v", st)
	}
}
