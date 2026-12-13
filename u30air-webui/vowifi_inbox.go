package main

import (
	"cmp"
	"crypto/sha256"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

var commStores sync.Map
var commNoChange = errors.New("no change")

// Use the same sibling flock as the IMS daemon, including for CLI users.
// A malformed document is never silently replaced with an empty store.
func commDoc(name string) (M, []byte, error) {
	raw, err := os.ReadFile(pathFor(name))
	if os.IsNotExist(err) {
		if name == voMessages {
			return M{"items": []M{}}, nil, nil
		}
		return M{}, nil, nil
	}
	if err != nil {
		return nil, nil, err
	}
	return decodeCommDoc(name, raw)
}

func decodeCommDoc(name string, raw []byte) (M, []byte, error) {
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		return nil, nil, err
	}
	if name == voMessages {
		if a, ok := v.([]any); ok {
			v = M{"items": a}
		}
		doc := obj(v)
		if ver, ok := doc["version"]; ok && ver != float64(1) {
			return nil, nil, errors.New("unsupported messages version")
		}
		rows, ok := doc["items"].([]any)
		if !ok || len(commListOf(rows)) != len(rows) {
			return nil, nil, errors.New("invalid messages")
		}
	}
	doc, ok := v.(M)
	if !ok {
		return nil, nil, errors.New("invalid document")
	}
	return doc, raw, nil
}

func commEdit(name string, edit func(M) error) error {
	path := pathFor(name)
	lock, _ := commStores.LoadOrStore(path, &sync.Mutex{})
	mu := lock.(*sync.Mutex)
	mu.Lock()
	defer mu.Unlock()
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	fp, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer fp.Close()
	if err = commLock(fp); err != nil {
		return err
	}
	doc, raw, err := commDoc(name)
	if err != nil {
		return err
	}
	if err = edit(doc); err != nil {
		if err == commNoChange {
			return nil
		}
		return err
	}
	if name == voMessages {
		if doc["version"] == nil && len(raw) != 0 {
			if _, e := os.Stat(path + ".pre-v1"); os.IsNotExist(e) {
				if err = writeAtomic(name+".pre-v1", raw, 0600); err != nil {
					return err
				}
			} else if e != nil {
				return e
			}
		}
		doc["version"] = 1
	}
	return saveJSON(name, doc)
}
func voRead() ([]M, error) {
	doc, _, err := commDoc(voMessages)
	if err != nil {
		return nil, err
	}
	return commListOf(doc["items"]), nil
}

var voCellCache = struct {
	sync.Mutex
	at    time.Time
	slot  int
	id    string
	items []M
}{}

func voCellular(force bool) ([]M, bool) {
	slot := simActive()
	if slot == 0 || commBusy(slot) {
		return nil, false
	}
	iccid := str(obj(simSlotCache()[strconv.Itoa(slot-1)])["iccid"])
	voCellCache.Lock()
	defer voCellCache.Unlock()
	if !force && voCellCache.id == iccid && voCellCache.slot == slot && time.Since(voCellCache.at) < 20*time.Second {
		return voCellCache.items, true
	}
	reply := commList(slot)
	if !truth(reply["ok"]) || slot != simActive() {
		return nil, false
	}
	rows := commListOf(reply["messages"])
	for _, r := range rows {
		r["channel"], r["slot"] = "cellular", slot
		if str(r["iccid_masked"]) == "" && iccid != "" {
			r["iccid_masked"] = simMaskICCID(iccid)
		}
	}
	voCellCache.at, voCellCache.slot, voCellCache.id, voCellCache.items = time.Now(), slot, iccid, rows
	return rows, true
}

