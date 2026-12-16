package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestVoPolicyStableIdentity(t *testing.T) {
	simSandbox(t)
	commFixture(t, voConf, M{"card_policies": M{euTestA: M{"label": "first"}}})
	var firstKey string
	for key := range obj(voPublic(voConfig())["card_policies"]) {
		firstKey = key
	}
	if r := voChange("policy_save", M{"iccid": multiSameMask, "label": "second"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	before := readText(voConf)
	for _, action := range []string{"policy_save", "policy_delete"} {
		if r := voChange(action, M{"key": simMaskICCID(euTestA)}); truth(r["ok"]) || readText(voConf) != before {
			t.Fatalf("%s accepted ambiguous mask", action)
		}
	}
	if r := voChange("policy_save", M{"key": firstKey, "label": "updated"}); !truth(r["ok"]) ||
		obj(obj(voConfig()["card_policies"])[euTestA])["label"] != "updated" {
		t.Fatal("original key changed owner", r)
	}
	if r := voChange("policy_delete", M{"line_id": voLineID(euTestA)}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	before = readText(voConf)
	if r := voChange("policy_delete", M{"key": firstKey}); truth(r["ok"]) || readText(voConf) != before {
		t.Fatal("stale key removed the other policy")
	}
}

func TestVoPolicyRecheckSlot(t *testing.T) {
	simSandbox(t)
	euCachePut(2, M{"ok": 1, "profiles_ok": true, "profiles": []M{{"iccid": euTestA, "enabled": true}}})
	commandMock = func(_ time.Duration, _ []byte, _ string, _ ...string) (string, error) {
		return string(commJSON(M{"ok": 1, "iccid": euTestB})), nil
	}
	if r := voChange("policy_save", M{"slot": 2}); truth(r["ok"]) || commFile(voConf) {
		t.Fatal("stale cached slot identity accepted", r)
	}
}

func TestVoPolicyCanonicalICCID(t *testing.T) {
	commSandbox(t)
	legacy := euTestA + "fF"
	commFixture(t, voConf, M{"card_policies": M{legacy: M{"route_mode": "direct", "label": "legacy"}}})
	if obj(obj(voConfig()["card_policies"])[euTestA])["label"] != "legacy" {
		t.Error("padded legacy policy not merged on read")
	}
	if r := voChange("policy_save", M{"line_id": voLineID(euTestA), "config": M{"pdn_type": "ipv6"}}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	policies := obj(readJSON(voConf)["card_policies"])
	if len(policies) != 1 || obj(policies[euTestA])["route_mode"] != "direct" || obj(policies[euTestA])["pdn_type"] != "ipv6" {
		t.Error("partial edit did not migrate padded policy")
	}
	if r := voChange("config_set", M{"save_for_iccid": "89-ab 1234567890123456ff"}); !truth(r["ok"]) ||
		obj(readJSON(voConf)["card_policies"])["89AB1234567890123456"] == nil {
		t.Error("formatted ICCID not canonicalized", r)
	}
	commFixture(t, voConf, M{"card_policies": M{legacy: M{"label": "one"}, euTestA: M{"label": "two"}}})
	before := readText(voConf)
	if len(obj(voConfig()["card_policies"])) != 0 {
		t.Error("conflicting aliases resolved to a usable policy")
	}
	for _, action := range []string{"config_set", "policy_save", "policy_delete"} {
		if r := voChange(action, M{"iccid": euTestA}); truth(r["ok"]) || before != readText(voConf) {
			t.Fatalf("%s overwrote conflicting policies", action)
		}
	}
}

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
		if bin == voEngine {
			return string(commJSON(M{"ok": 1, "iccid": euTestB + "F"})), nil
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

func TestVoGoPDNTypeConfigAndPolicy(t *testing.T) {
	simSandbox(t)
	commandMock = func(_ time.Duration, _ []byte, _ string, _ ...string) (string, error) {
		return `{"ok":1}`, nil
	}
	if cfg := voConfig(); str(cfg["pdn_type"]) != "auto" {
		t.Fatalf("default pdn_type=%v, want auto", cfg["pdn_type"])
	}
	if r := voChange("config_set", M{"pdn_type": "invalid"}); truth(r["ok"]) {
		t.Fatalf("invalid pdn_type accepted: %v", r)
	}
	if r := voChange("config_set", M{"pdn_type": ""}); !truth(r["ok"]) || str(voConfig()["pdn_type"]) != "auto" {
		t.Fatalf("empty pdn_type failed normalization: %v cfg=%v", r, voConfig())
	}
	if r := voChange("config_set", M{"ip_family": "ipv4", "pdn_type": "ipv4", "call_mode": "reject", "reject_calls": true, "reject_code": 486, "push_sms": true, "push_calls": true, "slot": 2, "socks5_pass": "keep-global-secret", "gemini_api_key": "sample_gemini_key", "save_for_iccid": euTestA, "policy_label": "Primary Card"}); !truth(r["ok"]) {
		t.Fatal(r)
	}
	policies := obj(voConfig()["card_policies"])
	if str(obj(policies[euTestA])["pdn_type"]) != "ipv4" || str(voConfig()["pdn_type"]) != "ipv4" {
		t.Fatalf("unexpected saved pdn_type: policies=%v cfg=%v", policies, voConfig())
	}
	euCachePut(2, M{"ok": 1, "profiles_ok": true, "profiles": []M{
		{"iccid": euTestA, "enabled": true, "nickname": "Primary Card"},
		{"iccid": euTestB, "enabled": false, "nickname": "Secondary Card"},
	}})
	commFixture(t, simCardsFile, M{"cards": M{
		euTestA: M{"phone": "+15550001111"},
		euTestB: M{"phone": "+15550002222"},
	}})
	commFixture(t, "/proc/456", "")
	commFixture(t, voState, M{"pid": 456, "lines": []M{{"line_id": voLineID(euTestA)}, {"line_id": voLineID(euTestB)}}})

	lineB := voLineID(euTestB)
	cardAPre := commJSON(obj(obj(voConfig()["card_policies"])[euTestA]))
	privilegedPayload := M{
		"preset": "custom", "route_mode": "direct", "ip_family": "ipv6", "pdn_type": "ipv6", "auto_start_on_switch": true,
		"call_mode": "auto_answer", "reject_calls": false, "reject_code": 603,
		"socks5_pass": "evil-override", "clear_socks5_pass": true,
		"gemini_api_key": "evil-gemini-key", "clear_gemini_api_key": true,
		"push_sms": false, "push_calls": false, "slot": 1,
		"multi_enabled": false, "busy_call_mode": "record", "save_for_iccid": euTestA, "autostart": true,
	}
	r := voChange("policy_save", M{"line_id": lineB, "config": privilegedPayload})
	if !truth(r["ok"]) {
		t.Fatalf("policy_save by line_id failed during multi-line active: %v", r)
	}
	cfgAfter := voConfig()
	policiesAfter := obj(cfgAfter["card_policies"])
	polB := obj(policiesAfter[euTestB])
	if str(polB["label"]) != "Secondary Card" || str(polB["pdn_type"]) != "ipv6" || str(polB["route_mode"]) != "direct" || !truth(polB["auto_start_on_switch"]) {
		t.Fatalf("unexpected card B policy: %v", polB)
	}
	for _, k := range []string{"call_mode", "reject_calls", "reject_code", "socks5_pass", "clear_socks5_pass", "gemini_api_key", "clear_gemini_api_key", "push_sms", "push_calls", "slot", "multi_enabled", "busy_call_mode", "save_for_iccid", "autostart"} {
		if _, leaked := polB[k]; leaked {
			t.Fatalf("privileged key %s persisted inside card policy: %v", k, polB)
		}
	}
	if str(cfgAfter["call_mode"]) != "reject" || cfgAfter["reject_calls"] != true || num(cfgAfter["reject_code"], 0) != 486 ||
		str(cfgAfter["pdn_type"]) != "ipv4" || str(cfgAfter["socks5_pass"]) != "keep-global-secret" ||
		str(cfgAfter["gemini_api_key"]) != "sample_gemini_key" || cfgAfter["push_sms"] != true ||
		cfgAfter["push_calls"] != true || num(cfgAfter["slot"], 0) != 2 || str(cfgAfter["busy_call_mode"]) != "reject" {
		t.Fatalf("policy_save mutated global settings: cfg=%v", cfgAfter)
	}
	if string(commJSON(obj(policiesAfter[euTestA]))) != string(cardAPre) {
		t.Fatalf("policy_save mutated sibling card A: before=%s after=%s", string(cardAPre), string(commJSON(obj(policiesAfter[euTestA]))))
	}

	maskB := simMaskICCID(euTestB)
	if r := voChange("policy_save", M{"key": maskB, "config": M{"pdn_type": "ipv4v6"}}); !truth(r["ok"]) {
		t.Fatalf("policy_save by masked key failed: %v", r)
	}
	polB = obj(obj(voConfig()["card_policies"])[euTestB])
	if str(polB["label"]) != "Secondary Card" || str(polB["pdn_type"]) != "ipv4v6" || str(polB["route_mode"]) != "direct" || str(polB["preset"]) != "custom" || str(polB["ip_family"]) != "ipv6" || !truth(polB["auto_start_on_switch"]) {
		t.Fatalf("partial policy_save failed to preserve existing fields: %v", polB)
	}

	if r := voChange("config_set", M{"multi_enabled": true, "multi_profiles": []string{voLineID(euTestA), lineB}}); !truth(r["ok"]) {
		t.Fatalf("enable multi_profiles failed: %v", r)
	}

	// Verify ephemeral probe SOCKS5 overrides do not touch voConf on disk
	confBeforeProbe := readText(voConf)
	var seenProbe M
	commandMock = func(_ time.Duration, data []byte, name string, args ...string) (string, error) {
		if name == voEngine && len(args) > 0 && args[0] == "inspect" {
			_ = json.Unmarshal(data, &seenProbe)
			if seenProbe["action"] == "probe" {
				return `{"ok":1,"any_replied":true}`, nil
			}
		}
		return `{"ok":1}`, nil
	}
	if pr := voProbe(M{"host": "epdg.example.org", "socks5_host": "bad host"}, true); truth(pr["ok"]) {
		t.Fatalf("invalid socks5_host accepted: %v", pr)
	}
	if pr := voProbe(M{"host": "epdg.example.org", "socks5_port": 70000}, true); truth(pr["ok"]) {
		t.Fatalf("invalid socks5_port accepted: %v", pr)
	}
	if pr := voProbe(M{"host": "epdg.example.org", "socks5_host": "100.64.0.9", "socks5_port": 1088, "socks5_user": "carduser"}, true); !truth(pr["ok"]) {
		t.Fatalf("ephemeral probe failed: %v", pr)
	}
	if !slices.Contains(commStrings(seenProbe["modes"]), "socks5") || readText(voConf) != confBeforeProbe {
		t.Fatalf("probe failed to include socks5 or mutated voConf: seen=%v", seenProbe)
	}

	confBeforeBad := readText(voConf)
	for _, bad := range []M{
		{"line_id": "invalid-id"},
		{"line_id": strings.Repeat("a", 24)},
		{"key": "899999••••9999"},
		{"config": M{"pdn_type": "ipv6", "slot": 2}},
		{"line_id": "", "slot": 2, "config": M{"pdn_type": "ipv6"}},
		{"key": "", "slot": 2, "config": M{"pdn_type": "ipv6"}},
		{"iccid": "", "slot": 2, "config": M{"pdn_type": "ipv6"}},
	} {
		if res := voChange("policy_save", bad); truth(res["ok"]) || readText(voConf) != confBeforeBad {
			t.Fatalf("invalid target %v succeeded or mutated voConf: %v", bad, res)
		}
	}

	st := voStatus()
	pubPols := obj(obj(st["config"])["card_policies"])
	if str(obj(pubPols[maskB+"#"+lineB])["line_id"]) != lineB {
		t.Fatalf("voPublic missing line_id on policy: %v", pubPols)
	}
	checkPhone := func(src M) {
		foundPhone := ""
		for _, row := range commListOf(src["multi_candidates"]) {
			if str(row["line_id"]) == lineB {
				foundPhone = str(row["phone"])
			}
		}
		if foundPhone != "+15550002222" {
			t.Fatalf("voStatus missing candidate phone: %v", src["multi_candidates"])
		}
	}
	checkPhone(st)
	euCachePut(2, nil)
	stExpired := voStatus()
	checkPhone(stExpired)
	for _, view := range []M{voPublic(voConfig()), st, stExpired} {
		rawJSON := string(commJSON(view))
		for _, secret := range []string{euTestA, euTestB, "keep-global-secret", "sample_gemini_key"} {
			if strings.Contains(rawJSON, secret) {
				t.Fatalf("view leaked sensitive value %q", secret)
			}
		}
	}
}

func TestVoPolicySaveNeverMutatesGlobalFields(t *testing.T) {
	simSandbox(t)
	commandMock = func(_ time.Duration, _ []byte, bin string, _ ...string) (string, error) {
		if bin == "systemctl" {
			t.Error("policy_save must not invoke systemctl")
		}
		return `{"ok":1}`, nil
	}
	lineA, lineB := voLineID(euTestA), voLineID(euTestB)
	commFixture(t, voConf, M{
		"preset": "voxi_uk", "slot": 2, "subscribe_reg": true, "reject_calls": true, "reject_code": 486,
		"call_mode": "reject", "voice_max_duration": 35, "voice_silence_hangup": 5, "voice_auto_dtmf": "1",
		"voice_auto_dtmf_delay": 3, "voice_whitelist": "+44123456", "voice_auto_disarm": true,
		"gemini_enabled": false, "gemini_api_key": "sample_gemini_key", "gemini_model": "gemini-2.5-flash",
		"gemini_api_base": "https://generativelanguage.googleapis.com", "gemini_target_lang": "简体中文",
		"push_sms": true, "push_calls": true, "socks5_pass": "keep-global-secret",
		"multi_enabled": false, "multi_profiles": []string{}, "busy_call_mode": "reject",
		"future_feature": true,
		"card_policies": M{
			euTestA: M{"label": "Primary Card", "preset": "voxi_uk", "pdn_type": "ipv4", "smsc": "777"},
			euTestB: M{"label": "Secondary Card", "preset": "vodafone_nl", "pdn_type": "ipv4", "route_mode": "auto"},
		},
	})
	euCachePut(2, M{"ok": 1, "profiles_ok": true, "profiles": []M{
		{"iccid": euTestA, "enabled": true, "nickname": "Primary Card"},
		{"iccid": euTestB, "enabled": false, "nickname": "Secondary Card"},
	}})
	withoutPolicies := func(doc M) string {
		clone := maps.Clone(doc)
		delete(clone, "card_policies")
		return string(commJSON(clone))
	}
	cardAPre := string(commJSON(obj(obj(readJSON(voConf)["card_policies"])[euTestA])))

	privilegedKeys := []string{
		"slot", "subscribe_reg", "reject_calls", "reject_code", "call_mode",
		"voice_max_duration", "voice_silence_hangup", "voice_auto_dtmf", "voice_auto_dtmf_delay",
		"voice_whitelist", "voice_auto_disarm", "gemini_enabled", "gemini_api_key", "clear_gemini_api_key",
		"gemini_model", "gemini_api_base", "gemini_target_lang", "push_sms", "push_calls",
		"socks5_pass", "clear_socks5_pass", "multi_enabled", "multi_profiles", "busy_call_mode",
		"save_for_iccid", "policy_label", "autostart",
	}
	allFlipped := M{
		"preset": "custom", "pdn_type": "ipv4v6", "route_mode": "direct",
		"slot": 1, "subscribe_reg": false, "reject_calls": false, "reject_code": 603, "call_mode": "auto_answer",
		"voice_max_duration": 80, "voice_silence_hangup": 12, "voice_auto_dtmf": "9#", "voice_auto_dtmf_delay": 9,
		"voice_whitelist": "+44999999", "voice_auto_disarm": false, "gemini_enabled": true,
		"gemini_api_key": "evil-gemini-key", "clear_gemini_api_key": true,
		"gemini_model": "gemini-2.5-pro", "gemini_api_base": "https://evil.example.org", "gemini_target_lang": "English",
		"push_sms": false, "push_calls": false, "socks5_pass": "evil-proxy-pass", "clear_socks5_pass": true,
		"multi_enabled": true, "multi_profiles": []string{lineA}, "busy_call_mode": "record",
		"save_for_iccid": euTestA, "policy_label": "Hijacked", "autostart": true,
	}

	assertClean := func(name string, q M, baseWithout string) {
		t.Helper()
		res := voChange("policy_save", q)
		if !truth(res["ok"]) {
			t.Fatalf("%s failed: %v", name, res)
		}
		after := readJSON(voConf)
		if got := withoutPolicies(after); got != baseWithout {
			t.Fatalf("%s mutated global config:\nwant=%s\ngot =%s", name, baseWithout, got)
		}
		policies := obj(after["card_policies"])
		if gotA := string(commJSON(obj(policies[euTestA]))); gotA != cardAPre {
			t.Fatalf("%s mutated sibling card A: want=%s got=%s", name, cardAPre, gotA)
		}
		polB := obj(policies[euTestB])
		if str(polB["pdn_type"]) != "ipv4v6" || str(polB["route_mode"]) != "direct" {
			t.Fatalf("%s failed to update card B fields: %v", name, polB)
		}
		for _, k := range privilegedKeys {
			if _, leaked := polB[k]; leaked {
				t.Fatalf("%s persisted privileged key %q into card policy: %v", name, k, polB)
			}
		}
	}

	base1 := withoutPolicies(readJSON(voConf))
	cases := []struct {
		name string
		req  M
	}{
		{"by_line_id_full_flipped", M{"line_id": lineB, "autostart": true, "save_for_iccid": euTestA, "policy_label": "Hijacked", "config": maps.Clone(allFlipped)}},
		{"by_masked_key_full_flipped", M{"key": simMaskICCID(euTestB), "autostart": true, "call_mode": "manual", "socks5_pass": "evil2", "config": maps.Clone(allFlipped)}},
	}
	for _, tc := range cases {
		assertClean(tc.name, tc.req, base1)
	}

	if r := voChange("config_set", M{"multi_enabled": true, "multi_profiles": []string{lineA, lineB}, "busy_call_mode": "record"}); !truth(r["ok"]) {
		t.Fatalf("config_set multi_enabled failed: %v", r)
	}
	base2 := withoutPolicies(readJSON(voConf))
	disableMulti := M{
		"preset": "custom", "pdn_type": "ipv4v6", "route_mode": "direct",
		"multi_enabled": false, "multi_profiles": []string{lineA}, "busy_call_mode": "reject",
		"call_mode": "manual", "reject_calls": false, "autostart": false,
	}
	assertClean("multi_active_disable_attempt", M{"line_id": lineB, "autostart": false, "config": disableMulti}, base2)

	// Verify partial default-template config_set leaves all global settings untouched
	globalBeforeDefaultSave := readJSON(voConf)
	if r := voChange("config_set", M{"preset": "custom", "route_mode": "direct", "pdn_type": "ipv6"}); !truth(r["ok"]) {
		t.Fatalf("partial default-template config_set failed: %v", r)
	}
	afterDefaultSave := readJSON(voConf)
	if str(afterDefaultSave["preset"]) != "custom" || str(afterDefaultSave["route_mode"]) != "direct" || str(afterDefaultSave["pdn_type"]) != "ipv6" {
		t.Fatalf("default template fields did not update: %v", afterDefaultSave)
	}
	for _, gk := range []string{"call_mode", "reject_calls", "reject_code", "socks5_pass", "gemini_api_key", "push_sms", "push_calls", "slot", "multi_enabled", "multi_profiles", "busy_call_mode"} {
		if string(commJSON(afterDefaultSave[gk])) != string(commJSON(globalBeforeDefaultSave[gk])) {
			t.Fatalf("partial default-template config_set mutated global key %q: want=%v got=%v", gk, globalBeforeDefaultSave[gk], afterDefaultSave[gk])
		}
	}
}

func TestVoProbeEphemeralSocks5ConfigFile(t *testing.T) {
	commSandbox(t)
	commFixture(t, voConf, M{
		"epdg_host": "epdg.example.org", "route_mode": "auto",
		"socks5_host": "global-proxy.invalid", "socks5_port": 1080,
		"socks5_user": "globaluser", "socks5_pass": "keep-global-secret",
		"card_policies": M{
			euTestB: M{"socks5_host": "100.64.0.9", "socks5_port": 1088, "socks5_user": "carduser"},
		},
	})
	confBefore := readText(voConf)

	var seenEnv []string
	var seenReq M
	var seenTmpPath string
	var seenTmpMode os.FileMode
	var seenTmpJSON M

	commandEnvMock = func(_ time.Duration, env []string, data []byte, name string, args ...string) (string, error) {
		seenEnv = slices.Clone(env)
		seenReq = M{}
		seenTmpPath = ""
		seenTmpMode = 0
		seenTmpJSON = nil
		if name != voEngine || len(args) == 0 || args[0] != "inspect" {
			t.Fatalf("unexpected command %s %v", name, args)
		}
		_ = json.Unmarshal(data, &seenReq)
		for _, item := range env {
			if p, ok := strings.CutPrefix(item, "MU300_VOWIFI_CONF="); ok {
				seenTmpPath = p
				st, err := os.Stat(p)
				if err != nil {
					t.Fatalf("stat MU300_VOWIFI_CONF=%s: %v", p, err)
				}
				seenTmpMode = st.Mode()
				raw, rerr := os.ReadFile(p)
				if rerr != nil {
					t.Fatalf("read MU300_VOWIFI_CONF=%s: %v", p, rerr)
				}
				if jerr := json.Unmarshal(raw, &seenTmpJSON); jerr != nil {
					t.Fatalf("parse MU300_VOWIFI_CONF JSON: %v", jerr)
				}
			}
		}
		return `{"ok":1,"any_replied":true,"results":[]}`, nil
	}

	// 1. Saved card endpoint (100.64.0.9:1088) reuses saved shared password in 0600 temp file and cleans up
	r1 := voProbe(M{"host": "epdg.example.org", "socks5_host": "100.64.0.9", "socks5_port": 1088, "socks5_user": "carduser"}, true)
	if !truth(r1["ok"]) {
		t.Fatalf("saved endpoint socks5 probe failed: %v", r1)
	}
	if seenTmpPath == "" {
		t.Fatalf("expected MU300_VOWIFI_CONF temp file in env=%v", seenEnv)
	}
	if runtime.GOOS != "windows" && seenTmpMode.Perm() != 0600 {
		t.Fatalf("temp file mode=%o, want 0600", seenTmpMode.Perm())
	}
	if str(seenTmpJSON["socks5_host"]) != "100.64.0.9" || num(seenTmpJSON["socks5_port"], 0) != 1088 ||
		str(seenTmpJSON["socks5_user"]) != "carduser" || str(seenTmpJSON["socks5_pass"]) != "keep-global-secret" {
		t.Fatalf("unexpected saved endpoint MU300_VOWIFI_CONF payload: %v", seenTmpJSON)
	}
	if !slices.Contains(commStrings(seenReq["modes"]), "socks5") {
		t.Fatalf("expected socks5 mode in %v", seenReq["modes"])
	}
	if _, err := os.Stat(seenTmpPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected temp file %s removed after exit, err=%v", seenTmpPath, err)
	}
	if readText(voConf) != confBefore {
		t.Fatal("voProbe mutated voConf on saved endpoint override")
	}

	// 2a. Unsaved new host (198.51.100.9:1088) must NOT receive saved shared password
	r2a := voProbe(M{"host": "epdg.example.org", "socks5_host": "198.51.100.9", "socks5_port": 1088, "socks5_user": "guest"}, true)
	if !truth(r2a["ok"]) || seenTmpPath == "" {
		t.Fatalf("unsaved host probe failed: %v tmp=%s", r2a, seenTmpPath)
	}
	if runtime.GOOS != "windows" && seenTmpMode.Perm() != 0600 {
		t.Fatalf("temp file mode=%o, want 0600", seenTmpMode.Perm())
	}
	if str(seenTmpJSON["socks5_host"]) != "198.51.100.9" || str(seenTmpJSON["socks5_pass"]) != "" {
		t.Fatalf("unsaved proxy host unexpectedly received saved password: %v", seenTmpJSON)
	}
	if !slices.Contains(commStrings(seenReq["modes"]), "socks5") {
		t.Fatalf("expected socks5 mode in %v", seenReq["modes"])
	}
	if _, err := os.Stat(seenTmpPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected temp file %s removed after exit, err=%v", seenTmpPath, err)
	}

	// 2b. Saved host on an unsaved port (100.64.0.9:9999) must NOT receive saved shared password
	r2b := voProbe(M{"host": "epdg.example.org", "socks5_host": "100.64.0.9", "socks5_port": 9999, "socks5_user": "carduser"}, true)
	if !truth(r2b["ok"]) || seenTmpPath == "" {
		t.Fatalf("unsaved port probe failed: %v tmp=%s", r2b, seenTmpPath)
	}
	if runtime.GOOS != "windows" && seenTmpMode.Perm() != 0600 {
		t.Fatalf("temp file mode=%o, want 0600", seenTmpMode.Perm())
	}
	if str(seenTmpJSON["socks5_host"]) != "100.64.0.9" || num(seenTmpJSON["socks5_port"], 0) != 9999 || str(seenTmpJSON["socks5_pass"]) != "" {
		t.Fatalf("unsaved proxy port unexpectedly received saved password: %v", seenTmpJSON)
	}
	if _, err := os.Stat(seenTmpPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected temp file %s removed after exit, err=%v", seenTmpPath, err)
	}

	// 3. Explicitly cleared socks5_host="" isolates via temp config with empty host/pass and skips socks5 mode
	r3 := voProbe(M{"host": "epdg.example.org", "socks5_host": ""}, true)
	if !truth(r3["ok"]) {
		t.Fatalf("cleared socks5 probe failed: %v", r3)
	}
	if seenTmpPath == "" {
		t.Fatalf("expected MU300_VOWIFI_CONF isolation file when clearing socks5_host, env=%v", seenEnv)
	}
	if runtime.GOOS != "windows" && seenTmpMode.Perm() != 0600 {
		t.Fatalf("temp file mode=%o, want 0600", seenTmpMode.Perm())
	}
	if str(seenTmpJSON["socks5_host"]) != "" || str(seenTmpJSON["socks5_pass"]) != "" {
		t.Fatalf("cleared socks5 temp file leaked host/pass: %v", seenTmpJSON)
	}
	if slices.Contains(commStrings(seenReq["modes"]), "socks5") {
		t.Fatalf("unexpected socks5 mode when socks5_host cleared: %v", seenReq["modes"])
	}
	if _, err := os.Stat(seenTmpPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected cleared-proxy temp file %s removed after exit, err=%v", seenTmpPath, err)
	}
	if readText(voConf) != confBefore {
		t.Fatal("voProbe mutated voConf on cleared socks5_host")
	}

	// 4. Omitting socks5_* uses disk voConf directly without MU300_VOWIFI_CONF override
	r4 := voProbe(M{"host": "epdg.example.org"}, true)
	if !truth(r4["ok"]) {
		t.Fatalf("default socks5 probe failed: %v", r4)
	}
	if seenTmpPath != "" || !slices.Contains(commStrings(seenReq["modes"]), "socks5") || readText(voConf) != confBefore {
		t.Fatalf("default probe should not pass MU300_VOWIFI_CONF and should use global socks5: tmp=%s modes=%v", seenTmpPath, seenReq["modes"])
	}
}
