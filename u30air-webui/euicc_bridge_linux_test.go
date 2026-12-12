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
)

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
}
