//go:build !linux

package main

import (
	"net"
	"os"
)

func vpnFlock(*os.File) error { return nil }
func vpnMark(*net.Dialer)     {}
