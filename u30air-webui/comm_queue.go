package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"
)

var (
	pushKick      = make(chan struct{}, 1)
	pushDrainLock sync.Mutex
	pushBackoff   = []int{30, 120, 300, 900}
)

func pushStats() M {
	doc := readJSON(commQueue)
	rows := commListOf(doc["items"])
	age, now := 0, int(time.Now().Unix())
	for _, r := range rows {
		age = max(age, now-num(r["created_at"], now))
	}
	return M{"pending": len(rows), "max_items": 40, "oldest_age_s": age, "last_error": str(doc["last_error"])}
}
func pushFingerprint(j pushJob) string {
	if j.cellularKey != "" {
		return j.cellularKey
	}
	return commDigest(strings.Join([]string{j.Category, j.Title, j.Body}, "\x00"))[:24]
}

func pushAppend(doc M, j pushJob, t pushRecipient, errMsg string, now int, initial bool) {
	rows := commListOf(doc["items"])
	event := pushFingerprint(j)
	for _, r := range rows {
		if r["event_id"] == event && r["target"] == t.id {
			return
		}
	}
	var id [10]byte
	rand.Read(id[:])
	next := now
	created := now
	if j.Meta["source"] == "vowifi" && num(j.Meta["created_at"], 0) > 0 {
		created = min(now, num(j.Meta["created_at"], now))
	}
	if !initial {
		next += pushBackoff[0]
	}
	rows = append(rows, M{"id": fmt.Sprintf("rq-%x", id), "category": j.Category, "target": t.id, "channel": t.channel, "event_id": event,
		"title": j.Title, "body": j.Body, "otp_code": j.OTP, "meta": obj(j.Meta), "created_at": created, "initial": initial,
		"last_error": errMsg, "attempts": 0, "next_try": next})
	doc["items"] = rows[max(0, len(rows)-40):]
	if errMsg != "" {
		doc["last_error"] = errMsg
	}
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
		if seen[key] != nil {
			return commNoChange
		}
		seen[key] = now
		created = true
		if background {
			for _, t := range targets {
				pushAppend(doc, j, t, "", now, true)
			}
		}
		return nil
	})
	return created, err
}
func pushQueueFailure(j pushJob, t pushRecipient, detail string) error {
	return commEdit(commQueue, func(doc M) error { pushAppend(doc, j, t, detail, int(time.Now().Unix()), false); return nil })
}
func pushFinish(id string, done bool, detail string) error {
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

func pushVoiceExists(meta M) (bool, error) {
	id := str(meta["voice_msg_id"])
	if id == "" {
		return true, nil
	}
	rows, err := voRead()
	return slices.ContainsFunc(rows, func(m M) bool { return str(m["id"]) == id }), err
}
func pushDrain(all bool) int {
	if !pushDrainLock.TryLock() {
		return 0
	}
	defer pushDrainLock.Unlock()
	n := 0
	for _, row := range commListOf(readJSON(commQueue)["items"]) {
		now := int(time.Now().Unix())
		if !all && num(row["next_try"], 0) > now {
			continue
		}
		var j pushJob
		if json.Unmarshal(commJSON(row), &j) != nil {
			continue
		}
		id := str(row["id"])
		exists, err := pushVoiceExists(j.Meta)
		if err != nil {
			continue
		}
		if !exists || j.OTP != "" && now-num(row["created_at"], 0) >= 300 || j.Category == "keepalive" && !voAck(j.Meta, false) {
			_ = pushFinish(id, true, "")
			continue
		}
		if j.Target != "" && len(pushTargets(commConfig(), j)) == 0 {
			_ = pushFinish(id, true, "")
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
		_ = pushFinish(id, done, reason)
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
