package main

import (
	"cmp"
	"context"
	"crypto/rand"
	"fmt"
	"html"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const tgOffsets = "/run/mu300-vowifi/tg-offset.json"

var tgCommands = []M{
	{"command": "status", "description": "查看 VoWiFi 注册与双卡状态"},
	{"command": "sms", "description": "查看融合短信，默认 5 条"},
	{"command": "send", "description": "通过 VoWiFi 发送短信，需再次确认"},
	{"command": "wfc", "description": "查看或启停 VoWiFi 隧道"},
	{"command": "esim", "description": "查看或切换 SIM 2 eSIM"},
	{"command": "keepalive", "description": "查看各卡保号到期日"},
	{"command": "help", "description": "查看指令帮助"},
}
var tgState struct {
	sync.Mutex
	cancel      context.CancelFunc
	active      bool
	last, issue string
	count       int
}
var tgWake = make(chan struct{}, 1)

func tgReady(cfg M) bool {
	return truth(cfg["tg_bot_enabled"]) && str(cfg["tg_bot_token"]) != "" && len(commSplit(str(cfg["tg_chat_id"]))) != 0
}
func tgStatus() M {
	cfg := commConfig()
	tgState.Lock()
	defer tgState.Unlock()
	return M{"enabled": truth(cfg["tg_bot_enabled"]), "configured": tgReady(cfg), "running": tgState.active && tgReady(cfg), "last_error": tgState.issue, "last_poll_at": tgState.last, "handled_count": tgState.count}
}
func tgReload() {
	tgState.Lock()
	if tgState.cancel != nil {
		tgState.cancel()
	}
	tgState.Unlock()
	select {
	case tgWake <- struct{}{}:
	default:
	}
}
func tgBase(cfg M) string {
	return cmp.Or(strings.TrimRight(str(cfg["tg_api_base"]), "/"), "https://api.telegram.org")
}
func tgRequest(ctx context.Context, cfg M, method string, payload M, seconds int) (int, M) {
	return commHTTP(ctx, tgBase(cfg)+"/bot"+str(cfg["tg_bot_token"])+"/"+method, commJSON(payload), nil, time.Duration(seconds)*time.Second)
}
func tgTest(q M) M {
	cfg := commConfig()
	if str(q["card_id"]) != "" || str(q["line_id"]) != "" || str(q["iccid"]) != "" || str(q["iccid_masked"]) != "" {
		cid, _, err := commResolveCardKey(cfg, q)
		if err != nil {
			return failure(err.Error())
		}
		for k, v := range obj(cfg["card_routes"]) {
			if commRouteCID(k) == cid {
				route := obj(v)
				if tok := str(route["tg_bot_token"]); tok != "" {
					cfg["tg_bot_token"] = tok
				}
				if base := str(route["tg_api_base"]); base != "" {
					cfg["tg_api_base"] = base
				}
				break
			}
		}
	}
	if raw := strings.TrimSpace(str(q["tg_bot_token"])); commSecret(raw) {
		cfg["tg_bot_token"] = raw
	}
	if str(cfg["tg_bot_token"]) == "" {
		return failure("请先输入或保存 Telegram Bot Token")
	}
	if base, ok := q["tg_api_base"]; ok {
		if b := strings.TrimSpace(str(base)); b != "" {
			cfg["tg_api_base"] = b
		}
	}
	if !commURL(tgBase(cfg)) || strings.Contains(tgBase(cfg), "?") {
		return failure("Telegram API 地址无效")
	}
	code, r := tgRequest(context.Background(), cfg, "getMe", M{}, 8)
	info := obj(r["result"])
	if code != 200 || !truth(r["ok"]) || len(info) == 0 {
		return failure("Telegram Bot 连接失败，请核对配置")
	}
	return M{"ok": 1, "api_base": tgBase(cfg), "bot_id": info["id"], "bot_username": str(info["username"]), "bot_name": str(info["first_name"]), "msg": "Bot 连通正常"}
}

func tgSaveOffset(fp string, next int) error {
	return commEdit(tgOffsets, func(doc M) error {
		offsets := obj(doc["offsets"])
		old := str(doc["token_fp"])
		if old != "" {
			offsets[old] = num(doc["offset"], 0)
		}
		offsets[fp] = next
		for k := range offsets {
			if len(offsets) <= 16 {
				break
			}
			if k != fp && k != old {
				delete(offsets, k)
			}
		}
		doc["offsets"], doc["token_fp"], doc["offset"], doc["updated_at"] = offsets, fp, next, time.Now().Unix()
		return nil
	})
}
func tgLoadOffset(fp string) int {
	doc := readJSON(tgOffsets)
	if doc["token_fp"] == fp {
		return num(doc["offset"], -1)
	}
	return num(obj(doc["offsets"])[fp], -1)
}

type tgSession struct {
	fp        string
	offset    int
	activated int64
	pending   map[string]M
}

func (t *tgSession) activate(cfg M) {
	fp := commDigest(str(cfg["tg_bot_token"]))[:12]
	if fp == t.fp {
		return
	}
	t.pending = map[string]M{}
	t.offset = tgLoadOffset(fp)
	if t.fp != "" {
		t.activated = time.Now().Unix()
		if t.offset < 0 {
			t.offset = 0
		}
	}
	t.fp = fp
}
func tgLoop(ctx context.Context) {
	session := &tgSession{}
	defer func() { tgState.Lock(); tgState.active = false; tgState.cancel = nil; tgState.Unlock() }()
	for ctx.Err() == nil {
		child, cancel := context.WithCancel(ctx)
		tgState.Lock()
		tgState.cancel = cancel
		tgState.Unlock()
		cfg := commConfig()
		ready := tgReady(cfg)
		tgState.Lock()
		tgState.active = ready
		tgState.Unlock()
		if ready {
			session.activate(cfg)
			tgRequest(child, cfg, "setMyCommands", M{"commands": tgCommands}, 10)
			for child.Err() == nil {
				ok := session.poll(child, cfg)
				if !ok {
					tgState.Lock()
					if child.Err() == nil {
						tgState.issue = "Telegram 轮询失败，稍后重试"
					}
					tgState.Unlock()
					select {
					case <-child.Done():
					case <-time.After(5 * time.Second):
					}
				}
			}
		} else {
			session.pending = nil
			session.fp = ""
			select {
			case <-child.Done():
			case <-tgWake:
			case <-time.After(30 * time.Second):
			}
		}
		cancel()
	}
}

func (t *tgSession) poll(ctx context.Context, cfg M) bool {
	cold := t.offset < 0
	timeout := 25
	if cold {
		timeout = 0
	}
	code, r := tgRequest(ctx, cfg, "getUpdates", M{"timeout": timeout, "offset": t.offset, "allowed_updates": []string{"message", "callback_query"}}, timeout+10)
	if ctx.Err() != nil || code != 200 || !truth(r["ok"]) {
		return false
	}
	tgState.Lock()
	tgState.last, tgState.issue = commNow(), ""
	tgState.Unlock()
	rows := commListOf(r["result"])
	if cold {
		next := 0
		for _, v := range rows {
			next = max(next, num(v["update_id"], -1)+1)
		}
		if tgSaveOffset(t.fp, next) != nil {
			return false
		}
		t.offset = next
		return true
	}
	for _, update := range rows {
		current := commConfig()
		if ctx.Err() != nil || !tgReady(current) || cfg["tg_bot_token"] != current["tg_bot_token"] || tgBase(current) != tgBase(cfg) {
			tgReload()
			return false
		}
		uid := num(update["update_id"], -1)
		if uid < t.offset {
			continue
		}
		// Persist before side effects: replaying a send or a SIM switch is unsafe.
		if tgSaveOffset(t.fp, uid+1) != nil {
			return false
		}
		t.offset = uid + 1
		cbID := str(obj(update["callback_query"])["id"])
		answered := false
		ack := func(text string) {
			if cbID == "" || answered {
				return
			}
			answered = true
			body := M{"callback_query_id": cbID}
			if text != "" {
				body["text"] = text
			}
			tgRequest(ctx, current, "answerCallbackQuery", body, 8)
		}
		method, payload := t.handleUpdate(current, update, ack)
		if cbID != "" && !answered {
			if method == "" {
				ack("无权限或操作无效")
			} else {
				ack("")
			}
		}
		if method == "" {
			continue
		}
		tgState.Lock()
		tgState.count++
		tgState.Unlock()
		status, result := tgRequest(ctx, current, method, payload, 12)
		if status == 400 && strings.Contains(str(result["description"]), "not modified") {
			continue
		}
		if status == 400 && strings.Contains(str(result["description"]), "parse entities") {
			delete(payload, "parse_mode")
			payload["text"] = html.UnescapeString(tgTags.ReplaceAllString(str(payload["text"]), ""))
			status, result = tgRequest(ctx, current, method, payload, 12)
		}
		if status != 200 || !truth(result["ok"]) {
			tgState.Lock()
			tgState.issue = "Telegram 指令结果发送失败"
			tgState.Unlock()
		}
	}
	return true
}

var tgTags = regexp.MustCompile(`</?(?:code|b|i|blockquote)>`)

func tgAuth(cfg M, chat M, sender string, sensitive bool) bool {
	id := str(chat["id"])
	if id == "" || !slices.Contains(commSplit(str(cfg["tg_chat_id"])), id) {
		return false
	}
	users := cfg["allowed_user_ids"]
	if users == nil || str(users) == "" {
		users = cfg["tg_allowed_user_ids"]
	}
	allowed := commStrings(users)
	if _, ok := users.(string); ok {
		allowed = commSplit(str(users))
	}
	if len(allowed) > 0 {
		return sender != "" && slices.Contains(allowed, sender)
	}
	group := str(chat["type"]) != "" && str(chat["type"]) != "private" || strings.HasPrefix(id, "-")
	return !group || !sensitive || truth(cfg["tg_allow_group_commands"]) || truth(cfg["allow_group_commands"])
}
func (t *tgSession) hold(item M, chat, sender string) string {
	var nonce [12]byte
	rand.Read(nonce[:])
	token := fmt.Sprintf("%x", nonce)
	if t.pending == nil {
		t.pending = map[string]M{}
	}
	if len(t.pending) >= 128 {
		for k := range t.pending {
			delete(t.pending, k)
			break
		}
	}
	item["chat"], item["sender"], item["expires"] = chat, sender, time.Now().Add(120*time.Second).Unix()
	t.pending[token] = item
	return token
}
func tgButton(text, data string) M { return M{"text": text, "callback_data": data} }
func tgConfirm(token string) [][]M {
	return [][]M{{tgButton("确认", "cb:ok:"+token), tgButton("取消", "cb:no:"+token)}}
}
func tgNav() [][]M {
	return [][]M{{tgButton("状态", "cb:cmd:status"), tgButton("短信", "cb:cmd:sms:5")}, {tgButton("eSIM", "cb:cmd:esim"), tgButton("保号", "cb:cmd:keepalive"), tgButton("帮助", "cb:cmd:help")}}
}
func tgText(s any) string { return html.EscapeString(str(s)) }
func tgFormat(j pushJob) string {
	var b strings.Builder
	fmt.Fprintf(&b, "<b>%s</b>\n", tgText(commCut(j.Title, 140)))
	if card := j.cardTag(); card != "" {
		fmt.Fprintf(&b, "<i>%s</i>\n", tgText(commCut(card, 100)))
	}
	if j.OTP != "" {
		fmt.Fprintf(&b, "验证码 <code>%s</code>\n", tgText(commCut(j.OTP, 32)))
	}
	b.WriteString("<blockquote>" + tgText(commCut(j.Body, 1800)) + "</blockquote>")
	return b.String()
}
func tgCallbackReadOnly(data string) bool {
	if slices.Contains([]string{"cb:cmd:status", "cb:cmd:sms", "cb:cmd:keepalive", "cb:cmd:help"}, data) {
		return true
	}
	return strings.HasPrefix(data, "cb:cmd:sms:") || strings.HasPrefix(data, "cb:sms:")
}

func (t *tgSession) handle(cfg, update M) (string, M) {
	return t.handleUpdate(cfg, update, nil)
}

func (t *tgSession) handleUpdate(cfg, update M, ack func(string)) (string, M) {
	cb := obj(update["callback_query"])
	msg := obj(update["message"])
	sender := str(obj(msg["from"])["id"])
	if len(cb) > 0 {
		msg = obj(cb["message"])
		sender = str(obj(cb["from"])["id"])
	}
	chat := obj(msg["chat"])
	id := str(chat["id"])
	if t.activated != 0 && int64(num(msg["date"], 0)) < t.activated {
		return "", nil
	}
	fields := strings.Fields(str(msg["text"]))
	cmd := ""
	if len(fields) > 0 {
		cmd = strings.ToLower(strings.Split(fields[0], "@")[0])
	}
	sensitive := slices.Contains([]string{"/send", "/esim", "/wfc", "/vowifi"}, cmd)
	if len(cb) > 0 {
		sensitive = !tgCallbackReadOnly(str(cb["data"]))
	}
	if !tgAuth(cfg, chat, sender, sensitive) {
		return "", nil
	}
	for k, p := range t.pending {
		if int64(num(p["expires"], 0)) < time.Now().Unix() {
			delete(t.pending, k)
		}
	}
	method := "sendMessage"
	payload := M{"chat_id": id, "parse_mode": "HTML", "disable_web_page_preview": true}
	reply := func(text string, kb [][]M) (string, M) {
		payload["text"] = text
		if kb != nil {
			payload["reply_markup"] = M{"inline_keyboard": kb}
		}
		return method, payload
	}
	nav := tgNav()
	if len(cb) > 0 {
		method = "editMessageText"
		payload["message_id"] = msg["message_id"]
		parts := strings.Split(str(cb["data"]), ":")
		if len(parts) < 3 || parts[0] != "cb" {
			return "", nil
		}
		if parts[1] == "cmd" {
			if !slices.Contains([]string{"status", "esim", "keepalive", "help", "sms"}, parts[2]) {
				return "", nil
			}
			if ack != nil {
				ack("")
			}
			cmd = "/" + parts[2]
			fields = append([]string{cmd}, parts[3:]...)
		} else {
			tok := parts[2]
			p := t.pending[tok]
			if p == nil {
				return reply("确认已过期或已处理，请重新发起指令。", nav)
			}
			if p["chat"] != id || p["sender"] != sender {
				return "", nil
			}
			delete(t.pending, tok)
			switch parts[1] {
			case "no":
				return reply("已取消该操作。", nav)
			case "esim":
				if p["kind"] != "pick" {
					return "", nil
				}
				p["kind"] = "switch"
				return reply("<b>确认切换 SIM 2 eSIM？</b>\n"+tgText(p["title"])+" · "+tgText(p["phone"])+"\nICCID 尾号 "+tgText(voTail(str(p["iccid"]))), tgConfirm(t.hold(p, id, sender)))
			case "ok":
				if p["kind"] != "sms" && p["kind"] != "switch" {
					return "", nil
				}
				if ack != nil {
					ack("正在处理，请稍候...")
				}
				var r M
				switch p["kind"] {
				case "sms":
					r = voAPI("send_sms", M{"to": p["to"], "text": p["text"], "operation_id": "tg-" + tok})
				case "switch":
					r = callBackend("sim", "euicc.enable", M{"slot": 2, "iccid": p["iccid"], "isdp_aid": p["isdp_aid"]})
				}
				if truth(r["ok"]) {
					return reply(tgText(cmp.Or(str(r["msg"]), "操作已完成")), nav)
				}
				return reply(tgText(cmp.Or(str(r["error"]), "操作未确认，请检查状态")), nav)
			default:
				return "", nil
			}
		}
	}
	switch cmd {
	case "/start", "/help":
		text := "<b>U30Air 控制台</b>"
		for _, c := range tgCommands {
			text += "\n/" + str(c["command"]) + " · " + str(c["description"])
		}
		return reply(text+"\n/send 号码 内容\n/wfc status|on|off|restart", nav)
	case "/status":
		s := voLive()
		return reply(fmt.Sprintf("<b>VoWiFi · %s</b>\nSIM %d · %s\n上网卡槽 SIM %d\n%s", tgText(s["state_label"]), num(s["slot"], 2), tgText(s["carrier"]), activeSlot(), tgText(s["msisdn"])), nav)
	case "/sms":
		n := 5
		if len(fields) > 1 {
			n = max(1, min(15, num(fields[1], 5)))
		}
		r := voInboxAPI("inbox", M{"limit": n})
		if !truth(r["ok"]) {
			return reply(tgText(r["error"]), nav)
		}
		lines := []string{"<b>最近通信记录</b>"}
		for _, m := range commListOf(r["messages"]) {
			line := fmt.Sprintf("<b>%s · %s</b>\n<i>%s · %s</i>\n%s", tgText(commCut(str(m["peer"]), 40)), tgText(m["channel"]), tgText(m["time"]), tgText(commCut(str(m["card_label"]), 40)), tgText(commCut(str(m["text"]), 150)))
			if otp := str(m["otp_code"]); otp != "" {
				line += "\n<code>" + tgText(otp) + "</code>"
			}
			if utf8.RuneCountInString(strings.Join(lines, "\n\n")+line) > 3800 {
				break
			}
			lines = append(lines, line)
		}
		if len(lines) == 1 {
			lines = append(lines, "暂无记录")
		}
		return reply(strings.Join(lines, "\n\n"), nav)
	case "/send":
		if len(fields) < 3 {
			return reply("用法 /send 号码 短信内容", nil)
		}
		number := fields[1]
		text := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(str(msg["text"])), fields[0])), number))
		if ok, _ := regexp.MatchString(`^\+?[0-9]{3,20}$`, number); !ok || text == "" || utf8.RuneCountInString(text) > 600 {
			return reply("收件号码或短信内容无效", nil)
		}
		token := t.hold(M{"kind": "sms", "to": number, "text": text}, id, sender)
		return reply("<b>确认通过 VoWiFi 发送短信？</b>\n<code>"+tgText(number)+"</code>\n<blockquote>"+tgText(text)+"</blockquote>", tgConfirm(token))
	case "/wfc", "/vowifi":
		sub := "status"
		if len(fields) > 1 {
			sub = strings.ToLower(fields[1])
		}
		act := map[string]string{"on": "start", "start": "start", "off": "stop", "stop": "stop", "restart": "restart", "status": "status"}[sub]
		if act == "" {
			return reply("用法 /wfc status|on|off|restart", nav)
		}
		r := voAPI(act, M{})
		return reply(tgText(cmp.Or(str(r["msg"]), str(r["error"]), str(obj(r["status"])["state_label"]), "操作未确认")), nav)
	case "/esim":
		r := callBackend("sim", "euicc.overview", M{"slot": 2})
		rows := commListOf(r["profiles"])
		if len(rows) == 0 {
			return reply(tgText(cmp.Or(str(r["error"]), "卡 2 未检测到已写入的 eSIM 配置")), nav)
		}
		text := "<b>SIM 2 eSIM 号码列表</b>"
		kb := [][]M{}
		for _, p := range rows[:min(len(rows), 10)] {
			title := commCut(cmp.Or(str(p["nickname"]), str(p["provider"]), str(p["profile_name"]), "eSIM"), 48)
			phone := str(p["phone"])
			flag := "🟢"
			if !truth(p["enabled"]) && str(p["iccid"]) != "" {
				flag = "⚪"
				tok := t.hold(M{"kind": "pick", "title": title, "iccid": p["iccid"], "phone": phone, "isdp_aid": p["isdp_aid"]}, id, sender)
				kb = append(kb, []M{tgButton(commCut("启用 "+title+" "+phone, 64), "cb:esim:"+tok)})
			}
			text += "\n" + flag + " " + tgText(title) + " · " + tgText(phone) + " · " + tgText(voTail(str(p["iccid"])))
		}
		return reply(text, append(kb, nav...))
	case "/keepalive":
		text := "<b>各卡保号到期日</b>"
		for _, r := range commListOf(voKeep("keepalive_list", nil)["items"]) {
			line := fmt.Sprintf("\n%s · %s · 剩余 %d 天", tgText(r["label"]), r["due_date"], num(r["days_left"], 0))
			if !truth(r["enabled"]) {
				line += "（已停用）"
			}
			if utf8.RuneCountInString(text+line) > 3800 {
				break
			}
			text += line
		}
		return reply(text, nav)
	default:
		if cmd != "" {
			return reply("未知指令，请发送 /help。", nav)
		}
	}
	return "", nil
}
