//go:build linux

package main

import (
	"context"
	"net"
	"path/filepath"
	"testing"
)

func TestSingleCommunicationOwner(t *testing.T) {
	m := &DaemonManager{opts: RunOptions{SockPath: filepath.Join(t.TempDir(), "voice.sock")}}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	closeFirst, err := m.startCtlSocket(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer closeFirst()
	if second, e := m.startCtlSocket(ctx); e == nil {
		second()
		t.Fatal("second daemon accepted")
	}
	c, e := net.Dial("unix", m.opts.SockPath)
	if e != nil {
		t.Fatal(e)
	}
	c.Close()
}