func voNormalize(r M, labels, phones map[string]string) M {
	channel, peer, kind, direction := "vowifi", cmp.Or(str(r["peer"]), str(r["sender"]), str(r["number"]), "未知号码"), "sms", "inbound"
	slot := 2
	if r["channel"] == "cellular" {
		slot = 1
		channel = "cellular"
	}
	slot = num(r["slot"], slot)
	if slot != 2 {
		slot = 1
	}
	if r["kind"] == "call" {
		kind = "call"
	}
	if r["direction"] == "outbound" {
		direction = "outbound"
	}
	id := str(r["iccid_masked"])
	if id == "" && str(r["iccid"]) != "" {
		id = simMaskICCID(str(r["iccid"]))
	}
	suffix := cmp.Or(str(r["iccid_suffix"]), voTail(id))
	label := cmp.Or(str(r["card_label"]), labels[id], labels[suffix], labels[fmt.Sprintf("slot:%d", slot)], fmt.Sprintf("SIM %d", slot))
	otp, text, stamp := str(r["otp_code"]), str(r["text"]), str(r["time"])
	if otp == "" && kind == "sms" {
		otp = commOTP(text)
	}
	msgID := str(r["id"])
	if msgID == "" {
		msgID = channel + "-" + commDigest(string(commJSON([]any{slot, id, peer, text, stamp, kind, direction})))[:24]
	}
	status := str(r["delivery_status"])
	if status == "" && direction == "inbound" {
		status = "delivered"
	}
	out := M{"id": msgID, "slot": slot, "iccid_masked": id, "iccid_suffix": suffix, "channel": channel, "peer": peer, "text": text, "kind": kind, "direction": direction, "time": stamp, "delivery_status": status, "error": str(r["error"]), "unread": truth(r["unread"]), "card_label": label, "card_phone": voPhone(phones, id), "otp_code": otp}
	if kind == "sms" && direction == "outbound" && channel == "vowifi" {
		if status == "failed" && commUncertain.MatchString(str(r["error"])) {
			out["delivery_status"] = "unknown"
		}
		n, delivered := num(r["parts"], 0), num(r["delivered_parts"], 0)
		if n > 0 && n <= 255 && delivered >= 0 && delivered <= n {
			out["parts"], out["delivered_parts"], out["delivery_confirmed"] = n, delivered, status == "ack" && r["delivery_confirmed"] == true && delivered == n
			if acked := num(r["acked_parts"], 0); acked > 0 && acked <= n && acked >= delivered {
				out["acked_parts"] = acked
			}
		}
	}
	if kind == "call" || r["voice_status"] != nil || r["audio_id"] != nil {
		for _, k := range strings.Fields("audio_id codec transcript translation target_lang voice_status sdp_codecs end_reason") {
			out[k] = str(r[k])
		}
		duration, _ := strconv.ParseFloat(str(r["duration_sec"]), 64)
		out["duration_sec"] = duration
	}
	return out
}
func voGroup(rows []M, q M, labels, phones map[string]string) M {
	cards, threads, items := []M{}, []M{}, []M{}
	total := 0
	buckets := map[string]M{}
	query, card, channel, kind := strings.ToLower(strings.TrimSpace(str(q["query"]))), str(q["card"]), str(q["channel"]), str(q["kind"])
	for _, raw := range rows {
		item := voNormalize(raw, labels, phones)
		slotName := "SIM " + str(item["slot"])
		key := cmp.Or(str(item["iccid_masked"]), slotName)
		c := buckets[key]
		if c == nil {
			c = M{"key": key, "label": item["card_label"], "iccid_masked": item["iccid_masked"], "slot": item["slot"], "card_phone": item["card_phone"], "count": 0, "unread": 0}
			buckets[key] = c
			cards = append(cards, c)
		}
		c["count"] = num(c["count"], 0) + 1
		if truth(item["unread"]) {
			total++
			c["unread"] = num(c["unread"], 0) + 1
		}
		if channel != "" && channel != "all" && item["channel"] != channel || kind != "" && kind != "all" && item["kind"] != kind {
			continue
		}
		if card != "" && card != key && card != slotName && card != item["iccid_suffix"] {
			continue
		}
		if query != "" && !strings.Contains(strings.ToLower(fmt.Sprint(item["peer"], " ", item["text"], " ", item["otp_code"], " ", item["card_label"])), query) {
			continue
		}
		items = append(items, item)
	}
	slices.SortStableFunc(items, func(a, b M) int {
		return cmp.Or(strings.Compare(str(b["time"]), str(a["time"])), strings.Compare(str(b["id"]), str(a["id"])))
	})
	slices.SortStableFunc(cards, func(a, b M) int {
		return cmp.Or(num(a["slot"], 0)-num(b["slot"], 0), strings.Compare(str(a["label"]), str(b["label"])))
	})
	// The panel needs both views. In compact responses each message appears
	// once, with indexes into the sorted timeline for the conversation view.
	compact := q["compact"] == true
	grouped := map[string]M{}
	for index, item := range items {
		base := cmp.Or(str(item["iccid_masked"]), "SIM "+str(item["slot"])) + "::"
		paged := compact && num(q["page_size"], 0) > 0
		if paged {
			base = str(item["slot"]) + "::" + base
		}
		key := base + strings.ToLower(strings.TrimSpace(str(item["peer"])))
		t := grouped[key]
		if t == nil {
			t = M{"thread_id": base + str(item["peer"]), "channels": []string{}, "total_count": 0, "unread_count": 0, "last_otp": item["otp_code"]}
			if compact {
				t["message_indexes"] = []int{}
				if paged {
					t["thread_id"] = key
				}
			} else {
				t["messages"] = []M{}
			}
			for _, k := range strings.Fields("peer slot iccid_masked card_label card_phone") {
				t[k] = item[k]
			}
			for _, k := range strings.Fields("time text direction kind") {
				t["last_"+k] = item[k]
			}
			grouped[key] = t
			threads = append(threads, t)
		}
		channels := t["channels"].([]string)
		if v := str(item["channel"]); !slices.Contains(channels, v) {
			channels = append(channels, v)
			slices.Sort(channels)
			t["channels"] = channels
		}
		if compact {
			t["message_indexes"] = append(t["message_indexes"].([]int), index)
		} else {
			t["messages"] = append(t["messages"].([]M), item)
		}
		t["total_count"] = num(t["total_count"], 0) + 1
		if truth(item["unread"]) {
			t["unread_count"] = num(t["unread_count"], 0) + 1
		}
	}
	result := M{"ok": 1, "total_unread": total, "count": len(items), "thread_count": len(threads), "cards": cards, "threads": threads, "items": items}
	if compact {
		for _, t := range threads {
			slices.Reverse(t["message_indexes"].([]int))
		}
	} else {
		for _, t := range threads {
			slices.Reverse(t["messages"].([]M))
		}
		result["messages"] = items[:min(len(items), max(1, num(q["limit"], 100)))]
	}
	return result
}

