//go:build !windows

package main

import (
	"os"
	"os/exec"
)

// Use the same POSIX shell as the installer. A simple character device
// check would allow /dev/null and other non-terminal devices.
func nvConsole(in, out, errOut *os.File) bool {
	cmd := exec.Command("/bin/sh", "-c", "test -t 0 && test -t 1 && test -t 2")
	cmd.Stdin, cmd.Stdout, cmd.Stderr = in, out, errOut
	cmd.Env = []string{"PATH=/bin:/usr/bin"}
	return cmd.Run() == nil
}
