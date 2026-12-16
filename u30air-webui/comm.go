package main

import (
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

func init() {
	registerBackend("comm", commAPI, commStart)
	registerCLI("mu300-vowifi", voCLI)
}

// Standby is a receive-only cellular path. A cached operation lookup and the
// independently routed IMS commands never submit anything to this broker.
func commStandbyGuard(method string, slot int) M {
	if slot != 2 {
		return nil
	}
	switch method {
	case "sms.send", "sms.delete", "ussd.send", "ussd.cancel", "call.dial", "call.dtmf":
		if simStandbyProtected() {
			return failure(standbyBlocked)
		}
	}
	return nil
}

func commAPI(method string, q M) M {
	if strings.HasPrefix(method, "vowifi.") {
		return voAPI(strings.TrimPrefix(method, "vowifi."), q)
	}
	switch method {
	case "comm.push_get", "sms.push_get":
		return commView()
	case "comm.push_set", "sms.push_set":
		return commSave(q)
	case "comm.card_route_set", "sms.card_route_set":
		return commCardRouteSave(q)
	case "comm.card_route_delete", "sms.card_route_delete":
		return commCardRouteDelete(q)
	case "comm.push_test", "sms.push_test":
		if str(q["card_id"]) != "" || str(q["line_id"]) != "" || str(q["iccid"]) != "" || str(q["iccid_masked"]) != "" {
			return commTestCardPush(q)
		}
		return pushDispatch(pushJob{Title: "U30 Air 通信中心推送测试", Body: fmt.Sprintf("测试时间: %s\n当前主用卡槽: SIM %d", commNow(), activeSlot()), Category: "test", OTP: "864209", Channel: str(q["channel"])}, false, false)
	case "comm.tg_test", "sms.tg_test":
		return tgTest(q)
	case "comm.push_retry_now", "sms.push_retry_now":
		n := pushDrain(true)
		r := commView()
		r["attempted"], r["msg"] = n, fmt.Sprintf("已触发重发 %d 条待重试通知", n)
		return r
	case "sms.list", "sms.send", "sms.delete", "ussd.send", "ussd.cancel", "call.status", "call.dial", "call.dtmf", "call.hangup":
		slot := 0
		if q["slot"] == nil {
			slot = simActive()
		} else {
			slot = simSlot(q, 0)
		}
		if slot != 1 && slot != 2 {
			return failure("无效的 SIM 卡槽")
		}
		if method == "sms.send" && truth(q["query_only"]) {
			return commSMS(q, slot, false)
		}
		if commBusy(slot) {
			return M{"ok": 0, "busy": true, "slot": slot, "error": "SIM 通道暂未就绪", "messages": []M{}}
		}
		if method == "sms.list" {
			return commList(slot)
		}
		if method == "call.status" {
			return commCalls(slot)
		}
		if !simChangeLock.TryLock() {
			return failure("SIM 操作中，请稍后重试")
		}
		defer simChangeLock.Unlock()
		if commBusy(slot) || q["slot"] == nil && simActive() != slot {
			return failure("卡槽状态已变化，请刷新重试")
		}
		if deny := commStandbyGuard(method, slot); deny != nil {
			return deny
		}
		switch method {
		case "sms.send":
			return commSMS(q, slot, false)
		case "sms.delete":
			res := commDelete(q, slot)
			voCellInvalidate(slot)
			return res
		case "ussd.send", "ussd.cancel":
			p := maps.Clone(q)
			if p == nil {
				p = M{}
			}
			p["slot"] = slot
			return muAPI(method, p)
		default:
			return commCall(method, q, slot)
		}
	}
	return nil
}

func commStart(ctx context.Context) {
	go commWatch(ctx)
	go tgLoop(ctx)
	go pushWorker(ctx)
}

func commTestCardPush(q M) M {
	cfg := commConfig()
	cid, label, err := commResolveCardKey(cfg, q)
	if err != nil {
		return failure(err.Error())
	}
	rid := commRouteID(cid)
	mask := simMaskICCID(cid)
	label = cmp.Or(label, mask)
	_, phones := simContacts(voLive(), false)
	meta := M{
		"card_id":         rid,
		"line_id":         voLineID(cid),
		"iccid_masked":    mask,
		"card_label":      label,
		"card_phone":      voPhone(phones, cid),
		"test_card_route": true,
	}
	return pushDispatch(pushJob{
		Title:    fmt.Sprintf("U30 Air 独立转发测试 (%s)", label),
		Body:     fmt.Sprintf("卡片: %s (%s)\n测试时间: %s", label, mask, commNow()),
		Category: "test",
		OTP:      "864209",
		Channel:  str(q["channel"]),
		Meta:     meta,
	}, false, false)
}

func commNow() string { return time.Now().Format(time.DateTime) }
func commCut(s string, n int) string {
	if utf8.RuneCountInString(s) <= n {
		return s
	}
	return string([]rune(s)[:n])
}
func commFile(name string) bool  { _, err := os.Stat(pathFor(name)); return err == nil }
func commJSON(v any) []byte      { b, _ := json.Marshal(v); return b }
func commDigest(s string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(s))) }
func commListOf(raw any) []M {
	if rows, ok := raw.([]M); ok {
		return rows
	}
	rows := []M{}
	for _, v := range arr(raw) {
		if r, ok := v.(M); ok {
			rows = append(rows, r)
		}
	}
	return rows
}
func commStrings(raw any) []string {
	if list, ok := raw.([]string); ok {
		return list
	}
	var result []string
	for _, s := range arr(raw) {
		result = append(result, str(s))
	}
	return result
}
func commBool(m M, key string, def bool) bool {
	if v, has := m[key]; has {
		return truth(v)
	}
	return def
}

