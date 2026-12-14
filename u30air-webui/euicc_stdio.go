package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"io"
	"slices"
	"strings"
)

type euExchange func(context.Context, string, []string, M) (M, error)

// One lpac v2.3.0 command, driven synchronously by os/exec's stdout writer.
// driver/http/stdio.c sends one JSON line, then waits for a line on stdin.
type euStdio struct {
	ctx          context.Context
	in           io.WriteCloser
	args         []string
	proxy        string
	exchange     euExchange
	download     bool
	packageStage bool
	failed       bool
	canceled     bool
	count        int
	receipts     map[[32]byte]bool
}

// EOF makes lpac fail the exchange and lets it finish local card cleanup.
// Even if the child attempts cancelSession afterwards, send no more traffic.
func (s *euStdio) abort() {
	s.failed = true
	_ = s.in.Close()
}

var euDownloadSteps = [...]string{"initiateAuthentication", "authenticateClient", "getBoundProfilePackage"}

func (s *euStdio) complete() bool {
	return !s.failed && !s.canceled && s.count > 0 && (!s.download || s.count == len(euDownloadSteps))
}

// Validate command ordering here. The HTTPS client separately verifies the
// destination, headers and encoded body before any bytes leave the process.
func (s *euStdio) accept(payload M) bool {
	url, _ := payload["url"].(string)
	if s.failed || s.canceled || s.ctx.Err() != nil {
		return false
	}
	if s.download {
		if s.count > 0 && strings.HasSuffix(url, euES9Path+"cancelSession") {
			s.canceled = true // Native cleanup after an eUICC/SM-DP+ refusal.
			return true
		}
		if s.count < len(euDownloadSteps) && strings.HasSuffix(url, euES9Path+euDownloadSteps[s.count]) {
			if strings.HasSuffix(url, euES9Path+"getBoundProfilePackage") {
				s.packageStage = true
			}
			return true
		}
		return false
	}
	if !strings.HasSuffix(url, euES9Path+"handleNotification") || s.count > 0 && !slices.Contains(s.args, "-a") {
		return false
	}
	tx, _ := payload["tx"].(string)
	id := sha256.Sum256([]byte(strings.ToLower(tx)))
	if tx == "" || s.receipts[id] {
		return false
	}
	if s.receipts == nil {
		s.receipts = make(map[[32]byte]bool)
	}
	s.receipts[id] = true
	return true
}

func (s *euStdio) respond(payload M) {
	if !s.accept(payload) {
		s.abort()
		return
	}
	exchange := s.exchange
	if exchange == nil {
		exchange = euHTTPExchange
	}
	reply, err := exchange(s.ctx, s.proxy, s.args, payload)
	if err != nil || s.ctx.Err() != nil || reply == nil {
		s.abort()
		return
	}
	if err := json.NewEncoder(s.in).Encode(M{"type": "http", "payload": reply}); err != nil {
		s.abort()
		return
	}
	s.count++
}
