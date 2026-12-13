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

func TestMessageSyncBoundaries(t *testing.T) {
	for _, fail := range []string{"file", "directory", "none"} {
		t.Run(fail, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "inbox.json")
			if err := os.WriteFile(path, []byte("prior"), 0600); err != nil {
				t.Fatal(err)
			}
			var steps []string
			syncFile := func(f *os.File) error {
				st, err := f.Stat()
				if err != nil {
					t.Fatal(err)
				}
				step, want := "file", "prior"
				if st.IsDir() {
					step, want = "directory", "new"
				}
				steps = append(steps, step)
				if got, e := os.ReadFile(path); e != nil || string(got) != want {
					t.Fatalf("unexpected visible contents during %s sync", step)
				}
				if step == fail {
					return os.ErrPermission
				}
				return syncInbox(f)
			}
			err := replaceFile(path, []byte("new"), 0600, syncFile)
			want, checks := "new", 2
			if fail == "file" {
				want, checks = "prior", 1
			}
			if (err != nil) != (fail == "file") || len(steps) != checks || steps[0] != "file" || checks == 2 && steps[1] != "directory" {
				t.Fatalf("sync steps %v, error %v", steps, err)
			}
			if got, e := os.ReadFile(path); e != nil || string(got) != want {
				t.Fatal("unexpected commit outcome")
			}
			if entries, e := os.ReadDir(dir); e != nil || len(entries) != 1 {
				t.Fatal("stranded temporary files")
			}
		})
	}
}
