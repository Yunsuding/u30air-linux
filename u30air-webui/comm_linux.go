//go:build linux

package main

import (
	"os"
	"syscall"
)

func commLock(f *os.File) error { return syscall.Flock(int(f.Fd()), syscall.LOCK_EX) }
func voExec() error             { return syscall.Exec(voEngine, []string{voEngine, "run"}, os.Environ()) }
