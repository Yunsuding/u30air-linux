package main

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestVoGoPolicyAndLegacy(t *testing.T) {
	commSandbox(t)
	a, b := "890123000011112222", "890123000022222222"
	commFixture(t, voConf, M{"reject_calls": false, "engine": "python", "socks5_pass": "sample_proxy_secret", "gemini_api_key": "sample_gemini_key", "future_feature": true})
	cfg := voConfig()
	if cfg["engine"] != "ims-go" || cfg["call_mode"] != "manual" || !truth(cfg["call_mode_migrated"]) || truth(cfg["reject_calls"]) {
		t.Fatal(cfg)
	}
	if voConfigFrom(M{})["call_mode"] != "reject" || voConfigFrom(M{"reject_calls": true})["call_mode"] != "reject" {
		t.Fatal("default reject policy changed")
	}
	if r := voChange("config_set", M{"voice_max_duration": 8}); truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := voChange("config_set", M{"call_mode": "manual", "gemini_api_key": "****_key", "save_for_iccid": a}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := voChange("policy_save", M{"iccid": b, "label": "second", "config": M{"preset": "custom", "slot": 1}}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	saved := readJSON(voConf)
	if !truth(saved["future_feature"]) || truth(saved["reject_calls"]) || saved["gemini_api_key"] != "sample_gemini_key" || len(obj(saved["card_policies"])) != 2 {
		t.Fatal(saved)
	}
	view := voPublic(voConfig())
	raw := string(commJSON(view))
	for _, s := range []string{a, b, "sample_proxy_secret", "sample_gemini_key"} {
		if strings.Contains(raw, s) {
			t.Fatalf("exposed %s", s)
		}
	}
	var second string
	for mask, v := range obj(view["card_policies"]) {
		if obj(v)["label"] == "second" {
			second = mask
		}
	}
	if !strings.Contains(second, "#") {
		t.Fatal(view)
	}
	if r := voChange("policy_delete", M{"key": second}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if rows := obj(voConfig()["card_policies"]); len(rows) != 1 || rows[a] == nil {
		t.Fatal(rows)
	}
	commFixture(t, voConf, "broken")
	if r := voChange("config_set", M{"preset": "custom"}); truth(r["ok"]) || readText(voConf) != "broken" {
		t.Fatal(r)
	}
}

func TestVoCardPolicyEditsLeaveGlobalConfigUntouched(t *testing.T) {
	simSandbox(t)
	commandMock = func(_ time.Duration, _ []byte, bin string, _ ...string) (string, error) {
		if bin == "systemctl" {
			t.Error("policy edits must not change service state")
		}
		return `{"ok":1}`, nil
	}
	commFixture(t, voConf, M{
		"preset": "voxi_uk", "slot": 2, "smsc": "777", "epdg_host": "first.invalid",
		"route_mode": "socks5", "socks5_host": "proxy.invalid", "socks5_pass": "original",
		"call_mode": "manual", "multi_enabled": false, "future_feature": true,
		"card_policies": M{euTestA: M{"preset": "voxi_uk", "smsc": "777"}},
	})
	before := string(commJSON(readJSON(voConf)))
	euCachePut(2, M{"ok": 1, "profiles_ok": true, "profiles": []M{
		{"iccid": euTestA}, {"iccid": euTestB, "enabled": true, "nickname": "Second"},
	}})
	// Like the browser, provide a full form and let the server identify the
	// current SIM. No field may affect another card or persist globally.
	form := M{
		"preset": voLebara, "auto_start_on_switch": true, "route_mode": "direct",
		"epdg_host": "stale.invalid", "ims_domain": "stale.invalid",
		"clear_socks5_pass": true, "gemini_api_key": "ignored", "call_mode": "auto_answer",
		"multi_enabled": true, "busy_call_mode": "record", "save_for_iccid": euTestA,
	}
	if r := voChange("policy_save", M{"slot": 2, "config": form, "autostart": false}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	saved := readJSON(voConf)
	policies := obj(saved["card_policies"])
	p := obj(policies[euTestB])
	if p["label"] != "Second" || p["preset"] != "auto" || p["preset_template"] != voLebara ||
		p["epdg_host"] != "" || p["ims_domain"] != "" || p["smsc"] != "" ||
		p["auto_start_on_switch"] != true || p["route_mode"] != "direct" {
		t.Fatal("wrong card policy")
	}
	for _, key := range []string{"call_mode", "socks5_pass", "gemini_api_key", "multi_enabled", "busy_call_mode"} {
		if _, exists := p[key]; exists {
			t.Fatalf("global field %s persisted in policy", key)
		}
	}
	delete(policies, euTestB)
	if string(commJSON(saved)) != before {
		t.Fatal("policy_save overwrote another card or global defaults")
	}
	if r := voChange("policy_save", M{"iccid": euTestB, "config": M{"apn": "invalid apn"}}); truth(r["ok"]) {
		t.Fatal("invalid card settings accepted")
	}
	if r := voChange("policy_delete", M{"key": simMaskICCID(euTestB), "config": form, "autostart": true}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	if string(commJSON(readJSON(voConf))) != before {
		t.Fatal("policy_delete modified unrelated settings")
	}
}

func TestVoGoInspectAndArm(t *testing.T) {
	commSandbox(t)
	commandMock = func(_ time.Duration, data []byte, name string, args ...string) (string, error) {
		if name == voEngine && args[0] == "inspect" {
			var req M
			_ = json.Unmarshal(data, &req)
			if req["action"] == "sim_check" {
				if req["ForPolicy"] != nil || req["slot"] != float64(2) {
					t.Fatal(req)
				}
				return `{"ok":1,"iccid":"private","iccid_masked":"masked"}`, nil
			}
			return `{"ok":1,"presets":[{"id":"extra","external":true,"apn":"imsx"}]}`, nil
		}
		return "", nil
	}
	if r := voAPI("sim_check", M{"slot": 2, "ForPolicy": true}); str(r["iccid"]) != "" || r["iccid_masked"] != "masked" {
		t.Fatal(r)
	}
	if r := voAPI("sim_check", M{"slot": "bad"}); truth(r["ok"]) {
		t.Fatal(r)
	}
	if r := voChange("config_set", M{"preset": "extra"}); !truth(r["ok"]) || voConfig()["apn"] != "imsx" {
		t.Fatal(r)
	}
	commFixture(t, voState, M{"pid": 240, "voice_otp_until": time.Now().Unix() + 180, "registered": true})
	if s := voLive(); s["state"] != "stopped" || truth(s["registered"]) {
		t.Fatal(s)
	}
	commFixture(t, "/proc/240", "")
	if s := voLive(); !truth(s["voice_otp_armed"]) {
		t.Fatal(s)
	}
	commPipe(t, func(q M) M {
		if q["cmd"] != "disarm_voice_otp" {
			t.Error(q)
		}
		return M{"ok": 1}
	})
	if r := voAPI("voice_disarm", nil); truth(r["ok"]) {
		t.Fatal("stale armed state was accepted")
	}
	commFixture(t, voState, M{"pid": 240, "voice_otp_until": 0})
	if r := voAPI("voice_disarm", nil); !truth(r["ok"]) {
		t.Fatal(r)
	}
}
func TestVoGoInboxTransactions(t *testing.T) {
	commSandbox(t)
	for _, raw := range []string{"broken", `{"items":[],"version":2}`, `{"items":[42]}`, `null`} {
		commFixture(t, voMessages, raw)
		if r := voInboxAPI("messages_clear", M{"delete_audio": true}); truth(r["ok"]) || readText(voMessages) != raw {
			t.Fatal(raw, r)
		}
	}
	id := "890123••••••4567"
	rows := []M{
		{"id": "old", "peer": "Abc", "unread": true, "iccid_masked": id, "text": "OTP 003456", "time": "2026-01-01"},
		{"id": "new", "peer": "abc", "unread": true, "iccid_masked": id, "channel": "cellular", "text": "=1+1", "time": "2026-01-03"},
		{"id": "other", "peer": "abc", "unread": true, "iccid_masked": "890123••••••3333", "text": "<script>", "kind": "call", "audio_id": "old_audio.wav", "time": "2026-01-02"},
	}
	commFixture(t, voMessages, rows)
	if r := voInboxAPI("mark_read", M{"peer": "ABC", "iccid_masked": id}); r["marked"] != 2 {
		t.Fatal(r)
	}
	if raw := readText(voMessages + ".pre-v1"); raw != string(commJSON(rows)) {
		t.Fatal(raw)
	}
	inbox := voInboxAPI("inbox", M{"include_cellular": false})
	threads := commListOf(inbox["threads"])
	if inbox["total_unread"] != 1 || len(threads) != 2 || len(commStrings(threads[0]["channels"])) != 2 {
		t.Fatal(inbox)
	}
	msgs := commListOf(threads[0]["messages"])
	if msgs[0]["otp_code"] != "003456" || msgs[1]["id"] != "new" {
		t.Fatal(msgs)
	}
	if r := voGroup(rows, M{"query": "003456", "card": "4567"}, nil, nil); r["count"] != 1 || len(commListOf(r["cards"])) != 2 {
		t.Fatal(r)
	}
	if r := voExport(rows, "csv"); !strings.Contains(str(r["content"]), "'=1+1") {
		t.Fatal(r)
	}
	if r := voExport(rows, "html"); !strings.Contains(str(r["content"]), "&lt;script&gt;") {
		t.Fatal(r)
	}
	var group sync.WaitGroup
	for i := 0; i < 6; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			if err := commEdit(voMessages, func(doc M) error {
				doc["items"] = append(commListOf(doc["items"]), M{"id": fmt.Sprint(i)})
				return nil
			}); err != nil {
				t.Error(err)
			}
		}()
	}
	group.Wait()
	if items, e := voRead(); e != nil || len(items) != 9 {
		t.Fatal(items, e)
	}
	commFixture(t, voAudio+"/old_audio.wav", "old")
	commFixture(t, voAudio+"/other_audio.wav", "unrelated")
	if r := voInboxAPI("messages_clear", M{"delete_audio": true}); !truth(r["ok"]) || voAudioPath("old_audio.wav") != "" || voAudioPath("other_audio.wav") == "" {
		t.Fatal(r)
	}
	if m := voNormalize(M{"direction": "outbound", "delivery_status": "failed", "error": "SIP 408"}, nil, nil); m["delivery_status"] != "unknown" {
		t.Fatal(m)
	}
}
func TestVoGoGeminiDoesNotResurrectDeletedMessage(t *testing.T) {
	commSandbox(t)
	commFixture(t, voConf, M{"gemini_api_key": "offline_key"})
	commFixture(t, voAudio+"/voice_1.wav", "mock")
	commFixture(t, voMessages, []M{{"id": "voice", "audio_id": "voice_1.wav"}})
	deleted := false
	req := M{"id": "voice", "target_lang": "none"}
	commHTTP = func(_ context.Context, endpoint string, data []byte, h map[string]string, _ time.Duration) (int, M) {
		if !strings.HasSuffix(endpoint, ":generateContent") || strings.Contains(endpoint, "offline_key") || h["x-goog-api-key"] != "offline_key" || !strings.Contains(string(data), "audio/wav") {
			t.Fatal("bad ASR request")
		}
		if r := voRecognize("voice_retranscribe", req); !truth(r["pending"]) {
			t.Fatal("duplicated transcription")
		}
		if deleted {
			voInboxAPI("messages_clear", M{})
		}
		part := M{"text": `{"transcript":"OTP 001234","translation":"ignored"}`}
		return 200, M{"candidates": []M{{"content": M{"parts": []M{part}}}}}
	}
	if r := voRecognize("voice_retranscribe", req); !truth(r["ok"]) || obj(r["message"])["otp_code"] != "001234" || obj(r["message"])["translation"] != "" {
		t.Fatal(r)
	}
	deleted = true
	if r := voRecognize("voice_retranscribe", req); truth(r["ok"]) {
		t.Fatal(r)
	}
	if items, e := voRead(); e != nil || len(items) > 0 {
		t.Fatal(items, e)
	}
}
func TestVoGoKeepCycle(t *testing.T) {
	commSandbox(t)
	now := time.Now()
	id := "890123••••••4567"
	set := M{"iccid": id, "cycle_days": 30, "last_activity": now.AddDate(0, 0, -27).Format(time.DateOnly)}
	r := voKeep("keepalive_set", set)
	if !truth(r["ok"]) || commListOf(r["items"])[0]["key"] != id {
		t.Fatal(r)
	}
	rec := func() M { return obj(obj(readJSON(voKeepPath)["cards"])[id]) }
	reminder := voAlert(id, rec(), now)
	if reminder["threshold"] != "3" || !voAck(reminder, false) || len(commStrings(rec()["notified_thresholds"])) > 0 {
		t.Fatal(reminder)
	}
	different := maps.Clone(reminder)
	different["days_left"] = 2
	if voAck(different, true) || !voAck(reminder, true) || len(commStrings(rec()["notified_thresholds"])) != 1 {
		t.Fatal(rec())
	}
	if r := voKeep("keepalive_touch", M{"iccid": id}); !truth(r["ok"]) || voAck(reminder, true) || len(commStrings(rec()["notified_thresholds"])) != 0 {
		t.Fatal(r)
	}
}

func TestVoGoProbeContract(t *testing.T) {
	commSandbox(t)
	n := 0
	commandMock = func(_ time.Duration, data []byte, name string, args ...string) (string, error) {
		n++
		var q M
		if json.Unmarshal(data, &q) != nil || name != voEngine || args[0] != "inspect" || q["action"] != "probe" || q["host"] != "carrier.invalid" || num(q["group"], 0) != 19 || len(arr(q["ports"])) != 2 || q["family"] != "ipv6" {
			t.Fatal(name, args, q)
		}
		return "info: test\n{\"ok\":1,\"results\":[],\"any_replied\":false}\n", nil
	}
	for _, bad := range []M{{"timeout": "NaN"}, {"host": "invalid name"}, {"ports": []any{500, 65536}}, {"modes": []string{"bad"}}} {
		if r := voProbe(bad, true); truth(r["ok"]) {
			t.Fatal(r)
		}
	}
	r := voProbe(M{"host": "carrier.invalid", "dh_group": 19, "ip_family": "ipv6", "ports": []any{500, 4500, 500}}, true)
	if !truth(r["ok"]) || r["any_replied"] != false || n != 1 {
		t.Fatal(r, n)
	}
}

func TestCompactInboxReferencesTimelineWithoutDuplicatingMessages(t *testing.T) {
	commSandbox(t)
	var rows []M
	for i := range 500 {
		rows = append(rows, M{"id": fmt.Sprint(i), "time": "2026-01-01 01:10:02", "peer": fmt.Sprintf("sample%02d", i%10), "kind": "sms", "text": strings.Repeat("m", 80), "slot": 2, "direction": "inbound"})
	}
	commFixture(t, voMessages, rows)
	q := M{"include_cellular": false, "limit": 200}
	original := voInboxAPI("inbox", q)
	q["compact"] = true
	compact := voInboxAPI("inbox", q)
	timeline := commListOf(compact["items"])
	if len(timeline) != 500 || len(commListOf(original["messages"])) != 200 || compact["messages"] != nil {
		t.Fatal("unexpected timeline or compatibility data")
	}
	full := commListOf(original["threads"])
	if len(full) != 10 || len(commListOf(compact["threads"])) != 10 {
		t.Fatal("missing threads")
	}
	for i, th := range commListOf(compact["threads"]) {
		want := commListOf(full[i]["messages"])
		indexes := th["message_indexes"].([]int)
		if th["messages"] != nil || len(indexes) != len(want) {
			t.Fatal("missing indexes or duplicated messages")
		}
		for j, index := range indexes {
			if timeline[index]["id"] != want[j]["id"] {
				t.Fatal("conversation order changed")
			}
		}
	}
	before, after := len(commJSON(original)), len(commJSON(compact))
	t.Logf("500 messages: legacy %d bytes, compact %d bytes", before, after)
	if after*2 >= before {
		t.Fatal("unexpected payload growth")
	}
}