var voAudioName = regexp.MustCompile(`^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb|mp3|ogg|flac)$`)

// Unlike the transfer digest, a read receipt survives changes in delivery
// state. Slot identity also disambiguates legacy records without an ICCID.
func voReadKey(item M) string {
	return commDigest(string(commJSON([]any{item["id"], item["channel"], item["slot"], item["iccid_masked"], item["peer"], item["time"], item["kind"], item["direction"]})))[:32]
}

// Retain the thread summaries but transfer only the selected conversation
// or timeline page. A cursor anchored to a message survives newer arrivals.
func voInboxPage(result, q M) {
	items, threads := commListOf(result["items"]), commListOf(result["threads"])
	var selected M
	for _, th := range threads {
		if th["thread_id"] == q["thread_id"] || selected == nil {
			selected = th
		}
	}
	var indexes []int
	if q["view"] == "timeline" {
		selected = nil
		for i := range items {
			indexes = append(indexes, i)
		}
	} else if selected != nil {
		result["thread_id"] = selected["thread_id"]
		indexes = selected["message_indexes"].([]int)
		slices.Reverse(indexes)
	}
	for _, th := range threads {
		delete(th, "message_indexes")
	}
	if cursor := str(q["before"]); cursor != "" {
		for i, idx := range indexes {
			if voReadKey(items[idx]) == cursor && i+1 < len(indexes) {
				indexes = indexes[i+1:]
				result["before"] = cursor
				break
			}
		}
	}
	limit := min(num(q["page_size"], 40), 100)
	if len(indexes) > limit {
		indexes = indexes[:limit]
		result["next"] = voReadKey(items[indexes[limit-1]])
	}
	known := map[string]bool{}
	for _, key := range commStrings(q["known"]) {
		known[key] = true
	}
	keys, changed := []string{}, []M{}
	for _, idx := range indexes {
		item := items[idx]
		item["read_key"] = voReadKey(item)
		key := commDigest(string(commJSON(item)))[:32]
		keys = append(keys, key)
		if !known[key] {
			changed = append(changed, item)
		}
	}
	if selected != nil {
		local := make([]int, len(keys))
		for i := range local {
			local[i] = len(keys) - i - 1
		}
		selected["message_indexes"] = local
	}
	result["item_keys"], result["items"] = keys, changed
}

