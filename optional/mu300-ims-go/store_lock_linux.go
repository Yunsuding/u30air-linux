//go:build linux

package main

import "syscall"

// Python locks the same sibling file. Closing the descriptor releases the lock.
func lockMessageFile(fd uintptr) error {
	return syscall.Flock(int(fd), syscall.LOCK_EX)
}
