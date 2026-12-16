package main

import (
	"bytes"
	"cmp"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"mime"
	"mime/quotedprintable"
	"net"
	"net/http"
	"net/mail"
	"net/smtp"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	commConf      = "/etc/mu300/webui-comm-push.json"
	commPushStamp = "/etc/mu300/comm-push.stamp"
	commEvents    = "/run/mu300/webui-comm-events.json"
	commSeen      = "/etc/mu300/webui-comm-seen.json"
	commQueue     = "/run/mu300/comm-push-retry.json"
)

var commRound, commDispatch, commTimeouts atomic.Int64
var commConfigMu sync.Mutex

func commConfig() M {
	return commConfigFrom(readJSON(commConf))
}

func commConfigFrom(raw M) M {
	cfg := M{"enabled": false, "bark_url": "", "tg_bot_token": "", "tg_chat_id": "", "tg_api_base": "", "tg_bot_enabled": false, "webhook_url": "", "webhook_secret": "", "pushplus_token": "", "smtp_host": "", "smtp_port": 465, "smtp_user": "", "smtp_pass": "", "smtp_from": "", "smtp_to": "", "smtp_tls": "ssl", "keyword_blocklist": "", "push_sms": true, "push_calls": true, "auto_hangup_calls": false, "card_routes": M{}}
	maps.Copy(cfg, raw)
	cfg["card_routes"] = obj(cfg["card_routes"])
	return cfg
}
func commEvent(kind, title, detail string, ok bool) {
	_ = commEdit(commEvents, func(doc M) error {
		rows := commListOf(doc["items"])
		doc["items"] = append([]M{{"time": commNow(), "kind": kind, "title": commCut(title, 80), "detail": commCut(detail, 160), "ok": ok}}, rows[:min(29, len(rows))]...)
		return nil
	})
}

func commMaskedPeer(peer string) string {
	user, _, _ := strings.Cut(peer, "@")
	user, _, _ = strings.Cut(user, ";")
	digits := strings.ReplaceAll(simPhoneClean.ReplaceAllString(user, ""), "+", "")
	if len(digits) <= 4 {
		return "****"
	}
	return "****" + digits[len(digits)-4:]
}

// History is visible outside the inbox. Never copy a notification title,
// body, transcript or user-defined card label into it.
func commHistoryTitle(category, otp string, meta M) string {
	title := cmp.Or(map[string]string{
		"sms": "短信", "flash_sms": "闪切接码", "call": "来电提醒",
		"test": "推送测试", "keepalive": "保号提醒", "quota_switch": "流量超限自动切卡",
	}[category], "通信通知")
	if meta["source"] == "vowifi" {
		title = "VoWiFi " + title
	}
	if slot := num(meta["slot"], 0); slot == 1 || slot == 2 {
		title = fmt.Sprintf("SIM %d %s", slot, title)
	}
	if peer := cmp.Or(str(meta["sender"]), str(meta["caller"])); peer != "" {
		title += " " + commMaskedPeer(peer)
	}
	if otp != "" {
		title += " 已识别验证码"
	}
	return title
}

func commPreview(s string) string {
	if s == "" {
		return ""
	}
	if r := []rune(s); len(r) > 12 {
		return string(r[:6]) + "••••" + string(r[len(r)-4:])
	}
	return "••••"
}
func commURLPreview(raw string) string {
	if u, err := url.Parse(raw); err == nil && u.Host != "" {
		return u.Scheme + "://" + u.Host + "/" + commPreview(strings.TrimLeft(u.Path, "/"))
	}
	return ""
}

func commRouteCID(raw string) string {
	cid := strings.TrimRight(strings.ToUpper(strings.TrimSpace(raw)), "F")
	if !simCIDRE.MatchString(cid) {
		return ""
	}
	return cid
}

func commRouteID(cid string) string {
	if id := voLineID(cid); id != "" {
		return id
	}
	if norm := commRouteCID(cid); norm != "" {
		return commDigest("u30air/ims-line/v1\x00" + norm)[:24]
	}
	return ""
}

func commRouteSummary(cfg, route M) M {
	wh := str(route["webhook_url"])
	ownTok, globalTok := str(route["tg_bot_token"]), str(cfg["tg_bot_token"])
	chat, base := str(route["tg_chat_id"]), str(route["tg_api_base"])
	hasChat := len(commSplit(chat)) > 0
	effTok := cmp.Or(ownTok, globalTok)
	whReady := wh != ""
	tgReady := hasChat && effTok != ""
	enabled := truth(route["enabled"])
	return M{
		"enabled":              enabled,
		"active":               enabled && (tgReady || whReady && !hasChat),
		"label":                str(route["label"]),
		"updated_at":           str(route["updated_at"]),
		"webhook_configured":   whReady,
		"webhook_preview":      commURLPreview(wh),
		"webhook_secret_set":   str(route["webhook_secret"]) != "",
		"tg_chat_id":           chat,
		"tg_api_base":          base,
		"tg_token_set":         ownTok != "",
		"tg_token_preview":     commPreview(ownTok),
		"tg_uses_global_token": chat != "" && ownTok == "" && globalTok != "",
		"tg_missing_token":     chat != "" && ownTok == "" && globalTok == "",
		"tg_configured":        tgReady,
	}
}