var (
	commOTPGate    = regexp.MustCompile(`(?i)验证码|动态码|校验码|one[\s-]*time|passcode|verification|confirm|code|otp|pin`)
	commHasDigit   = regexp.MustCompile(`[0-9]`)
	commOTPFormats = []*regexp.Regexp{
		regexp.MustCompile(`['"“‘\x60]([A-Za-z0-9]{4,8})['"”’\x60]`),
		regexp.MustCompile(`(?i)(?:otp|passcode|verification\s+code|code|pin|验证码|动态码|校验码)(?:\s+(?:is|for\b[^:：]{0,20}\bis))?\s*[:：为]?\s*['"“‘\x60]?([A-Za-z0-9]{4,8})\b`),
		regexp.MustCompile(`(?:^|[^0-9])([0-9]{4,8})(?:[^0-9]|$)`),
	}
	commPhone     = regexp.MustCompile(`^\+?[0-9*#]{2,24}$`)
	commDigit     = regexp.MustCompile(`^[0-9A-D*#]{1,8}$`)
	commOp        = regexp.MustCompile(`^[A-Za-z0-9_-]{8,80}$`)
	commUncertain = regexp.MustCompile(`(?i)time.?out|timed out|no confirmation|超时|未返回有效响应|connection reset|broken pipe|no response|SIP.*\b(?:408|504)\b`)
)

func commOTP(text string) string {
	if commOTPGate.MatchString(text) {
		for _, r := range commOTPFormats {
			for _, m := range r.FindAllStringSubmatch(text, -1) {
				if commHasDigit.MatchString(m[1]) {
					return m[1]
				}
			}
		}
	}
	return ""
}

func commBusy(slot int) bool {
	return commFile("/run/mu300/sim-switching") || slot == 2 && !commFile("/run/mu300-at4/cmd")
}

func commStandbyReady() bool {
	return simStandbyActive() && readText(standbyState) == "ready" &&
		readText("/run/mu300/sim-slot") == "0" && !commFile("/run/mu300/sim-active-unknown") &&
		!euSwitchBusy(pathFor) && !voPending() && !commBusy(2)
}

