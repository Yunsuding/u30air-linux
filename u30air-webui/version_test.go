package main

import (
	"regexp"
	"testing"
)

func TestPanelVersion(t *testing.T) {
	re := regexp.MustCompile(`^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$`)
	if !re.MatchString(panelVersion) {
		t.Fatalf("invalid panelVersion %q", panelVersion)
	}
	if commands["version"] == nil || commands["--version"] == nil || commands["-v"] == nil {
		t.Fatalf("version CLI commands not registered")
	}
	if rc := versionCLI(nil); rc != 0 {
		t.Fatalf("versionCLI(nil) = %d, want 0", rc)
	}
	if rc := versionCLI([]string{"--json"}); rc != 0 {
		t.Fatalf("versionCLI(--json) = %d, want 0", rc)
	}
}
