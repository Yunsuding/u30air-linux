package main

import (
	"bytes"
	"cmp"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"mime"
	"mime/quotedprintable"
	"net"
	"net/http"
	"net/mail"
	"net/smtp"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync/atomic"
	"time"
)

const (
	commConf      = "/etc/mu300/webui-comm-push.json"
	commPushStamp = "/etc/mu300/comm-push.stamp"
	commEvents    = "/run/mu300/webui-comm-events.json"
	commSeen      = "/etc/mu300/webui-comm-seen.json"
	commQueue     = "/run/mu300/comm-push-retry.json"
)

var commRound, commDispatch, commTimeouts atomic.Int64

func commConfig() M {
	cfg := M{"enabled": false, "bark_url": "", "tg_bot_token": "", "tg_chat_id": "", "tg_api_base": "", "tg_bot_enabled": false, "webhook_url": "", "webhook_secret": "", "pushplus_token": "", "smtp_host": "", "smtp_port": 465, "smtp_user": "", "smtp_pass": "", "smtp_from": "", "smtp_to": "", "smtp_tls": "ssl", "keyword_blocklist": "", "push_sms": true, "push_calls": true, "auto_hangup_calls": false}
	maps.Copy(cfg, readJSON(commConf))
	return cfg
}
func commEvent(kind, title, detail string, ok bool) {
	_ = commEdit(commEvents, func(doc M) error {
		rows := commListOf(doc["items"])
		doc["items"] = append([]M{{"time": commNow(), "kind": kind, "title": commCut(title, 80), "detail": commCut(detail, 160), "ok": ok}}, rows[:min(29, len(rows))]...)
		return nil
	})
}

func commPreview(s string) string {
	if s == "" {
		return ""
	}
	if r := []rune(s); len(r) > 12 {
		return string(r[:6]) + "••••" + string(r[len(r)-4:])
	}
	return "••••"
}
func commView() M {
	cfg := commConfig()
	out := M{}
	for _, k := range strings.Fields("enabled tg_chat_id tg_api_base tg_bot_enabled smtp_host smtp_port smtp_user smtp_from smtp_to smtp_tls keyword_blocklist push_sms push_calls auto_hangup_calls") {
		out[k] = cfg[k]
	}
	for _, prefix := range []string{"bark", "webhook"} {
		raw := str(cfg[prefix+"_url"])
		preview := ""
		if u, err := url.Parse(raw); err == nil && u.Host != "" {
			preview = u.Scheme + "://" + u.Host + "/" + commPreview(strings.TrimLeft(u.Path, "/"))
		}
		out[prefix+"_preview"], out[prefix+"_configured"] = preview, raw != ""
	}
	tok, plus := str(cfg["tg_bot_token"]), str(cfg["pushplus_token"])
	out["tg_token_set"], out["tg_token_preview"], out["tg_configured"] = tok != "", commPreview(tok), tok != "" && str(cfg["tg_chat_id"]) != ""
	out["pushplus_configured"], out["pushplus_preview"] = plus != "", commPreview(plus)
	out["webhook_secret_set"], out["smtp_pass_set"] = str(cfg["webhook_secret"]) != "", str(cfg["smtp_pass"]) != ""
	out["smtp_configured"] = str(cfg["smtp_host"]) != "" && str(cfg["smtp_to"]) != ""
	events := commListOf(readJSON(commEvents)["items"])
	return M{"ok": 1, "config": out, "retry_queue": pushStats(), "tg_bot": tgStatus(), "events": events[:min(20, len(events))],
		"watcher": M{"last_round_ms": commRound.Load(), "last_dispatch_ms": commDispatch.Load(), "timeouts": commTimeouts.Load()}}
}

