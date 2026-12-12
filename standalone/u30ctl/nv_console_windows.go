package main

import (
	"os"
	"syscall"
)

// A character device alone could also be NUL. Require real console handles.
func nvConsole(in, out, errOut *os.File) bool {
	var mode uint32
	for _, f := range []*os.File{in, out, errOut} {
		if syscall.GetConsoleMode(syscall.Handle(f.Fd()), &mode) != nil {
			return false
		}
	}
	return true
}
