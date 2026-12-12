//go:build !linux

package main

import (
	"errors"
	"os"
)

func commLock(f *os.File) error { return nil }
func voExec() error             { return errors.New("通信服务需要 Linux") }