func commSave(q M) M {
	patch := M{}
	for _, k := range strings.Fields("enabled push_sms push_calls auto_hangup_calls tg_bot_enabled") {
		if v, ok := q[k]; ok {
			patch[k] = truth(v)
		}
	}
	for _, k := range []string{"bark_url", "webhook_url", "tg_api_base"} {
		if v, ok := q[k]; ok {
			raw := strings.TrimSpace(str(v))
			if k == "tg_api_base" {
				raw = strings.TrimRight(raw, "/")
				if len(raw) > 200 || strings.Contains(raw, "?") {
					return failure("Telegram API 地址无效")
				}
			}
			if raw != "" && !commURL(raw) {
				return failure("请输入有效的 HTTP 或 HTTPS 地址")
			}
			patch[k] = raw
		}
	}
	if v, ok := q["smtp_port"]; ok {
		p := num(v, 0)
		if p < 1 || p > 65535 {
			return failure("SMTP 端口无效")
		}
		patch["smtp_port"] = p
	}
	if v, ok := q["smtp_tls"]; ok {
		if !slices.Contains([]string{"ssl", "starttls", "none"}, str(v)) {
			return failure("SMTP 加密方式无效")
		}
		patch["smtp_tls"] = v
	}
	for k, n := range map[string]int{"tg_chat_id": 192, "smtp_host": 128, "smtp_user": 128, "smtp_from": 128, "smtp_to": 256, "keyword_blocklist": 1024} {
		if v, ok := q[k]; ok {
			patch[k] = commCut(strings.TrimSpace(str(v)), n)
		}
	}
	for _, k := range strings.Fields("tg_bot_token webhook_secret pushplus_token smtp_pass") {
		raw := str(q[k])
		if k != "smtp_pass" {
			raw = strings.TrimSpace(raw)
		}
		if commSecret(raw) {
			patch[k] = commCut(raw, 256)
		}
	}
	for flag, keys := range map[string]string{"clear_bark": "bark_url", "clear_tg": "tg_bot_token tg_chat_id tg_api_base", "clear_webhook": "webhook_url webhook_secret", "clear_pushplus": "pushplus_token", "clear_smtp": "smtp_host smtp_user smtp_pass smtp_from smtp_to"} {
		if truth(q[flag]) {
			for _, k := range strings.Fields(keys) {
				patch[k] = ""
			}
			if flag == "clear_tg" {
				patch["tg_bot_enabled"] = false
			}
		}
	}
	prevRaw, prevReadErr := os.ReadFile(pathFor(commConf))
	prevInfo, prevStatErr := os.Stat(pathFor(commConf))
	_, priorBlocked, wasPending, _ := commInspectStamp(commPushStamp, commPushPending, prevInfo, prevStatErr, "cutoff_ms")
	if err := writeAtomic(commPushPending, []byte("1"), 0600); err != nil {
		commConfGuardBroken.Store(true)
		return failure("无法写入通知提交标记，请检查存储空间")
	}
	if err := commEdit(commConf, func(cfg M) error { maps.Copy(cfg, patch); return nil }); err != nil {
		if !wasPending {
			_ = os.Remove(pathFor(commPushPending))
		}
		return failure("保存通知配置失败，请检查文件")
	}
	rollbackConf := func() {
		var rerr error
		if prevReadErr == nil {
			rerr = writeAtomic(commConf, prevRaw, 0600)
			if rerr == nil && prevStatErr == nil {
				rerr = os.Chtimes(pathFor(commConf), prevInfo.ModTime(), prevInfo.ModTime())
			}
		} else if errors.Is(prevReadErr, os.ErrNotExist) {
			rerr = os.Remove(pathFor(commConf))
		} else {
			rerr = prevReadErr
		}
		if rerr != nil {
			commConfGuardBroken.Store(true)
		} else if !wasPending {
			if rmErr := os.Remove(pathFor(commPushPending)); rmErr != nil && !os.IsNotExist(rmErr) {
				commConfGuardBroken.Store(true)
			}
		}
	}
	info, statErr := os.Stat(pathFor(commConf))
	if statErr != nil {
		rollbackConf()
		return failure("保存通知水位失败，请检查配置文件")
	}
	cutoffMS := info.ModTime().UnixMilli()
	blocked, snapErr := commSnapshotFutureIMS(cutoffMS, priorBlocked)
	if snapErr != nil {
		rollbackConf()
		return failure("校验待推短信水位失败，未保存配置")
	}
	if err := saveJSON(commPushStamp, M{"cutoff_ms": cutoffMS, "conf_mtime_ms": cutoffMS, "blocked_ids": blocked}); err != nil {
		rollbackConf()
		return failure("保存通知水位失败，请检查存储空间")
	}
	if rmErr := os.Remove(pathFor(commPushPending)); rmErr != nil && !os.IsNotExist(rmErr) {
		commConfGuardBroken.Store(true)
		return failure("清理通知提交标记失败，请重试保存")
	}
	commConfGuardBroken.Store(false)
	tgReload()
	res := commView()
	res["msg"] = "通知推送与来电规则已保存"
	return res
}

