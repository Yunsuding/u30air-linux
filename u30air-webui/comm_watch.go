package main

import (
	"bufio"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync/atomic"
	"time"
)

const (
	commPushPending = commPushStamp + ".pending"
	voPushPending   = voPushStamp + ".pending"
)

var (
	commConfGuardBroken atomic.Bool
	voConfGuardBroken   atomic.Bool
)

func commReadStamp(path, field string, mtime int64) (M, bool) {
	stamp, err := readJSONObjectOr(pathFor(path), M{"conf_mtime_ms": mtime, field: mtime})
	if err != nil || int64(num(stamp["conf_mtime_ms"], -1)) != mtime || num(stamp[field], 0) <= 0 {
		return stamp, false
	}
	if raw, exists := stamp["scopes"]; exists {
		scopes, ok := raw.(M)
		if !ok {
			return stamp, false
		}
		for _, scope := range scopes {
			if num(obj(scope)["cutoff_ms"], 0) <= 0 {
				return stamp, false
			}
		}
	}
	return stamp, true
}

func commInspectStamp(stampPath, pendingPath string, confInfo os.FileInfo, confStatErr error, field string) (prior M, wasPending, broken bool) {
	_, err := os.Stat(pathFor(pendingPath))
	wasPending = !os.IsNotExist(err)
	if confStatErr != nil {
		return nil, wasPending, true
	}
	stamp, ok := commReadStamp(stampPath, field, confInfo.ModTime().UnixMilli())
	return stamp, wasPending, wasPending || !ok
}

