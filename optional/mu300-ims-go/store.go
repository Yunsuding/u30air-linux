package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	maxMessagesStore = 500
	maxLogEvents     = 40
)

var (
	reNonDigits   = regexp.MustCompile(`[^0-9]`)
	reNonHex      = regexp.MustCompile(`[^0-9A-Fa-f]`)
	reOTPPatterns = []*regexp.Regexp{
		regexp.MustCompile(`(?i)\b(?:OTP|code|passcode|pin|verification(?:\s+code)?)\b(?:\s+for\s+[^:.\n]{1,40})?\s*(?:is|=|:|：)\s*['"]?([A-Za-z0-9]{4,10})['"]?`),
		regexp.MustCompile(`(?:验证码|动态码|校验码|安全码|一次性密码)\s*(?:是|为|:|：|【|\[)?\s*['"]?([A-Za-z0-9]{4,10})['"]?`),
		regexp.MustCompile(`(?i)(?:^|[\s:：(\['"])([A-Z]{1,4}\d[A-Z0-9]{2,6}|\d[A-Z0-9]{3,7})(?:['"\s.,!?)\]]|$)`),
		regexp.MustCompile(`(?:^|[^0-9])(\d{4,8})(?:[^0-9]|$)`),
	}
	reOTPGate  = regexp.MustCompile(`(?i)验证码|动态码|校验码|安全码|一次性密码|one[\s-]*time|passcode|verification|confirm|code|otp|pin`)
	reHasDigit = regexp.MustCompile(`\d`)
)

type StatusEvent struct {
	Time  string `json:"time"`
	Level string `json:"level"`
	Msg   string `json:"msg"`
}

type CallSnapshot struct {
	LineID    string `json:"line_id,omitempty"`
	CallID    string `json:"call_id,omitempty"`
	From      string `json:"from,omitempty"`
	To        string `json:"to,omitempty"`
	Direction string `json:"direction,omitempty"`
	State     string `json:"state,omitempty"`
	StartedAt string `json:"started_at,omitempty"`
}

type EntitlementSnapshot struct {
	Scheme           string `json:"scheme,omitempty"`
	Carrier          string `json:"carrier,omitempty"`
	Entitled         bool   `json:"entitled"`
	Pending          bool   `json:"pending,omitempty"`
	Action           string `json:"action,omitempty"`
	MSISDN           string `json:"msisdn,omitempty"`
	WebsheetURL      string `json:"websheet_url,omitempty"`
	WebsheetPostData string `json:"websheet_post_data,omitempty"`
	Detail           string `json:"detail,omitempty"`
	CheckedAt        string `json:"checked_at,omitempty"`
}

type StatusPayload struct {
	Lines        []StatusPayload      `json:"lines,omitempty"`
	MultiBlocked bool                 `json:"multi_blocked,omitempty"`
	LineID       string               `json:"line_id,omitempty"`
	Registration registrationStats    `json:"registration"`
	VoiceUntil   int64                `json:"voice_otp_until"`
	VoiceActive  bool                 `json:"voice_call_active"`
	State        string               `json:"state"`
	StateLabel   string               `json:"state_label"`
	Engine       string               `json:"engine"`
	Netstack     string               `json:"netstack"`
	Capabilities []string             `json:"capabilities"`
	PID          int                  `json:"pid"`
	StartedAt    string               `json:"started_at"`
	UpdatedAt    string               `json:"updated_at"`
	Slot         int                  `json:"slot"`
	Preset       string               `json:"preset"`
	Carrier      string               `json:"carrier"`
	ICCIDMasked  string               `json:"iccid_masked"`
	RouteMode    string               `json:"route_mode"`
	EPDGHost     string               `json:"epdg_host"`
	EPDGIP       string               `json:"epdg_ip"`
	EPDGPort     int                  `json:"epdg_port"`
	InnerIP4     string               `json:"inner_ip4"`
	InnerIP6     string               `json:"inner_ip6"`
	PCSCFIP      string               `json:"pcscf_ip"`
	MSISDN       string               `json:"msisdn"`
	Registered   bool                 `json:"registered"`
	LastError    string               `json:"last_error"`
	Events       []StatusEvent        `json:"events"`
	ActiveCall   *CallSnapshot        `json:"active_call,omitempty"`
	Entitlement  *EntitlementSnapshot `json:"entitlement,omitempty"`
}