// Never include a request URL or remote response body in an error: they may
// contain device keys. Credentials are not forwarded to redirect locations.
var commHTTP = func(ctx context.Context, endpoint string, body []byte, headers map[string]string, timeout time.Duration) (int, M) {
	if testRoot != "" {
		return 0, nil
	}
	method := http.MethodPost
	if body == nil {
		method = http.MethodGet
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, bytes.NewReader(body))
	if err != nil {
		return 0, nil
	}
	req.Header.Set("Content-Type", "application/json; charset=utf-8")
	req.Header.Set("User-Agent", "U30Air-WebUI/2.0")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	client := http.Client{Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			commTimeouts.Add(1)
			return 408, nil
		}
		return 0, nil
	}
	defer resp.Body.Close()
	var data M
	decoder := json.NewDecoder(io.LimitReader(resp.Body, 2<<20))
	decoder.UseNumber()
	if decoder.Decode(&data) != nil {
		data = nil
	}
	return resp.StatusCode, data
}

type pushJob struct {
	Title         string `json:"title"`
	Body          string `json:"body"`
	Category      string `json:"category"`
	OTP           string `json:"otp_code"`
	Meta          M      `json:"meta"`
	Channel       string `json:"channel"`
	Target        string `json:"target"`
	smsKey        string // Internal event fingerprint shared by all durable SMS sources.
	smsCreated    int    // First observation time, including after a reboot.
	smsObservedMS int64  // Original IMS inbox clock for first admission only.
}

type pushRecipient struct{ channel, id, address string }

func commSplit(s string) []string {
	var out []string
	for _, item := range regexp.MustCompile(`[,;\s]+`).Split(s, -1) {
		if item != "" && !slices.Contains(out, item) {
			out = append(out, item)
		}
	}
	return out
}

// Python's retry file indexes targets using json.dumps with its default
// separator. Keep those opaque IDs stable across a backend upgrade.
func pushID(parts ...string) string {
	v := make([]string, len(parts))
	for i, p := range parts {
		var b bytes.Buffer
		enc := json.NewEncoder(&b)
		enc.SetEscapeHTML(false)
		_ = enc.Encode(p)
		var text strings.Builder
		for _, r := range strings.TrimSpace(b.String()) {
			switch {
			case r < 127:
				text.WriteRune(r)
			case r <= 65535:
				fmt.Fprintf(&text, "\\u%04x", r)
			default:
				r -= 0x10000
				fmt.Fprintf(&text, "\\u%04x\\u%04x", 0xd800+(r>>10), 0xdc00+(r&1023))
			}
		}
		v[i] = text.String()
	}
	return commDigest("[" + strings.Join(v, ", ") + "]")[:24]
}