func commDrainVoice() {
	// Never consume a spool line against a transient pending marker, nor
	// rename the spool while a config transaction is snapshotting it.
	commConfigMu.Lock()
	defer commConfigMu.Unlock()
	smsRestoreIMS()
	name := pathFor(voEvents)
	pending := name + ".draining"
	const cursor = voEvents + ".draining.offset"
	if _, err := os.Stat(pending); os.IsNotExist(err) {
		if _, err = os.Stat(name); err != nil {
			return
		}
		if err := os.Remove(pathFor(cursor)); err != nil && !os.IsNotExist(err) {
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
	labels, phones := simContacts(live, false)
	keep := false
	start, line := num(readText(cursor), 0), 0
	for scan.Scan() {
		line++
		if line <= start {
			continue
		}
		var meta M
		if json.Unmarshal(scan.Bytes(), &meta) != nil || meta == nil {
			continue
		}
		category := cmp.Or(str(meta["category"]), "sms")
		meta["category"] = category
		if created := num(meta["created_at"], 0); created > 0 && str(meta["otp_code"]) != "" && int(time.Now().Unix())-created >= 300 {
			continue
		}
		if category == "call" && !truth(cfg["push_calls"]) || category == "sms" && !truth(cfg["push_sms"]) {
			continue
		}
		exists, at, e := pushVoiceSource(meta)
		if e != nil {
			keep = true
			break
		}
		if !exists {
			continue
		}
		title, body := cmp.Or(str(meta["title"]), "VoWiFi 通知"), str(meta["body"])
		slot := num(meta["slot"], 2)
		durable := category == "sms" && str(meta["voice_msg_id"]) != ""
		meta["source"] = "vowifi"
		// Durable records must keep their original fields for smsIMSKey.
		if !durable && str(meta["line_id"]) == "" && str(meta["card_id"]) == "" {
			cid := commLegacyOwner(commConfig(), meta, live)
			if cid == "" {
				commEvent(category, "通知已停止转发", commIdentityWarning, false)
				continue
			}
			if simRegistered(live) && slot == num(live["slot"], 2) && commRouteID(cid) == str(live["line_id"]) {
				meta["line_id"] = live["line_id"]
			}
		}
		id := cmp.Or(str(meta["line_id"]), str(meta["iccid_masked"]))
		meta["card_phone"] = cmp.Or(str(meta["card_phone"]), voPhone(phones, id))
		meta["card_label"] = cmp.Or(str(meta["card_label"]), labels[id], labels[fmt.Sprintf("slot:%d", slot)])
		commEvent(category, commHistoryTitle(category, str(meta["otp_code"]), meta), "收到 VoWiFi 通知", true)
		var issue string
		if durable {
			if err := smsTrackIMS(meta, at); err != nil {
				issue = pushQueueError(err)
			}
		} else if r := commPush(title, body, category, str(meta["otp_code"]), meta, true); truth(r["queue_error"]) {
			issue = str(r["error"])
		}
		if issue != "" {
			commEvent(category, issue, "已保留 VoWiFi 通知，等待重试", false)
			keep = true
			break
		}
	}
	_ = file.Close()
	if !keep && scan.Err() == nil {
		_ = os.Remove(pending)
		_ = os.Remove(pathFor(cursor))
	} else if keep && line-1 > start {
		// A full queue may remain blocked longer than the 90s dedup window.
		// Resume at the first unaccepted event without replaying earlier ones.
		_ = writeAtomic(cursor, []byte(fmt.Sprint(line-1)), 0600)
	}
}

// Match only the immutable fields of an inbound IMS SMS. Reading the SMS
// changes "unread", but replacing the card, sender or body invalidates it.
func smsIMSKey(meta M) string {
	fields := []string{str(meta["voice_msg_id"]), str(meta["slot"]), str(meta["iccid_masked"]),
		str(meta["sender"]), str(meta["title"]), str(meta["body"]), str(meta["otp_code"])}
	if line := str(meta["line_id"]); line != "" {
		fields = append(fields, line)
	}
	return "ims-" + commDigest(string(commJSON(fields)))[:24]
}

func smsIMSMeta(row M) M {
	slot, sender, otp := num(row["slot"], 0), str(row["peer"]), str(row["otp_code"])
	if row["direction"] != "inbound" || row["kind"] != "sms" || row["channel"] != "vowifi" ||
		str(row["id"]) == "" || slot < 1 || slot > 2 || sender == "" || str(row["time"]) == "" {
		return nil
	}
	title := fmt.Sprintf("[SIM %d VoWiFi 短信] 来自 %s", slot, sender)
	if otp != "" {
		title = fmt.Sprintf("[SIM %d VoWiFi 短信] 验证码 %s", slot, otp)
	}
	body := fmt.Sprintf("发件人: %s\n通道: VoWiFi IMS\n时间: %s\n内容: %s", sender, str(row["time"]), str(row["text"]))
	return M{"line_id": str(row["line_id"]), "source": "vowifi", "category": "sms", "voice_msg_id": row["id"], "slot": slot, "sender": sender,
		"iccid_masked": str(row["iccid_masked"]), "otp_code": otp, "title": title, "body": body}
}

func smsIMSJob(meta M) pushJob {
	return pushJob{Title: str(meta["title"]), Body: str(meta["body"]), OTP: str(meta["otp_code"]),
		Category: "sms", Meta: meta, smsKey: smsIMSKey(meta)}
}

func smsTrackIMS(meta M, at int64) error {
	job := smsIMSJob(meta)
	job.smsObservedMS = at
	if at > 0 {
		meta["created_at"] = at / 1000
	}
	event := commDigest(str(meta["voice_msg_id"]))[:24]
	targets, result := pushPlan(commConfig(), job)
	created := min(num(meta["created_at"], 0), int(time.Now().Unix()))
	if created <= 0 || len(targets) == 0 && !truth(result["route_blocked"]) {
		return nil
	}
	err := commEdit(commSeen, func(doc M) error {
		pending, seen := obj(doc["sms_pending"]), commStrings(doc["ims_seen"])
		if pending[job.smsKey] != nil || slices.Contains(seen, event) {
			return commNoChange
		}
		if len(targets) != 0 {
			if len(pending) >= 400 {
				return errPushFull
			}
			pending[job.smsKey] = smsReference(job, targets, created)
			doc["sms_pending"] = pending
		}
		// Remember rejected event digests too. Reboot or a changed card
		// catalog must not revive a previously ambiguous notification.
		seen = append(seen, event)
		doc["ims_seen"] = seen[max(0, len(seen)-500):]
		return nil
	})
	if err != nil || len(targets) == 0 {
		return err
	}
	// Retries use the original inbox row even if /run is lost.
	if err := smsActivate([]pushJob{job}); err != nil {
		commEvent("sms", pushQueueError(err), "已保留 VoWiFi 短信待推送记录", false)
	}
	return nil
}

func commEventDigest(meta M) string {
	if id := str(meta["voice_msg_id"]); id != "" {
		return commDigest(id)[:24]
	}
	return commDigest(string(commJSON(meta)))[:24]
}

// Snapshot pre-existing future-dated IMS events without raising the wall-clock cutoff
// so genuine normal-time SMS arriving right after a settings edit are never suppressed.
func commSnapshotFutureIMS(cutoffMS int64, priorBlocked []string) ([]string, error) {
	const maxBlocked = 512
	mandatorySet := map[string]bool{}
	var mandatory []string
	addMandatory := func(d string) {
		if d == "" || mandatorySet[d] {
			return
		}
		mandatorySet[d] = true
		mandatory = append(mandatory, d)
	}
	if _, err := os.Stat(pathFor(voMessages)); err == nil {
		rows, err := voRead()
		if err != nil {
			return nil, err
		}
		for _, row := range rows {
			id := str(row["id"])
			if id == "" {
				continue
			}
			at := max(int64(num(row["push_at_ms"], 0)), int64(num(row["created_at"], 0))*1000)
			if at > cutoffMS {
				addMandatory(commDigest(id)[:24])
			}
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	for _, p := range []string{voEvents, voEvents + ".draining"} {
		f, err := os.Open(pathFor(p))
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return nil, err
		}
		scan := bufio.NewScanner(f)
		scan.Buffer(make([]byte, 4096), 1<<20)
		for scan.Scan() {
			line := strings.TrimSpace(scan.Text())
			if line == "" {
				continue
			}
			var meta M
			if err := json.Unmarshal([]byte(line), &meta); err != nil || meta == nil {
				_ = f.Close()
				return nil, errors.New("corrupt voEvents line")
			}
			at := max(int64(num(meta["push_at_ms"], 0)), int64(num(meta["created_at"], 0))*1000)
			if at == 0 || at > cutoffMS {
				addMandatory(commEventDigest(meta))
			}
		}
		if err := scan.Err(); err != nil {
			_ = f.Close()
			return nil, err
		}
		_ = f.Close()
	}
	if rawQ, err := os.ReadFile(pathFor(commQueue)); err == nil {
		var qdoc M
		if err := json.Unmarshal(rawQ, &qdoc); err != nil || qdoc == nil {
			return nil, errors.New("corrupt commQueue json")
		}
		for _, item := range commListOf(qdoc["items"]) {
			meta := obj(item["meta"])
			if meta["source"] != "vowifi" && str(meta["voice_msg_id"]) == "" {
				continue
			}
			at := max(int64(num(meta["push_at_ms"], 0)), int64(num(meta["created_at"], 0))*1000)
			if at == 0 || at > cutoffMS {
				addMandatory(commEventDigest(meta))
			}
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	if len(mandatory) > maxBlocked {
		return nil, errors.New("too many future IMS events to track")
	}
	var carry []string
	carrySeen := map[string]bool{}
	for _, d := range priorBlocked {
		if d == "" || mandatorySet[d] || carrySeen[d] {
			continue
		}
		carrySeen[d] = true
		carry = append(carry, d)
	}
	if rem := maxBlocked - len(mandatory); len(carry) > rem {
		carry = carry[len(carry)-rem:]
	}
	return append(carry, mandatory...), nil
}

// Independent recipient fingerprints already include the line ID. A line
// returning to shared recipients needs its own additional lower bound.
func commDestinations(cfg M) (targets, independent map[string]bool) {
	targets, independent = map[string]bool{}, map[string]bool{}
	add := func(route pushRoute) {
		for _, t := range route.targets(pushJob{}) {
			targets[t.id] = true
		}
	}
	add(pushRoute{cfg: cfg})
	for cid, raw := range obj(cfg["card_routes"]) {
		id := commRouteID(commRouteCID(cid))
		if id != "" && truth(obj(raw)["enabled"]) {
			independent[id] = true
			add(commCardConfig(cfg, obj(raw), id, false))
		}
	}
	return targets, independent
}

func commNextStamp(before, after, prior M, mtime int64, reset bool) (M, error) {
	old, oldCards := commDestinations(before)
	current, cards := commDestinations(after)
	scopes := obj(prior["scopes"])
	var changed []string
	shared := false
	for id := range current {
		if old[id] {
			shared = true
		} else {
			changed = append(changed, id)
		}
	}
	for id := range oldCards {
		if !cards[id] {
			changed = append(changed, "fallback:"+id)
		}
	}
	maps.DeleteFunc(scopes, func(key string, raw any) bool {
		if id, ok := strings.CutPrefix(key, "fallback:"); ok {
			return cards[id] || mtime-int64(num(obj(raw)["cutoff_ms"], 0)) >= 86400000
		}
		return !current[key]
	})
	reset = reset || !shared || truth(before["enabled"]) != truth(after["enabled"]) ||
		truth(before["push_sms"]) != truth(after["push_sms"]) || str(before["keyword_blocklist"]) != str(after["keyword_blocklist"])
	if reset || len(changed) > 0 {
		blocked, err := commSnapshotFutureIMS(mtime, commStrings(prior["blocked_ids"]))
		if err != nil {
			return nil, err
		}
		fresh := M{"cutoff_ms": mtime, "blocked_ids": blocked}
		if reset {
			fresh["conf_mtime_ms"] = mtime
			return fresh, nil
		}
		for _, key := range changed {
			scopes[key] = fresh
		}
	}
	prior["conf_mtime_ms"], prior["scopes"] = mtime, scopes
	return prior, nil
}

func commAfterStamp(stamp M, field, digest string, at int64) bool {
	cutoff := int64(num(stamp[field], 0))
	return cutoff > 0 && at > cutoff && (digest == "" || !slices.Contains(commStrings(stamp["blocked_ids"]), digest))
}

func smsIMSCurrent(at int64, otp bool) bool {
	return smsIMSCurrentEvent("", at, otp)
}

func smsIMSCurrentEvent(eventDigest string, at int64, otp bool) bool {
	_, ok := smsIMSScopes(eventDigest, at, otp)
	return ok
}

func smsIMSScopes(eventDigest string, at int64, otp bool) (M, bool) {
	if commConfGuardBroken.Load() || voConfGuardBroken.Load() {
		return nil, false
	}
	for _, p := range []string{commPushPending, voPushPending} {
		if _, err := os.Stat(pathFor(p)); err == nil || !os.IsNotExist(err) {
			return nil, false
		}
	}
	now := time.Now().UnixMilli()
	if at <= 0 || at > now+120*1000 || now-at >= 86400000 || otp && now-at >= 300000 {
		return nil, false
	}
	var scopes M
	for _, item := range []struct {
		conf, stamp, field string
		opt                bool
	}{
		{commConf, commPushStamp, "cutoff_ms", false},
		{voConf, voPushStamp, "push_sms_at_ms", true},
	} {
		info, err := os.Stat(pathFor(item.conf))
		if item.opt && os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, false
		}
		stamp, ok := commReadStamp(item.stamp, item.field, info.ModTime().UnixMilli())
		if !ok || !commAfterStamp(stamp, item.field, eventDigest, at) {
			return nil, false
		}
		if item.stamp == commPushStamp {
			scopes = obj(stamp["scopes"])
		}
	}
	return scopes, true
}

// On boot the RAM spool may have disappeared between the IMS inbox write
// and admission to the panel outbox. Only new-format inbound rows qualify.
func smsRecoverSpool() {
	commConfigMu.Lock()
	defer commConfigMu.Unlock()
	if !truth(commConfig()["enabled"]) {
		return
	}
	seen := commStrings(readJSON(commSeen)["ims_seen"])
	rows, err := voRead()
	if err != nil {
		return
	}
	labels, phones := simContacts(voLive(), false)
	for i := len(rows) - 1; i >= 0; i-- {
		row := rows[i]
		at := int64(num(row["push_at_ms"], 0))
		if at <= 0 || slices.Contains(seen, commDigest(str(row["id"]))[:24]) {
			continue
		}
		meta := smsIMSMeta(row)
		if meta == nil {
			continue
		}
		id := cmp.Or(str(meta["line_id"]), str(meta["iccid_masked"]))
		meta["card_phone"] = voPhone(phones, id)
		meta["card_label"] = cmp.Or(labels[id], labels["slot:"+str(meta["slot"])])
		if err := smsTrackIMS(meta, at); err != nil {
			commEvent("sms", pushQueueError(err), "未能恢复尚未入队的 VoWiFi 通知", false)
			return
		}
	}
}

func smsRestoreIMS() {
	doc := readJSON(commSeen)
	if len(obj(doc["sms_pending"])) == 0 {
		return
	}
	waiting := smsWaiting(doc, commListOf(readJSON(commQueue)["items"]))
	maps.DeleteFunc(waiting, func(key string, _ any) bool { return !strings.HasPrefix(key, "ims-") })
	if len(waiting) == 0 {
		return
	}
	rows, err := voRead()
	if err != nil {
		return // Temporary store error. Never infer deletion from a read failure.
	}
	now := int(time.Now().Unix())
	labels, phones := simContacts(voLive(), false)
	var jobs []pushJob
	for i := len(rows) - 1; i >= 0; i-- {
		meta := smsIMSMeta(rows[i])
		if meta == nil {
			continue
		}
		key := smsIMSKey(meta)
		ref := obj(waiting[key])
		if now >= num(ref["expires"], 0) {
			continue
		}
		id := cmp.Or(str(meta["line_id"]), str(meta["iccid_masked"]))
		meta["created_at"] = ref["created_at"]
		meta["card_phone"] = voPhone(phones, id)
		meta["card_label"] = cmp.Or(labels[id], labels["slot:"+str(meta["slot"])])
		jobs = append(jobs, smsIMSJob(meta))
		delete(waiting, key)
	}
	// Expired or removed originals cannot be forwarded or replaced.
	if len(waiting) != 0 {
		_ = commEdit(commSeen, func(doc M) error {
			for key := range waiting {
				delete(obj(doc["sms_pending"]), key)
			}
			return nil
		})
	}
	if err := smsActivate(jobs); err != nil {
		commEvent("sms", pushQueueError(err), "等待恢复 VoWiFi 短信推送", false)
	}
}

var commCLIP = regexp.MustCompile(`\+CLIP:\s*"([^"]*)"`)

type commWatcher struct {
	clip                            int
	offsets                         map[string]int64
	rings                           map[string]time.Time
	lastSMS, lastKeep, lastRecovery time.Time
	lastStandby                     time.Time
	standbyPoll                     chan bool
	standbyDirty                    bool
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
	if truth(cfg["auto_hangup_calls"]) && !(slot == 2 && simStandbyProtected()) && simChangeLock.TryLock() {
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
	meta := M{"slot": slot, "caller": caller, "auto_hung_up": hung}
	if cid := commRouteCID(str(obj(simSlotCache()[fmt.Sprint(slot-1)])["iccid"])); cid != "" {
		meta["card_id"] = commRouteID(cid)
		meta["iccid_masked"] = simMaskICCID(cid)
		if lid := voLineID(cid); lid != "" {
			meta["line_id"] = lid
		}
		labels, phones := simContacts(voLive(), false)
		if lbl := labels[cid]; lbl != "" {
			meta["card_label"] = lbl
		}
		if ph := phones[cid]; ph != "" {
			meta["card_phone"] = ph
		}
	}
	commEvent("call", commHistoryTitle("call", "", meta), action, true)
	commPush(title, fmt.Sprintf("来电号码: %s\n处理状态: %s\n时间: %s", caller, action, commNow()), "call", "", meta, true)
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
func commSMSCard(slot int) string {
	cid := strings.ToUpper(str(obj(simSlotCache()[fmt.Sprint(slot-1)])["iccid"]))
	if simCIDRE.MatchString(cid) {
		return commDigest(cid)[:24]
	}
	return fmt.Sprintf("slot:%d", slot)
}

func commSMSKey(card string, msg M) string {
	// A modem may reuse an index. Never write the sender, OTP or body to the seen file.
	fields := []string{card, str(msg["id"]), str(msg["time"]), simFirst(msg["sender"], msg["number"]), str(msg["text"])}
	return commDigest(string(commJSON(fields)))[:24]
}

func commSMSJob(slot int, card string, msg M, category, key string) pushJob {
	sender := simFirst(msg["sender"], msg["number"], "未知号码")
	otp := simFirst(msg["otp_code"], commOTP(str(msg["text"])))
	title := fmt.Sprintf("[SIM %d 新短信] 来自 %s", slot, sender)
	if category == "flash_sms" {
		label := "来自 " + sender
		if otp != "" {
			label = "验证码 " + otp
		}
		title = fmt.Sprintf("[SIM %d 闪切接码] %s", slot, label)
	}
	body := fmt.Sprintf("发件人: %s\n时间: %s\n内容: %s", sender, str(msg["time"]), str(msg["text"]))
	meta := M{"slot": slot, "sender": sender}
	// Preserve the raw commSMSCard dedup key, but route by normalized ICCID.
	rawCID := strings.ToUpper(str(obj(simSlotCache()[fmt.Sprint(slot-1)])["iccid"]))
	if id := str(msg["line_id"]); slot == 2 && voLinePattern.MatchString(id) {
		meta["line_id"], meta["card_id"], meta["iccid_masked"] = id, id, str(msg["iccid_masked"])
	} else if cid := commRouteCID(rawCID); cid != "" && (commDigest(rawCID)[:24] == card || commDigest(cid)[:24] == card || commRouteID(cid) == card) {
		meta["card_id"] = commRouteID(cid)
		meta["iccid_masked"] = simMaskICCID(cid)
		if lid := voLineID(cid); lid != "" {
			meta["line_id"] = lid
		}
		labels, phones := simContacts(voLive(), false)
		if lbl := labels[cid]; lbl != "" {
			meta["card_label"] = lbl
		}
		if ph := phones[cid]; ph != "" {
			meta["card_phone"] = ph
		}
	}
	return pushJob{Title: title, Body: body, Category: category, OTP: otp, Meta: meta, smsKey: key}
}

func smsReference(job pushJob, targets []pushRecipient, created int) M {
	ids := M{}
	for _, t := range targets {
		ids[t.id] = t.channel
	}
	expires := created + 86400
	if job.OTP != "" {
		expires = created + 300
	}
	return M{"slot": job.Meta["slot"], "created_at": created, "expires": expires, "category": job.Category, "targets": ids}
}

// The persistent outbox only contains fingerprints, not the SMS, OTP, sender
// or destination address. A live batch always covers every outstanding target.
func smsWaiting(doc M, rows []M) M {
	waiting := maps.Clone(obj(doc["sms_pending"]))
	for _, r := range rows {
		if truth(r["sms_ref"]) {
			delete(waiting, str(r["event_id"]))
		}
	}
	return waiting
}

func smsSettle(key, target string) error {
	return commEdit(commSeen, func(doc M) error {
		pending := obj(doc["sms_pending"])
		targets := obj(obj(pending[key])["targets"])
		if targets[target] == nil {
			return commNoChange
		}
		delete(targets, target)
		if len(targets) == 0 {
			delete(pending, key)
		}
		return nil
	})
}

func smsActivate(jobs []pushJob) error {
	if len(jobs) == 0 {
		return nil
	}
	// Recheck under the same lock after the durable commit. Another observer
	// may already have activated or completed some of the targets.
	return commEdit(commSeen, func(doc M) error {
		waiting := smsWaiting(doc, commListOf(readJSON(commQueue)["items"]))
		for _, job := range jobs {
			ref := obj(waiting[job.smsKey])
			var targets []pushRecipient
			for id, channel := range obj(ref["targets"]) {
				targets = append(targets, pushRecipient{channel: str(channel), id: id})
			}
			if len(targets) == 0 {
				continue
			}
			job.smsCreated = num(ref["created_at"], 0)
			if _, err := pushPrepare(job, targets, true); err != nil {
				return err
			}
			select {
			case pushKick <- struct{}{}:
			default:
			}
		}
		return commNoChange
	})
}

// A full snapshot (including an empty inbox) establishes a silent baseline.
// A flash capture is a delta, so it must never initialize a card by itself.
func commTrackSMS(slot int, card string, rows []M, category string) {
	var jobs []pushJob
	full := false
	err := commEdit(commSeen, func(doc M) error {
		cards := commListOf(doc["sms_cards"])
		pos := slices.IndexFunc(cards, func(c M) bool { return c["card"] == card })
		state := M{"card": card}
		if pos >= 0 {
			state = cards[pos]
		}
		seen := commStrings(state["seen"])
		baseline := category != "flash_sms" && !truth(state["ready"])
		dirty := baseline
		pending := obj(doc["sms_pending"])
		doc["sms_pending"] = pending
		waiting := smsWaiting(doc, commListOf(readJSON(commQueue)["items"]))
		now := int(time.Now().Unix())
		for key, value := range waiting {
			if strings.HasPrefix(key, "ims-") {
				delete(waiting, key)
				continue
			}
			if now >= num(obj(value)["expires"], 0) {
				delete(waiting, key)
				delete(pending, key)
				dirty = true
			}
		}
		// Include older rows in the baseline so that deleting a recent message
		// cannot turn the next row below the normal scan window into a new SMS.
		limit := len(rows)
		if category == "sms" && !baseline {
			limit = min(100, limit)
		} else if category != "flash_sms" {
			limit = min(400, limit)
		}
		if len(waiting) == 0 {
			rows = rows[:limit]
		}
		cfg := commConfig()
		for i := len(rows) - 1; i >= 0; i-- {
			msg := rows[i]
			if msg["line_id"] != nil && msg["have"] != nil && num(msg["parts"], 1) > num(msg["have"], 1) {
				continue // One notification when all parts are present.
			}
			key := commSMSKey(card, msg)
			if ref := obj(waiting[key]); len(ref) > 0 {
				jobs = append(jobs, commSMSJob(slot, card, msg, str(ref["category"]), key))
				delete(waiting, key)
				continue
			}
			if i >= limit || pending[key] != nil || slices.Contains(seen, key) {
				continue
			}
			if category != "" && !baseline {
				job := commSMSJob(slot, card, msg, category, key)
				if targets, _ := pushPlan(cfg, job); len(targets) != 0 {
					if len(pending) >= 400 {
						full = true
						continue // No durable slot. Do not consume the source message.
					}
					pending[key] = smsReference(job, targets, now)
					jobs = append(jobs, job)
				}
			}
			dirty = true
			seen = append(seen, key)
		}
		if !dirty {
			return commNoChange
		}
		if baseline {
			state["ready"] = true
		}
		state["seen"] = seen[max(0, len(seen)-400):]
		if pos >= 0 {
			cards = slices.Delete(cards, pos, pos+1)
		}
		cards = append(cards, state)
		doc["sms_cards"] = cards[max(0, len(cards)-16):]
		return nil
	})
	if err != nil {
		commEvent("sms", "短信去重记录不可用", fmt.Sprintf("请检查 SIM %d 的通知记录", slot), false)
	} else if err := smsActivate(jobs); err != nil {
		commEvent("sms", pushQueueError(err), "已保留待推送记录，将在下次读取原短信时重试", false)
	}
	if full {
		commEvent("sms", "短信待推送记录已满", "请保留原短信，清理积压后重新读取", false)
	}
}

func (w *commWatcher) pollSMS(slot int, send bool) bool {
	standby := slot == 2 && simStandbyActive()
	card := ""
	if !standby {
		card = commSMSCard(slot)
	}
	r := voCellWatchList(slot)
	if !truth(r["ok"]) {
		return false
	}
	if standby {
		card = str(r["standby_card"])
		if !voLinePattern.MatchString(card) || !commStandbyReady() {
			return false
		}
	} else if r["standby_card"] != nil || commSMSCard(slot) != card {
		return false
	}
	rows := commListOf(r["messages"])
	category := ""
	if send {
		category = "sms"
	}
	commTrackSMS(slot, card, rows, category)
	return true
}

// A slow nr4 read cannot delay the IMS spool or SIM 1. Coalesce CMTI bursts
// during a read into one follow-up and retry an unconfirmed snapshot promptly.
func (w *commWatcher) pollStandby(event, enabled bool) {
	w.standbyDirty = w.standbyDirty || event
	if w.standbyPoll != nil {
		select {
		case ok := <-w.standbyPoll:
			w.standbyPoll = nil
			w.standbyDirty = w.standbyDirty || !ok
		default:
			return
		}
	}
	if !commStandbyReady() {
		w.lastStandby = time.Time{}
		voCellInvalidate(2)
		return
	}
	if !w.standbyDirty && !w.lastStandby.IsZero() {
		// Back off only speculative SIM storage reads after a confirmed
		// network rejection. Keep the baseline, CMTI and retries immediate.
		interval := 35 * time.Second
		standbyReading.RLock()
		s := standbyReading.sample
		standbyReading.RUnlock()
		if !s.registered && s.rejectCodes != "" && time.Since(s.at) < 45*time.Second {
			interval = 2 * time.Minute
		}
		if !enabled || time.Since(w.lastStandby) < interval {
			return
		}
	}
	done := make(chan bool, 1)
	w.standbyDirty, w.lastStandby, w.standbyPoll = false, time.Now(), done
	go func() { done <- w.pollSMS(2, enabled) }()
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
	prime := slot != 0 && w.lastSMS.IsZero()
	recoverSlot := map[int]bool{}
	if enabled && !prime && time.Since(w.lastRecovery) >= 35*time.Second {
		for key, ref := range smsWaiting(readJSON(commSeen), commListOf(readJSON(commQueue)["items"])) {
			if !strings.HasPrefix(key, "ims-") {
				recoverSlot[num(obj(ref)["slot"], 0)] = true
			}
		}
		w.lastRecovery = time.Now()
	}
	standby := simStandbyActive()
	for i, path := range []string{"/run/mu300-at/urc/stty_nr0.log", "/run/mu300-at4/urc/stty_nr3.log"} {
		target := i + 1
		if target == 2 && standby {
			event := w.scan(target, path, cfg)
			w.pollStandby(event || recoverSlot[target], enabled)
			continue
		}
		if target != slot {
			continue
		}
		event := w.scan(target, path, cfg)
		if event || enabled && (prime || recoverSlot[target] || time.Since(w.lastSMS) >= 35*time.Second) {
			w.pollSMS(target, enabled)
			w.lastSMS = time.Now()
		}
	}
}
func commWatch(ctx context.Context) {
	select {
	case <-ctx.Done():
		return
	case <-time.After(8 * time.Second):
	}
	smsRecoverSpool()
	w := commWatcher{offsets: map[string]int64{}, rings: map[string]time.Time{}}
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