func commCardCatalog(cfg M) (candidates []M, byID map[string]string, maskOwners map[string]string) {
	live := voLive()
	labels, phones, baseOwners := simContactIndex(live, false)
	maskOwners = maps.Clone(baseOwners)
	if maskOwners == nil {
		maskOwners = map[string]string{}
	}
	byID = map[string]string{}
	records := map[string]M{}
	activeSlot := simActive()
	claim := func(rawCID string, slot int, enabled, available bool, hints ...string) {
		cid := commRouteCID(rawCID)
		if cid == "" {
			return
		}
		rid := commRouteID(cid)
		if rid == "" {
			return
		}
		byID[rid] = cid
		mask := simMaskICCID(cid)
		if prev, exists := maskOwners[mask]; exists && prev != cid {
			maskOwners[mask] = ""
		} else {
			maskOwners[mask] = cid
		}
		rec := records[cid]
		if rec == nil {
			rec = M{"cid": cid, "card_id": rid, "line_id": voLineID(cid), "iccid_masked": mask, "iccid_suffix": voTail(cid), "slot": 0, "enabled": false, "available": false, "hints": []string{}}
			records[cid] = rec
		}
		if slot > 0 && (num(rec["slot"], 0) == 0 || slot == activeSlot) {
			rec["slot"] = slot
		}
		rec["enabled"] = truth(rec["enabled"]) || enabled
		rec["available"] = truth(rec["available"]) || available
		h := commStrings(rec["hints"])
		for _, item := range hints {
			if s := strings.TrimSpace(item); s != "" && !slices.Contains(h, s) {
				h = append(h, s)
			}
		}
		rec["hints"] = h
	}

	slotCache := simSlotCache()
	for i := 0; i < 2; i++ {
		slot := i + 1
		row := obj(slotCache[fmt.Sprint(i)])
		cid := str(row["iccid"])
		if cid == "" {
			continue
		}
		claim(cid, slot, slot == activeSlot && (slot == 1 || !truth(row["is_euicc"])), true, str(row["carrier"]))
	}
	for _, p := range euCachedProfiles() {
		claim(str(p["iccid"]), 2, truth(p["enabled"]), true, str(p["nickname"]), str(p["provider"]), str(p["profile_name"]))
	}
	for key, raw := range obj(simCardDB()["cards"]) {
		c := obj(raw)
		claim(simFirst(c["iccid"], key), 0, false, false, str(c["nickname"]), str(c["carrier_custom"]), str(c["operator"]))
	}
	vcfg := voConfig()
	for key, raw := range obj(vcfg["card_policies"]) {
		cid, _, _ := strings.Cut(key, "#")
		claim(cid, 0, false, false, str(obj(raw)["label"]))
	}
	for _, cid := range commStrings(vcfg["multi_profiles"]) {
		claim(cid, 2, false, false)
	}
	for key, raw := range obj(readJSON(voKeepPath)["cards"]) {
		claim(key, 0, false, false, str(obj(raw)["label"]))
	}
	routesByCID := map[string]M{}
	for key, raw := range obj(cfg["card_routes"]) {
		cid := commRouteCID(key)
		if cid == "" {
			continue
		}
		r := obj(raw)
		routesByCID[cid] = r
		claim(cid, 0, false, false, str(r["label"]))
	}

	candidates = []M{}
	for cid, rec := range records {
		rid := str(rec["card_id"])
		slot := num(rec["slot"], 0)
		route, hasRoute := routesByCID[cid]
		var routePub M
		if hasRoute {
			routePub = commRouteSummary(cfg, route)
		}
		slotLabel := ""
		if slot > 0 {
			slotLabel = fmt.Sprintf("SIM %d", slot)
		}
		label := cmp.Or(str(obj(route)["label"]), labels[cid], firstNonEmpty(commStrings(rec["hints"])...), simCarrier(cid, ""), slotLabel, str(rec["iccid_masked"]))
		item := M{
			"card_id":         rid,
			"line_id":         str(rec["line_id"]),
			"iccid_masked":    str(rec["iccid_masked"]),
			"iccid_suffix":    str(rec["iccid_suffix"]),
			"label":           label,
			"phone":           phones[cid],
			"slot":            slot,
			"enabled":         truth(rec["enabled"]),
			"available":       truth(rec["available"]),
			"route_configured": hasRoute,
			"route_active":    routePub != nil && truth(routePub["active"]),
			"route":           routePub,
		}
		candidates = append(candidates, item)
	}
	rank := func(c M) int {
		switch {
		case num(c["slot"], 0) == 1 && truth(c["enabled"]):
			return 0
		case num(c["slot"], 0) == 1 && truth(c["available"]):
			return 1
		case num(c["slot"], 0) == 2 && truth(c["enabled"]):
			return 2
		case truth(c["available"]):
			return 3
		case truth(c["route_active"]):
			return 4
		case truth(c["route_configured"]):
			return 5
		default:
			return 6
		}
	}
	slices.SortFunc(candidates, func(a, b M) int {
		if ra, rb := rank(a), rank(b); ra != rb {
			return cmp.Compare(ra, rb)
		}
		if c := strings.Compare(str(a["label"]), str(b["label"])); c != 0 {
			return c
		}
		return strings.Compare(str(a["card_id"]), str(b["card_id"]))
	})
	return candidates, byID, maskOwners
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

func commView() M {
	cfg := commConfig()
	out := M{}
	for _, k := range strings.Fields("enabled tg_chat_id tg_api_base tg_bot_enabled smtp_host smtp_port smtp_user smtp_from smtp_to smtp_tls keyword_blocklist push_sms push_calls auto_hangup_calls") {
		out[k] = cfg[k]
	}
	for _, prefix := range []string{"bark", "webhook"} {
		raw := str(cfg[prefix+"_url"])
		out[prefix+"_preview"], out[prefix+"_configured"] = commURLPreview(raw), raw != ""
	}
	tok, plus := str(cfg["tg_bot_token"]), str(cfg["pushplus_token"])
	out["tg_token_set"], out["tg_token_preview"], out["tg_configured"] = tok != "", commPreview(tok), tok != "" && str(cfg["tg_chat_id"]) != ""
	out["pushplus_configured"], out["pushplus_preview"] = plus != "", commPreview(plus)
	out["webhook_secret_set"], out["smtp_pass_set"] = str(cfg["webhook_secret"]) != "", str(cfg["smtp_pass"]) != ""
	out["smtp_configured"] = str(cfg["smtp_host"]) != "" && str(cfg["smtp_to"]) != ""

	candidates, _, _ := commCardCatalog(cfg)
	routesOut := M{}
	activeRoutes := 0
	for _, cand := range candidates {
		if route := obj(cand["route"]); truth(cand["route_configured"]) && len(route) > 0 {
			entry := maps.Clone(route)
			entry["card_id"] = cand["card_id"]
			entry["line_id"] = cand["line_id"]
			entry["iccid_masked"] = cand["iccid_masked"]
			entry["iccid_suffix"] = cand["iccid_suffix"]
			entry["phone"] = cand["phone"]
			entry["slot"] = cand["slot"]
			if str(entry["label"]) == "" {
				entry["label"] = cand["label"]
			}
			routesOut[str(cand["card_id"])] = entry
			if truth(entry["active"]) {
				activeRoutes++
			}
		}
	}
	out["card_routes"], out["card_route_count"] = routesOut, activeRoutes

	events := commListOf(readJSON(commEvents)["items"])
	return M{"ok": 1, "config": out, "card_candidates": candidates, "retry_queue": pushStats(), "tg_bot": tgStatus(), "events": events[:min(20, len(events))],
		"watcher": M{"last_round_ms": commRound.Load(), "last_dispatch_ms": commDispatch.Load(), "timeouts": commTimeouts.Load()}}
}

type commErrMsg string

func (e commErrMsg) Error() string { return string(e) }

func commCommitConfig(mutate func(cfg M) error) error {
	commConfigMu.Lock()
	defer commConfigMu.Unlock()
	prevRaw, prevReadErr := os.ReadFile(pathFor(commConf))
	prevInfo, prevStatErr := os.Stat(pathFor(commConf))
	if prevReadErr != nil && !os.IsNotExist(prevReadErr) || prevStatErr != nil && !os.IsNotExist(prevStatErr) {
		return commErrMsg("读取通知配置失败，请检查文件")
	}
	prior, wasPending, broken := commInspectStamp(commPushStamp, commPushPending, prevInfo, prevStatErr, "cutoff_ms")
	if err := writeAtomic(commPushPending, []byte("1"), 0600); err != nil {
		commConfGuardBroken.Store(true)
		return commErrMsg("无法写入通知提交标记，请检查存储空间")
	}
	var validErr error
	var before, after M
	if err := commEdit(commConf, func(cfg M) error {
		before = commConfigFrom(cfg)
		if err := mutate(cfg); err != nil {
			validErr = err
			return err
		}
		after = commConfigFrom(cfg)
		return nil
	}); err != nil {
		if !wasPending {
			_ = os.Remove(pathFor(commPushPending))
		}
		if validErr != nil {
			return validErr
		}
		return commErrMsg("保存通知配置失败，请检查文件")
	}
	rollbackConf := func() {
		var rerr error
		if prevReadErr == nil {
			rerr = writeAtomic(commConf, prevRaw, 0600)
			if rerr == nil && prevStatErr == nil {
				rerr = os.Chtimes(pathFor(commConf), prevInfo.ModTime(), prevInfo.ModTime())
			}
		} else if errors.Is(prevReadErr, os.ErrNotExist) {
			rerr = os.Remove(pathFor(commConf))
		} else {
			rerr = prevReadErr
		}
		if rerr != nil {
			commConfGuardBroken.Store(true)
		} else if !wasPending {
			if rmErr := os.Remove(pathFor(commPushPending)); rmErr != nil && !os.IsNotExist(rmErr) {
				commConfGuardBroken.Store(true)
			}
		}
	}
	info, statErr := os.Stat(pathFor(commConf))
	if statErr != nil {
		rollbackConf()
		return commErrMsg("保存通知水位失败，请检查配置文件")
	}
	reset := broken || commConfGuardBroken.Load()
	stamp, snapErr := commNextStamp(before, after, prior, info.ModTime().UnixMilli(), reset)
	if snapErr != nil {
		rollbackConf()
		return commErrMsg("校验待推短信水位失败，未保存配置")
	}
	if err := saveJSON(commPushStamp, stamp); err != nil {
		rollbackConf()
		return commErrMsg("保存通知水位失败，请检查存储空间")
	}
	if rmErr := os.Remove(pathFor(commPushPending)); rmErr != nil && !os.IsNotExist(rmErr) {
		commConfGuardBroken.Store(true)
		return commErrMsg("清理通知提交标记失败，请重试保存")
	}
	commConfGuardBroken.Store(false)
	tgReload()
	return nil
}

func commResolveCardKey(cfg M, q M) (cid, label string, err error) {
	candidates, byID, maskOwners := commCardCatalog(cfg)
	candLabel := func(targetCID string) string {
		rid := commRouteID(targetCID)
		for _, c := range candidates {
			if str(c["card_id"]) == rid {
				return str(c["label"])
			}
		}
		return ""
	}
	if rawICCID, has := q["iccid"]; has && strings.TrimSpace(str(rawICCID)) != "" {
		cid = commRouteCID(str(rawICCID))
		if cid == "" {
			return "", "", commErrMsg("无效的 ICCID 格式")
		}
		return cid, candLabel(cid), nil
	}
	if tid := strings.TrimSpace(cmp.Or(str(q["card_id"]), str(q["line_id"]))); tid != "" {
		if !voLinePattern.MatchString(tid) {
			return "", "", commErrMsg("无效的卡片标识")
		}
		cid = byID[tid]
		if cid == "" {
			return "", "", commErrMsg("未找到指定卡片，请先刷新 SIM 卡列表后重试")
		}
		return cid, candLabel(cid), nil
	}
	if mask := strings.TrimSpace(str(q["iccid_masked"])); mask != "" {
		owner, known := maskOwners[mask]
		if !known {
			return "", "", commErrMsg("未找到指定卡片，请先刷新 SIM 卡列表后重试")
		}
		if owner == "" {
			return "", "", commErrMsg("存在相同掩码的卡片，请使用唯一卡片标识")
		}
		return owner, candLabel(owner), nil
	}
	return "", "", commErrMsg("缺少目标卡片标识")
}

func commCardRouteSave(q M) M {
	var savedLabel string
	if err := commCommitConfig(func(cfg M) error {
		cid, defaultLabel, err := commResolveCardKey(cfg, q)
		if err != nil {
			return err
		}
		routes := obj(cfg["card_routes"])
		normRoutes := M{}
		var existing M
		for k, v := range routes {
			nc := commRouteCID(k)
			if nc == "" {
				continue
			}
			if nc == cid {
				existing = maps.Clone(obj(v))
			} else {
				normRoutes[nc] = obj(v)
			}
		}
		existed := existing != nil
		if existing == nil {
			existing = M{}
		}
		if v, ok := q["enabled"]; ok {
			existing["enabled"] = truth(v)
		} else if !existed {
			existing["enabled"] = true
		}
		if v, ok := q["label"]; ok && strings.TrimSpace(str(v)) != "" {
			existing["label"] = commCut(strings.TrimSpace(str(v)), 48)
		} else if str(existing["label"]) == "" {
			existing["label"] = commCut(cmp.Or(defaultLabel, simMaskICCID(cid)), 48)
		}
		savedLabel = cmp.Or(str(existing["label"]), simMaskICCID(cid))

		if v, ok := q["webhook_url"]; ok {
			raw := strings.TrimSpace(str(v))
			if raw != "" && !commURL(raw) {
				return commErrMsg("请输入有效的 Webhook HTTP 或 HTTPS 地址")
			}
			existing["webhook_url"] = raw
		}
		if raw := strings.TrimSpace(str(q["webhook_secret"])); commSecret(raw) {
			existing["webhook_secret"] = commCut(raw, 256)
		}
		if truth(q["clear_webhook_secret"]) {
			existing["webhook_secret"] = ""
		}
		if truth(q["clear_webhook"]) {
			existing["webhook_url"], existing["webhook_secret"] = "", ""
		}

		if v, ok := q["tg_chat_id"]; ok {
			existing["tg_chat_id"] = commCut(strings.TrimSpace(str(v)), 192)
		}
		if v, ok := q["tg_api_base"]; ok {
			raw := strings.TrimRight(strings.TrimSpace(str(v)), "/")
			if len(raw) > 200 || strings.Contains(raw, "?") || (raw != "" && !commURL(raw)) {
				return commErrMsg("Telegram API 地址无效")
			}
			existing["tg_api_base"] = raw
		}
		if raw := strings.TrimSpace(str(q["tg_bot_token"])); commSecret(raw) {
			existing["tg_bot_token"] = commCut(raw, 256)
		}
		if truth(q["clear_tg_token"]) {
			existing["tg_bot_token"] = ""
		}
		if truth(q["clear_tg"]) {
			existing["tg_bot_token"], existing["tg_chat_id"], existing["tg_api_base"] = "", "", ""
		}

		hasWH := str(existing["webhook_url"]) != ""
		hasChat := len(commSplit(str(existing["tg_chat_id"]))) > 0
		effTok := cmp.Or(str(existing["tg_bot_token"]), str(cfg["tg_bot_token"]))
		if truth(existing["enabled"]) {
			if !hasWH && !hasChat {
				return commErrMsg("请保留独立 Webhook 地址或 Telegram Chat ID，若要跟随全局请先停用或删除独立通道")
			}
			if hasChat && effTok == "" {
				return commErrMsg("请填写独立 Telegram Bot Token，或先配置全局 Telegram Bot Token")
			}
		}
		existing["updated_at"] = commNow()
		normRoutes[cid] = existing
		cfg["card_routes"] = normRoutes
		return nil
	}); err != nil {
		return failure(err.Error())
	}
	res := commView()
	res["msg"] = fmt.Sprintf("已保存「%s」独立转发通道", savedLabel)
	return res
}

func commCardRouteDelete(q M) M {
	var cid, label string
	if err := commCommitConfig(func(cfg M) error {
		var err error
		cid, label, err = commResolveCardKey(cfg, q)
		if err != nil {
			return err
		}
		routes := obj(cfg["card_routes"])
		normRoutes := M{}
		removed := false
		for k, v := range routes {
			nc := commRouteCID(k)
			if nc == "" {
				continue
			}
			if nc == cid {
				removed = true
				continue
			}
			normRoutes[nc] = obj(v)
		}
		if !removed {
			return commErrMsg("该卡未配置独立转发通道")
		}
		cfg["card_routes"] = normRoutes
		return nil
	}); err != nil {
		return failure(err.Error())
	}
	res := commView()
	res["msg"] = fmt.Sprintf("已移除「%s」独立转发配置，恢复跟随全局通道", cmp.Or(label, simMaskICCID(cid)))
	return res
}

func commSave(q M) M {
	patch := M{}
	for _, k := range strings.Fields("enabled push_sms push_calls auto_hangup_calls tg_bot_enabled") {
		if v, ok := q[k]; ok {
			patch[k] = truth(v)
		}
	}
	for _, k := range []string{"bark_url", "webhook_url", "tg_api_base"} {
		if v, ok := q[k]; ok {
			raw := strings.TrimSpace(str(v))
			if k == "tg_api_base" {
				raw = strings.TrimRight(raw, "/")
				if len(raw) > 200 || strings.Contains(raw, "?") {
					return failure("Telegram API 地址无效")
				}
			}
			if raw != "" && !commURL(raw) {
				return failure("请输入有效的 HTTP 或 HTTPS 地址")
			}
			patch[k] = raw
		}
	}
	if v, ok := q["smtp_port"]; ok {
		p := num(v, 0)
		if p < 1 || p > 65535 {
			return failure("SMTP 端口无效")
		}
		patch["smtp_port"] = p
	}
	if v, ok := q["smtp_tls"]; ok {
		if !slices.Contains([]string{"ssl", "starttls", "none"}, str(v)) {
			return failure("SMTP 加密方式无效")
		}
		patch["smtp_tls"] = v
	}
	for k, n := range map[string]int{"tg_chat_id": 192, "smtp_host": 128, "smtp_user": 128, "smtp_from": 128, "smtp_to": 256, "keyword_blocklist": 1024} {
		if v, ok := q[k]; ok {
			patch[k] = commCut(strings.TrimSpace(str(v)), n)
		}
	}
	for _, k := range strings.Fields("tg_bot_token webhook_secret pushplus_token smtp_pass") {
		raw := str(q[k])
		if k != "smtp_pass" {
			raw = strings.TrimSpace(raw)
		}
		if commSecret(raw) {
			patch[k] = commCut(raw, 256)
		}
	}
	for flag, keys := range map[string]string{"clear_bark": "bark_url", "clear_tg": "tg_bot_token tg_chat_id tg_api_base", "clear_webhook": "webhook_url webhook_secret", "clear_pushplus": "pushplus_token", "clear_smtp": "smtp_host smtp_user smtp_pass smtp_from smtp_to"} {
		if truth(q[flag]) {
			for _, k := range strings.Fields(keys) {
				patch[k] = ""
			}
			if flag == "clear_tg" {
				patch["tg_bot_enabled"] = false
			}
		}
	}
	if err := commCommitConfig(func(cfg M) error { maps.Copy(cfg, patch); return nil }); err != nil {
		return failure(err.Error())
	}
	res := commView()
	res["msg"] = "通知推送与来电规则已保存"
	return res
}

// Never include a request URL or remote response body in an error: they may
// contain device keys. Credentials are not forwarded to redirect locations.
var commHTTP = func(ctx context.Context, endpoint string, body []byte, headers map[string]string, timeout time.Duration) (int, M) {
	if testRoot != "" {
		return 0, nil
	}
	method := http.MethodPost
	if body == nil {
		method = http.MethodGet
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, bytes.NewReader(body))
	if err != nil {
		return 0, nil
	}
	req.Header.Set("Content-Type", "application/json; charset=utf-8")
	req.Header.Set("User-Agent", "U30Air-WebUI/2.0")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	client := http.Client{Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			commTimeouts.Add(1)
			return 408, nil
		}
		return 0, nil
	}
	defer resp.Body.Close()
	var data M
	decoder := json.NewDecoder(io.LimitReader(resp.Body, 2<<20))
	decoder.UseNumber()
	if decoder.Decode(&data) != nil {
		data = nil
	}
	return resp.StatusCode, data
}