func pushTargets(cfg M, j pushJob) []pushRecipient {
	ch := strings.ToLower(strings.TrimSpace(j.Channel))
	if alias := map[string]string{"tg": "telegram", "mail": "email", "smtp": "email", "wh": "webhook"}[ch]; alias != "" {
		ch = alias
	}
	var out []pushRecipient
	add := func(name, addr string, parts ...string) {
		if addr == "" || ch != "" && ch != "all" && ch != name {
			return
		}
		id := pushID(append([]string{name}, parts...)...)
		if j.Target == "" || j.Target == id {
			out = append(out, pushRecipient{name, id, addr})
		}
	}
	bark := strings.TrimRight(str(cfg["bark_url"]), "/")
	add("bark", bark, bark)
	if tok := str(cfg["tg_bot_token"]); tok != "" {
		for i, chat := range commSplit(str(cfg["tg_chat_id"])) {
			if i == 5 {
				break
			}
			add("telegram", chat, tgBase(cfg), tok, chat)
		}
	}
	pp := str(cfg["pushplus_token"])
	add("pushplus", pp, pp)
	if host := str(cfg["smtp_host"]); host != "" {
		for _, dest := range commSplit(str(cfg["smtp_to"])) {
			add("email", dest, host, dest)
		}
	}
	wh := str(cfg["webhook_url"])
	add("webhook", wh, wh)
	return out
}
func pushEmail(cfg M, to string, j pushJob) error {
	if testRoot != "" {
		return errors.New("mail disabled in tests")
	}
	user, host := str(cfg["smtp_user"]), str(cfg["smtp_host"])
	from := cmp.Or(str(cfg["smtp_from"]), user, "u30air@localhost")
	sender, err := mail.ParseAddress(from)
	if err != nil {
		return err
	}
	dest, err := mail.ParseAddress(to)
	if err != nil {
		return err
	}
	tlsCfg := &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}
	addr := net.JoinHostPort(host, str(cfg["smtp_port"]))
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	var conn net.Conn
	if cfg["smtp_tls"] == "ssl" {
		conn, err = tls.DialWithDialer(dialer, "tcp", addr, tlsCfg)
	} else {
		conn, err = dialer.Dial("tcp", addr)
	}
	if err != nil {
		return err
	}
	defer conn.Close()
	return pushSMTP(conn, cfg, sender, dest, j)
}

// Some SMTP relays advertise LOGIN only. Apply the same transport and host
// checks as net/smtp.PlainAuth before answering either challenge.
type commLoginAuth struct {
	plain      smtp.Auth
	user, pass string
	step       int
}

func (a *commLoginAuth) Start(info *smtp.ServerInfo) (string, []byte, error) {
	if _, _, err := a.plain.Start(info); err != nil {
		return "", nil, err
	}
	a.step = 0
	return "LOGIN", nil, nil
}

func (a *commLoginAuth) Next(_ []byte, more bool) ([]byte, error) {
	if !more {
		return nil, nil
	}
	a.step++
	switch a.step {
	case 1:
		return []byte(a.user), nil
	case 2:
		return []byte(a.pass), nil
	}
	return nil, errors.New("无效的邮件登录响应")
}

func pushSMTP(conn net.Conn, cfg M, sender, dest *mail.Address, j pushJob) error {
	user, pass, host := str(cfg["smtp_user"]), str(cfg["smtp_pass"]), str(cfg["smtp_host"])
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	client, err := smtp.NewClient(conn, host)
	if err != nil {
		return err
	}
	defer client.Close()
	if cfg["smtp_tls"] == "starttls" {
		if err = client.StartTLS(&tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}); err != nil {
			return err
		}
	}
	if user != "" && pass != "" {
		_, offered := client.Extension("AUTH")
		methods := strings.Fields(strings.ToUpper(offered))
		auth := smtp.PlainAuth("", user, pass, host)
		switch {
		case slices.Contains(methods, "CRAM-MD5"):
			auth = smtp.CRAMMD5Auth(user, pass)
		case slices.Contains(methods, "LOGIN") && !slices.Contains(methods, "PLAIN"):
			auth = &commLoginAuth{plain: auth, user: user, pass: pass}
		}
		if err = client.Auth(auth); err != nil {
			return err
		}
	}
	if err = client.Mail(sender.Address); err != nil {
		return err
	}
	if err = client.Rcpt(dest.Address); err != nil {
		return err
	}
	data, err := client.Data()
	if err != nil {
		return err
	}
	subject := strings.NewReplacer("\n", " ", "\r", " ").Replace(commCut(j.Title, 180))
	if _, err = fmt.Fprintf(data, "From: %s\r\nTo: %s\r\nSubject: %s\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n", sender, dest, mime.QEncoding.Encode("utf-8", subject)); err != nil {
		return err
	}
	qp := quotedprintable.NewWriter(data)
	if _, err = io.WriteString(qp, j.content()); err != nil {
		return err
	}
	if err = qp.Close(); err != nil {
		return err
	}
	if err = data.Close(); err != nil {
		return err
	}
	_ = client.Quit()
	return nil
}
func (j pushJob) cardTag() string {
	label := strings.TrimSpace(str(j.Meta["card_label"]))
	phone := strings.TrimSpace(str(j.Meta["card_phone"]))
	if label != "" && phone != "" && label != phone && !strings.Contains(label, phone) {
		return label + " " + phone
	}
	if label != "" {
		return label
	}
	return phone
}

