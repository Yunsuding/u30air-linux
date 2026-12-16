package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	simcard "github.com/damonto/wwan-go/sim/card"
	"github.com/damonto/wwan-go/sim/simfile"
)

type deadlineSIMReader struct {
	stubSIMReader
	deadline time.Time
}

func (r *deadlineSIMReader) ListApplications(ctx context.Context) ([]simcard.Application, error) {
	r.deadline, _ = ctx.Deadline()
	return nil, errors.New("stop after deadline check")
}

func TestSessionPreparationDeadline(t *testing.T) {
	r := &deadlineSIMReader{}
	m := &DaemonManager{}
	start := time.Now()
	if err := m.prepareSessionConfig(context.Background(), r); err == nil || !r.deadline.After(start) || r.deadline.After(start.Add(time.Minute)) {
		t.Fatalf("SIM preparation deadline = %v, err=%v", r.deadline, err)
	}
}

func TestAPDUBounds(t *testing.T) {
	for _, tc := range []struct {
		name, reply string
		maxCalls    int
	}{
		{"wrong_Le", "6C01", 3},
		{"empty_chain", "6100", 32},
		{"cumulative_size", strings.Repeat("AA", 256) + "6100", 17},
		{"large_final", strings.Repeat("AA", 4097) + "9000", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			send := func(context.Context, string, int) (string, error) {
				calls++
				if calls > tc.maxCalls {
					t.Fatalf("sent %d commands, limit %d", calls, tc.maxCalls)
				}
				return fmt.Sprintf("+CGLA: %d,%s", len(tc.reply), tc.reply), nil
			}
			body, _, err := txAPDU(t.Context(), 1, 0, 0xB0, 0, 0, nil, 8, send)
			if err == nil || len(body) != 0 {
				t.Fatalf("returned %d bytes, err=%v", len(body), err)
			}
		})
	}
}

func TestAPDUCorrectLeAndContinue(t *testing.T) {
	steps := []struct{ frame, reply string }{{"01B0000008", "6C02"}, {"01B0000002", "AB6101"}, {"01C0000001", "CD9000"}}
	send := func(_ context.Context, cmd string, _ int) (string, error) {
		if len(steps) == 0 || cmd != fmt.Sprintf(`AT+CGLA=1,10,"%s"`, steps[0].frame) {
			t.Fatalf("unexpected command %s", cmd)
		}
		reply := steps[0].reply
		steps = steps[1:]
		return fmt.Sprintf("+CGLA: %d,%s", len(reply), reply), nil
	}
	body, sw, err := txAPDU(t.Context(), 1, 0, 0xB0, 0, 0, nil, 8, send)
	if err != nil || sw != 0x9000 || !bytes.Equal(body, []byte{0xAB, 0xCD}) || len(steps) != 0 {
		t.Fatalf("result %x, %04x, %v", body, sw, err)
	}
}

func TestATAnswerNames(t *testing.T) {
	// The vendor FIFO drops the entire request unless the suffix is numeric.
	want := regexp.MustCompile(fmt.Sprintf(`^answer\.%d[0-9]{20}$`, os.Getpid()))
	names := make(map[string]bool)
	for range 128 {
		name := nextATAnswerName()
		if !want.MatchString(name) || names[name] {
			t.Fatalf("invalid or reused AT answer name: %q", name)
		}
		names[name] = true
	}
}

func TestActiveSIMSlot(t *testing.T) {
	for _, tc := range []struct {
		out  string
		err  error
		want int
	}{
		{"0\n", nil, 1}, {"1\r\n", nil, 2},
		{"2", nil, 0}, {"", nil, 0}, {"SIM 1", nil, 0}, {"0\n1", nil, 0},
		{"0", errors.New("command failed"), 0},
	} {
		if got := parseActiveSIMSlot([]byte(tc.out), tc.err); got != tc.want {
			t.Errorf("parseActiveSIMSlot(%q, %v) = %d, want %d", tc.out, tc.err, got, tc.want)
		}
	}
	for _, slot := range []int{1, 2} {
		if checkATSlot(slot, 0, false) == nil || checkATSlot(slot, 0, true) == nil ||
			checkATSlot(0, slot, false) == nil || checkATSlot(slot, slot, false) == nil {
			t.Errorf("allowed unknown or active SIM %d", slot)
		}
		if checkATSlot(slot, 3-slot, false) != nil || checkATSlot(slot, slot, true) != nil {
			t.Errorf("blocked standby SIM %d or IMEI fallback", slot)
		}
	}
}