type pushJob struct {
	Title         string `json:"title"`
	Body          string `json:"body"`
	Category      string `json:"category"`
	OTP           string `json:"otp_code"`
	Meta          M      `json:"meta"`
	Channel       string `json:"channel"`
	Target        string `json:"target"`
	smsKey        string // Internal event fingerprint shared by all durable SMS sources.
	smsCreated    int    // First observation time, including after a reboot.
	smsObservedMS int64  // Original IMS inbox clock for first admission only.
}

type pushRecipient struct{ channel, id, address string }

func commSplit(s string) []string {
	var out []string
	for _, item := range regexp.MustCompile(`[,;\s]+`).Split(s, -1) {
		if item != "" && !slices.Contains(out, item) {
			out = append(out, item)
		}
	}
	return out
}

// Python's retry file indexes targets using json.dumps with its default
// separator. Keep those opaque IDs stable across a backend upgrade.
func pushID(parts ...string) string {
	v := make([]string, len(parts))
	for i, p := range parts {
		var b bytes.Buffer
		enc := json.NewEncoder(&b)
		enc.SetEscapeHTML(false)
		_ = enc.Encode(p)
		var text strings.Builder
		for _, r := range strings.TrimSpace(b.String()) {
			switch {
			case r < 127:
				text.WriteRune(r)
			case r <= 65535:
				fmt.Fprintf(&text, "\\u%04x", r)
			default:
				r -= 0x10000
				fmt.Fprintf(&text, "\\u%04x\\u%04x", 0xd800+(r>>10), 0xdc00+(r&1023))
			}
		}
		v[i] = text.String()
	}
	return commDigest("[" + strings.Join(v, ", ") + "]")[:24]
}