func (j pushJob) displayBody() string {
	card := j.cardTag()
	if card == "" {
		return j.Body
	}
	prefix := "接收号码: " + card
	if j.Body == prefix || strings.HasPrefix(j.Body, prefix+"\n") {
		return j.Body
	}
	if j.Body == "" {
		return prefix
	}
	return prefix + "\n" + j.Body
}

func (j pushJob) content() string {
	body := j.displayBody()
	if j.OTP != "" {
		return "验证码: " + j.OTP + "\n\n" + body
	}
	return body
}

func pushDeliver(ctx context.Context, cfg M, j pushJob, t pushRecipient) (bool, string) {
	var payload M
	headers := map[string]string{}
	endpoint := t.address
	switch t.channel {
	case "bark":
		u, err := url.Parse(endpoint)
		if err != nil {
			return false, "地址无效"
		}
		payload = M{"title": j.Title, "body": j.displayBody(), "group": "U30Air"}
		if i := strings.LastIndex(u.Path, "/"); i >= 0 {
			key := u.Path[i+1:]
			if key != "push" && key != "" {
				payload["device_key"] = key
				u.Path = u.Path[:i] + "/push"
			}
		} else {
			u.Path = "/push"
		}
		endpoint = u.String()
		if j.OTP != "" {
			payload["copy"], payload["autoCopy"] = j.OTP, "1"
		}
	case "telegram":
		payload = M{"chat_id": t.address, "text": tgFormat(j), "parse_mode": "HTML", "disable_web_page_preview": true}
		code, r := tgRequest(ctx, cfg, "sendMessage", payload, 8)
		if code == 400 {
			code, r = tgRequest(ctx, cfg, "sendMessage", M{"chat_id": t.address, "text": commCut(j.Title+"\n"+j.content(), 3800)}, 8)
		}
		return code == 200 && truth(r["ok"]), fmt.Sprintf("HTTP %d", code)
	case "webhook":
		payload = M{"event": j.Category, "title": j.Title, "body": j.Body, "otp_code": j.OTP, "meta": obj(j.Meta), "timestamp": time.Now().Unix()}
		if secret := str(cfg["webhook_secret"]); secret != "" {
			mac := hmac.New(sha256.New, []byte(secret))
			_, _ = mac.Write(commJSON(payload))
			headers["X-Webhook-Secret"], headers["X-Webhook-Signature-256"] = secret, fmt.Sprintf("sha256=%x", mac.Sum(nil))
		}
	case "pushplus":
		endpoint = "https://www.pushplus.plus/send"
		payload = M{"token": t.address, "title": commCut(j.Title, 100), "content": j.content(), "template": "txt"}
	case "email":
		if pushEmail(cfg, t.address, j) != nil {
			return false, "邮件投递失败，请检查地址、加密及授权设置"
		}
		return true, "已发送"
	default:
		return false, "不支持的通道"
	}
	code, reply := commHTTP(ctx, endpoint, commJSON(payload), headers, 8*time.Second)
	if (t.channel == "pushplus" || t.channel == "bark") && reply["code"] != nil && num(reply["code"], 0) != 200 {
		return false, "服务未接受通知"
	}
	if code == 0 {
		return false, "连接失败"
	}
	return code >= 200 && code < 300, fmt.Sprintf("HTTP %d", code)
}

