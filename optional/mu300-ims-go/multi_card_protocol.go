package main

import (
	"bytes"
	"context"
	"encoding/asn1"
	"encoding/hex"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/damonto/wwan-go/sim/simfile"
)

const (
	isdRAID       = "A0000005591010FFFFFFFF8900000100"
	isdRAIDPrefix = "A0000005591010"
	// GSMA SGP.22 ES10c. Fetch only fields used by the selector.
	profileGetEID  = "\xBF\x3E\x03\x5C\x01\x5A"
	profileGetList = "\xBF\x2D\x08\x5C\x06\x5A\x4F\x9F\x70\x95\x99"
)

var isdRFallbackAIDs = []string{
	isdRAID,
	"A0000005591010FFFFFFFF8900050500",
}

func normalizeProfileID(id string) string {
	if !validProfileID(id) {
		return ""
	}
	return strings.TrimRight(id, "F")
}

func decodeProfileID(data []byte) string {
	var id simfile.ICCID
	if len(data) != 10 || id.UnmarshalBinary(data) != nil {
		return ""
	}
	return normalizeProfileID(id.String())
}

// Only one form of mutation: EnableProfile by full ICCID.
// No reset, disable, deletion, download, notification or alternate request.
func profileEnableRequest(id string) ([]byte, error) {
	return profileEnableRequestWithRefresh(id, true)
}

func profileEnableRequestWithRefresh(id string, refresh bool) ([]byte, error) {
	norm := normalizeProfileID(id)
	if norm == "" {
		return nil, errProfileGuard
	}
	for len(norm) < 20 {
		norm += "F"
	}
	bcd, err := simfile.ICCID(norm).MarshalBinary()
	if err != nil || len(bcd) != 10 {
		return nil, errProfileGuard
	}
	flag := byte(0x00)
	if refresh {
		flag = 0xFF
	}
	data := append([]byte{0xBF, 0x31, 0x11, 0xA0, 0x0C, 0x5A, 0x0A}, bcd...)
	return append(data, 0x81, 0x01, flag), nil
}

func parseProfileEnableReply(raw []byte) (int, error) {
	v, err := profileValue(raw, "\xBF\x31")
	if err != nil {
		return 0, errProfileUncertain
	}
	var (
		found bool
		code  int
	)
	for len(v) > 0 {
		var field asn1.RawValue
		v, err = asn1.Unmarshal(v, &field)
		if err != nil {
			return 0, errProfileUncertain
		}
		if len(field.FullBytes) == 0 || field.FullBytes[0] != 0x80 || found {
			return 0, errProfileUncertain
		}
		if len(field.Bytes) == 0 || len(field.Bytes) > 4 {
			return 0, errProfileUncertain
		}
		for _, b := range field.Bytes {
			code = (code << 8) | int(b)
		}
		found = true
	}
	if !found {
		return 0, errProfileUncertain
	}
	return code, nil
}

func profileValue(raw []byte, tag string) ([]byte, error) {
	var v asn1.RawValue
	rest, err := asn1.Unmarshal(raw, &v)
	if err != nil || len(rest) != 0 || !bytes.HasPrefix(v.FullBytes, []byte(tag)) {
		return nil, errProfileGuard
	}
	return v.Bytes, nil
}

func parseProfileEID(raw []byte) (string, error) {
	v, err := profileValue(raw, "\xBF\x3E")
	if err != nil {
		return "", err
	}
	eid, err := profileValue(v, "\x5A")
	if err != nil || len(eid) != 16 || strings.Trim(hex.EncodeToString(eid), "0123456789") != "" {
		return "", errProfileGuard
	}
	return string(eid), nil
}