func voAudioPath(id string) string {
	if !voAudioName.MatchString(id) {
		return ""
	}
	path := pathFor(filepath.Join(voAudio, id))
	if info, err := os.Lstat(path); err != nil || !info.Mode().IsRegular() {
		return ""
	}
	return path
}

func voInboxAPI(action string, q M) M {
	bad := failure("消息历史无法读取，已保留原文件，请先备份并核对格式")
	if action == "messages_clear" || action == "mark_read" {
		n := 0
		ids := commStrings(q["ids"])
		keys := commStrings(q["read_keys"])
		peer, card := strings.TrimSpace(str(q["peer"])), str(q["iccid_masked"])
		audio := map[string]bool{}
		err := commEdit(voMessages, func(doc M) error {
			for _, r := range commListOf(doc["items"]) {
				if action == "messages_clear" {
					if id := str(r["audio_id"]); id != "" {
						audio[id] = true
					}
					continue
				}
				if !truth(r["unread"]) {
					continue
				}
				match := truth(q["all"])
				if !match {
					item := voNormalize(r, nil, nil)
					switch {
					case q["read_keys"] != nil:
						match = slices.Contains(keys, voReadKey(item))
					case q["ids"] != nil:
						match = slices.Contains(ids, str(item["id"]))
					case peer != "" && strings.EqualFold(peer, str(item["peer"])):
						match = card == item["iccid_masked"] && (card != "" || simSlot(q, 0) == item["slot"])
					}
				}
				if match {
					r["unread"] = false
					n++
				}
			}
			if action == "messages_clear" {
				doc["items"] = []M{}
			} else if n == 0 {
				return commNoChange
			}
			return nil
		})
		if err != nil {
			return bad
		}
		if action == "mark_read" {
			return M{"ok": 1, "marked": n}
		}
		if q["delete_audio"] == true {
			for id := range audio {
				if path := voAudioPath(id); path != "" {
					if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
						return failure("消息已清空，部分录音未删除")
					}
				}
			}
		}
		return M{"ok": 1, "messages": []M{}, "msg": "已清空 VoWiFi 消息记录"}
	}
	if action == "messages" {
		rows, err := voRead()
		if err != nil {
			return bad
		}
		return M{"ok": 1, "messages": rows[:min(len(rows), max(1, num(q["limit"], 50)))]}
	}
	// Hash and then decode the same snapshot. An unchanged poll need not
	// allocate a decoded copy of every message or hold any plaintext cache.
	raw, err := os.ReadFile(pathFor(voMessages))
	if os.IsNotExist(err) {
		raw = []byte("[]")
	} else if err != nil || len(raw) == 0 {
		return bad
	}
	valid := true
	var cell []M
	if commBool(q, "include_cellular", true) {
		cell, valid = voCellular(truth(q["force_cellular"]))
	}
	labels := maps.Clone(simCardLabels())
	if labels == nil {
		labels = map[string]string{}
	}
	for id, raw := range obj(voConfig()["card_policies"]) {
		if label := str(obj(raw)["label"]); label != "" {
			labels[simMaskICCID(id)] = label
		}
	}
	phones := simCardPhones()
	revision := ""
	if action == "inbox" && q["compact"] == true && num(q["page_size"], 0) > 0 {
		// Skip sorting, normalization and delivery of unchanged history.
		scope := []any{q["query"], q["card"], q["channel"], q["kind"], q["view"], q["thread_id"], q["page_size"], q["before"]}
		revision = commDigest(string(commJSON([]any{sha256.Sum256(raw), cell, valid, labels, phones, scope})))
		if revision == q["revision"] {
			return M{"ok": 1, "unchanged": true, "cellular_ok": valid, "revision": revision}
		}
	}
	doc, _, err := decodeCommDoc(voMessages, raw)
	if err != nil {
		return bad
	}
	rows := append(commListOf(doc["items"]), cell...)
	result := voGroup(rows, q, labels, phones)
	if revision != "" {
		voInboxPage(result, q)
		result["revision"] = revision
	}
	result["cellular_ok"] = valid
	if action == "export_messages" {
		return voExport(commListOf(result["items"]), cmp.Or(str(q["format"]), "html"))
	}
	return result
}

