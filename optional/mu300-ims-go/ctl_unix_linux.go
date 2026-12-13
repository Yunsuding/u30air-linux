//go:build linux

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

func (m *DaemonManager) startCtlSocket(ctx context.Context) (func(), error) {
	if dir := filepath.Dir(m.opts.SockPath); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return nil, err
		}
	}
	owner, err := os.OpenFile(m.opts.SockPath+".lock", os.O_RDWR|os.O_CREATE, 0600)
	if err != nil {
		return nil, err
	}
	acquired := false
	defer func() {
		if !acquired {
			owner.Close()
		}
	}()
	if err = syscall.Flock(int(owner.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return nil, err
	}
	// A pre-upgrade Python daemon may still own an endpoint without the lock.
	if fi, e := os.Lstat(m.opts.SockPath); e == nil {
		if fi.Mode()&os.ModeSocket == 0 {
			return nil, errors.New("unexpected control path")
		}
		conn, e := net.DialTimeout("unix", m.opts.SockPath, time.Second)
		if e == nil {
			conn.Close()
			return nil, errors.New("communication service already running")
		}
		if !errors.Is(e, syscall.ECONNREFUSED) {
			return nil, e
		}
		if e = os.Remove(m.opts.SockPath); e != nil {
			return nil, e
		}
	} else if !os.IsNotExist(e) {
		return nil, e
	}
	ln, err := net.Listen("unix", m.opts.SockPath)
	if err != nil {
		return nil, err
	}
	if err = os.Chmod(m.opts.SockPath, 0600); err != nil {
		ln.Close()
		return nil, err
	}
	acquired = true

	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
					return
				}
				continue
			}
			go m.handleCtlConn(conn)
		}
	}()

	return func() {
		_ = ln.Close()
		_ = owner.Close()
	}, nil
}

func (m *DaemonManager) handleCtlConn(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(40 * time.Second))

	sc := bufio.NewScanner(conn)
	sc.Buffer(make([]byte, 0, 8192), 64*1024)
	if !sc.Scan() {
		return
	}
	var req ctlRequest
	if err := json.Unmarshal(sc.Bytes(), &req); err != nil {
		writeJSONLine(conn, map[string]any{"ok": 0, "error": "invalid JSON request"})
		return
	}

	writeJSONLine(conn, m.command(req))
}

func writeJSONLine(conn net.Conn, v any) {
	raw, err := json.Marshal(v)
	if err != nil {
		raw = []byte(`{"ok":0,"error":"marshal error"}`)
	}
	raw = append(raw, '\n')
	_, _ = conn.Write(raw)
}
