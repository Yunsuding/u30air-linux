package main

import (
	"regexp"
	"testing"
)

func TestCtlVersion(t *testing.T) {
	re := regexp.MustCompile(`^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$`)
	if !re.MatchString(ctlVersion) {
		t.Fatalf("invalid ctlVersion %q", ctlVersion)
	}
}
