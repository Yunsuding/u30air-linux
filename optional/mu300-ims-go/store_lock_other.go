//go:build !linux

package main

// Non-device builds use the process-wide storeMu.
func lockMessageFile(_ uintptr) error { return nil }
