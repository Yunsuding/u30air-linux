package main

import (
	"slices"
	"testing"
)

func TestVoGoInboxReadOnlyVisibleRows(t *testing.T) {
	commSandbox(t)
	rows := []M{
		{"slot": 1, "peer": "42", "time": "02", "text": "needle", "unread": true},
		{"slot": 2, "peer": "42", "time": "02", "text": "needle", "unread": true},
		{"slot": 1, "peer": "42", "time": "01", "text": "hidden", "unread": true},
	}
	commFixture(t, voMessages, rows)
	q := M{"compact": true, "page_size": 10, "include_cellular": false, "query": "needle", "card": "SIM 1"}
	page := voInboxAPI("inbox", q)
	items := commListOf(page["items"])
	if len(items) != 1 || items[0]["read_key"] == nil {
		t.Fatal(page)
	}
	rows = append(rows, M{"slot": 1, "peer": "42", "time": "03", "text": "needle", "unread": true})
	commFixture(t, voMessages, rows)
	if r := voInboxAPI("mark_read", M{"read_keys": []any{items[0]["read_key"]}, "peer": "42"}); r["marked"] != 1 {
		t.Fatal(r)
	}
	if r := voInboxAPI("mark_read", M{"peer": "42", "iccid_masked": "masked"}); r["marked"] != 0 {
		t.Fatal("cardless records matched a different card", r)
	}
	stored, err := voRead()
	if err != nil || len(stored) != 4 {
		t.Fatal(err, stored)
	}
	for i, item := range stored {
		if truth(item["unread"]) != (i != 0) {
			t.Fatal(i, stored)
		}
	}
}

func TestVoGoInboxPageDeltaAndCursor(t *testing.T) {
	commSandbox(t)
	rows := []M{
		{"slot": 1, "iccid_masked": "same", "id": "a", "peer": "42", "time": "01"},
		{"slot": 1, "iccid_masked": "same", "id": "b", "peer": "42", "time": "03"},
		{"slot": 1, "iccid_masked": "same", "id": "c", "peer": "42", "time": "04"},
		{"slot": 2, "iccid_masked": "same", "id": "a", "peer": "42", "time": "02"},
	}
	commFixture(t, voMessages, rows)
	q := M{"compact": true, "page_size": 2, "include_cellular": false}
	page := voInboxAPI("inbox", q)
	threads, items := commListOf(page["threads"]), commListOf(page["items"])
	if len(threads) != 2 || len(items) != 2 || items[0]["id"] != "c" || items[1]["id"] != "b" ||
		!slices.Equal(threads[0]["message_indexes"].([]int), []int{1, 0}) || page["next"] == nil {
		t.Fatal(page)
	}
	q["revision"], q["known"] = page["revision"], page["item_keys"]
	if r := voInboxAPI("inbox", q); !truth(r["unchanged"]) || r["items"] != nil || r["threads"] != nil {
		t.Fatal(r)
	}
	rows = append(rows, M{"slot": 1, "iccid_masked": "same", "id": "d", "peer": "42", "time": "05"})
	commFixture(t, voMessages, rows)
	delta := voInboxAPI("inbox", q)
	changed := commListOf(delta["items"])
	if len(changed) != 1 || changed[0]["id"] != "d" || len(commStrings(delta["item_keys"])) != 2 {
		t.Fatal(delta)
	}
	q["before"] = page["next"]
	older := voInboxAPI("inbox", q)
	items = commListOf(older["items"])
	if len(items) != 1 || items[0]["id"] != "a" || items[0]["slot"] != 1 || older["next"] != nil {
		t.Fatal(older)
	}
	q["view"] = "timeline"
	timeline := voInboxAPI("inbox", q)
	if items = commListOf(timeline["items"]); len(items) != 2 || items[0]["slot"] != 2 || items[1]["slot"] != 1 {
		t.Fatal(timeline)
	}
	if r := voInboxAPI("export_messages", q); r["count"] != len(rows) {
		t.Fatal(r)
	}
}
