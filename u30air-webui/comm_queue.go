package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"
)

const pushCapacity = 40

var (
	errPushFull   = errors.New("推送队列已满")
	pushKick      = make(chan struct{}, 1)
	pushDrainLock sync.Mutex
	pushBackoff   = []int{30, 120, 300, 900}
)

func pushQueueError(err error) string {
	if errors.Is(err, errPushFull) {
		return errPushFull.Error()
	}
	return "通知队列不可写，请检查状态"
}

func pushStats() M {
	doc := readJSON(commQueue)
	rows := commListOf(doc["items"])
	age, retrying, now := 0, 0, int(time.Now().Unix())
	for _, r := range rows {
		age = max(age, now-num(r["created_at"], now))
		if !truth(r["initial"]) {
			retrying++
		}
	}
	waiting := 0
	for _, value := range smsWaiting(readJSON(commSeen), rows) {
		ref := obj(value)
		waiting += len(obj(ref["targets"]))
		age = max(age, now-num(ref["created_at"], now))
	}
	return M{"pending": len(rows), "max_items": pushCapacity, "oldest_age_s": age, "last_error": str(doc["last_error"]),
		"waiting_sms": waiting, "retrying": retrying, "failed": num(doc["failed"], 0), "expired": num(doc["expired"], 0)}
}
func pushFingerprint(j pushJob) string {
	if j.smsKey != "" {
		return j.smsKey
	}
	return commDigest(strings.Join([]string{j.Category, j.Title, j.Body}, "\x00"))[:24]
}

func pushAppend(doc M, j pushJob, t pushRecipient, errMsg string, now int, initial bool) error {
	rows := commListOf(doc["items"])
	event := pushFingerprint(j)
	for _, r := range rows {
		if r["event_id"] == event && r["target"] == t.id {
			return nil
		}
	}
	if len(rows) >= pushCapacity {
		return errPushFull
	}
	var id [10]byte
	rand.Read(id[:])
	next := now
	created := now
	if j.smsCreated > 0 {
		created = j.smsCreated
	}
	if j.Meta["source"] == "vowifi" && num(j.Meta["created_at"], 0) > 0 {
		created = min(now, num(j.Meta["created_at"], now))
	}
	if !initial {
		next += pushBackoff[0]
	}
	rows = append(rows, M{"id": fmt.Sprintf("rq-%x", id), "category": j.Category, "target": t.id, "channel": t.channel, "event_id": event,
		"title": j.Title, "body": j.Body, "otp_code": j.OTP, "meta": obj(j.Meta), "created_at": created, "initial": initial,
		"last_error": errMsg, "attempts": 0, "next_try": next})
	if j.smsKey != "" {
		rows[len(rows)-1]["sms_ref"] = true
	}
	doc["items"] = rows
	if errMsg != "" {
		doc["last_error"] = errMsg
	}
	return nil
}

// Deduplication and queuing share one transaction. Each destination keeps
// its own delivery result even if another recipient of this event succeeded.
func pushPrepare(j pushJob, targets []pushRecipient, background bool) (bool, error) {
	now := int(time.Now().Unix())
	created := false
	err := commEdit(commQueue, func(doc M) error {
		seen := obj(doc["seen"])
		doc["seen"] = seen
		for key, ts := range seen {
			if now-num(ts, 0) >= 90 {
				delete(seen, key)
			}
		}
		key := pushFingerprint(j)
		if j.smsKey == "" && seen[key] != nil {
			return commNoChange
		}
		if j.smsKey == "" {
			seen[key] = now
		}
		if background {
			for _, t := range targets {
				if err := pushAppend(doc, j, t, "", now, true); err != nil {
					return err // commEdit aborts the entire batch, including the dedup key.
				}
			}
		}
		created = true
		return nil
	})
	return created && err == nil, err
}
func pushQueueFailure(j pushJob, t pushRecipient, detail string) error {
	return commEdit(commQueue, func(doc M) error { return pushAppend(doc, j, t, detail, int(time.Now().Unix()), false) })
}
func pushFinish(row M, done bool, detail string) error {
	id := str(row["id"])
	terminal := done || !truth(row["initial"]) && num(row["attempts"], 0)+1 >= len(pushBackoff)
	if terminal && truth(row["sms_ref"]) {
		// A completed target must not reappear if /run is lost after this point.
		if err := smsSettle(str(row["event_id"]), str(row["target"])); err != nil {
			return err
		}
	}
	return commEdit(commQueue, func(doc M) error {
		rows := commListOf(doc["items"])
		for i, r := range rows {
			if r["id"] != id {
				continue
			}
			if !done {
				n := num(r["attempts"], 0) + 1
				if truth(r["initial"]) {
					n = 0
					r["initial"] = false
				}
				detail = commCut(detail, 120)
				doc["last_error"] = detail
				if n >= 0 && n < len(pushBackoff) {
					r["attempts"], r["next_try"], r["last_error"] = n, int(time.Now().Unix())+pushBackoff[n], detail
					return nil
				}
				doc["failed"] = num(doc["failed"], 0) + 1
			} else if detail == "expired" {
				doc["expired"] = num(doc["expired"], 0) + 1
			}
			doc["items"] = slices.Delete(rows, i, i+1)
			if done && len(rows) == 1 {
				doc["last_error"] = ""
			}
			return nil
		}
		return commNoChange
	})
}

