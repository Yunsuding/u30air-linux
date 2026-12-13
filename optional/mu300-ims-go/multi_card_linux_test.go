//go:build linux

package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	simcard "github.com/damonto/wwan-go/sim/card"
)

func TestProfileLeaseAndFIFO(t *testing.T) {
	root := t.TempDir()
	r := newATFIFOReaderAt(2, root)
	r.atLockDir = filepath.Join(root, "lock")
	release, err := r.profileLease(t.Context())
	if err != nil || !r.ownsProfileLease() {
		t.Fatal("missing lease", err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := r.profileLease(ctx); err == nil || !r.ownsProfileLease() {
		t.Fatal("lease stolen")
	}
	if err := os.Rename(r.atLockDir, r.atLockDir+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(r.atLockDir, 0700); err != nil {
		t.Fatal(err)
	}
	release()
	if _, err := os.Stat(r.atLockDir); err != nil {
		t.Fatal("removed a replacement lease")
	}

	fifo := filepath.Join(root, "cmd")
	if err := os.WriteFile(fifo, []byte("untouched"), 0600); err != nil {
		t.Fatal(err)
	}
	if writeProfileFIFO(t.Context(), fifo, "bad") == nil {
		t.Fatal("wrote to regular file")
	}
	if b, err := os.ReadFile(fifo); err != nil || string(b) != "untouched" {
		t.Fatal("changed regular file")
	}
	if err := os.Remove(fifo); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(fifo, 0600); err != nil {
		t.Fatal(err)
	}
	if writeProfileFIFO(t.Context(), fifo, "bad") == nil {
		t.Fatal("accepted FIFO without reader")
	}
	f, err := os.OpenFile(fifo, os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := os.Symlink(fifo, fifo+".link"); err != nil {
		t.Fatal(err)
	}
	if writeProfileFIFO(t.Context(), fifo+".link", "bad") == nil {
		t.Fatal("followed symlink")
	}
	if err := writeProfileFIFO(t.Context(), fifo, "ok\n"); err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 3)
	if _, err := io.ReadFull(f, b); err != nil || string(b) != "ok\n" {
		t.Fatal("bad FIFO transfer", err)
	}
}

// Exercise the actual Linux reader, all four locks, FIFO transport and
// complete switch/readback/AKA sequence. No modem, subprocess or network.
func TestProfileReaderEndToEnd(t *testing.T) {
	for _, lost := range []bool{false, true} {
		t.Run(fmt.Sprintf("lost_reply_%t", lost), func(t *testing.T) {
			root := t.TempDir()
			r := newATFIFOReaderAt(2, root)
			r.selector = newProfileSelector([]string{profileA, profileB}, &voiceHub{})
			r.selector.marker = filepath.Join(root, profilePendingPath)
			r.expectedICCID = profileB
			slot := filepath.Join(root, "run/mu300/sim-slot")
			journal := filepath.Join(root, "etc/mu300/webui-euicc-download.json")
			for _, dir := range []string{r.atDir, filepath.Dir(slot), filepath.Dir(journal)} {
				if !strings.HasPrefix(dir, root+"/") {
					t.Fatal("unsafe fixture path")
				}
				if err := os.MkdirAll(dir, 0700); err != nil {
					t.Fatal(err)
				}
			}
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			auth := func() ([]byte, error) {
				return r.Authenticate3G(ctx, simcard.AuthenticateRequest{
					AID: fixtureBytes(t, "A0000000871002"), Rand: make([]byte, 16), AUTN: make([]byte, 16),
				})
			}
			write := func(path, v string) {
				t.Helper()
				if err := os.WriteFile(path, []byte(v), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if _, err := auth(); err == nil || r.profileSlotReady() {
				t.Fatal("created or accepted missing runtime slot")
			}
			write(slot, "1\n")
			if _, err := auth(); err == nil || r.profileSlotReady() {
				t.Fatal("used primary SIM")
			}
			write(slot, "0\n")
			write(journal, `{"ID":"x","Phase":"unconfirmed"}`)
			if _, err := auth(); err == nil || !strings.Contains(err.Error(), "写卡") {
				t.Fatal("pending download allowed", err)
			}
			write(journal, `{"ID":"x","Phase":"checked"}`)

			if err := syscall.Mkfifo(r.cmdFIFO, 0600); err != nil {
				t.Fatal(err)
			}
			f, err := os.OpenFile(r.cmdFIFO, os.O_RDWR, 0600)
			if err != nil {
				t.Fatal(err)
			}
			defer f.Close()

			type step struct{ cmd, reply string }
			apdu := func(cmd, reply string) step {
				return step{fmt.Sprintf(`AT+CGLA=1,%d,"%s"`, len(cmd), cmd), fmt.Sprintf(`+CGLA: %d,"%s"`, len(reply), reply)}
			}
			const read = "AT+CRSM=176,12258,0,0,10"
			a := step{read, "+CRSM: 144,0,\"980000000000000100F1\""}
			b := step{read, "+CRSM: 144,0,\"980000000000000200F1\""}
			closeChannel := step{"AT+CCHC=1", "OK"}
			begin := []step{
				{"AT+CPIN?", "+CPIN: READY"},
				{`AT+CCHO="A0000005591010FFFFFFFF8900000100"`, "+CCHO: 1"},
				apdu("81E2910006BF3E035C015A00", "BF3E125A10890123456789999999999999999999999000"),
			}
			list := func(x, y string) step {
				return apdu("81E291000BBF2D085C065A4F9F70959900", "BF2D50A04E"+
					"E3255A0A980000000000000100F14F10A0000005591010FFFFFFFF89000010009F7001"+x+"950102"+
					"E3255A0A980000000000000200F14F10A0000005591010FFFFFFFF89000010019F7001"+y+"9501029000")
			}
			enable := apdu("81E2910014BF3111A00C5A0A980000000000000200F18101FF00", "BF31038001009000")
			if lost {
				enable.reply = ""
			}
			steps := append([]step{a}, begin...)
			steps = append(steps, list("01", "00"), closeChannel)
			steps = append(steps, begin...)
			steps = append(steps, enable, closeChannel)
			if !lost {
				steps = append(steps, b)
				steps = append(steps, begin...)
				steps = append(steps, list("00", "01"), closeChannel, b, b,
					step{`AT+CCHO="A0000000871002"`, "1"},
					apdu("0188008122"+strings.Repeat("10"+strings.Repeat("00", 16), 2)+"00", "AA9000"), closeChannel)
			}
			done := make(chan int, 1)
			go func() {
				i := 0
				defer func() { done <- i }()
				sc := bufio.NewScanner(f)
				for sc.Scan() && sc.Text() != "" {
					parts := strings.Fields(sc.Text())
					if len(parts) != 3 || filepath.Dir(parts[1]) != r.atDir || !strings.HasPrefix(filepath.Base(parts[1]), "answer.") {
						t.Error("invalid FIFO request")
						return
					}
					reply := "ERROR"
					if i < len(steps) && parts[2] == steps[i].cmd {
						reply = steps[i].reply
					} else {
						t.Errorf("unexpected AT command at step %d", i)
					}
					i++
					if os.WriteFile(parts[1]+".part", []byte(reply+"\n"), 0600) != nil || os.Rename(parts[1]+".part", parts[1]) != nil {
						t.Error("test broker failed")
						return
					}
				}
			}()
			result, err := auth()
			if lost {
				if err == nil || !r.selector.blocked() {
					t.Error("lost result did not block")
				}
				if _, err := auth(); err == nil {
					t.Error("replayed uncertain request")
				}
			} else if err != nil || string(result) != "\xAA" || r.selector.blocked() {
				t.Error("expected verified profile and AKA", err)
			}
			if _, err := f.WriteString("\n"); err != nil {
				t.Fatal(err)
			}
			if count := <-done; count != len(steps) {
				t.Fatalf("dispatched %d of %d commands", count, len(steps))
			}
			if _, err := os.Lstat(r.atLockDir); !os.IsNotExist(err) {
				t.Error("lease leaked")
			}
		})
	}
}
