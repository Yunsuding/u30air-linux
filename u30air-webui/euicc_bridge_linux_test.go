package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestEULinuxInstallerLock(t *testing.T) {
	simSandbox(t)
	lock := pathFor("/run/u30air-deploy.lock")
	release, err := euBeginWrite()
	if err != nil {
		t.Fatal(err)
	}
	if !euControlBusy(lock) {
		t.Error("write lock not visible on the installer path")
	}
	if flock, err := exec.LookPath("flock"); err == nil {
		cmd := exec.Command(flock, "-n", lock, "true")
		if err := cmd.Run(); err == nil || cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != 1 {
			t.Error("installer did not observe a busy lock", err)
		}
	}
	release()
	if euControlBusy(lock) {
		t.Fatal("write lock not released")
	}
	f, err := os.OpenFile(lock, os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if r := simAPI("euicc.download", M{"smdp": "test.invalid"}); r["accepted"] != false {
		t.Fatal("write accepted during deployment")
	}
}

func TestEULinuxPTY(t *testing.T) {
	if _, e := os.Stat("/dev/ptmx"); e != nil {
		t.Skip("devpts unavailable")
	}
	master, slave, err := euOpenPTY()
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	b := &euBridge{send: func(cmd string, _ int) (string, error) {
		if cmd == `AT+CCHO="`+euAidA+`"` {
			return "+CCHO: 2\nOK", nil
		}
		return "OK", nil
	}}
	go func() { defer close(done); b.serve(master) }()
	defer func() {
		slave.Close()
		master.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("PTY reader did not exit")
		}
	}()
	if _, e := io.WriteString(slave, "AT+CCHO=\""+euAidA+"\"\r\nAT+CCHC=2\r"); e != nil {
		t.Fatal(e)
	}
	replies := make(chan string, 1)
	go func() {
		rd := bufio.NewReader(slave)
		text := ""
		for i := 0; i < 3; i++ {
			s, e := rd.ReadString('\n')
			if e != nil {
				break
			}
			text += strings.TrimSpace(s) + " "
		}
		replies <- text
	}()
	select {
	case result := <-replies:
		if result != "+CCHO: 2 OK OK " {
			t.Errorf("unexpected PTY response %q", result)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("PTY timeout")
	}
}
func TestEULinuxFIFOAndFlock(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "eu.lock")
	f, e := euFlock(path)
	if e != nil {
		t.Fatal(e)
	}
	if !euControlBusy(path) {
		t.Error("flock not visible")
	}
	f.Close()
	if euControlBusy(path) {
		t.Fatal("flock was not released")
	}
	cmd := filepath.Join(root, "cmd")
	if e = syscall.Mkfifo(cmd, 0600); e != nil {
		t.Fatal(e)
	}
	busy := func() bool { return false }
	release, e := euLease(root, busy)
	if e != nil {
		t.Fatal(e)
	}
	defer release()
	server, e := os.OpenFile(cmd, os.O_RDWR, 0600)
	if e != nil {
		t.Fatal(e)
	}
	defer server.Close()
	names := make(chan string, 2)
	go func() {
		rd := bufio.NewReader(server)
		for i := 0; i < 2; i++ {
			line, err := rd.ReadString('\n')
			fields := strings.Fields(line)
			if err != nil || len(fields) != 3 || fields[0] != "1" || fields[2] != "AT+CPIN?" || filepath.Dir(fields[1]) != root {
				return
			}
			names <- fields[1]
			_ = os.WriteFile(fields[1]+".part", []byte(fmt.Sprintf("%d\r\nOK", i)), 0600)
			_ = os.Rename(fields[1]+".part", fields[1])
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for i := 0; i < 2; i++ {
		reply, err := euSendFIFO(ctx, root, "AT+CPIN?", 1, busy)
		if err != nil || reply != fmt.Sprintf("%d\nOK", i) {
			t.Fatal(err, reply)
		}
	}
	if a, b := <-names, <-names; a == b || euExists(a) || euExists(b) {
		t.Error("responses reused or leaked")
	}

	// An empty answer.<id> file written on daemon timeout must surface as an AT timeout error.
	go func() {
		rd := bufio.NewReader(server)
		line, err := rd.ReadString('\n')
		fields := strings.Fields(line)
		if err != nil || len(fields) != 3 {
			return
		}
		_ = os.WriteFile(fields[1], []byte("  \r\n"), 0600)
	}()
	if reply, err := euSendFIFO(ctx, root, "AT+CPIN?", 1, busy); err == nil || reply != "" {
		t.Fatalf("expected timeout error on empty answer file, got reply=%q err=%v", reply, err)
	}
}
