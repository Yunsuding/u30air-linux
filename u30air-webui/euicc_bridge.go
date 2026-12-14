package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// A session owns both the eUICC flock and a broker lease for the whole
// read/write/read sequence. Never acquire a second lease inside an APDU.
type euProgress func(stage, detail string, count int)
type euSession interface {
	run(timeout int, args ...string) map[string]any
	setDownloadProxy(string)
	apduCount() int
	close()
}

type euBridge struct {
	send     func(cmd string, seconds int) (string, error)
	progress euProgress
	channels map[int]bool
	last     int
	count    atomic.Int64
	issueMu  sync.Mutex
	issue    string
}

var (
	euOpenChannel = regexp.MustCompile(`(?m)^(?:\+CCHO:\s*)?([1-9][0-9]*)\s*$`)
	euFrame       = regexp.MustCompile(`\+CGLA:\s*(\d+)\s*,\s*"?([0-9a-fA-F]+)"?`)
	euHex         = regexp.MustCompile(`^(?:[a-fA-F0-9]{2})+$`)
)

func (b *euBridge) setIssue(s string) {
	b.issueMu.Lock()
	b.issue = s
	b.issueMu.Unlock()
}
func (b *euBridge) closeChannel(ch int) {
	if ch == 0 {
		ch = b.last
	}
	if !b.channels[ch] {
		return
	}
	_, _ = b.send(fmt.Sprintf("AT+CCHC=%d", ch), 4)
	delete(b.channels, ch)
	if ch == b.last {
		b.last = 0
		for k := range b.channels {
			b.last = max(b.last, k)
		}
	}
}
func (b *euBridge) respond(line string) string {
	const ok = "OK\r\n"
	fail := func(detail string) string { b.setIssue(detail); return "ERROR\r\n" }
	cmd, body, _ := strings.Cut(strings.ToUpper(strings.TrimSpace(line)), "=")
	body = strings.TrimSpace(body)
	if body == "?" {
		return ok
	}
	switch cmd {
	case "AT+CCHO":
		aid := strings.Trim(body, "\"")
		if !euHex.MatchString(aid) || len(aid) > 32 {
			return fail("无效的 ISD-R AID")
		}
		out, err := b.send(`AT+CCHO="`+aid+`"`, 6)
		if err != nil {
			return fail(err.Error())
		}
		m := euOpenChannel.FindStringSubmatch(out)
		if m == nil {
			return fail("无法打开 ISD-R 逻辑通道，请确认卡片支持 eUICC")
		}
		ch, _ := strconv.Atoi(m[1])
		if ch < 1 || ch > 19 {
			return fail("非法的逻辑通道号")
		}
		if b.channels == nil {
			b.channels = make(map[int]bool)
		}
		b.channels[ch] = true
		b.last = ch
		return fmt.Sprintf("+CCHO: %d\r\n%s", ch, ok)
	case "AT+CCHC":
		// lpac probes unrelated channels at startup. Only close channels opened here.
		if ch, e := strconv.Atoi(body); e == nil {
			b.closeChannel(ch)
		}
		return ok
	case "AT+CGLA":
		parts := strings.SplitN(body, ",", 3)
		if len(parts) != 3 {
			return fail("无效的 APDU 参数")
		}
		ch, err := strconv.Atoi(strings.TrimSpace(parts[0]))
		if ch == 0 {
			ch = b.last
		}
		payload := strings.Trim(strings.TrimSpace(parts[2]), "\"")
		if err != nil || !b.channels[ch] || !euHex.MatchString(payload) || len(payload) > 3072 {
			return fail("APDU 通道或报文无效")
		}
		count := int(b.count.Add(1))
		if b.progress != nil && (count == 1 || count%5 == 0) {
			b.progress("apdu", fmt.Sprintf("正在与 eUICC 交互（第 %d 帧 APDU）", count), count)
		}
		out, err := b.send(fmt.Sprintf(`AT+CGLA=%d,%d,"%s"`, ch, len(payload), payload), 25)
		if err != nil {
			return fail(err.Error())
		}
		m := euFrame.FindStringSubmatch(out)
		if m == nil || !euHex.MatchString(m[2]) {
			return fail("智能卡数据帧交换失败")
		}
		return fmt.Sprintf("+CGLA: %d,\"%s\"\r\n%s", len(m[2]), strings.ToUpper(m[2]), ok)
	}
	// Other modem setup (ATE0, etc.) is local to the virtual terminal.
	return ok
}

func (b *euBridge) serve(pty io.ReadWriter) {
	buf := make([]byte, 4096)
	var line []byte
	for {
		n, err := pty.Read(buf)
		for _, c := range buf[:n] {
			if c != '\r' && c != '\n' {
				if len(line) >= 4096 {
					b.setIssue("虚拟串口命令过长")
					return
				}
				line = append(line, c)
				continue
			}
			if len(line) == 0 {
				continue
			}
			response := b.respond(string(line))
			line = line[:0]
			if _, e := io.WriteString(pty, response); e != nil {
				return
			}
		}
		if err != nil || n == 0 {
			return
		}
	}
}

var euStage = map[string]string{
	"es10x_init":                         "正在与 eUICC 握手",
	"es9p_initiate_authentication":       "正在连接运营商 SM-DP+ 服务器",
	"es10b_authenticate_server":          "芯片正在验证服务器证书",
	"es9p_authenticate_client":           "正在向运营商提交芯片应答",
	"es10b_prepare_download":             "正在准备安全下载通道",
	"es9p_get_bound_profile_package":     "正在下载加密号码包",
	"es10b_load_bound_profile_package":   "正在分片写入 eSIM 配置",
	"es10b_get_euicc_challenge_and_info": "正在读取芯片挑战和证书",
	"es10b_retrieve_notifications_list":  "正在读取待上报回执",
	"es9p_handle_notification":           "正在向运营商同步回执",
}

