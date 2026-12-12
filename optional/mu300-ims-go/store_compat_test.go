package main

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func TestMessageStoreMigration(t *testing.T) {
	for _, original := range []string{
		`[{"id":"old","audio_id":"vm-test.wav","translation":"translated"}]`,
		`{"extra":"retained","items":[{"id":"old","audio_id":"vm-test.wav","translation":"translated"}]}`,
	} {
		path := filepath.Join(t.TempDir(), "inbox.json")
		if err := os.WriteFile(path, []byte(original), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := appendMessage(path, MessageRecord{ID: "new"}); err != nil {
			t.Fatal(err)
		}
		doc, items, err := readMessageStore(path, false)
		if err != nil || string(doc["version"]) != "1" || len(items) != 2 ||
			!bytes.Contains(items[1], []byte("vm-test.wav")) || !bytes.Contains(items[1], []byte("translated")) {
			t.Fatalf("history lost during migration: %s %v", items, err)
		}
		if original[0] == '{' && string(doc["extra"]) != `"retained"` {
			t.Fatal("top-level metadata lost")
		}
		back, err := os.ReadFile(path + ".pre-v1")
		if err != nil || string(back) != original {
			t.Fatal("missing original backup")
		}
		if err := appendMessage(path, MessageRecord{ID: "later"}); err != nil {
			t.Fatal(err)
		}
		if got := loadMessages(path); len(got) != 3 || got[2].ID != "old" {
			t.Fatal("versioned read or append lost history")
		}
	}
}

func TestMessageStoreRefusesCorruptHistory(t *testing.T) {
	for _, original := range []string{`{"items":`, `{"items":null}`, `[null]`, `{"version":2,"items":[]}`} {
		path := filepath.Join(t.TempDir(), "inbox.json")
		if err := os.WriteFile(path, []byte(original), 0o600); err != nil {
			t.Fatal(err)
		}
		if appendMessage(path, MessageRecord{ID: "new"}) == nil {
			t.Fatal("corrupt store overwritten")
		}
		if got, err := os.ReadFile(path); err != nil || string(got) != original {
			t.Fatal("original changed")
		}
	}
}
