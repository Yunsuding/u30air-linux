package main

import (
	"bufio"
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
)

func commDrainVoice() {
	name := pathFor(voEvents)
	pending := name + ".draining"
	if _, err := os.Stat(pending); os.IsNotExist(err) {
		if _, err = os.Stat(name); err != nil {
			return
		}
		lock, err := os.OpenFile(name+".lock", os.O_CREATE|os.O_RDWR, 0600)
		if err != nil {
			return
		}
		if err = commLock(lock); err == nil {
			err = os.Rename(name, pending)
		}
		_ = lock.Close()
		if err != nil {
			return
		}
	}
	file, err := os.Open(pending)
	if err != nil {
		return
	}
	scan := bufio.NewScanner(file)
	scan.Buffer(make([]byte, 4096), 1<<20)
	cfg, live := voConfig(), voLive()
	labels, phones := simCardLabels(), simCardPhones()
	keep := false
	for scan.Scan() {
		var meta M
		if json.Unmarshal(scan.Bytes(), &meta) != nil || meta == nil {
			continue
		}
		category := cmp.Or(str(meta["category"]), "sms")
		if created := num(meta["created_at"], 0); created > 0 && str(meta["otp_code"]) != "" && int(time.Now().Unix())-created >= 300 {
			continue
		}
		if category == "call" && !truth(cfg["push_calls"]) || category == "sms" && !truth(cfg["push_sms"]) {
			continue
		}
		exists, e := pushVoiceExists(meta)
		if e != nil {
			keep = true
			break
		}
		if !exists {
			continue
		}
		title, body := cmp.Or(str(meta["title"]), "VoWiFi 通知"), str(meta["body"])
		commEvent(category, title, strings.SplitN(body, "\n", 2)[0], true)
		slot := num(meta["slot"], 2)
		id := str(meta["iccid_masked"])
		if id == "" && slot == num(live["slot"], 2) {
			id = str(live["iccid_masked"])
		}
		meta["source"] = "vowifi"
		meta["iccid_masked"] = id
		meta["card_phone"] = cmp.Or(str(meta["card_phone"]), voPhone(phones, id))
		meta["card_label"] = cmp.Or(str(meta["card_label"]), labels[id], labels[fmt.Sprintf("slot:%d", slot)])
		if r := commPush(title, body, category, str(meta["otp_code"]), meta, true); str(r["error"]) == "通知队列不可写，请检查状态" {
			keep = true
			break
		}
	}
	_ = file.Close()
	if !keep && scan.Err() == nil {
		_ = os.Remove(pending)
	}
}

var commCLIP = regexp.MustCompile(`\+CLIP:\s*"([^"]*)"`)

type commWatcher struct {
	clip              int
	offsets           map[string]int64
	rings             map[string]time.Time
	seen              []string
	lastSMS, lastKeep time.Time
}