func parseProfileList(raw []byte) (profileInventory, error) {
	view := profileInventory{selectable: make(map[string]string)}
	v, err := profileValue(raw, "\xBF\x2D")
	if err != nil {
		return view, err
	}
	rows, err := profileValue(v, "\xA0")
	if err != nil {
		return view, err
	}
	ids, aids := make(map[string]bool), make(map[string]bool)
	for len(rows) > 0 {
		var row asn1.RawValue
		rows, err = asn1.Unmarshal(rows, &row)
		if err != nil || row.FullBytes[0] != 0xE3 {
			return view, errProfileGuard
		}
		fields := make(map[byte][]byte)
		for tail := row.Bytes; len(tail) > 0; {
			var field asn1.RawValue
			tail, err = asn1.Unmarshal(tail, &field)
			if err != nil {
				return view, errProfileGuard
			}
			tag := field.FullBytes[0]
			if _, exists := fields[tag]; exists {
				return view, errProfileGuard
			}
			switch tag {
			case 0x5A, 0x4F, 0x95, 0x99:
			case 0x9F:
				if field.Tag != 0x70 {
					return view, errProfileGuard
				}
			default:
				return view, errProfileGuard
			}
			fields[tag] = field.Bytes
		}
		id, aid := decodeProfileID(fields[0x5A]), string(fields[0x4F])
		state, class := fields[0x9F], fields[0x95]
		if id == "" || len(aid) != 16 || ids[id] || aids[aid] || len(state) != 1 || state[0] > 1 || len(class) != 1 || class[0] > 2 {
			return view, errProfileGuard
		}
		ids[id], aids[aid] = true, true
		if state[0] == 1 {
			if view.enabled != "" {
				return view, errProfileGuard
			}
			view.enabled = id
		}
		// PPR1 forbids disabling the profile. Do not select a test,
		// provisioning or non-switchable subscription, even as first line.
		if ppr, ok := fields[0x99]; ok {
			if len(ppr) == 0 || ppr[0] > 7 || (len(ppr) == 1 && ppr[0] != 0) {
				return view, errProfileGuard
			}
			// SGP.22 v2.2.2 section 2.8.1.1: only update control and PPR2
			// (deletion forbidden) are safe here. Unknown bits fail closed.
			if len(ppr) > 1 && (ppr[len(ppr)-1]&byte((1<<ppr[0])-1) != 0 ||
				ppr[1]&^0xA0 != 0 || len(bytes.Trim(ppr[2:], "\x00")) != 0) {
				continue
			}
		}
		if class[0] == 2 {
			view.selectable[id] = aid
		}
	}
	if view.enabled == "" {
		return view, errProfileGuard
	}
	return view, nil
}

var profileCCHO = regexp.MustCompile(`(?m)^(?:\+CCHO:[ \t]*)?([1-9][0-9]*)[ \t]*$`)

func parseProfileChannel(out string) (int, error) {
	m := profileCCHO.FindAllStringSubmatch(out, 2)
	if len(m) != 1 || strings.Contains(out, "ERROR") {
		return -1, errProfileGuard
	}
	ch, err := strconv.Atoi(m[0][1])
	if err != nil || ch < 1 || ch > 19 {
		return -1, errProfileGuard
	}
	return ch, nil
}

var profileCGLA = regexp.MustCompile(`(?m)^\+CGLA:\s*([0-9]+)\s*,\s*"?([A-Fa-f0-9]+)"?[ \t]*$`)

// STORE DATA uses a proprietary CLA. GET RESPONSE uses the interindustry
// CLA for the same logical channel. Only GET RESPONSE may follow 61xx.
func profileStore(ctx context.Context, ch int, data []byte, send func(context.Context, string, int) (string, error)) ([]byte, error) {
	if ch < 1 || ch > 19 || len(data) == 0 || len(data) > 255 {
		return nil, errProfileGuard
	}
	cla := byte(ch)
	if ch >= 4 {
		cla = 0x40 | byte(ch-4)
	}
	frame := append([]byte{0x80 | cla, 0xE2, 0x91, 0, byte(len(data))}, data...)
	frame = append(frame, 0)
	var result []byte
	for range 32 {
		cmd := fmt.Sprintf(`AT+CGLA=%d,%d,"%X"`, ch, 2*len(frame), frame)
		out, err := send(ctx, cmd, 10)
		if err != nil {
			return nil, errProfileGuard
		}
		match := profileCGLA.FindAllStringSubmatch(out, 2)
		if len(match) != 1 || strings.Contains(out, "ERROR") {
			return nil, errProfileGuard
		}
		n, err := strconv.Atoi(match[0][1])
		if err != nil || n != len(match[0][2]) || n > 516 {
			return nil, errProfileGuard
		}
		reply, err := hex.DecodeString(match[0][2])
		if err != nil || len(reply) < 2 {
			return nil, errProfileGuard
		}
		sw1, sw2 := reply[len(reply)-2], reply[len(reply)-1]
		result = append(result, reply[:len(reply)-2]...)
		if sw1 == 0x61 {
			frame = []byte{cla, 0xC0, 0, 0, sw2}
			continue
		}
		if (sw1 == 0x90 && sw2 == 0) || sw1 == 0x91 {
			return result, nil
		}
		return nil, errProfileGuard
	}
	return nil, errProfileGuard
}