const commIdentityWarning = "无法唯一确认通知所属卡片，已停止转发"

// A slot is not an identity. Only a unique original mask can identify a
// legacy event. A same-slot registration may contradict it, never replace it.
func commLegacyOwner(cfg, meta, live M) string {
	mask := str(meta["iccid_masked"])
	if mask == "" {
		return ""
	}
	_, _, owners := commCardCatalog(cfg)
	cid := owners[mask]
	if cid == "" || simMaskICCID(cid) != mask {
		return ""
	}
	if meta["source"] != "vowifi" {
		return cid
	}
	id := commRouteID(cid)
	if simRegistered(live) && num(meta["slot"], 2) == num(live["slot"], 2) {
		if lid := str(live["line_id"]); str(live["iccid_masked"]) != mask || lid != "" && lid != id {
			return ""
		}
	}
	for _, line := range commListOf(live["lines"]) {
		if line["iccid_masked"] == mask && line["line_id"] != id {
			return ""
		}
	}
	return cid
}

type pushRoute struct {
	cfg          M
	id           string
	fallbackCard string
	issue        string
}

func commEffectiveConfig(cfg M, j pushJob) pushRoute {
	forceCard := truth(j.Meta["test_card_route"])
	card, line := str(j.Meta["card_id"]), str(j.Meta["line_id"])
	id, mask := cmp.Or(card, line), str(j.Meta["iccid_masked"])
	if id != "" {
		if !voLinePattern.MatchString(id) || line != "" && line != id {
			return pushRoute{issue: commIdentityWarning}
		}
	} else if mask != "" || j.Meta["source"] == "vowifi" {
		id = commRouteID(commLegacyOwner(cfg, j.Meta, voLive()))
		if id == "" {
			return pushRoute{issue: commIdentityWarning}
		}
	}
	var route M
	for key, raw := range obj(cfg["card_routes"]) {
		cid := commRouteCID(key)
		if cid == "" || commRouteID(cid) != id {
			continue
		}
		if route != nil || mask != "" && simMaskICCID(cid) != mask {
			return pushRoute{issue: commIdentityWarning}
		}
		route = obj(raw)
	}
	if route == nil && mask != "" && j.Meta["source"] == "vowifi" && line != "" {
		// An unconfigured line may use global targets, but not if the
		// original mask contradicts its known full identity.
		_, byID, owners := commCardCatalog(cfg)
		cid := byID[id]
		if _, known := owners[mask]; cid != "" && simMaskICCID(cid) != mask || cid == "" && known {
			return pushRoute{issue: commIdentityWarning}
		}
	}
	return commCardConfig(cfg, route, id, forceCard)
}

