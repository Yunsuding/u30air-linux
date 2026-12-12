package main

import (
	"net"
	"os"
	"syscall"
)

func vpnFlock(f *os.File) error { return syscall.Flock(int(f.Fd()), syscall.LOCK_EX) }
func vpnMark(d *net.Dialer) {
	d.Control = func(_, _ string, c syscall.RawConn) error {
		var markErr error
		if err := c.Control(func(fd uintptr) { markErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_MARK, 0x2d0) }); err != nil {
			return err
		}
		return markErr
	}
}
