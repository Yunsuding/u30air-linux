package main

import (
	"errors"
	"fmt"
	"os"
	"regexp"
	"testing"
)

func TestATAnswerNames(t *testing.T) {
	// The vendor FIFO drops the entire request unless the suffix is numeric.
	want := regexp.MustCompile(fmt.Sprintf(`^answer\.%d[0-9]{20}$`, os.Getpid()))
	names := make(map[string]bool)
	for range 128 {
		name := nextATAnswerName()
		if !want.MatchString(name) || names[name] {
			t.Fatalf("invalid or reused AT answer name: %q", name)
		}
		names[name] = true
	}
}

func TestActiveSIMSlot(t *testing.T) {
	for _, tc := range []struct {
		out  string
		err  error
		want int
	}{
		{"0\n", nil, 1}, {"1\r\n", nil, 2},
		{"2", nil, 0}, {"", nil, 0}, {"SIM 1", nil, 0}, {"0\n1", nil, 0},
		{"0", errors.New("command failed"), 0},
	} {
		if got := parseActiveSIMSlot([]byte(tc.out), tc.err); got != tc.want {
			t.Errorf("parseActiveSIMSlot(%q, %v) = %d, want %d", tc.out, tc.err, got, tc.want)
		}
	}
	for _, slot := range []int{1, 2} {
		if checkATSlot(slot, 0, false) == nil || checkATSlot(slot, 0, true) == nil ||
			checkATSlot(0, slot, false) == nil || checkATSlot(slot, slot, false) == nil {
			t.Errorf("allowed unknown or active SIM %d", slot)
		}
		if checkATSlot(slot, 3-slot, false) != nil || checkATSlot(slot, slot, true) != nil {
			t.Errorf("blocked standby SIM %d or IMEI fallback", slot)
		}
	}
}

func TestEFDirRecordLength(t *testing.T) {
	for _, tc := range []struct {
		sw1, sw2 int
		err      error
		want     string
	}{
		{0x90, 0, nil, "[64]"},
		{0x67, 0, nil, "[64 0]"},
		{0x6C, 36, nil, "[64 36]"},
		{0x6A, 0x83, nil, "[64]"},
		{0x67, 0, errors.New("transport"), "[64]"},
	} {
		var sizes []int
		data, sw1, _, err := readEFDirRecord(func(size int) ([]byte, int, int, error) {
			sizes = append(sizes, size)
			if len(sizes) == 1 {
				return nil, tc.sw1, tc.sw2, tc.err
			}
			return make([]byte, 36), 0x90, 0, nil
		})
		if fmt.Sprint(sizes) != tc.want || err != tc.err || (len(sizes) == 2 && (len(data) != 36 || sw1 != 0x90)) {
			t.Errorf("EF_DIR %02x%02x: sizes %v, data %d, result %02x, error %v", tc.sw1, tc.sw2, sizes, len(data), sw1, err)
		}
	}
}