func commCardConfig(cfg, route M, id string, forceCard bool) pushRoute {
	if !truth(route["enabled"]) {
		if forceCard {
			return pushRoute{issue: "请先启用该卡的独立转发通道"}
		}
		return pushRoute{cfg: cfg, fallbackCard: id}
	}
	chat := str(route["tg_chat_id"])
	tok := cmp.Or(str(route["tg_bot_token"]), str(cfg["tg_bot_token"]))
	hasChat := len(commSplit(chat)) > 0
	if hasChat && tok == "" {
		return pushRoute{issue: "独立 Telegram 通道缺少 Bot Token，已停止该卡转发，请补充 Token 或明确停用独立通道"}
	}
	if !hasChat && str(route["webhook_url"]) == "" {
		return pushRoute{issue: "独立通道缺少接收目标，已停止该卡转发"}
	}
	return pushRoute{id: id, cfg: M{
		"webhook_url":    str(route["webhook_url"]),
		"webhook_secret": str(route["webhook_secret"]),
		"tg_chat_id":     chat,
		"tg_bot_token":   tok,
		"tg_api_base":    cmp.Or(str(route["tg_api_base"]), str(cfg["tg_api_base"])),
	}}
}

func pushTargets(cfg M, j pushJob) []pushRecipient {
	route := commEffectiveConfig(cfg, j)
	if route.issue != "" {
		commEvent(j.Category, "通知已停止转发", route.issue, false)
		return nil
	}
	return route.targets(j)
}