var commStandbyMask = regexp.MustCompile(`^[0-9]{6}••••••[0-9]{4}$`)

func commList(slot int) M {
	standby := slot == 2 && simStandbyActive()
	if slot < 1 || slot > 2 || commBusy(slot) || slot == 2 && simStandbyProtected() && !commStandbyReady() {
		return M{"ok": 0, "busy": true, "error": "短信通道暂未就绪", "messages": []M{}}
	}
	res := muAPI("sms.list", M{"slot": slot})
	if !truth(res["ok"]) {
		return res
	}
	if commBusy(slot) || standby && !commStandbyReady() || !standby && slot == 2 && simStandbyActive() {
		return failure("卡槽状态已变化，请刷新重试")
	}
	// The standby helper validates CPIN/CCID before and after the complete SM
	// read under the same AT4 lock. A saved slot cache can name an old profile.
	data := obj(res["data"])
	card, line, mask := str(data["standby_card"]), str(data["line_id"]), str(data["iccid_masked"])
	raw := res["messages"]
	if standby {
		if data["store"] != "SM" || !voLinePattern.MatchString(card) || !voLinePattern.MatchString(line) || !commStandbyMask.MatchString(mask) {
			return failure("无法确认 SIM 2 卡片和短信来源")
		}
		raw = data["messages"]
	}
	if raw == nil {
		raw = obj(res["data"])["messages"]
	}
	if raw == nil {
		raw = res["data"]
	}
	switch raw.(type) {
	case []any, []M:
	default:
		return failure("未确认短信列表，请刷新重试")
	}
	items := commListOf(raw)
	if len(items) != len(arr(raw)) {
		return failure("短信列表不完整，请刷新重试")
	}
	for _, r := range items {
		if r["slot"] != nil && simSlot(r, 0) != slot {
			return failure("短信来源卡槽不匹配，请刷新重试")
		}
		if standby {
			if r["iccid"] != nil || r["iccid_masked"] != nil && r["iccid_masked"] != mask || r["line_id"] != nil && r["line_id"] != line {
				return failure("短信与副卡当前身份不匹配")
			}
			r["iccid_masked"], r["line_id"] = mask, line
		}
		if r["id"] == nil {
			r["id"] = r["index"]
			if parts := arr(r["index"]); len(parts) > 0 {
				r["id"] = parts[0]
			}
		}
		r["slot"], r["otp_code"] = slot, commOTP(str(r["text"]))
	}
	slices.SortStableFunc(items, func(a, b M) int { return strings.Compare(str(b["time"]), str(a["time"])) })
	out := M{"ok": 1, "slot": slot, "messages": items}
	if standby {
		out["standby_card"], out["line_id"], out["iccid_masked"] = card, line, mask
	}
	return out
}

type commOperation struct {
	fingerprint string
	result      M
	busy        bool
	until       time.Time
}

var commOperations = struct {
	sync.Mutex
	items map[string]*commOperation
}{items: map[string]*commOperation{}}

