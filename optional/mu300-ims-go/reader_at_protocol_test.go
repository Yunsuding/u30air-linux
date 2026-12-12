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
