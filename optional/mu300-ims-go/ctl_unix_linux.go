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
	"syscall"
	"time"
)

type ctlRequest struct {
	OperationID string `json:"operation_id"`
	QueryOnly   bool   `json:"query_only"`
	Seconds     int    `json:"seconds"`
	Cmd         string `json:"cmd"`
	To          string `json:"to"`
	Text        string `json:"text"`
	Action      string `json:"action"`
	CallID      string `json:"call_id"`
	StreamID    string `json:"stream_id"`
	PCM         string `json:"pcm"`
	Code        string `json:"code"`
	Digits      string `json:"digits"`
}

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

	var resp any
	switch strings.ToLower(strings.TrimSpace(req.Cmd)) {
	case "status":
		resp = map[string]any{"ok": 1, "status": m.statusSnapshot()}
	case "arm_voice_otp":
		resp = m.armVoice(max(30, min(1800, req.Seconds)))
	case "disarm_voice_otp":
		resp = m.armVoice(0)
	case "reregister":
		select {
		case m.reregCh <- struct{}{}:
		default:
		}
		resp = map[string]any{"ok": 1, "msg": "已触发 ims-go 重连/重新注册"}
	case "send_sms", "sms_status":
		query := req.QueryOnly || strings.EqualFold(strings.TrimSpace(req.Cmd), "sms_status")
		resp = m.smsOnce(req.OperationID, req.To, req.Text, query, m.handleSendSMS)
	case "ussd":
		resp = m.handleUSSD(req.Action, req.Code)
	case "entitlement":
		resp = m.handleEntitlement()
	case "call":
		resp = m.handlePublicCall(req.Action, req.To, req.Digits, req.CallID)
	case "audio":
		resp = m.handleBrowserAudio(req.Action, req.CallID, req.StreamID, req.PCM)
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