func TestEFDirRecordLength(t *testing.T) {
	for _, tc := range []struct {
		sw1, sw2 int
		err      error
		want     string
	}{
		{0x90, 0, nil, "[64]"},
		{0x67, 0, nil, "[64 0]"},
		{0x6C, 36, nil, "[64 36]"},
		{0x6A, 0x83, nil, "[64]"},
		{0x67, 0, errors.New("transport"), "[64]"},
	} {
		var sizes []int
		data, sw1, _, err := readEFDirRecord(func(size int) ([]byte, int, int, error) {
			sizes = append(sizes, size)
			if len(sizes) == 1 {
				return nil, tc.sw1, tc.sw2, tc.err
			}
			return make([]byte, 36), 0x90, 0, nil
		})
		if fmt.Sprint(sizes) != tc.want || err != tc.err || (len(sizes) == 2 && (len(data) != 36 || sw1 != 0x90)) {
			t.Errorf("EF_DIR %02x%02x: sizes %v, data %d, result %02x, error %v", tc.sw1, tc.sw2, sizes, len(data), sw1, err)
		}
	}
}

func TestActiveSIMSlotNumAtFiles(t *testing.T) {
	root := t.TempDir()
	_ = os.MkdirAll(filepath.Join(root, "run", "mu300"), 0700)
	fallbackCalls := 0
	fb := func() int { fallbackCalls++; return 2 }

	// Falls back when no runtime file exists.
	if got := activeSimSlotNumAt(root, fb); got != 2 || fallbackCalls != 1 {
		t.Fatalf("expected fallback 2, got %d calls=%d", got, fallbackCalls)
	}
	// Reads /run/mu300/sim-slot without spawning fallback.
	_ = os.WriteFile(filepath.Join(root, "run", "mu300", "sim-slot"), []byte("0\n"), 0600)
	if got := activeSimSlotNumAt(root, fb); got != 1 || fallbackCalls != 1 {
		t.Fatalf("expected slot 1 without fallback, got %d calls=%d", got, fallbackCalls)
	}
	// Prefers /run/mu300/sim-active over /run/mu300/sim-slot.
	_ = os.WriteFile(filepath.Join(root, "run", "mu300", "sim-active"), []byte("1\n"), 0600)
	if got := activeSimSlotNumAt(root, fb); got != 2 || fallbackCalls != 1 {
		t.Fatalf("expected sim-active slot 2, got %d calls=%d", got, fallbackCalls)
	}
	// Switching or unknown markers force slot 0.
	_ = os.WriteFile(filepath.Join(root, "run", "mu300", "sim-switching"), []byte("1"), 0600)
	if got := activeSimSlotNumAt(root, fb); got != 0 {
		t.Fatalf("expected 0 during sim-switching, got %d", got)
	}
	_ = os.Remove(filepath.Join(root, "run", "mu300", "sim-switching"))
	_ = os.WriteFile(filepath.Join(root, "run", "mu300", "sim-active-unknown"), []byte("1"), 0600)
	if got := activeSimSlotNumAt(root, fb); got != 0 {
		t.Fatalf("expected 0 during sim-active-unknown, got %d", got)
	}

	// 18-digit ICCID matches FF-padded EF_ICCID bytes.
	bcd, _ := simfile.ICCID("894450123456789012FF").MarshalBinary()
	if !matchesICCID("894450123456789012", bcd) {
		t.Fatalf("expected 18-digit matchesICCID with FF padding")
	}
}

