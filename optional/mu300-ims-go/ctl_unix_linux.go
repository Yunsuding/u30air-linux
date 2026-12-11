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
	"strings"
	"time"
)

type ctlRequest struct {
	Cmd    string `json:"cmd"`
	To     string `json:"to"`
	Text   string `json:"text"`
	Action string `json:"action"`
	Code   string `json:"code"`
	Digits string `json:"digits"`
}

func (m *DaemonManager) startCtlSocket(ctx context.Context) (func(), error) {
	if dir := filepath.Dir(m.opts.SockPath); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return nil, err
		}
	}
	_ = os.Remove(m.opts.SockPath)
	ln, err := net.Listen("unix", m.opts.SockPath)
	if err != nil {
		return nil, err
	}
	_ = os.Chmod(m.opts.SockPath, 0o600)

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
		_ = os.Remove(m.opts.SockPath)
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

	var resp any
	switch strings.ToLower(strings.TrimSpace(req.Cmd)) {
	case "status":
		resp = map[string]any{"ok": 1, "status": m.statusSnapshot()}
	case "reregister":
		select {
		case m.reregCh <- struct{}{}:
		default:
		}
		resp = map[string]any{"ok": 1, "msg": "已触发 ims-go 重连/重新注册"}
	case "send_sms":
		resp = m.handleSendSMS(req.To, req.Text)
	case "ussd":
		resp = m.handleUSSD(req.Action, req.Code)
	case "entitlement":
		resp = m.handleEntitlement()
	case "call":
		resp = m.handleCallControl(req.Action, req.To, req.Digits)
	default:
		resp = map[string]any{"ok": 0, "error": "未知控制指令: " + req.Cmd}
	}
	writeJSONLine(conn, resp)
}

func writeJSONLine(conn net.Conn, v any) {
	raw, err := json.Marshal(v)
	if err != nil {
		raw = []byte(`{"ok":0,"error":"marshal error"}`)
	}
	raw = append(raw, '\n')
	_, _ = conn.Write(raw)
}