type MessageRecord struct {
	LineID            string  `json:"line_id,omitempty"`
	QueuedAtMS        int64   `json:"push_at_ms,omitempty"`
	ASRStart          int64   `json:"asr_started_at,omitempty"`
	AudioID           string  `json:"audio_id,omitempty"`
	VoiceStatus       string  `json:"voice_status,omitempty"`
	Duration          float64 `json:"duration_sec,omitempty"`
	Codec             string  `json:"codec,omitempty"`
	EndReason         string  `json:"end_reason,omitempty"`
	Transcript        string  `json:"transcript,omitempty"`
	Translation       string  `json:"translation,omitempty"`
	TargetLang        string  `json:"target_lang,omitempty"`
	ID                string  `json:"id"`
	Direction         string  `json:"direction"`
	Kind              string  `json:"kind"`
	Slot              int     `json:"slot"`
	ICCIDMasked       string  `json:"iccid_masked"`
	Channel           string  `json:"channel"`
	Unread            bool    `json:"unread"`
	DeliveryStatus    string  `json:"delivery_status"`
	Parts             int     `json:"parts,omitempty"`
	AckedParts        int     `json:"acked_parts,omitempty"`
	DeliveredParts    int     `json:"delivered_parts,omitempty"`
	DeliveryConfirmed bool    `json:"delivery_confirmed,omitempty"`
	Error             string  `json:"error,omitempty"`
	Peer              string  `json:"peer"`
	Text              string  `json:"text"`
	OTPCode           string  `json:"otp_code"`
	Time              string  `json:"time"`
}

type PushEventRecord struct {
	LineID      string `json:"line_id,omitempty"`
	CreatedAt   int64  `json:"created_at"`
	VoiceID     string `json:"voice_msg_id,omitempty"`
	Category    string `json:"category"`
	Title       string `json:"title"`
	Body        string `json:"body"`
	OTPCode     string `json:"otp_code"`
	Slot        int    `json:"slot"`
	ICCIDMasked string `json:"iccid_masked,omitempty"`
	Sender      string `json:"sender,omitempty"`
	Caller      string `json:"caller,omitempty"`
}

var storeMu sync.Mutex

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	return replaceFile(path, data, perm, nil)
}

func syncInbox(f *os.File) error {
	// Directory sync is supported on the device, but not all test hosts.
	if runtime.GOOS != "linux" {
		if info, err := f.Stat(); err == nil && info.IsDir() {
			return nil
		}
	}
	return f.Sync()
}