type stubSIMReader struct {
	mu         sync.Mutex
	apps       []simcard.Application
	iccidBytes []byte
	imsiBytes  []byte
	adBytes    []byte
	authErr    error
	delay      time.Duration
	listCalls  int
	attrCalls  int
	transCalls int
	recCalls   int
	authCalls  int
	smsppCalls int
}

func (s *stubSIMReader) ListApplications(context.Context) ([]simcard.Application, error) {
	if s.delay > 0 {
		time.Sleep(s.delay)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.listCalls++
	return s.apps, nil
}
func (s *stubSIMReader) FileAttributes(_ context.Context, file simcard.FileRef) (simcard.FileAttributes, error) {
	if s.delay > 0 {
		time.Sleep(s.delay)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.attrCalls++
	if len(s.imsiBytes) > 0 || len(s.adBytes) > 0 {
		switch {
		case isEFICCIDRef(file):
			return simcard.FileAttributes{FileStructure: simfile.StructureTransparent, FileSize: uint16(len(s.iccidBytes))}, nil
		case len(file.Path) == 2 && file.Path[0] == 0x6F && file.Path[1] == 0x07:
			return simcard.FileAttributes{FileStructure: simfile.StructureTransparent, FileSize: uint16(len(s.imsiBytes))}, nil
		case len(file.Path) == 2 && file.Path[0] == 0x6F && file.Path[1] == 0xAD:
			return simcard.FileAttributes{FileStructure: simfile.StructureTransparent, FileSize: uint16(len(s.adBytes))}, nil
		default:
			return simcard.FileAttributes{}, errors.New("optional file absent")
		}
	}
	return simcard.FileAttributes{FileSize: 10}, nil
}
func (s *stubSIMReader) ReadTransparent(_ context.Context, req simcard.TransparentRead) ([]byte, error) {
	if s.delay > 0 {
		time.Sleep(s.delay)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.transCalls++
	if isEFICCIDRef(req.File) {
		return bytes.Clone(s.iccidBytes), nil
	}
	if len(req.File.Path) == 2 && req.File.Path[0] == 0x6F && req.File.Path[1] == 0x07 && len(s.imsiBytes) > 0 {
		return bytes.Clone(s.imsiBytes), nil
	}
	if len(req.File.Path) == 2 && req.File.Path[0] == 0x6F && req.File.Path[1] == 0xAD && len(s.adBytes) > 0 {
		return bytes.Clone(s.adBytes), nil
	}
	if len(s.imsiBytes) > 0 || len(s.adBytes) > 0 {
		return nil, errors.New("optional file absent")
	}
	return []byte{0x01, 0x02}, nil
}
func (s *stubSIMReader) ReadRecord(context.Context, simcard.RecordRead) ([]byte, error) {
	if s.delay > 0 {
		time.Sleep(s.delay)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.recCalls++
	if len(s.imsiBytes) > 0 || len(s.adBytes) > 0 {
		return nil, errors.New("optional record absent")
	}
	return []byte{0x03, 0x04}, nil
}
func (s *stubSIMReader) Authenticate3G(context.Context, simcard.AuthenticateRequest) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.authCalls++
	if s.authErr != nil {
		return nil, s.authErr
	}
	return []byte{0xAA, 0xBB}, nil
}
func (s *stubSIMReader) SMSPPDownload(context.Context, simcard.SMSPPDownloadRequest) (simcard.SMSPPDownloadResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.smsppCalls++
	return simcard.SMSPPDownloadResponse{SW1: 0x90}, nil
}
func (s *stubSIMReader) Close() error { return nil }

func TestStaticSIMIdentityCacheAndAuthPassThrough(t *testing.T) {
	bcdA, _ := simfile.ICCID("894450123456789012FF").MarshalBinary()
	bcdB, _ := simfile.ICCID("894450123456789099FF").MarshalBinary()
	stub := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00}, Label: "USIM"}},
		iccidBytes: bcdA,
	}
	cache := newSIMIdentityCache()
	efIMSI := simcard.FileRef{AID: []byte{0xA0, 0x00}, Path: []byte{0x6F, 0x07}}
	efICCID := simcard.FileRef{Path: []byte{0x2F, 0xE2}}

	// Session 1 populates cache, duplicate read inside same session uses RAM.
	r1 := newCachedSIMReader(stub, cache, 2, nil, nil, false)
	_, _ = r1.ListApplications(t.Context())
	_, _ = r1.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = r1.FileAttributes(t.Context(), efIMSI)
	_, _ = r1.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	_, _ = r1.ReadRecord(t.Context(), simcard.RecordRead{File: efIMSI, Record: 1, Length: 4})
	if stub.listCalls != 1 || stub.attrCalls != 1 || stub.transCalls != 2 || stub.recCalls != 1 {
		t.Fatalf("unexpected initial base calls: %+v", stub)
	}
	_, _ = r1.ListApplications(t.Context())
	_, _ = r1.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = r1.FileAttributes(t.Context(), efIMSI)
	_, _ = r1.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	_, _ = r1.ReadRecord(t.Context(), simcard.RecordRead{File: efIMSI, Record: 1, Length: 4})
	if stub.listCalls != 1 || stub.attrCalls != 1 || stub.transCalls != 2 || stub.recCalls != 1 {
		t.Fatalf("duplicate session reads should be served from cache: %+v", stub)
	}

	// Single-line reconnect verifies live ICCID once (+1 transCalls) and serves everything else from cache.
	r2 := newCachedSIMReader(stub, cache, 2, nil, nil, false)
	_, _ = r2.ListApplications(t.Context())
	_, _ = r2.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = r2.FileAttributes(t.Context(), efIMSI)
	_, _ = r2.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	_, _ = r2.ReadRecord(t.Context(), simcard.RecordRead{File: efIMSI, Record: 1, Length: 4})
	if stub.listCalls != 1 || stub.attrCalls != 1 || stub.transCalls != 3 || stub.recCalls != 1 {
		t.Fatalf("single-line reconnect should only probe live ICCID once: %+v", stub)
	}

	// Multi-line reconnect probes live EF_ICCID once per session (+1 transCalls)
	// while serving ListApplications and all remaining static EFs from cache.
	rMulti := newCachedSIMReader(stub, cache, 2, func() string { return "894450123456789012" }, nil, true)
	_, _ = rMulti.ListApplications(t.Context())
	_, _ = rMulti.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = rMulti.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = rMulti.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub.listCalls != 1 || stub.transCalls != 4 {
		t.Fatalf("multi-line reconnect should only probe EF_ICCID once per session: %+v", stub)
	}

	// Authenticate3G must never be cached.
	_, _ = rMulti.Authenticate3G(t.Context(), simcard.AuthenticateRequest{})
	_, _ = rMulti.Authenticate3G(t.Context(), simcard.AuthenticateRequest{})
	if stub.authCalls != 2 {
		t.Fatalf("expected Authenticate3G to hit base twice, got %d", stub.authCalls)
	}

	// Hot-swapping physical SIM in single-line mode detects new ICCID and caches separately.
	stub.iccidBytes = bcdB
	r3 := newCachedSIMReader(stub, cache, 2, nil, nil, false)
	_, _ = r3.ListApplications(t.Context())
	_, _ = r3.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub.listCalls != 2 || stub.transCalls != 6 {
		t.Fatalf("swapped SIM must miss old card cache and reload static files: %+v", stub)
	}
}