// A timeout is ambiguous. Only a dedicated status request may follow it.
// Never resubmit either a multipart SMS or a queued IMS operation.
func commSMS(q M, slot int, ims bool) M {
	op, validID := q["operation_id"].(string)
	query := truth(q["query_only"])
	if q["operation_id"] != nil && !validID || (op != "" || query) && !commOp.MatchString(op) {
		return failure("无效的短信操作编号")
	}
	target, body := str(q["number"]), str(q["text"])
	if ims {
		target, body = strings.TrimSpace(str(q["to"])), strings.TrimSpace(body)
		if valid, _ := regexp.MatchString(`^\+?[0-9]{3,20}$`, target); !valid || body == "" || utf8.RuneCountInString(body) > 600 {
			return failure("收件号码或短信内容无效")
		}
	}
	pending := M{"ok": 0, "pending": true, "delivery_status": "unknown", "error": "短信可能已部分或全部提交，请核对收件方，勿重复发送"}
	var entry *commOperation
	if op != "" {
		key := strconv.FormatBool(ims) + ":" + op
		fp := commDigest(string(commJSON([]any{q["slot"], str(q["line_id"]), target, body})))
		commOperations.Lock()
		now := time.Now()
		for k, r := range commOperations.items {
			if !r.busy && now.After(r.until) {
				delete(commOperations.items, k)
			}
		}
		entry = commOperations.items[key]
		if entry != nil {
			if fp != entry.fingerprint {
				commOperations.Unlock()
				return failure("短信操作编号与内容不匹配")
			}
			if entry.busy || !query || !ims || !truth(entry.result["pending"]) {
				out := maps.Clone(entry.result)
				commOperations.Unlock()
				return out
			}
		} else {
			if query && !ims || len(commOperations.items) >= 512 {
				commOperations.Unlock()
				if query {
					return pending
				}
				return failure("发送操作过多，请稍后重试")
			}
			entry = &commOperation{fingerprint: fp, result: pending}
			commOperations.items[key] = entry
		}
		entry.busy = true
		commOperations.Unlock()
	}
	var result M
	if ims {
		cmd, timeout := "send_sms", 32
		if query {
			cmd, timeout = "sms_status", 5
		}
		if err := voLineGuard(q, true); err != nil {
			result = failure(err.Error())
		} else {
			result = voControl(M{"cmd": cmd, "line_id": str(q["line_id"]), "to": target, "text": body, "operation_id": op}, timeout)
		}
	} else {
		result = muAPI("sms.send", M{"number": target, "text": body, "slot": slot})
	}
	if !truth(result["ok"]) && (truth(result["pending"]) || str(result["delivery_status"]) == "unknown" || query && str(result["delivery_status"]) != "failed" || str(result["error"]) == "" || commUncertain.Match(commJSON(result))) {
		result = pending
	}
	if entry != nil {
		commOperations.Lock()
		entry.busy, entry.until, entry.result = false, time.Now().Add(10*time.Minute), maps.Clone(result)
		commOperations.Unlock()
	}
	return result
}

func commParts(value any) []string {
	parts := commStrings(value)
	if parts == nil && value != nil {
		parts = []string{str(value)}
	}
	slices.Sort(parts)
	return slices.Compact(parts)
}

func commDelete(q M, slot int) M {
	if str(q["id"]) == "all" {
		res := muAPI("sms.delete", M{"slot": slot, "id": "all"})
		if truth(res["ok"]) {
			if after := commList(slot); !truth(after["ok"]) || len(commListOf(after["messages"])) != 0 {
				return failure("未确认收件箱已清空，请刷新核对")
			}
		}
		return res
	}
	ids := commParts(q["id"])
	if len(ids) == 0 || len(ids) > 255 {
		return failure("无效的短信分片编号")
	}
	for _, id := range ids {
		if matched, _ := regexp.MatchString(`^[0-9]{1,6}$`, id); !matched {
			return failure("无效的短信分片编号")
		}
	}
	parts := func(m M) []string {
		if m["index"] != nil {
			return commParts(m["index"])
		}
		return commParts(m["id"])
	}
	before := commList(slot)
	if !truth(before["ok"]) || !slices.ContainsFunc(commListOf(before["messages"]), func(m M) bool { return slices.Equal(parts(m), ids) }) {
		return failure("短信列表已变化，请刷新核对")
	}
	var results []M
	for _, id := range ids {
		r := muAPI("sms.delete", M{"slot": slot, "id": id})
		results = append(results, M{"id": id, "ok": r["ok"], "error": str(r["error"])})
	}
	after := commList(slot)
	if !truth(after["ok"]) {
		return M{"ok": 0, "parts": results, "error": "删除结果待确认，请刷新短信列表"}
	}
	left := map[string]bool{}
	for _, r := range commListOf(after["messages"]) {
		for _, n := range parts(r) {
			left[n] = true
		}
	}
	n := 0
	for _, r := range results {
		if left[str(r["id"])] {
			r["ok"], r["error"] = 0, "分片仍存在"
		}
		if truth(r["ok"]) {
			n++
		}
	}
	if n != len(ids) {
		return M{"ok": 0, "parts": results, "error": fmt.Sprintf("仅确认删除 %d/%d 个分片，请刷新核对", n, len(ids))}
	}
	return M{"ok": 1, "parts": results}
}

