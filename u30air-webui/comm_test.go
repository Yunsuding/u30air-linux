package main

import (
	"context"
	"encoding/json"
	"maps"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func commSandbox(t *testing.T) {
	t.Helper()
	oldRoot, oldMock, oldEnvMock, oldHTTP, oldDial := testRoot, commandMock, commandEnvMock, commHTTP, voDial
	oldOps := commOperations.items
	oldVersion := simVoiceVersion
	testRoot, commandMock, commandEnvMock = t.TempDir(), nil, nil
	commConfGuardBroken.Store(false)
	voConfGuardBroken.Store(false)
	commOperations.items = map[string]*commOperation{}
	voCellInvalidate(0)
	voCatalog.at = time.Time{}
	voDial = func(time.Duration) (net.Conn, error) { return nil, net.ErrClosed }
	t.Cleanup(func() {
		commConfGuardBroken.Store(false)
		voConfGuardBroken.Store(false)
		voCellInvalidate(0)
		testRoot, commandMock, commandEnvMock, commHTTP, voDial = oldRoot, oldMock, oldEnvMock, oldHTTP, oldDial
		commOperations.items = oldOps
		simVoiceVersion = oldVersion
		voCatalog.at = time.Time{}
	})
}
func commFixture(t *testing.T, path string, v any) {
	t.Helper()
	var err error
	if text, ok := v.(string); ok {
		err = writeAtomic(path, []byte(text), 0600)
	} else {
		err = saveJSON(path, v)
	}
	if err != nil {
		t.Fatal(err)
	}
}
func commPipe(t *testing.T, response func(M) M) {
	t.Helper()
	var wg sync.WaitGroup
	t.Cleanup(wg.Wait)
	voDial = func(time.Duration) (net.Conn, error) {
		panel, engine := net.Pipe()
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer engine.Close()
			var q M
			if e := json.NewDecoder(engine).Decode(&q); e != nil {
				t.Errorf("bad control request %v", e)
				return
			}
			if r := response(q); r != nil {
				_ = json.NewEncoder(engine).Encode(r)
			}
		}()
		return panel, nil
	}
}
func TestCommSMSUncertain(t *testing.T) {
	commSandbox(t)
	q := M{"to": "+12345", "text": "hello", "operation_id": "test-id-01"}
	entered := make(chan struct{})
	release := make(chan struct{})
	var sends, polls atomic.Int32
	commPipe(t, func(req M) M {
		switch req["cmd"] {
		case "send_sms":
			if sends.Add(1) == 1 {
				close(entered)
				<-release
			}
			return nil // accepted by daemon, response lost
		case "sms_status":
			polls.Add(1)
			if req["operation_id"] != q["operation_id"] {
				t.Error(req)
			}
			return M{"ok": 1, "delivery_status": "ack"}
		}
		t.Error(req)
		return nil
	})
	done := make(chan M, 1)
	go func() { done <- commAPI("vowifi.send_sms", q) }()
	<-entered
	for _, op := range []string{"send_sms", "sms_status"} {
		if r := voAPI(op, q); !truth(r["pending"]) {
			t.Error(r)
		}
	}
	close(release)
	if r := <-done; r["delivery_status"] != "unknown" {
		t.Fatal(r)
	}
	if r := voAPI("send_sms", q); !truth(r["pending"]) {
		t.Fatal(r)
	}
	bad := maps.Clone(q)
	bad["text"] = "different"
	if r := voAPI("sms_status", bad); truth(r["ok"]) || truth(r["pending"]) {
		t.Fatal(r)
	}
	if r := voAPI("sms_status", q); r["delivery_status"] != "ack" {
		t.Fatal(r)
	}
	if r := voAPI("send_sms", q); !truth(r["ok"]) || sends.Load() != 1 || polls.Load() != 1 {
		t.Fatal(r, sends.Load(), polls.Load())
	}
}
func TestCommCellularSMS(t *testing.T) {
	commSandbox(t)
	n := 0
	commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) {
		if name != "/usr/local/bin/mu300-api" || args[0] != "sms.send" {
			t.Fatal(name, args)
		}
		n++
		return "", context.DeadlineExceeded
	}
	q := M{"number": "+12345", "text": "hello", "operation_id": "mock-12345", "slot": 1}
	for _, slot := range []any{true, 1.5, "1.2", -1, 3, 0} {
		bad := maps.Clone(q)
		bad["slot"] = slot
		if r := commAPI("sms.send", bad); truth(r["ok"]) || truth(r["pending"]) {
			t.Fatal(slot, r)
		}
	}
	bad := maps.Clone(q)
	bad["operation_id"] = 123456789
	if r := commAPI("sms.send", bad); truth(r["ok"]) || n != 0 {
		t.Fatal(r)
	}
	if r := commAPI("sms.send", q); !truth(r["pending"]) {
		t.Fatal(r)
	}
	q["query_only"] = true
	if r := commAPI("sms.send", q); !truth(r["pending"]) || n != 1 {
		t.Fatal(r, n)
	}
	q["operation_id"] = "unknown-01"
	if r := commAPI("sms.send", q); !truth(r["pending"]) || n != 1 {
		t.Fatal(r, n)
	}
}
func TestCommDeleteParts(t *testing.T) {
	commSandbox(t)
	q := M{"id": []any{4, 5}, "slot": 1}
	var deleted []string
	rows := `{"ok":1,"data":{"messages":[{"index":[5,4],"text":"OTP 456789"}]}}`
	after := `{"ok":1,"data":{"messages":[{"index":[5]}]}}`
	commandMock = func(_ time.Duration, b []byte, name string, args ...string) (string, error) {
		switch args[0] {
		case "sms.list":
			if len(deleted) > 0 {
				return after, nil
			}
			return rows, nil
		case "sms.delete":
			var req M
			_ = json.Unmarshal(b, &req)
			deleted = append(deleted, str(req["id"]))
			return `{"ok":1}`, nil
		}
		t.Fatal(name, args)
		return "", nil
	}
	if r := commAPI("sms.list", q); commListOf(r["messages"])[0]["otp_code"] != "456789" {
		t.Fatal(r)
	}
	if r := commAPI("sms.delete", M{"id": 5, "slot": 1}); truth(r["ok"]) || len(deleted) > 0 {
		t.Fatal(r)
	}
	if r := commAPI("sms.delete", q); truth(r["ok"]) || !slices.Equal(deleted, []string{"4", "5"}) {
		t.Fatal(r, deleted)
	}
	deleted = nil
	after = `{"ok":1,"data":{}}`
	if r := commAPI("sms.delete", q); truth(r["ok"]) {
		t.Fatal(r)
	}
	deleted = nil
	after = `{"ok":1,"data":{"messages":[]}}`
	if r := commAPI("sms.delete", q); !truth(r["ok"]) {
		t.Fatal(r)
	}
}
func TestCommCallIDsAndAudio(t *testing.T) {
	commSandbox(t)
	id, stream := strings.Repeat("3", 32), strings.Repeat("a", 32)
	var n atomic.Int32
	commPipe(t, func(q M) M {
		n.Add(1)
		if q["call_id"] != id {
			t.Error(q)
		}
		if q["cmd"] == "audio" && q["stream_id"] != stream {
			t.Error(q)
		}
		return M{"ok": 1}
	})
	for _, q := range []M{{"action": "hangup"}, {"action": "answer", "call_id": "old"}, {"action": "record", "call_id": id}, {"action": "dtmf", "call_id": id, "digits": "bad!"}, {"action": "dial", "call_id": id, "to": "+12345"}} {
		if r := voAPI("call", q); truth(r["ok"]) {
			t.Fatal(r)
		}
	}
	for _, q := range []M{{"action": "open", "call_id": id}, {"action": "exchange", "stream_id": stream, "call_id": id, "pcm": strings.Repeat("a", 8540)}, {"action": "close", "stream_id": stream, "call_id": id, "pcm": "AAAA"}} {
		if r := voAPI("audio", q); truth(r["ok"]) {
			t.Fatal(r)
		}
	}
	if r := voAPI("call", M{"action": "answer", "call_id": id}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := voAPI("audio", M{"action": "exchange", "call_id": id, "stream_id": stream, "pcm": "AAAA"}); !truth(r["ok"]) || n.Load() != 2 {
		t.Fatal(r)
	}
}

func TestCommWatcherHangupSafety(t *testing.T) {
	commSandbox(t)
	w := commWatcher{rings: map[string]time.Time{}, offsets: map[string]int64{}}
	cfg := M{"auto_hangup_calls": true}
	commFixture(t, "/run/mu300-at/cmd", "")
	const logPath = "/run/mu300-at/urc/stty_nr0.log"
	commFixture(t, logPath, "RING\r\n")
	state := "+CLCC: 1,0,2,0,0,\"12345\"\nOK"
	count := 0
	commandMock = func(_ time.Duration, _ []byte, name string, args ...string) (string, error) {
		switch args[len(args)-1] {
		case "AT+CLCC":
			return state, nil
		case "AT+CHUP":
			count++
			state = "OK"
			return "OK", nil
		}
		t.Fatalf("unexpected %s %v", name, args)
		return "", nil
	}
	w.scan(1, logPath, cfg)
	if commFile(commEvents) {
		t.Fatal("old RING replayed")
	}
	commFixture(t, logPath, "RING\r\n+CLIP: \"12345\"\r\n+CMTI: \"SM\",1\r\n")
	if !w.scan(1, logPath, cfg) || count != 0 {
		t.Fatal("outgoing call affected by stale ring")
	}
	state = "+CLCC: 1,1,4,0,0,\"67890\"\nOK"
	w.ring(1, "67890", cfg)
	w.ring(1, "", cfg)
	w.ring(1, "67890", cfg)
	if count != 1 || len(commListOf(readJSON(commEvents)["items"])) != 2 {
		t.Fatal("ring was replayed or valid call missed")
	}
	state = "+CLCC: malformed\nOK"
	if r := commAPI("call.status", M{"slot": 1}); truth(r["ok"]) {
		t.Fatal(r)
	}
}