func TestSIMCacheInvalidationAndTTLExpiry(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	const validICCID = "894450123456789012"
	bcdA, _ := simfile.ICCID(validICCID + "FF").MarshalBinary()
	blankIMSI, err := (simfile.IMSI{Digits: "001010123456063"}).MarshalBinary()
	if err != nil {
		t.Fatal(err)
	}
	validIMSI, err := (simfile.IMSI{Digits: "234151234567890"}).MarshalBinary()
	if err != nil {
		t.Fatal(err)
	}

	// 1. blankSIM error in prepareSessionConfig invalidates the cache so blank cards never poison it.
	now := time.Unix(1_700_000_000, 0)
	var nowMu sync.Mutex
	cache := newSIMIdentityCache()
	cache.now = func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return now
	}
	stub := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00, 0x00, 0x00, 0x87, 0x10, 0x02}, Label: "USIM"}},
		iccidBytes: bcdA,
		imsiBytes:  blankIMSI,
		adBytes:    []byte{0x00, 0x00, 0x00, 0x02},
	}
	m := startupManager(t, `{"preset":"auto"}`, RunOptions{})
	rBlank := newCachedSIMReader(stub, cache, 2, nil, nil, false)
	if err := m.prepareSessionConfig(t.Context(), rBlank); err == nil || !strings.Contains(err.Error(), "尚未启用") {
		t.Fatalf("expected blankSIM error, got %v", err)
	}
	if cache.hasSlot(2) || cache.hasCompleteEntry(2, validICCID) || rBlank.verifiedCacheID() != "" {
		t.Fatal("blank SIM poisoned SIM identity cache")
	}

	// usim.New failure after partial cache population also invalidates slot cache.
	badStub := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00, 0x00, 0x00, 0x87, 0x10, 0x02}, Label: "USIM"}},
		iccidBytes: bcdA,
		imsiBytes:  []byte{0x00}, // malformed EF_IMSI triggers usim.New failure after EF_ICCID bind
		adBytes:    []byte{0x00, 0x00, 0x00, 0x02},
	}
	rBadUSIM := newCachedSIMReader(badStub, cache, 2, nil, nil, false)
	if err := m.prepareSessionConfig(t.Context(), rBadUSIM); err == nil || !strings.Contains(err.Error(), "读取 SIM 卡资料失败") {
		t.Fatalf("expected usim.New error, got %v", err)
	}
	if cache.hasSlot(2) || rBadUSIM.verifiedCacheID() != "" {
		t.Fatal("usim.New failure did not invalidate cache")
	}

	// 2. Activating valid IMSI reloads from hardware and populates cache, then SMSPPDownload invalidates it.
	stub.imsiBytes = validIMSI
	rValid := newCachedSIMReader(stub, cache, 2, nil, nil, false)
	if err := m.prepareSessionConfig(t.Context(), rValid); err != nil {
		t.Fatalf("expected valid SIM to prepare session: %v", err)
	}
	if !cache.hasCompleteEntry(2, validICCID) {
		t.Fatal("expected valid SIM entry in cache")
	}
	if _, err := rValid.SMSPPDownload(t.Context(), simcard.SMSPPDownloadRequest{}); err != nil {
		t.Fatal(err)
	}
	if cache.hasSlot(2) || cache.hasCompleteEntry(2, validICCID) || rValid.verifiedCacheID() != "" {
		t.Fatal("SMSPPDownload did not invalidate SIM cache")
	}

	// 3. Re-populate via simple stub and verify Authenticate3G error invalidates cache and forces live re-read.
	efIMSI := simcard.FileRef{AID: []byte{0xA0, 0x00}, Path: []byte{0x6F, 0x07}}
	efICCID := simcard.FileRef{Path: []byte{0x2F, 0xE2}}
	stub2 := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00}, Label: "USIM"}},
		iccidBytes: bcdA,
	}
	rPop := newCachedSIMReader(stub2, cache, 2, nil, nil, false)
	_, _ = rPop.ListApplications(t.Context())
	_, _ = rPop.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = rPop.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub2.listCalls != 1 || stub2.transCalls != 2 {
		t.Fatalf("unexpected initial counts: %+v", stub2)
	}

	// Multi-line reconnect hits cache while within TTL.
	rMulti := newCachedSIMReader(stub2, cache, 2, func() string { return validICCID }, nil, true)
	_, _ = rMulti.ListApplications(t.Context())
	_, _ = rMulti.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub2.listCalls != 1 || stub2.transCalls != 2 {
		t.Fatalf("expected multi-line cache hit before auth error: %+v", stub2)
	}
	stub2.authErr = errors.New("aka failed")
	if _, err := rMulti.Authenticate3G(t.Context(), simcard.AuthenticateRequest{}); err == nil {
		t.Fatal("expected Authenticate3G error")
	}
	if cache.hasSlot(2) || rMulti.verifiedCacheID() != "" {
		t.Fatal("Authenticate3G error did not invalidate cache")
	}
	// Next retry (even with multi-line selector) must re-read hardware from scratch.
	rMultiRetry := newCachedSIMReader(stub2, cache, 2, func() string { return validICCID }, nil, true)
	_, _ = rMultiRetry.ListApplications(t.Context())
	_, _ = rMultiRetry.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = rMultiRetry.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub2.listCalls != 2 || stub2.transCalls != 4 {
		t.Fatalf("expected live re-read after Authenticate3G error, got %+v", stub2)
	}

	// 4. Expired TTL (> 15m) automatically misses cache for both single-line and multi-line readers.
	nowMu.Lock()
	now = now.Add(14 * time.Minute)
	nowMu.Unlock()
	rWithinTTL := newCachedSIMReader(stub2, cache, 2, func() string { return validICCID }, nil, true)
	_, _ = rWithinTTL.ListApplications(t.Context())
	_, _ = rWithinTTL.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub2.listCalls != 2 || stub2.transCalls != 4 {
		t.Fatalf("expected cache hit within 15m TTL, got %+v", stub2)
	}

	nowMu.Lock()
	now = now.Add(2 * time.Minute) // total +16m > 15m TTL
	nowMu.Unlock()
	if cache.hasSlot(2) || cache.hasCompleteEntry(2, validICCID) {
		t.Fatal("expired entry still reported as active in cache")
	}
	rExpiredMulti := newCachedSIMReader(stub2, cache, 2, func() string { return validICCID }, nil, true)
	_, _ = rExpiredMulti.ListApplications(t.Context())
	_, _ = rExpiredMulti.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	_, _ = rExpiredMulti.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9})
	if stub2.listCalls != 3 || stub2.transCalls != 6 {
		t.Fatalf("expired multi-line reader must miss cache and re-read live, got %+v", stub2)
	}

	// 5. Concurrent reader methods serialize cleanly via opMu without races or stale pendingApps.
	concStub := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00}, Label: "USIM"}},
		iccidBytes: bcdA,
		delay:      2 * time.Millisecond,
	}
	concCache := newSIMIdentityCache()
	rConc := newCachedSIMReader(concStub, concCache, 2, nil, nil, false)
	var wg sync.WaitGroup
	var ops atomic.Int32
	for i := range 8 {
		wg.Go(func() {
			switch i % 5 {
			case 0:
				_, _ = rConc.ListApplications(t.Context())
			case 1:
				_, _ = rConc.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
			case 2:
				_, _ = rConc.FileAttributes(t.Context(), efIMSI)
			case 3:
				_, _ = rConc.ReadRecord(t.Context(), simcard.RecordRead{File: efIMSI, Record: 1, Length: 4})
			case 4:
				_, _ = rConc.SMSPPDownload(t.Context(), simcard.SMSPPDownloadRequest{})
			}
			ops.Add(1)
		})
	}
	wg.Wait()
	if ops.Load() != 8 {
		t.Fatalf("unexpected completed ops: %d", ops.Load())
	}

	// 6. Single-line mode must never trust getExpected across sessions without probing EF_ICCID.
	singleStub := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00, 0x00, 0x00, 0x87, 0x10, 0x02}, Label: "USIM"}},
		iccidBytes: bcdA,
		imsiBytes:  validIMSI,
		adBytes:    []byte{0x00, 0x00, 0x00, 0x02},
	}
	singleCache := newSIMIdentityCache()
	rs1 := newCachedSIMReader(singleStub, singleCache, 2, nil, nil, false)
	if err := m.prepareSessionConfig(t.Context(), rs1); err != nil {
		t.Fatal(err)
	}
	prevTrans := singleStub.transCalls
	rs2 := newCachedSIMReader(singleStub, singleCache, 2, func() string { return validICCID }, nil, false)
	_, _ = rs2.ListApplications(t.Context())
	if singleStub.transCalls != prevTrans+1 {
		t.Fatalf("single-line reconnect must probe live EF_ICCID even when getExpected is set: before=%d after=%d", prevTrans, singleStub.transCalls)
	}

	// 7. lineICCID mismatch in prepareSessionConfig invalidates cache.
	mMismatch := startupManager(t, `{"preset":"auto"}`, RunOptions{})
	mMismatch.lineICCID = "894450123456789099"
	rsMismatch := newCachedSIMReader(singleStub, singleCache, 2, nil, nil, false)
	if err := mMismatch.prepareSessionConfig(t.Context(), rsMismatch); err == nil || !strings.Contains(err.Error(), "不匹配") {
		t.Fatalf("expected lineICCID mismatch error, got %v", err)
	}
	if singleCache.hasSlot(2) || rsMismatch.verifiedCacheID() != "" {
		t.Fatal("lineICCID mismatch did not invalidate cache")
	}

	// 8. Invalidation between ListApplications and ReadTransparent(EF_ICCID) discards stale pendingApps.
	pendCache := newSIMIdentityCache()
	rPend := newCachedSIMReader(stub2, pendCache, 2, nil, nil, false)
	_, _ = rPend.ListApplications(t.Context())
	pendCache.invalidateSlot(2) // advances slot generation between ListApplications and EF_ICCID bind
	_, _ = rPend.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	if pendCache.hasCompleteEntry(2, validICCID) {
		t.Fatal("stale pendingApps survived slot invalidation")
	}

	// 9. Cross-reader invalidation clears Reader A's verifiedGen/verifiedICCID so A cannot
	//    poison the new generation, and multi-line EF_ICCID always detects physical swap.
	crossStub := &stubSIMReader{
		apps:       []simcard.Application{{AID: []byte{0xA0, 0x00}, Label: "USIM"}},
		iccidBytes: bcdA,
	}
	crossCache := newSIMIdentityCache()
	readerA := newCachedSIMReader(crossStub, crossCache, 2, func() string { return validICCID }, nil, true)
	readerB := newCachedSIMReader(crossStub, crossCache, 2, nil, nil, false)
	if raw, rerr := readerA.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10}); rerr != nil || decodeRawICCID(raw) != validICCID {
		t.Fatalf("readerA initial EF_ICCID failed: %v", rerr)
	}
	beforeSwap := crossStub.transCalls
	bcdSwapped, _ := simfile.ICCID("894450123456789088FF").MarshalBinary()
	crossStub.iccidBytes = bcdSwapped
	readerB.invalidateSIMCache(true)
	if _, rerr := readerA.ReadTransparent(t.Context(), simcard.TransparentRead{File: efIMSI, Length: 9}); rerr != nil {
		t.Fatalf("readerA post-invalidation static read failed: %v", rerr)
	}
	if crossCache.hasCompleteEntry(2, validICCID) {
		t.Fatal("readerA poisoned new generation with old verifiedICCID")
	}
	if _, rerr := readerA.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10}); rerr != nil {
		t.Fatalf("readerA EF_ICCID re-probe failed: %v", rerr)
	}
	if crossStub.transCalls != beforeSwap+2 || readerA.verifiedCacheID() != "894450123456789088" {
		t.Fatalf("expected hardware re-probe to detect swapped card, transCalls=%d before=%d verified=%q", crossStub.transCalls, beforeSwap, readerA.verifiedCacheID())
	}
	readerC := newCachedSIMReader(crossStub, crossCache, 2, func() string { return validICCID }, nil, true)
	rawLive, rerr := readerC.ReadTransparent(t.Context(), simcard.TransparentRead{File: efICCID, Length: 10})
	if rerr != nil || decodeRawICCID(rawLive) != "894450123456789088" {
		t.Fatalf("multi-line EF_ICCID failed to detect physical card swap: got %q err=%v", decodeRawICCID(rawLive), rerr)
	}
}
