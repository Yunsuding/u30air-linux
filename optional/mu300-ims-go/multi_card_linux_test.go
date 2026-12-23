//go:build linux

package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	simcard "github.com/damonto/wwan-go/sim/card"
)

func TestSingleATFullFIFOReleasesLocks(t *testing.T) {
	root := t.TempDir()
	r := newATFIFOReaderAt(2, root)
	run := filepath.Join(root, "run/mu300")
	for _, dir := range []string{run, r.atDir} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(run, "sim-slot"), []byte("0\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(r.cmdFIFO, 0600); err != nil {
		t.Fatal(err)
	}
	fd, err := syscall.Open(r.cmdFIFO, syscall.O_RDWR|syscall.O_NONBLOCK, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(fd)
	block := make([]byte, os.Getpagesize())
	for {
		if _, err := syscall.Write(fd, block); errors.Is(err, syscall.EAGAIN) {
			break
		} else if err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := r.ReadIMEI(ctx)
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "FIFO") {
			t.Fatal("expected a failed FIFO write", err)
		}
	case <-ctx.Done():
		// Unstick a regressed blocking writer before ending the test.
		_, _ = syscall.Read(fd, block)
		t.Fatal("AT write blocked on full FIFO")
	}
	if _, err := os.Stat(r.atLockDir); !os.IsNotExist(err) {
		t.Fatal("AT lock still present", err)
	}
	f, err := acquireEuiccFlock(t.Context(), filepath.Join(run, "euicc.lock"), 0)
	if err != nil {
		t.Fatal("eUICC lock still held", err)
	}
	f.Close()
}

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
			r.refreshSettle = 5 * time.Millisecond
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
			if lost {
				steps = append(steps, enable, closeChannel)
			} else {
				steps = append(steps, enable)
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

// The selector compares the raw 16 EID bytes, not their hex form.
const testRawEID = "\x89\x01\x23\x45\x67\x89\x99\x99\x99\x99\x99\x99\x99\x99\x99\x99"

func TestProfileLinuxZombieLockISDRAndRefreshFallback(t *testing.T) {
	root := t.TempDir()
	r := newATFIFOReaderAt(2, root)
	r.atLockDir = filepath.Join(root, "lock")
	if err := os.MkdirAll(r.atLockDir, 0700); err != nil {
		t.Fatal(err)
	}
	// PID 999999999 is non-existent (ESRCH): stale lock must be reclaimed safely.
	if err := os.WriteFile(filepath.Join(r.atLockDir, "pid"), []byte("999999999\n"), 0600); err != nil {
		t.Fatal(err)
	}
	release, err := r.profileLease(t.Context())
	if err != nil || !r.ownsProfileLease() {
		t.Fatalf("failed to reclaim zombie lock: %v", err)
	}
	defer release()

	slot := filepath.Join(root, "run", "mu300", "sim-slot")
	_ = os.MkdirAll(filepath.Dir(slot), 0700)
	_ = os.WriteFile(slot, []byte("0\n"), 0600)
	_ = os.MkdirAll(r.atDir, 0700)
	if err := syscall.Mkfifo(r.cmdFIFO, 0600); err != nil {
		t.Fatal(err)
	}
	f, err := os.OpenFile(r.cmdFIFO, os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()

	s := newProfileSelector([]string{profileA, profileB}, &voiceHub{})
	s.switching.Store(true)
	r.selector = s

	type step struct{ cmd, reply string }
	apdu := func(cmd, reply string) step {
		return step{fmt.Sprintf(`AT+CGLA=1,%d,"%s"`, len(cmd), cmd), fmt.Sprintf(`+CGLA: %d,"%s"`, len(reply), reply)}
	}
	steps := []step{
		{"AT+CPIN?", "+CPIN: READY"},
		{fmt.Sprintf(`AT+CCHO="%s"`, isdRAID), "ERROR"},
		{"AT+CRSM=178,12032,1,4,64", `+CRSM: 144,0,"61124F10A0000005591010FFFFFFFF8900050500"`},
		{"AT+CRSM=178,12032,2,4,64", "+CRSM: 106,131"},
		{`AT+CCHO="A0000005591010FFFFFFFF8900050500"`, "+CCHO: 1"},
		apdu("81E2910006BF3E035C015A00", "BF3E125A10890123456789999999999999999999999000"),
		apdu("81E2910014BF3111A00C5A0A980000000000000200F18101FF00", "BF31038001059000"),
		apdu("81E2910014BF3111A00C5A0A980000000000000200F181010000", "BF31038001009000"),
		{"AT+CCHC=1", "OK"},
	}
	done := make(chan int, 1)
	go func() {
		i := 0
		defer func() { done <- i }()
		sc := bufio.NewScanner(f)
		for sc.Scan() && sc.Text() != "" {
			parts := strings.Fields(sc.Text())
			reply := "ERROR"
			if i < len(steps) && parts[2] == steps[i].cmd {
				reply = steps[i].reply
			} else {
				t.Errorf("unexpected cmd at %d: %q", i, parts[2])
			}
			i++
			_ = os.WriteFile(parts[1]+".part", []byte(reply+"\n"), 0600)
			_ = os.Rename(parts[1]+".part", parts[1])
		}
	}()
	if err := r.enableProfile(t.Context(), testRawEID, profileB); err != nil {
		t.Fatalf("expected EF_DIR ISD-R + refresh=0 fallback to succeed: %v", err)
	}
	_ = f.Close()
	if got := <-done; got != len(steps) {
		t.Fatalf("ran %d of %d commands", got, len(steps))
	}
}

func TestProfileLeaseConcurrentReclaimContention(t *testing.T) {
	root := t.TempDir()
	lockDir := filepath.Join(root, "lock")
	if err := os.MkdirAll(lockDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(lockDir, "pid"), []byte("999999999\n"), 0600); err != nil {
		t.Fatal(err)
	}

	// Verify .reclaim flock prevents reclaiming while held by another reclaimer.
	reclaimFile, err := os.OpenFile(lockDir+".reclaim", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if err := syscall.Flock(int(reclaimFile.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = reclaimFile.Close()
		t.Fatal(err)
	}
	rGuard := newATFIFOReaderAt(2, root)
	rGuard.atLockDir = lockDir
	ctxGuard, cancelGuard := context.WithTimeout(t.Context(), 150*time.Millisecond)
	_, gerr := rGuard.profileLease(ctxGuard)
	cancelGuard()
	if gerr == nil {
		_ = syscall.Flock(int(reclaimFile.Fd()), syscall.LOCK_UN)
		_ = reclaimFile.Close()
		t.Fatal("profileLease proceeded while .reclaim lock was held")
	}
	if _, err := os.Lstat(lockDir); err != nil {
		_ = syscall.Flock(int(reclaimFile.Fd()), syscall.LOCK_UN)
		_ = reclaimFile.Close()
		t.Fatalf("stale lock dir removed despite .reclaim lock: %v", err)
	}
	_ = syscall.Flock(int(reclaimFile.Fd()), syscall.LOCK_UN)
	_ = reclaimFile.Close()

	// Race 12 concurrent reclaimers against the same stale lock dir; none may
	// delete or steal a fellow contender's freshly created lock dir.
	const workers = 12
	var active atomic.Int32
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for range workers {
		wg.Go(func() {
			r := newATFIFOReaderAt(2, root)
			r.atLockDir = lockDir
			release, err := r.profileLease(t.Context())
			if err != nil {
				errs <- err
				return
			}
			if cur := active.Add(1); cur != 1 {
				errs <- fmt.Errorf("concurrent lease owners: %d", cur)
			}
			if !r.ownsProfileLease() {
				errs <- errors.New("lost lease ownership immediately after acquire")
			}
			time.Sleep(8 * time.Millisecond)
			if !r.ownsProfileLease() {
				errs <- errors.New("fresh lock dir deleted by concurrent reclaimer")
			}
			active.Add(-1)
			release()
		})
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	if _, err := os.Lstat(lockDir); !os.IsNotExist(err) {
		t.Fatalf("lock dir leaked after concurrent reclaimers: %v", err)
	}

	// Unremovable stale directory must wait cleanly via sleep instead of tight-spinning.
	if err := os.MkdirAll(filepath.Join(lockDir, "blocker"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(lockDir, "pid"), []byte("999999999\n"), 0600); err != nil {
		t.Fatal(err)
	}
	rUnremovable := newATFIFOReaderAt(2, root)
	rUnremovable.atLockDir = lockDir
	ctxSpin, cancelSpin := context.WithTimeout(t.Context(), 150*time.Millisecond)
	defer cancelSpin()
	start := time.Now()
	if _, err := rUnremovable.profileLease(ctxSpin); err == nil {
		t.Fatal("expected failure on unremovable lock dir")
	}
	if elapsed := time.Since(start); elapsed < 100*time.Millisecond {
		t.Fatalf("expected clean backoff sleep instead of immediate return/spin, elapsed=%v", elapsed)
	}
}

func TestProfileEnableReplyCodeHandling(t *testing.T) {
	runCase := func(t *testing.T, replies []string) error {
		t.Helper()
		root := t.TempDir()
		r := newATFIFOReaderAt(2, root)
		slot := filepath.Join(root, "run", "mu300", "sim-slot")
		_ = os.MkdirAll(filepath.Dir(slot), 0700)
		_ = os.WriteFile(slot, []byte("0\n"), 0600)
		_ = os.MkdirAll(r.atDir, 0700)
		if err := syscall.Mkfifo(r.cmdFIFO, 0600); err != nil {
			t.Fatal(err)
		}
		f, err := os.OpenFile(r.cmdFIFO, os.O_RDWR, 0600)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()

		s := newProfileSelector([]string{profileA, profileB}, &voiceHub{})
		s.switching.Store(true)
		r.selector = s
		// The caller (exclusiveProfile) holds the AT lease in production.
		release, err := r.profileLease(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		defer release()

		type step struct{ cmd, reply string }
		apdu := func(cmd, reply string) step {
			return step{fmt.Sprintf(`AT+CGLA=1,%d,"%s"`, len(cmd), cmd), fmt.Sprintf(`+CGLA: %d,"%s"`, len(reply), reply)}
		}
		steps := []step{
			{"AT+CPIN?", "+CPIN: READY"},
			{fmt.Sprintf(`AT+CCHO="%s"`, isdRAID), "+CCHO: 1"},
			apdu("81E2910006BF3E035C015A00", "BF3E125A10890123456789999999999999999999999000"),
			apdu("81E2910014BF3111A00C5A0A980000000000000200F18101FF00", replies[0]),
		}
		if len(replies) > 1 {
			steps = append(steps, apdu("81E2910014BF3111A00C5A0A980000000000000200F181010000", replies[1]))
		}
		steps = append(steps, step{"AT+CCHC=1", "OK"})

		done := make(chan int, 1)
		go func() {
			i := 0
			defer func() { done <- i }()
			sc := bufio.NewScanner(f)
			for sc.Scan() && sc.Text() != "" {
				parts := strings.Fields(sc.Text())
				reply := "ERROR"
				if i < len(steps) && parts[2] == steps[i].cmd {
					reply = steps[i].reply
				} else {
					t.Errorf("unexpected cmd at %d: %q", i, parts[2])
				}
				i++
				_ = os.WriteFile(parts[1]+".part", []byte(reply+"\n"), 0600)
				_ = os.Rename(parts[1]+".part", parts[1])
			}
		}()

		err = r.enableProfile(t.Context(), testRawEID, profileB)
		_ = f.Close()
		if got := <-done; got != len(steps) {
			t.Fatalf("ran %d of %d commands", got, len(steps))
		}
		return err
	}

	for _, code := range []string{"01", "02", "03", "04"} {
		err := runCase(t, []string{"BF31038001" + code + "9000"})
		if !errors.Is(err, errProfileRefused) {
			t.Fatalf("code %s: expected immediate errProfileRefused without second APDU, got %v", code, err)
		}
	}
	if err := runCase(t, []string{"BF31038001079000"}); !errors.Is(err, errProfileUncertain) {
		t.Fatalf("out-of-range code 7: expected errProfileUncertain without second APDU, got %v", err)
	}
	if err := runCase(t, []string{"BF31038001069000", "BF31038001009000"}); err != nil {
		t.Fatalf("code 6 fallback to refresh=0 should succeed, got %v", err)
	}
	if err := runCase(t, []string{"BF31038001059000", "BF31038001079000"}); !errors.Is(err, errProfileUncertain) {
		t.Fatalf("out-of-range fallback code 7: expected errProfileUncertain, got %v", err)
	}
}

func TestProfileEnableRefreshSkipsCloseAndSettles(t *testing.T) {
	if def := newATFIFOReader(2).refreshSettle; def < time.Second {
		t.Fatalf("expected default refreshSettle >= 1s, got %v", def)
	}
	for _, tc := range []struct {
		name       string
		reply      string
		settle     time.Duration
		cancelAt   time.Duration
		wantErr    error
		minElapsed time.Duration
	}{
		{name: "sw_9000", reply: "BF31038001009000", settle: 40 * time.Millisecond, minElapsed: 35 * time.Millisecond},
		{name: "sw_910b", reply: "BF3103800100910B", settle: 40 * time.Millisecond, minElapsed: 35 * time.Millisecond},
		{name: "ctx_cancelled_during_settle", reply: "BF31038001009000", settle: 5 * time.Second, cancelAt: 100 * time.Millisecond, wantErr: errProfileUncertain},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			r := newATFIFOReaderAt(2, root)
			r.refreshSettle = tc.settle
			slot := filepath.Join(root, "run", "mu300", "sim-slot")
			_ = os.MkdirAll(filepath.Dir(slot), 0700)
			_ = os.WriteFile(slot, []byte("0\n"), 0600)
			_ = os.MkdirAll(r.atDir, 0700)
			if err := syscall.Mkfifo(r.cmdFIFO, 0600); err != nil {
				t.Fatal(err)
			}
			f, err := os.OpenFile(r.cmdFIFO, os.O_RDWR, 0600)
			if err != nil {
				t.Fatal(err)
			}
			defer f.Close()

			s := newProfileSelector([]string{profileA, profileB}, &voiceHub{})
			s.switching.Store(true)
			r.selector = s
			// The caller (exclusiveProfile) holds the AT lease in production.
			release, err := r.profileLease(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			defer release()

			type step struct{ cmd, reply string }
			apdu := func(cmd, reply string) step {
				return step{fmt.Sprintf(`AT+CGLA=1,%d,"%s"`, len(cmd), cmd), fmt.Sprintf(`+CGLA: %d,"%s"`, len(reply), reply)}
			}
			steps := []step{
				{"AT+CPIN?", "+CPIN: READY"},
				{fmt.Sprintf(`AT+CCHO="%s"`, isdRAID), "+CCHO: 1"},
				apdu("81E2910006BF3E035C015A00", "BF3E125A10890123456789999999999999999999999000"),
				apdu("81E2910014BF3111A00C5A0A980000000000000200F18101FF00", tc.reply),
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			done := make(chan int, 1)
			go func() {
				i := 0
				defer func() { done <- i }()
				sc := bufio.NewScanner(f)
				for sc.Scan() && sc.Text() != "" {
					parts := strings.Fields(sc.Text())
					reply := "ERROR"
					if i < len(steps) && parts[2] == steps[i].cmd {
						reply = steps[i].reply
					} else {
						t.Errorf("unexpected cmd at %d: %q", i, parts[2])
					}
					i++
					_ = os.WriteFile(parts[1]+".part", []byte(reply+"\n"), 0600)
					_ = os.Rename(parts[1]+".part", parts[1])
					if i == len(steps) && tc.cancelAt > 0 {
						time.AfterFunc(tc.cancelAt, cancel)
					}
				}
			}()

			start := time.Now()
			err = r.enableProfile(ctx, testRawEID, profileB)
			elapsed := time.Since(start)
			_ = f.Close()
			if got := <-done; got != len(steps) {
				t.Fatalf("ran %d of %d commands (AT+CCHC must be skipped on refresh=true success)", got, len(steps))
			}
			if tc.wantErr != nil {
				if !errors.Is(err, tc.wantErr) {
					t.Fatalf("expected error %v, got %v", tc.wantErr, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if elapsed < tc.minElapsed {
				t.Fatalf("expected settle wait >= %v, got %v", tc.minElapsed, elapsed)
			}
		})
	}
}