var commCLCC = regexp.MustCompile(`^\+CLCC:\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*"([^"]*)")?`)

func commCalls(slot int) M {
	text, err := simAT(slot, "AT+CLCC", 4, 4)
	lines := strings.Split(strings.ReplaceAll(text, "\r", ""), "\n")
	if err != nil || !slices.Contains(lines, "OK") {
		return failure("当前通话状态未知，请稍后刷新")
	}
	states := []string{"通话中", "保持中", "拨号呼叫中", "对方振铃中", "来电振铃中", "等待接听"}
	calls := []M{}
	recent := []M{}
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "+CLCC:") {
			continue
		}
		match := commCLCC.FindStringSubmatch(line)
		if match == nil {
			return failure("通话状态无法解析，请再次确认")
		}
		state := num(match[3], -1)
		label, dir, mode := "未知", "outgoing", "other"
		if state >= 0 && state < len(states) {
			label = states[state]
		}
		if match[2] == "1" {
			dir = "incoming"
		}
		if match[4] == "0" {
			mode = "voice"
		}
		calls = append(calls, M{"id": num(match[1], 0), "direction": dir, "mode": mode, "state_code": state, "state_text": label, "number": cmp.Or(match[6], "未知号码")})
	}
	for _, r := range commListOf(readJSON(commEvents)["items"]) {
		if r["kind"] == "call" || r["kind"] == "dial" {
			recent = append(recent, r)
			if len(recent) == 10 {
				break
			}
		}
	}
	return M{"ok": 1, "slot": slot, "calls": calls, "recent_calls": recent}
}

func commCall(method string, q M, slot int) M {
	send := func(cmd string, seconds int) bool {
		text, err := simAT(slot, cmd, seconds, 5)
		if err != nil {
			return false
		}
		for _, line := range strings.Split(text, "\n") {
			if strings.TrimSpace(line) == "OK" || method == "call.hangup" && strings.TrimSpace(line) == "NO CARRIER" {
				return true
			}
		}
		return false
	}
	switch method {
	case "call.dial":
		number := regexp.MustCompile(`[\s\-()]`).ReplaceAllString(str(q["number"]), "")
		if !commPhone.MatchString(number) {
			return failure("号码格式无效")
		}
		send("AT+CLIP=1", 3)
		if !send("ATD"+number+";", 8) {
			return failure("拨号未确认，请先检查通话状态")
		}
		commEvent("dial", fmt.Sprintf("SIM %d 外呼保号", slot), "已拨打 "+commMaskedPeer(number), true)
		return M{"ok": 1, "slot": slot, "number": number, "msg": "已发起语音呼叫"}
	case "call.dtmf":
		digits := strings.ToUpper(strings.TrimSpace(str(q["digits"])))
		if !commDigit.MatchString(digits) {
			return failure("DTMF 按键无效")
		}
		for _, ch := range digits {
			if !send(fmt.Sprintf("AT+VTS=\"%c\"", ch), 4) {
				return failure("发送 DTMF 失败")
			}
		}
		return M{"ok": 1, "digits": digits}
	default:
		if send("AT+CHUP", 5) || send("ATH", 5) {
			if r := commCalls(slot); truth(r["ok"]) && len(commListOf(r["calls"])) == 0 {
				return M{"ok": 1, "msg": "已挂断当前通话"}
			}
		}
		return failure("未确认通话已结束，请刷新状态并检查是否需要再次挂断")
	}
}
