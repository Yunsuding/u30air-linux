//go:build !linux

package main

import (
	"context"
	"errors"

	simcard "github.com/damonto/wwan-go/sim/card"
)

var errATUnsupported = errors.New("AT FIFO SIM reader is only supported on Linux")

type atFifoReader struct {
	expectedICCID string
	selector      *profileSelector
}

var _ simcard.Reader = (*atFifoReader)(nil)

func newATFIFOReader(_ int) *atFifoReader { return &atFifoReader{} }

func activeSimSlotNum() int { return 1 }

func (r *atFifoReader) ReadIMEI(_ context.Context) (string, error) { return "", errATUnsupported }

func (r *atFifoReader) ListApplications(_ context.Context) ([]simcard.Application, error) {
	return nil, errATUnsupported
}

func (r *atFifoReader) FileAttributes(_ context.Context, _ simcard.FileRef) (simcard.FileAttributes, error) {
	return simcard.FileAttributes{}, errATUnsupported
}

func (r *atFifoReader) ReadTransparent(_ context.Context, _ simcard.TransparentRead) ([]byte, error) {
	return nil, errATUnsupported
}

func (r *atFifoReader) ReadRecord(_ context.Context, _ simcard.RecordRead) ([]byte, error) {
	return nil, errATUnsupported
}

func (r *atFifoReader) Authenticate3G(_ context.Context, _ simcard.AuthenticateRequest) ([]byte, error) {
	return nil, errATUnsupported
}

func (r *atFifoReader) SMSPPDownload(_ context.Context, _ simcard.SMSPPDownloadRequest) (simcard.SMSPPDownloadResponse, error) {
	return simcard.SMSPPDownloadResponse{}, errATUnsupported
}

func (r *atFifoReader) Close() error { return nil }

func (r *atFifoReader) profileSlotReady() bool { return false }
