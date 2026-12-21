package main

import (
	"encoding/json"
	"fmt"
	"os"
)

const panelVersion = "1.1.0"
const panelAPILevel = 1

func init() {
	registerCLI("version", versionCLI)
	registerCLI("--version", versionCLI)
	registerCLI("-v", versionCLI)
}

func versionCLI(args []string) int {
	for _, a := range args {
		if a == "--json" || a == "-json" {
			_ = json.NewEncoder(os.Stdout).Encode(M{"ok": 1, "name": "u30air-panel", "version": panelVersion})
			return 0
		}
	}
	fmt.Printf("u30air-panel v%s\n", panelVersion)
	return 0
}