// os/exec drains stdout concurrently; limit a malformed line without blocking
// the child. Activation codes and raw stderr must never reach the event log.
type euLPAOutput struct {
	bridge    *euBridge
	network   *euStdio
	tail      []byte
	oversized bool
	result    map[string]any
}

func (o *euLPAOutput) line() {
	var msg struct {
		Type    string
		Payload M
	}
	if json.Unmarshal(o.tail, &msg) == nil && msg.Payload != nil && o.result == nil {
		switch msg.Type {
		case "lpa":
			o.result = msg.Payload
			return
		case "progress":
			stage, _ := msg.Payload["message"].(string)
			if text, ok := euStage[stage]; ok && o.bridge.progress != nil {
				o.bridge.progress(stage, text, int(o.bridge.count.Load()))
			}
			return
		case "http":
			if o.network != nil {
				o.network.respond(msg.Payload)
				return
			}
		}
	}
	if o.network != nil {
		o.network.abort()
	}
}

func (o *euLPAOutput) Write(p []byte) (int, error) {
	n := len(p)
	for len(p) > 0 {
		if o.network != nil && o.network.failed {
			break // Keep draining the child without servicing more requests.
		}
		part, rest, done := bytes.Cut(p, []byte{'\n'})
		if len(part)+len(o.tail) > 1<<20 {
			o.oversized = true
			if o.network != nil {
				o.network.abort()
				break
			}
		}
		if !o.oversized {
			o.tail = append(o.tail, part...)
		}
		if !done {
			break
		}
		if !o.oversized && len(o.tail) > 0 {
			o.line()
		}
		o.tail = o.tail[:0]
		o.oversized = false
		p = rest
	}
	return n, nil
}

type euNative struct {
	bridge        *euBridge
	lpac, slave   string
	downloadProxy string
	exchange      euExchange
	prepare       func(*exec.Cmd)
	release       func()
}

func (s *euNative) close()                        { s.release() }
func (s *euNative) apduCount() int                { return int(s.bridge.count.Load()) }
func (s *euNative) setDownloadProxy(proxy string) { s.downloadProxy = proxy }

func (s *euNative) run(seconds int, args ...string) map[string]any {
	b := s.bridge
	b.setIssue("")
	before := b.count.Load()
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(seconds)*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, s.lpac, args...)
	cmd.WaitDelay = 2 * time.Second
	if s.prepare != nil {
		s.prepare(cmd)
	}
	download := len(args) >= 2 && args[0] == "profile" && args[1] == "download"
	mss := "120"
	if download {
		mss = "180"
	}
	pending := func(reason string) map[string]any {
		return map[string]any{"ok": 0, "needs_confirmation": true, "error": reason}
	}
	// Do not inherit proxies, debug switches or service credentials. lpac
	// talks to the modem via the PTY and to our HTTPS client via stdio.
	cmd.Env = []string{"LPAC_APDU=at", "LPAC_APDU_AT_DEVICE=" + s.slave, "LPAC_HTTP=stdio", "LPAC_CUSTOM_ES10X_MSS=" + mss}
	out := &euLPAOutput{bridge: b}
	cmd.Stdout = out
	if download || len(args) >= 2 && args[0] == "notification" && args[1] == "process" {
		in, err := cmd.StdinPipe()
		if err != nil {
			return pending("无法建立安全回传通道，请核实卡片状态")
		}
		defer in.Close()
		stop := context.AfterFunc(ctx, func() { _ = in.Close() })
		defer stop()
		out.network = &euStdio{ctx: ctx, in: in, args: args, proxy: s.downloadProxy, exchange: s.exchange, download: download}
	}
	err := cmd.Run()
	if out.network == nil {
		out.Write([]byte{'\n'})
	}
	b.issueMu.Lock()
	issue := b.issue
	b.issueMu.Unlock()
	code, valid := out.result["code"].(float64)
	if out.network != nil && out.network.download && !out.oversized && len(out.tail) == 0 && !out.network.packageStage &&
		(out.network.count == 0 || (out.network.canceled && !out.network.failed)) && (err != nil || !valid || code != 0) {
		reason, _ := out.result["message"].(string)
		if !valid || reason == "" {
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				reason = fmt.Sprintf("连接 SM-DP+ 服务器或代理连接未就绪 (%ds)", seconds)
			} else {
				reason = "未能连接 SM-DP+ 服务器或下载已取消"
			}
		} else if v, ok := out.result["data"].(string); ok && v != "" {
			reason += ": " + v
		}
		if issue != "" {
			reason = issue + " (" + reason + ")"
		}
		return map[string]any{"ok": 0, "code": int(code), "error": reason}
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return pending(fmt.Sprintf("eSIM 操作超时 (%ds)", seconds))
	}
	if out.network != nil && (err != nil || !valid || code != 0 || len(out.tail) != 0 || !out.network.complete()) {
		return pending("未能确认安全传输结果，请核对号码和回执，勿重复提交")
	}
	if !valid || out.oversized || (code == 0 && err != nil) {
		if issue == "" {
			issue = "lpac 未返回有效结果，请核实卡片状态"
		}
		return pending(issue)
	}
	if code == 0 {
		return map[string]any{"ok": 1, "code": 0, "data": out.result["data"], "apdu_count": int(b.count.Load() - before)}
	}
	reason, _ := out.result["message"].(string)
	if reason == "" {
		reason = "lpac 操作失败"
	}
	if v, ok := out.result["data"].(string); ok && v != "" {
		reason += ": " + v
	}
	if issue != "" {
		reason = issue + " (" + reason + ")"
	}
	return map[string]any{"ok": 0, "code": int(code), "error": reason}
}