func (w *commWatcher) ring(slot int, caller string, cfg M) {
	now := time.Now()
	for k, at := range w.rings {
		if now.Sub(at) > 5*time.Minute {
			delete(w.rings, k)
		}
	}
	prefix := fmt.Sprintf("%d:", slot)
	if now.Sub(w.rings[prefix+caller]) < 25*time.Second || caller == "" && now.Sub(w.rings[prefix+"*"]) < 25*time.Second {
		return
	}
	w.rings[prefix+caller], w.rings[prefix+"*"] = now, now
	caller = cmp.Or(caller, "未知来电号码")
	action, hung := "正在振铃", false
	if truth(cfg["auto_hangup_calls"]) && simChangeLock.TryLock() {
		// Only hang up a currently ringing call, never a new outgoing call
		// that has replaced a stale URC during the polling interval.
		state := commCalls(slot)
		if calls := commListOf(state["calls"]); truth(state["ok"]) && len(calls) == 1 && calls[0]["direction"] == "incoming" && num(calls[0]["state_code"], -1) == 4 {
			hung = truth(commCall("call.hangup", nil, slot)["ok"])
			action = "挂断未确认"
			if hung {
				action = "已自动挂断防打扰"
			}
		}
		simChangeLock.Unlock()
	}
	title := fmt.Sprintf("[SIM %d 来电提醒] %s", slot, caller)
	commEvent("call", title, action, true)
	commPush(title, fmt.Sprintf("来电号码: %s\n处理状态: %s\n时间: %s", caller, action, commNow()), "call", "", M{"slot": slot, "caller": caller, "auto_hung_up": hung}, true)
}
func (w *commWatcher) scan(slot int, path string, cfg M) bool {
	f, err := os.Open(pathFor(path))
	if err != nil {
		return false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return false
	}
	prev, ok := w.offsets[path]
	if !ok {
		w.offsets[path] = info.Size()
		return false
	}
	if info.Size() < prev {
		prev = 0
	}
	if prev == info.Size() {
		return false
	}
	if _, err = f.Seek(prev, io.SeekStart); err != nil {
		return false
	}
	buf, err := io.ReadAll(io.LimitReader(f, 65536))
	if err != nil {
		return false
	}
	w.offsets[path] = prev + int64(len(buf))
	ring, sms, caller := false, false, ""
	for _, s := range strings.Split(string(buf), "\n") {
		line := strings.TrimSpace(s)
		if strings.Contains(line, "+CMTI:") {
			sms = true
		}
		if line == "RING" || strings.HasPrefix(line, "+CLIP:") {
			ring = true
			if m := commCLIP.FindStringSubmatch(line); m != nil {
				caller = m[1]
			}
		}
	}
	if ring {
		w.ring(slot, caller, cfg)
	}
	return sms
}
func (w *commWatcher) pollSMS(slot int, send bool) {
	r := commList(slot)
	if !truth(r["ok"]) {
		return
	}
	rows := commListOf(r["messages"])
	dirty := false
	for i := min(100, len(rows)) - 1; i >= 0; i-- {
		msg := rows[i]
		sig := fmt.Sprintf("%d:%s:%s", slot, str(msg["id"]), str(msg["time"]))
		if slices.Contains(w.seen, sig) {
			continue
		}
		if send {
			sender, otp := cmp.Or(str(msg["sender"]), str(msg["number"]), "未知号码"), str(msg["otp_code"])
			title := fmt.Sprintf("[SIM %d 新短信] 来自 %s", slot, sender)
			body := fmt.Sprintf("发件人: %s\n时间: %s\n内容: %s", sender, str(msg["time"]), str(msg["text"]))
			if r := commPush(title, body, "sms", otp, M{"slot": slot, "sender": sender}, true); str(r["error"]) == "通知队列不可写，请检查状态" {
				continue
			}
		}
		dirty = true
		w.seen = append(w.seen, sig)
		w.seen = w.seen[max(0, len(w.seen)-400):]
	}
	if dirty {
		_ = saveJSON(commSeen, M{"sms": w.seen})
	}
}
func (w *commWatcher) round() {
	start := time.Now()
	defer func() { commRound.Store(time.Since(start).Milliseconds()) }()
	commDrainVoice()
	cfg := commConfig()
	if !truth(cfg["enabled"]) {
		w.lastKeep = time.Time{}
	} else if time.Since(w.lastKeep) >= 6*time.Hour {
		voRemind()
		w.lastKeep = time.Now()
	}
	slotState := callBackend("sim", "sim.switch_status", M{})
	if commFile("/run/mu300/sim-switching") || truth(obj(slotState["flash"])["running"]) {
		return
	}
	slot := num(slotState["active_slot"], 0)
	if slot != 0 && w.clip != slot {
		if _, e := simAT(slot, "AT+CLIP=1", 3, 2); e == nil {
			w.clip = slot
		}
	}
	enabled := truth(cfg["enabled"]) && truth(cfg["push_sms"])
	for i, path := range []string{"/run/mu300-at/urc/stty_nr0.log", "/run/mu300-at4/urc/stty_nr3.log"} {
		target := i + 1
		if w.scan(target, path, cfg) || target == slot && enabled && time.Since(w.lastSMS) >= 35*time.Second {
			w.pollSMS(target, enabled)
			if target == slot {
				w.lastSMS = time.Now()
			}
		}
	}
}
func commWatch(ctx context.Context) {
	select {
	case <-ctx.Done():
		return
	case <-time.After(8 * time.Second):
	}
	w := commWatcher{offsets: map[string]int64{}, rings: map[string]time.Time{}, seen: commStrings(readJSON(commSeen)["sms"])}
	if slot := simActive(); slot > 0 && len(w.seen) == 0 {
		w.pollSMS(slot, false)
	}
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for ctx.Err() == nil {
		w.round()
		select {
		case <-ticker.C:
		case <-ctx.Done():
			return
		}
	}
}
