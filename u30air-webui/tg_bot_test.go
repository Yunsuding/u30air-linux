package main

import (
	"context"
	"encoding/json"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestTGGoCallbackOwnerAndExpiry(t *testing.T) {
	commSandbox(t)
	cfg := M{"tg_bot_token": "sample", "tg_chat_id": "-23"}
	session := tgSession{}
	session.activate(cfg)
	chat := M{"id": -23, "type": "group"}
	msg := M{"chat": chat, "text": "/send +12345 hello <world>", "from": M{"id": 1}}
	trigger := func() string {
		_, reply := session.handle(cfg, M{"message": msg})
		if !strings.Contains(str(reply["text"]), "&lt;world&gt;") {
			t.Fatal(reply)
		}
		buttons := obj(reply["reply_markup"])["inline_keyboard"].([][]M)
		return str(buttons[0][0]["callback_data"])
	}
	if m, _ := session.handle(cfg, M{"message": msg}); m != "" || len(session.pending) != 0 {
		t.Fatal("sensitive group command accepted")
	}
	cfg["tg_allowed_user_ids"] = []any{1, 2}
	callback := func(data string, user int) string {
		method, _ := session.handle(cfg, M{"callback_query": M{"id": "a", "message": M{"chat": chat, "message_id": 52}, "from": M{"id": user}, "data": data}})
		return method
	}
	var sends atomic.Int32
	commPipe(t, func(req M) M {
		sends.Add(1)
		if req["cmd"] != "send_sms" || req["text"] != "hello <world>" {
			t.Error(req)
		}
		return M{"ok": 1}
	})
	token := trigger()
	if callback(token, 2) != "" || len(session.pending) != 1 {
		t.Fatal("wrong user consumed pending operation")
	}
	if callback(token, 1) != "editMessageText" || len(session.pending) != 0 || sends.Load() != 1 {
		t.Fatal("not sent")
	}
	callback(token, 1)
	token = trigger()
	session.pending[strings.TrimPrefix(token, "cb:ok:")]["expires"] = time.Now().Unix() - 1
	callback(token, 1)
	token = trigger()
	callback(strings.Replace(token, ":ok:", ":no:", 1), 1)
	callback(token, 1)
	if sends.Load() != 1 || len(session.pending) != 0 {
		t.Fatal("replayed or expired confirmation sent an SMS")
	}
}
func TestTGGoColdStartAndSavedPosition(t *testing.T) {
	commSandbox(t)
	cfg := M{"tg_bot_token": "one", "tg_chat_id": "42", "tg_bot_enabled": true}
	commFixture(t, commConf, cfg)
	ctx := context.Background()
	var s tgSession
	s.activate(cfg)
	if s.offset != -1 {
		t.Fatal(s.offset)
	}
	id, replies := 4, 0
	stamp := time.Now().Unix() - 30
	commHTTP = func(_ context.Context, endpoint string, b []byte, _ map[string]string, _ time.Duration) (int, M) {
		switch {
		case strings.HasSuffix(endpoint, "/getUpdates"):
			var req M
			_ = json.Unmarshal(b, &req)
			if num(req["offset"], -10) != s.offset {
				t.Fatal(req)
			}
			return 200, M{"ok": true, "result": []M{{"update_id": id, "message": M{"chat": M{"id": 42}, "from": M{"id": 42}, "text": "/help", "date": stamp}}}}
		case strings.HasSuffix(endpoint, "/sendMessage"):
			if tgLoadOffset(s.fp) != id+1 {
				t.Error("side effect before persisting offset")
			}
			replies++
			return 200, M{"ok": true}
		}
		t.Fatal("unexpected method")
		return 0, nil
	}
	if !s.poll(ctx, cfg) || s.offset != 5 || replies != 0 {
		t.Fatal("cold backlog not skipped")
	}
	id++
	if !s.poll(ctx, cfg) || replies != 1 || s.offset != 6 {
		t.Fatal("new message not processed")
	}
	s = tgSession{}
	s.activate(cfg)
	if s.offset != 6 || !s.poll(ctx, cfg) || replies != 1 {
		t.Fatal("update replayed after restart")
	}
	cfg["tg_bot_token"] = "two"
	commFixture(t, commConf, cfg)
	s.activate(cfg)
	if !s.poll(ctx, cfg) || replies != 1 {
		t.Fatal("old command accepted after token change")
	}
	id++
	stamp = time.Now().Unix()
	if !s.poll(ctx, cfg) || replies != 2 {
		t.Fatal("valid command skipped after token change")
	}
	cfg["tg_bot_token"] = "one"
	s.activate(cfg)
	if s.offset != 6 {
		t.Fatal("did not restore independent offset")
	}
}

func TestTGGoCallbackReadOnlyAuthAndAckOrder(t *testing.T) {
	commSandbox(t)
	cfg := M{"tg_bot_token": "tok1", "tg_chat_id": "-99", "tg_bot_enabled": true}
	commFixture(t, commConf, cfg)
	var s tgSession
	s.activate(cfg)
	s.offset = 10
	chat := M{"id": -99, "type": "group"}

	for _, ro := range []string{"cb:cmd:status", "cb:cmd:sms:5", "cb:cmd:keepalive", "cb:cmd:help", "cb:sms:42"} {
		if !tgCallbackReadOnly(ro) {
			t.Fatalf("expected %q to be read-only", ro)
		}
	}
	for _, rw := range []string{"cb:cmd:esim", "cb:ok:abc", "cb:no:abc", "cb:esim:abc"} {
		if tgCallbackReadOnly(rw) {
			t.Fatalf("expected %q to require sensitive auth", rw)
		}
	}
	if !tgAuth(cfg, chat, "1", !tgCallbackReadOnly("cb:cmd:help")) {
		t.Fatal("read-only nav callback should pass group auth")
	}
	if tgAuth(cfg, chat, "1", !tgCallbackReadOnly("cb:cmd:esim")) {
		t.Fatal("sensitive callback should fail group auth when disabled")
	}

	tok := s.hold(M{"kind": "sms", "to": "+12345", "text": "hi"}, "-99", "1")
	var events []string
	commPipe(t, func(req M) M {
		events = append(events, "pipe:"+str(req["cmd"]))
		return M{"ok": 1}
	})
	cfg["tg_allowed_user_ids"] = []any{1}
	commFixture(t, commConf, cfg)
	updates := []M{
		// Unauthorized sender clicking cb:ok -> must still answerCallbackQuery
		{"update_id": 10, "callback_query": M{"id": "q-unauth", "message": M{"chat": chat, "message_id": 1}, "from": M{"id": 2}, "data": "cb:ok:" + tok}},
		// Authorized sender clicking cb:ok -> answerCallbackQuery must fire BEFORE send_sms and editMessageText
		{"update_id": 11, "callback_query": M{"id": "q-ok", "message": M{"chat": chat, "message_id": 2}, "from": M{"id": 1}, "data": "cb:ok:" + tok}},
	}
	commHTTP = func(_ context.Context, endpoint string, b []byte, _ map[string]string, _ time.Duration) (int, M) {
		switch {
		case strings.HasSuffix(endpoint, "/getUpdates"):
			return 200, M{"ok": true, "result": updates}
		case strings.HasSuffix(endpoint, "/answerCallbackQuery"):
			var req M
			_ = json.Unmarshal(b, &req)
			events = append(events, "ack:"+str(req["callback_query_id"]))
			return 200, M{"ok": true}
		case strings.HasSuffix(endpoint, "/editMessageText"):
			events = append(events, "edit")
			return 200, M{"ok": true}
		}
		return 0, nil
	}
	if !s.poll(context.Background(), cfg) {
		t.Fatal("poll failed")
	}
	want := []string{"ack:q-unauth", "ack:q-ok", "pipe:send_sms", "edit"}
	if strings.Join(events, ",") != strings.Join(want, ",") {
		t.Fatalf("unexpected callback execution order: got %v want %v", events, want)
	}
}