func (route pushRoute) targets(j pushJob) []pushRecipient {
	effCfg := route.cfg
	ch := strings.ToLower(strings.TrimSpace(j.Channel))
	if alias := map[string]string{"tg": "telegram", "mail": "email", "smtp": "email", "wh": "webhook"}[ch]; alias != "" {
		ch = alias
	}
	var out []pushRecipient
	add := func(name, addr string, parts ...string) {
		if addr == "" || ch != "" && ch != "all" && ch != name {
			return
		}
		idParts := append([]string{name}, parts...)
		if route.id != "" {
			idParts = append([]string{"card:" + route.id, name}, parts...)
		}
		id := pushID(idParts...)
		if j.Target == "" || j.Target == id {
			out = append(out, pushRecipient{name, id, addr})
		}
	}
	bark := strings.TrimRight(str(effCfg["bark_url"]), "/")
	add("bark", bark, bark)
	if tok := str(effCfg["tg_bot_token"]); tok != "" {
		for i, chat := range commSplit(str(effCfg["tg_chat_id"])) {
			if i == 5 {
				break
			}
			add("telegram", chat, tgBase(effCfg), tok, chat)
		}
	}
	pp := str(effCfg["pushplus_token"])
	add("pushplus", pp, pp)
	if host := str(effCfg["smtp_host"]); host != "" {
		for _, dest := range commSplit(str(effCfg["smtp_to"])) {
			add("email", dest, host, dest)
		}
	}
	wh := str(effCfg["webhook_url"])
	add("webhook", wh, wh)
	return out
}
func pushEmail(cfg M, to string, j pushJob) error {
	if testRoot != "" {
		return errors.New("mail disabled in tests")
	}
	user, host := str(cfg["smtp_user"]), str(cfg["smtp_host"])
	from := cmp.Or(str(cfg["smtp_from"]), user, "u30air@localhost")
	sender, err := mail.ParseAddress(from)
	if err != nil {
		return err
	}
	dest, err := mail.ParseAddress(to)
	if err != nil {
		return err
	}
	tlsCfg := &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}
	addr := net.JoinHostPort(host, str(cfg["smtp_port"]))
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	var conn net.Conn
	if cfg["smtp_tls"] == "ssl" {
		conn, err = tls.DialWithDialer(dialer, "tcp", addr, tlsCfg)
	} else {
		conn, err = dialer.Dial("tcp", addr)
	}
	if err != nil {
		return err
	}
	defer conn.Close()
	return pushSMTP(conn, cfg, sender, dest, j)
}

// Some SMTP relays advertise LOGIN only. Apply the same transport and host
// checks as net/smtp.PlainAuth before answering either challenge.
type commLoginAuth struct {
	plain      smtp.Auth
	user, pass string
	step       int
}