func commPush(title, body, category, otp string, meta M, background bool) M {
	return pushDispatch(pushJob{Title: title, Body: body, Category: category, OTP: otp, Meta: meta}, false, background)
}
func pushPlan(cfg M, j pushJob) ([]pushRecipient, M) {
	if j.Category != "test" {
		flag := map[string]string{"sms": "push_sms", "call": "push_calls", "flash_sms": "push_sms"}[j.Category]
		if !truth(cfg["enabled"]) || flag != "" && (!truth(cfg[flag]) || j.Meta["source"] == "vowifi" && !truth(voConfig()[flag])) {
			return nil, M{"ok": 0, "skipped": true, "error": "通知已停用"}
		}
		if j.Target == "" && j.Category == "sms" && j.Meta["source"] == "vowifi" {
			at := j.smsObservedMS
			if at == 0 {
				// Legacy or unpersisted events only have a whole-second clock.
				at = int64(num(j.Meta["created_at"], 0)) * 1000
			}
			if !smsIMSCurrentEvent(commEventDigest(j.Meta), at, j.OTP != "") {
				return nil, M{"ok": 0, "skipped": true, "error": "短信已过期或无法确认原通知设置"}
			}
		}
		hay := strings.ToLower(j.Title + "\n" + j.Body)
		for _, kw := range strings.FieldsFunc(str(cfg["keyword_blocklist"]), func(r rune) bool { return strings.ContainsRune("\r\n,，", r) }) {
			if word := strings.TrimSpace(kw); word != "" && strings.Contains(hay, strings.ToLower(word)) {
				commEvent(j.Category, "[已过滤] "+j.Title, "命中屏蔽词", true)
				return nil, M{"ok": 0, "skipped": true, "blocked_keyword": word}
			}
		}
	}
	recipients := pushTargets(cfg, j)
	if len(recipients) == 0 {
		return nil, failure("尚未配置该推送通道，或接收目标已变更")
	}
	return recipients, nil
}
func pushDispatch(j pushJob, retry, background bool) M {
	start := time.Now()
	cfg := commConfig()
	recipients, skipped := pushPlan(cfg, j)
	if skipped != nil {
		return skipped
	}
	if j.Category != "test" && !retry {
		ok, err := pushPrepare(j, recipients, background)
		if err != nil {
			return M{"ok": 0, "queue_error": true, "error": pushQueueError(err)}
		}
		if !ok {
			return M{"ok": 0, "skipped": true, "dedup": true}
		}
		if background {
			select {
			case pushKick <- struct{}{}:
			default:
			}
			return M{"ok": 1, "queued": true}
		}
	}
	targets, channels := []M{}, []M{}
	var queueErr error
	success := 0
	counts := map[string][2]int{}
	for _, t := range recipients {
		ok, detail := pushDeliver(context.Background(), cfg, j, t)
		c := counts[t.channel]
		c[1]++
		if ok {
			c[0]++
			success++
		} else if j.Category != "test" && j.Target == "" {
			if err := pushQueueFailure(j, t, detail); err != nil {
				queueErr = err
			}
		}
		counts[t.channel] = c
		targets = append(targets, M{"channel": t.channel, "target": t.id, "ok": ok, "detail": detail})
	}
	var parts []string
	for _, name := range []string{"Bark", "Telegram", "PushPlus", "Email", "Webhook"} {
		v := counts[strings.ToLower(name)]
		if v[1] == 0 {
			continue
		}
		detail := fmt.Sprintf("%d/%d 成功", v[0], v[1])
		channels = append(channels, M{"name": name, "ok": v[0] == v[1], "detail": detail})
		parts = append(parts, name+" "+detail)
	}
	ok := 0
	if success == len(recipients) {
		ok = 1
	}
	summary := strings.Join(parts, "；")
	commEvent(j.Category, j.Title, summary, ok == 1)
	if j.Category == "keepalive" && success > 0 {
		voAck(j.Meta, true)
	}
	commDispatch.Store(time.Since(start).Milliseconds())
	result := M{"ok": ok, "partial": success > 0 && ok == 0, "summary": summary, "targets": targets, "channels": channels}
	if queueErr != nil {
		result["queue_error"], result["error"] = true, pushQueueError(queueErr)
	}
	return result
}