// Return the original millisecond timestamp only from the matching inbox
// record. Events in the RAM spool use whole seconds and can lag behind it.
func pushVoiceSource(meta M) (bool, int64, error) {
	id := str(meta["voice_msg_id"])
	if id == "" {
		return true, 0, nil
	}
	rows, err := voRead()
	if err != nil {
		return false, 0, err
	}
	var match M
	for _, r := range rows {
		if str(r["id"]) == id {
			if match != nil {
				return false, 0, nil // Ambiguous source ID.
			}
			match = r
		}
	}
	if meta["category"] == "sms" {
		source := smsIMSMeta(match)
		return source != nil && smsIMSKey(source) == smsIMSKey(meta), int64(num(match["push_at_ms"], 0)), nil
	}
	return match != nil, 0, nil
}
func pushDrain(all bool) int {
	if !pushDrainLock.TryLock() {
		return 0
	}
	defer pushDrainLock.Unlock()
	n := 0
	for _, row := range commListOf(readJSON(commQueue)["items"]) {
		now := int(time.Now().Unix())
		if str(row["otp_code"]) != "" && now-num(row["created_at"], 0) >= 300 {
			_ = pushFinish(row, true, "expired")
			continue
		}
		if !all && num(row["next_try"], 0) > now {
			continue
		}
		var j pushJob
		if json.Unmarshal(commJSON(row), &j) != nil {
			continue
		}
		if truth(row["sms_ref"]) {
			store, _, err := commDoc(commSeen)
			if err != nil {
				continue
			}
			ref := obj(obj(store["sms_pending"])[str(row["event_id"])])
			if len(ref) > 0 && now >= num(ref["expires"], 0) {
				_ = pushFinish(row, true, "expired")
				continue
			}
			if obj(ref["targets"])[j.Target] == nil || strings.HasPrefix(str(row["event_id"]), "ims-") &&
				(j.Meta["source"] != "vowifi" || j.Meta["category"] != "sms" || j.Category != "sms" ||
					smsIMSKey(j.Meta) != row["event_id"] || j.Title != j.Meta["title"] || j.Body != j.Meta["body"] || j.OTP != str(j.Meta["otp_code"])) {
				_ = pushFinish(row, true, "")
				continue
			}
		}
		exists, _, err := pushVoiceSource(j.Meta)
		if err != nil {
			continue
		}
		if !exists || j.Category == "keepalive" && !voAck(j.Meta, false) {
			_ = pushFinish(row, true, "")
			continue
		}
		if j.Target != "" && len(pushTargets(commConfig(), j)) == 0 {
			_ = pushFinish(row, true, "")
			continue
		}
		r := pushDispatch(j, true, false)
		if truth(r["skipped"]) && str(r["blocked_keyword"]) == "" {
			continue
		}
		done := truth(r["ok"]) || str(r["blocked_keyword"]) != "" || len(commListOf(r["targets"])) > 0 && j.Target == ""
		reason := str(r["summary"])
		if reason == "" {
			reason = str(r["error"])
		}
		_ = pushFinish(row, done, reason)
		n++
	}
	return n
}
func pushWorker(ctx context.Context) {
	tick := time.NewTicker(10 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		case <-pushKick:
		}
		if ctx.Err() != nil {
			return
		}
		pushDrain(false)
	}
}
