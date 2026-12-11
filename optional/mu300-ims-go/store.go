package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	maxMessagesStore = 200
	maxLogEvents     = 40
)

var (
	reNonDigits = regexp.MustCompile(`[^0-9]`)
	reNonHex    = regexp.MustCompile(`[^0-9A-Fa-f]`)
	reOTPPatterns = []*regexp.Regexp{
		regexp.MustCompile(`(?i)\b(?:OTP|code|passcode|pin|verification(?:\s+code)?)\b(?:\s+for\s+[^:.\n]{1,40})?\s*(?:is|=|:|：)\s*['"]?([A-Za-z0-9]{4,10})['"]?`),
		regexp.MustCompile(`(?:验证码|动态码|校验码|安全码|一次性密码)\s*(?:是|为|:|：|【|\[)?\s*['"]?([A-Za-z0-9]{4,10})['"]?`),
		regexp.MustCompile(`(?i)(?:^|[\s:：(\['"])([A-Z]{1,4}\d[A-Z0-9]{2,6}|\d[A-Z0-9]{3,7})(?:['"\s.,!?)\]]|$)`),
		regexp.MustCompile(`(?:^|[^0-9])(\d{4,8})(?:[^0-9]|$)`),
	}
	reHasDigit = regexp.MustCompile(`\d`)
	tmpSeq     atomic.Uint64
)

type StatusEvent struct {
	Time  string `json:"time"`
	Level string `json:"level"`
	Msg   string `json:"msg"`
}

type CallSnapshot struct {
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
	ID             string `json:"id"`
	Direction      string `json:"direction"`
	Kind           string `json:"kind"`
	Slot           int    `json:"slot"`
	ICCIDMasked    string `json:"iccid_masked"`
	Channel        string `json:"channel"`
	Unread         bool   `json:"unread"`
	DeliveryStatus string `json:"delivery_status"`
	Error          string `json:"error,omitempty"`
	Peer           string `json:"peer"`
	Text           string `json:"text"`
	OTPCode        string `json:"otp_code"`
	Time           string `json:"time"`
}

type PushEventRecord struct {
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
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	seq := tmpSeq.Add(1)
	tmp := fmt.Sprintf("%s.tmp.%d.%d", path, os.Getpid(), seq)
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	_ = os.Chmod(tmp, perm)
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func atomicWriteJSON(path string, v any, perm os.FileMode) error {
	raw, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	return atomicWriteFile(path, raw, perm)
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
	if s == "" {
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

func loadMessages(path string) []MessageRecord {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var items []MessageRecord
	if err := json.Unmarshal(raw, &items); err != nil {
		return nil
	}
	return items
}

func appendMessage(path string, rec MessageRecord) error {
	storeMu.Lock()
	defer storeMu.Unlock()

	if rec.Time == "" {
		rec.Time = time.Now().Format("2006-01-02 15:04:05")
	}
	if rec.ID == "" {
		rec.ID = fmt.Sprintf("%s-%d-%s", rec.Direction, time.Now().UnixMilli(), randomHex(3))
	}
	if rec.Channel == "" {
		rec.Channel = "vowifi"
	}
	items := loadMessages(path)
	out := make([]MessageRecord, 0, min(maxMessagesStore, len(items)+1))
	out = append(out, rec)
	out = append(out, items...)
	if len(out) > maxMessagesStore {
		out = out[:maxMessagesStore]
	}
	return atomicWriteJSON(path, out, 0o600)
}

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
	raw, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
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