func (a *commLoginAuth) Start(info *smtp.ServerInfo) (string, []byte, error) {
	if _, _, err := a.plain.Start(info); err != nil {
		return "", nil, err
	}
	a.step = 0
	return "LOGIN", nil, nil
}

func (a *commLoginAuth) Next(_ []byte, more bool) ([]byte, error) {
	if !more {
		return nil, nil
	}
	a.step++
	switch a.step {
	case 1:
		return []byte(a.user), nil
	case 2:
		return []byte(a.pass), nil
	}
	return nil, errors.New("无效的邮件登录响应")
}

func pushSMTP(conn net.Conn, cfg M, sender, dest *mail.Address, j pushJob) error {
	user, pass, host := str(cfg["smtp_user"]), str(cfg["smtp_pass"]), str(cfg["smtp_host"])
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	client, err := smtp.NewClient(conn, host)
	if err != nil {
		return err
	}
	defer client.Close()
	if cfg["smtp_tls"] == "starttls" {
		if err = client.StartTLS(&tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}); err != nil {
			return err
		}
	}
	if user != "" && pass != "" {
		_, offered := client.Extension("AUTH")
		methods := strings.Fields(strings.ToUpper(offered))
		auth := smtp.PlainAuth("", user, pass, host)
		switch {
		case slices.Contains(methods, "CRAM-MD5"):
			auth = smtp.CRAMMD5Auth(user, pass)
		case slices.Contains(methods, "LOGIN") && !slices.Contains(methods, "PLAIN"):
			auth = &commLoginAuth{plain: auth, user: user, pass: pass}
		}
		if err = client.Auth(auth); err != nil {
			return err
		}
	}
	if err = client.Mail(sender.Address); err != nil {
		return err
	}
	if err = client.Rcpt(dest.Address); err != nil {
		return err
	}
	data, err := client.Data()
	if err != nil {
		return err
	}
	subject := strings.NewReplacer("\n", " ", "\r", " ").Replace(commCut(j.Title, 180))
	if _, err = fmt.Fprintf(data, "From: %s\r\nTo: %s\r\nSubject: %s\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n", sender, dest, mime.QEncoding.Encode("utf-8", subject)); err != nil {
		return err
	}
	qp := quotedprintable.NewWriter(data)
	if _, err = io.WriteString(qp, j.content()); err != nil {
		return err
	}
	if err = qp.Close(); err != nil {
		return err
	}
	if err = data.Close(); err != nil {
		return err
	}
	_ = client.Quit()
	return nil
}
func (j pushJob) cardTag() string {
	label := strings.TrimSpace(str(j.Meta["card_label"]))
	phone := strings.TrimSpace(str(j.Meta["card_phone"]))
	if label != "" && phone != "" && label != phone && !strings.Contains(label, phone) {
		return label + " " + phone
	}
	if label != "" {
		return label
	}
	return phone
}

func (j pushJob) displayBody() string {
	card := j.cardTag()
	if card == "" {
		return j.Body
	}
	prefix := "接收号码: " + card
	if j.Body == prefix || strings.HasPrefix(j.Body, prefix+"\n") {
		return j.Body
	}
	if j.Body == "" {
		return prefix
	}
	return prefix + "\n" + j.Body
}

func (j pushJob) content() string {
	body := j.displayBody()
	if j.OTP != "" {
		return "验证码: " + j.OTP + "\n\n" + body
	}
	return body
}

func pushDeliver(ctx context.Context, cfg M, j pushJob, t pushRecipient) (bool, string) {
	var payload M
	headers := map[string]string{}
	endpoint := t.address
	switch t.channel {
	case "bark":
		u, err := url.Parse(endpoint)
		if err != nil {
			return false, "地址无效"
		}
		payload = M{"title": j.Title, "body": j.displayBody(), "group": "U30Air"}
		if i := strings.LastIndex(u.Path, "/"); i >= 0 {
			key := u.Path[i+1:]
			if key != "push" && key != "" {
				payload["device_key"] = key
				u.Path = u.Path[:i] + "/push"
			}
		} else {
			u.Path = "/push"
		}
		endpoint = u.String()
		if j.OTP != "" {
			payload["copy"], payload["autoCopy"] = j.OTP, "1"
		}
	case "telegram":
		payload = M{"chat_id": t.address, "text": tgFormat(j), "parse_mode": "HTML", "disable_web_page_preview": true}
		code, r := tgRequest(ctx, cfg, "sendMessage", payload, 8)
		if code == 400 {
			code, r = tgRequest(ctx, cfg, "sendMessage", M{"chat_id": t.address, "text": commCut(j.Title+"\n"+j.content(), 3800)}, 8)
		}
		return code == 200 && truth(r["ok"]), fmt.Sprintf("HTTP %d", code)
	case "webhook":
		payload = M{"event": j.Category, "title": j.Title, "body": j.Body, "otp_code": j.OTP, "meta": obj(j.Meta), "timestamp": time.Now().Unix()}
		if secret := str(cfg["webhook_secret"]); secret != "" {
			mac := hmac.New(sha256.New, []byte(secret))
			_, _ = mac.Write(commJSON(payload))
			headers["X-Webhook-Secret"], headers["X-Webhook-Signature-256"] = secret, fmt.Sprintf("sha256=%x", mac.Sum(nil))
		}
	case "pushplus":
		endpoint = "https://www.pushplus.plus/send"
		payload = M{"token": t.address, "title": commCut(j.Title, 100), "content": j.content(), "template": "txt"}
	case "email":
		if pushEmail(cfg, t.address, j) != nil {
			return false, "邮件投递失败，请检查地址、加密及授权设置"
		}
		return true, "已发送"
	default:
		return false, "不支持的通道"
	}
	code, reply := commHTTP(ctx, endpoint, commJSON(payload), headers, 8*time.Second)
	if (t.channel == "pushplus" || t.channel == "bark") && reply["code"] != nil && num(reply["code"], 0) != 200 {
		return false, "服务未接受通知"
	}
	if code == 0 {
		return false, "连接失败"
	}
	return code >= 200 && code < 300, fmt.Sprintf("HTTP %d", code)
}

