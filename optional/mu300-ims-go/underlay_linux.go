//go:build linux

package main

import (
	"syscall"
)

func directSocketControl(_, _ string, c syscall.RawConn) error {
	var sockErr error
	if err := c.Control(func(fd uintptr) {
		sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_MARK, soMarkDirectValue)
	}); err != nil {
		return err
	}
	return sockErr
}