func voExport(rows []M, format string) M {
	var b strings.Builder
	mime := "text/" + format
	switch format {
	case "json":
		mime = "application/json"
		b.Write(commJSON(M{"count": len(rows), "items": rows, "exported_at": commNow()}))
	case "csv":
		b.WriteRune('\ufeff')
		w := csv.NewWriter(&b)
		w.UseCRLF = true
		keys := strings.Fields("time channel slot card_label iccid_masked direction kind peer otp_code delivery_status text")
		_ = w.Write(keys)
		for _, row := range rows {
			cells := make([]string, len(keys))
			for i, k := range keys {
				v := str(row[k])
				if v != "" && strings.ContainsAny(v[:1], "=+-@\t\r\n") {
					v = "'" + v
				}
				cells[i] = v
			}
			_ = w.Write(cells)
		}
		w.Flush()
	case "html":
		fmt.Fprintf(&b, `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>U30Air 通信记录</title><style>body{background:#f5f7fa;color:#123;max-width:48rem;margin:auto;padding:2rem;font:16px/1.6 system-ui}article{background:white;border-radius:12px;margin:1rem 0;padding:1rem;white-space:pre-wrap;overflow-wrap:anywhere}small{color:#456}</style><h1>U30Air 通信记录</h1>%s · 共 %d 条`, commNow(), len(rows))
		for _, r := range rows {
			esc := func(k string) string { return html.EscapeString(str(r[k])) }
			fmt.Fprintf(&b, "<article><small>%s · %s · %s · %s</small><br><b>%s</b><br>%s", esc("time"), esc("card_label"), esc("channel"), esc("direction"), esc("peer"), esc("text"))
			for _, k := range []string{"otp_code", "transcript", "translation"} {
				if v := esc(k); v != "" {
					fmt.Fprintf(&b, "<br>%s · %s", k, v)
				}
			}
			b.WriteString("</article>")
		}
		b.WriteString("</html>")
	default:
		return failure("不支持的导出格式")
	}
	return M{"ok": 1, "format": format, "filename": "u30air-sms-" + time.Now().Format("20060102-150405") + "." + format, "mime": mime + "; charset=utf-8", "content": b.String(), "count": len(rows)}
}
