package main

import (
	"cmp"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
)

const voKeepPath = "/etc/mu300/sim-keepalive.json"

// Existing reminders may use a masked ICCID or a user-provided card label.
func voKeepMask(key string) string {
	if voID.MatchString(strings.ToUpper(key)) {
		return simMaskICCID(key)
	}
	return key
}

func voKeepKey(cards M, input string) (string, error) {
	raw := strings.TrimSpace(input)
	if raw == "" || len(raw) > 100 {
		return "", errors.New("缺少有效卡片标识")
	}
	if _, ok := cards[raw]; ok {
		return raw, nil
	}
	matched := ""
	for key := range cards {
		if voKeepMask(key) == raw || len(raw) == 4 && strings.HasSuffix(key, raw) {
			if matched != "" {
				return "", errors.New("卡片标识不唯一，请提供完整 ICCID")
			}
			matched = key
		}
	}
	if matched != "" {
		return matched, nil
	}
	if voID.MatchString(strings.ToUpper(raw)) {
		raw = strings.ToUpper(raw)
	}
	return raw, nil
}

func voKeep(action string, q M) M {
	if action != "keepalive_list" {
		err := commEdit(voKeepPath, func(doc M) error {
			cards := obj(doc["cards"])
			doc["cards"] = cards
			key, err := voKeepKey(cards, cmp.Or(str(q["iccid"]), str(q["key"])))
			if err != nil {
				return err
			}
			rec := obj(cards[key])
			cards[key] = rec
			touch := action == "keepalive_touch"
			if touch && len(rec) == 0 {
				return errors.New("请先为该卡设置保号周期")
			}
			date := str(q["last_activity"])
			if date == "" && !touch {
				date = str(rec["last_activity"])
			}
			if date == "" {
				date = time.Now().Format(time.DateOnly)
			}
			if _, err := time.Parse(time.DateOnly, date); err != nil {
				return errors.New("保号日期格式无效")
			}
			old := num(rec["cycle_days"], 0)
			days := old
			if !touch {
				days = max(7, min(730, num(q["cycle_days"], 180)))
				rec["enabled"], rec["label"] = commBool(q, "enabled", true), commCut(cmp.Or(str(q["label"]), str(rec["label"]), voKeepMask(key)), 48)
			}
			if touch || old != days || rec["last_activity"] != date {
				rec["notified_thresholds"] = []string{}
			}
			rec["note"] = commCut(cmp.Or(str(q["note"]), str(rec["note"])), 160)
			rec["cycle_days"], rec["last_activity"], rec["updated_at"] = days, date, commNow()
			return nil
		})
		if err != nil {
			return failure(err.Error())
		}
	}
	items := []M{}
	phones := simCardPhones()
	for key, v := range obj(readJSON(voKeepPath)["cards"]) {
		row := voKeepRow(key, obj(v), time.Now())
		row["phone"] = voPhone(phones, key)
		items = append(items, row)
	}
	slices.SortStableFunc(items, func(a, b M) int {
		if a["enabled"] != b["enabled"] {
			if truth(a["enabled"]) {
				return -1
			}
			return 1
		}
		return num(a["days_left"], 0) - num(b["days_left"], 0)
	})
	return M{"ok": 1, "items": items, "msg": "保号提醒已更新"}
}
func voKeepRow(key string, r M, now time.Time) M {
	today, _ := time.Parse(time.DateOnly, now.Format(time.DateOnly))
	date, err := time.Parse(time.DateOnly, str(r["last_activity"]))
	if err != nil {
		date = today
	}
	days := max(7, min(730, num(r["cycle_days"], 180)))
	due := date.AddDate(0, 0, days)
	left := int(due.Sub(today) / (24 * time.Hour))
	enabled := commBool(r, "enabled", true)
	state := "ok"
	switch {
	case !enabled:
		state = "disabled"
	case left <= 0:
		state = "overdue"
	case left <= 3:
		state = "urgent"
	case left <= 15:
		state = "soon"
	}
	id := voKeepMask(key)
	return M{"key": id, "iccid_masked": id, "iccid_suffix": voTail(id), "label": cmp.Or(str(r["label"]), id), "cycle_days": days, "days_left": left, "last_activity": date.Format(time.DateOnly), "due_date": due.Format(time.DateOnly), "enabled": enabled, "status": state, "note": str(r["note"])}
}

func voAlert(key string, rec M, now time.Time) M {
	row := voKeepRow(key, rec, now)
	left, due := num(row["days_left"], 0), str(row["due_date"])
	if left > 15 || !truth(row["enabled"]) {
		return nil
	}
	tag := "15"
	switch {
	case left <= 0:
		tag = "overdue-" + now.Format(time.DateOnly)
	case left <= 3:
		tag = "3"
	case left <= 7:
		tag = "7"
	}
	label := str(row["label"])
	title := fmt.Sprintf("[保号临期提醒] %s 剩余 %d 天", label, left)
	if left <= 0 {
		title = "[保号已到期] " + label
	}
	alert := M{"alert_id": commDigest(key + ":" + due + ":" + tag)[:24], "threshold": tag, "label": label, "iccid_masked": row["iccid_masked"], "days_left": left, "due_date": due, "title": title,
		"body": fmt.Sprintf("卡片 %s (%s) 保号到期日 %s，请及时完成短信、流量或拨号活跃。", label, row["iccid_masked"], due)}
	if rid := commRouteID(key); rid != "" {
		alert["card_id"] = rid
	}
	if lid := voLineID(key); lid != "" {
		alert["line_id"] = lid
	}
	return alert
}

func voAck(alert M, save bool) bool {
	valid := false
	err := commEdit(voKeepPath, func(doc M) error {
		for key, v := range obj(doc["cards"]) {
			r := obj(v)
			current := voAlert(key, r, time.Now())
			if current == nil || current["alert_id"] != alert["alert_id"] || num(current["days_left"], 0) != num(alert["days_left"], 999) {
				continue
			}
			valid = true
			tag := str(current["threshold"])
			seen := commStrings(r["notified_thresholds"])
			if save && !slices.Contains(seen, tag) {
				seen = append(seen, tag)
				r["notified_thresholds"] = seen[max(0, len(seen)-12):]
				return nil
			}
		}
		return commNoChange
	})
	return err == nil && valid
}

func voRemind() {
	for key, v := range obj(readJSON(voKeepPath)["cards"]) {
		r := obj(v)
		alert := voAlert(key, r, time.Now())
		if alert != nil && !slices.Contains(commStrings(r["notified_thresholds"]), str(alert["threshold"])) {
			commPush(str(alert["title"]), str(alert["body"]), "keepalive", "", alert, true)
		}
	}
}