func commPush(title, body, category, otp string, meta M, background bool) M {
	return pushDispatch(pushJob{Title: title, Body: body, Category: category, OTP: otp, Meta: meta}, false, background)
}
func pushPlan(cfg M, j pushJob) ([]pushRecipient, M) {
	return commEffectiveConfig(cfg, j).plan(cfg, j)
}

func (route pushRoute) plan(cfg M, j pushJob) ([]pushRecipient, M) {
	recipients := route.targets(j)
	if j.Category != "test" {
		flag := map[string]string{"sms": "push_sms", "call": "push_calls", "flash_sms": "push_sms"}[j.Category]
		if !truth(cfg["enabled"]) || flag != "" && (!truth(cfg[flag]) || j.Meta["source"] == "vowifi" && !truth(voConfig()[flag])) {
			return nil, M{"ok": 0, "skipped": true, "error": "通知已停用"}
		}
		if j.Target == "" && j.Category == "sms" && j.Meta["source"] == "vowifi" {
			at := j.smsObservedMS
			if at == 0 {
				// Legacy or unpersisted events only have a whole-second clock.
				at = int64(num(j.Meta["created_at"], 0)) * 1000
			}
			digest := commEventDigest(j.Meta)
			scopes, ok := smsIMSScopes(digest, at, j.OTP != "")
			allowed := func(key string) bool {
				raw, exists := scopes[key]
				return !exists || commAfterStamp(obj(raw), "cutoff_ms", digest, at)
			}
			if !ok || !allowed("fallback:"+route.fallbackCard) {
				return nil, M{"ok": 0, "skipped": true, "error": "短信已过期或无法确认原通知设置"}
			}
			recipients = slices.DeleteFunc(recipients, func(t pushRecipient) bool { return !allowed(t.id) })
		}
		hay := strings.ToLower(j.Title + "\n" + j.Body)
		for _, kw := range strings.FieldsFunc(str(cfg["keyword_blocklist"]), func(r rune) bool { return strings.ContainsRune("\r\n,，", r) }) {
			if word := strings.TrimSpace(kw); word != "" && strings.Contains(hay, strings.ToLower(word)) {
				commEvent(j.Category, "[已过滤] "+commHistoryTitle(j.Category, j.OTP, j.Meta), "命中屏蔽词", true)
				return nil, M{"ok": 0, "skipped": true, "blocked_keyword": word}
			}
		}
	}
	if route.issue != "" {
		commEvent(j.Category, "通知已停止转发", route.issue, false)
		return nil, M{"ok": 0, "error": route.issue, "route_blocked": true}
	}
	if len(recipients) == 0 {
		if j.Category == "test" && truth(j.Meta["test_card_route"]) {
			return nil, failure("该卡尚未启用有效的独立转发通道（或缺少 Telegram Bot Token），请先保存后再测试")
		}
		return nil, failure("尚未配置该推送通道，或接收目标已变更")
	}
	return recipients, nil
}
func pushDispatch(j pushJob, retry, background bool) M {
	start := time.Now()
	cfg := commConfig()
	route := commEffectiveConfig(cfg, j)
	recipients, skipped := route.plan(cfg, j)
	if skipped != nil {
		return skipped
	}
	effCfg, scoped := route.cfg, route.id != ""
	if j.Category != "test" && !retry {
		ok, err := pushPrepare(j, recipients, background)
		if err != nil {
			return M{"ok": 0, "queue_error": true, "error": pushQueueError(err)}
		}
		if !ok {
			return M{"ok": 0, "skipped": true, "dedup": true}
		}
		if background {
			select {
			case pushKick <- struct{}{}:
			default:
			}
			return M{"ok": 1, "queued": true}
		}
	}
	targets, channels := []M{}, []M{}
	var queueErr error
	success := 0
	counts := map[string][2]int{}
	for _, t := range recipients {
		ok, detail := pushDeliver(context.Background(), effCfg, j, t)
		c := counts[t.channel]
		c[1]++
		if ok {
			c[0]++
			success++
		} else if j.Category != "test" && j.Target == "" {
			if err := pushQueueFailure(j, t, detail); err != nil {
				queueErr = err
			}
		}
		counts[t.channel] = c
		targets = append(targets, M{"channel": t.channel, "target": t.id, "ok": ok, "detail": detail})
	}
	var parts []string
	for _, name := range []string{"Bark", "Telegram", "PushPlus", "Email", "Webhook"} {
		v := counts[strings.ToLower(name)]
		if v[1] == 0 {
			continue
		}
		detail := fmt.Sprintf("%d/%d 成功", v[0], v[1])
		channels = append(channels, M{"name": name, "ok": v[0] == v[1], "detail": detail})
		parts = append(parts, name+" "+detail)
	}
	ok := 0
	if success == len(recipients) {
		ok = 1
	}
	summary := strings.Join(parts, "；")
	eventDetail := summary
	if scoped {
		eventDetail = "独立通道 · " + summary
	}
	commEvent(j.Category, commHistoryTitle(j.Category, j.OTP, j.Meta), eventDetail, ok == 1)
	if j.Category == "keepalive" && success > 0 {
		voAck(j.Meta, true)
	}
	commDispatch.Store(time.Since(start).Milliseconds())
	result := M{"ok": ok, "partial": success > 0 && ok == 0, "scoped": scoped, "summary": summary, "targets": targets, "channels": channels}
	if queueErr != nil {
		result["queue_error"], result["error"] = true, pushQueueError(queueErr)
	}
	return result
}