// Only the persistent inbox and its migration backup need a durability
// barrier. PID, status and audio live in /run and skip both sync calls.
func replaceFile(path string, data []byte, perm os.FileMode, syncFile func(*os.File) error) error {
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	f, err := os.CreateTemp(dir, ".mu300-ims-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err == nil {
		err = f.Chmod(perm)
	}
	if err == nil && syncFile != nil {
		err = syncFile(f)
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(f.Name(), path); err != nil || syncFile == nil {
		return err
	}
	d, err := os.Open(dir)
	if err == nil {
		err = syncFile(d)
		d.Close()
	}
	if err != nil {
		// The row is already visible. Returning failure would discard its
		// notification ID and allow a second delivery during recovery.
		log.Print("消息文件已替换，目录同步失败，断电后请核对记录")
	}
	return nil
}

func atomicWriteJSON(path string, v any, perm os.FileMode, syncFile func(*os.File) error) error {
	raw, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	return replaceFile(path, raw, perm, syncFile)
}

func maskICCID(iccid string) string {
	clean := strings.ToUpper(reNonHex.ReplaceAllString(strings.TrimSpace(iccid), ""))
	if len(clean) >= 12 {
		return clean[:6] + "••••••" + clean[len(clean)-4:]
	}
	return clean
}

func extractOTPCode(text string) string {
	s := strings.TrimSpace(text)
	if s == "" || !reOTPGate.MatchString(s) {
		return ""
	}
	for _, pat := range reOTPPatterns {
		m := pat.FindStringSubmatch(s)
		if len(m) >= 2 {
			cand := strings.TrimSpace(m[1])
			if cand != "" && reHasDigit.MatchString(cand) {
				return cand
			}
		}
	}
	return ""
}

// Keep the original fields, including Python-only audio and translation metadata.
func readMessageStore(path string, writing bool) (map[string]json.RawMessage, []json.RawMessage, error) {
	doc := make(map[string]json.RawMessage)
	raw, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return doc, nil, nil
	}
	if err != nil {
		return nil, nil, err
	}
	rows := bytes.TrimSpace(raw)
	if len(rows) > 0 && rows[0] == '{' {
		if err := json.Unmarshal(rows, &doc); err != nil {
			return nil, nil, err
		}
		rows = bytes.TrimSpace(doc["items"])
	}
	if v, ok := doc["version"]; ok && string(v) != "1" {
		return nil, nil, fmt.Errorf("unsupported message store version")
	}
	var items []json.RawMessage
	if len(rows) == 0 || rows[0] != '[' || json.Unmarshal(rows, &items) != nil {
		return nil, nil, fmt.Errorf("invalid message store")
	}
	for _, item := range items {
		if len(item) == 0 || item[0] != '{' {
			return nil, nil, fmt.Errorf("invalid message record")
		}
	}
	if writing && doc["version"] == nil {
		backup := path + ".pre-v1"
		if _, err := os.Stat(backup); os.IsNotExist(err) {
			if err := replaceFile(backup, raw, 0o600, syncInbox); err != nil {
				return nil, nil, err
			}
		} else if err != nil {
			return nil, nil, err
		}
	}
	return doc, items, nil
}

func loadMessages(path string) []MessageRecord {
	_, rows, err := readMessageStore(path, false)
	if err != nil {
		return nil
	}
	items := make([]MessageRecord, 0, len(rows))
	for _, row := range rows {
		var item MessageRecord
		if err := json.Unmarshal(row, &item); err == nil {
			items = append(items, item)
		}
	}
	return items
}

func newMessageID(direction string) string {
	return fmt.Sprintf("%s-%d-%s", direction, time.Now().UnixMilli(), randomHex(8))
}

func appendMessage(path string, rec MessageRecord) error {
	if rec.Time == "" {
		rec.Time = time.Now().Format("2006-01-02 15:04:05")
	}
	if rec.ID == "" {
		rec.ID = newMessageID(rec.Direction)
	}
	if rec.Channel == "" {
		rec.Channel = "vowifi"
	}
	return editInbox(path, func(items []json.RawMessage) ([]json.RawMessage, error) {
		row, err := json.Marshal(rec)
		if err != nil {
			return nil, err
		}
		items = append([]json.RawMessage{row}, items...)
		if len(items) > maxMessagesStore {
			items = items[:maxMessagesStore]
		}
		return items, nil
	})
}

func editInbox(path string, edit func([]json.RawMessage) ([]json.RawMessage, error)) error {
	storeMu.Lock()
	defer storeMu.Unlock()

	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := lockMessageFile(lock.Fd()); err != nil {
		return err
	}
	doc, items, err := readMessageStore(path, true)
	if err != nil {
		return err
	}
	items, err = edit(items)
	if err != nil {
		return err
	}
	doc["version"] = json.RawMessage("1")
	doc["items"], err = json.Marshal(items)
	if err != nil {
		return err
	}
	return atomicWriteJSON(path, doc, 0o600, syncInbox)
}

// This private local spool is independent of the startup push settings.
// The panel checks current per-event permissions before actual delivery.
func appendEventJSONL(path string, ev PushEventRecord) error {
	if strings.TrimSpace(path) == "" {
		return nil
	}
	storeMu.Lock()
	defer storeMu.Unlock()

	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	ev.CreatedAt = time.Now().Unix()
	raw, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	// Serialize append against the UI's atomic rename to .draining. A
	// descriptor opened just before rotation must never outlive the handoff.
	lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := lockMessageFile(lock.Fd()); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.Write(raw)
	return err
}

func randomHex(nBytes int) string {
	buf := make([]byte, nBytes)
	if _, err := rand.Read(buf); err != nil {
		return "0000"
	}
	return hex.EncodeToString(buf)
}
