//go:build !linux

package main

import (
	"syscall"
)

func directSocketControl(_, _ string, _ syscall.RawConn) error {
	return nil
}
