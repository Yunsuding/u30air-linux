//go:build !linux

package main

import (
	"context"
	"errors"
)

func (m *DaemonManager) startCtlSocket(_ context.Context) (func(), error) {
	return nil, errors.New("unix control socket is only supported on Linux")
}
