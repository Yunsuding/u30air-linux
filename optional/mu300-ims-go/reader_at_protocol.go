package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	simcard "github.com/damonto/wwan-go/sim/card"
	"github.com/damonto/wwan-go/sim/simfile"
)

func matchesICCID(expected string, data []byte) bool {
	var id simfile.ICCID
	if expected == "" || id.UnmarshalBinary(data) != nil {
		return false
	}
	got := strings.TrimRight(strings.ToUpper(id.String()), "F")
	want := strings.TrimRight(strings.ToUpper(expected), "F")
	return got != "" && got == want
}

func activeSimSlotNumAt(root string, fallback func() int) int {
	for _, marker := range []string{"/run/mu300/sim-switching", "/run/mu300/sim-active-unknown"} {
		if _, err := os.Stat(filepath.Join(root, marker)); !os.IsNotExist(err) {
			return 0
		}
	}
	for _, path := range []string{"/run/mu300/sim-active", "/run/mu300/sim-slot"} {
		raw, err := os.ReadFile(filepath.Join(root, path))
		if slot := parseActiveSIMSlot(raw, err); slot > 0 {
			return slot
		}
	}
	if fallback != nil {
		return fallback()
	}
	return 0
}

const simIdentityCacheTTL = 15 * time.Minute

type simCacheKey struct {
	slot  int
	iccid string
}

type simCachedEntry struct {
	apps      []simcard.Application
	hasApps   bool
	attrs     map[string]simcard.FileAttributes
	trans     map[string][]byte
	records   map[string][]byte
	updatedAt time.Time
	gen       uint64
}

// simIdentityCache caches immutable USIM/ISIM metadata per (slot, ICCID)
// to eliminate duplicate reads within a session and across weak-network
// reconnects. Never stores AKA authentication challenges or dynamic state.
type simIdentityCache struct {
	mu      sync.RWMutex
	now     func() time.Time
	gen     uint64
	slotGen map[int]uint64
	entries map[simCacheKey]*simCachedEntry
}

func newSIMIdentityCache() *simIdentityCache {
	return &simIdentityCache{
		now:     time.Now,
		slotGen: make(map[int]uint64),
		entries: make(map[simCacheKey]*simCachedEntry),
	}
}

func (c *simIdentityCache) nowTime() time.Time {
	if c != nil && c.now != nil {
		return c.now()
	}
	return time.Now()
}

func (c *simIdentityCache) isExpiredLocked(e *simCachedEntry, now time.Time) bool {
	return e == nil || e.updatedAt.IsZero() || now.Sub(e.updatedAt) > simIdentityCacheTTL
}

func (c *simIdentityCache) slotGeneration(slot int) uint64 {
	if c == nil || slot == 0 {
		return 0
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.slotGen[slot]
}

func (c *simIdentityCache) slotGenerationLocked(slot int) uint64 {
	if c == nil || slot == 0 {
		return 0
	}
	return c.slotGen[slot]
}

func (c *simIdentityCache) invalidateSlot(slot int) {
	if c == nil || slot == 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for k := range c.entries {
		if k.slot == slot {
			delete(c.entries, k)
		}
	}
	if c.slotGen == nil {
		c.slotGen = make(map[int]uint64)
	}
	c.gen++
	c.slotGen[slot] = c.gen
}

func normalizeCacheICCID(s string) string {
	return strings.TrimRight(strings.ToUpper(reNonHex.ReplaceAllString(s, "")), "F")
}

func cloneSIMApps(apps []simcard.Application) []simcard.Application {
	out := make([]simcard.Application, len(apps))
	for i, a := range apps {
		out[i] = simcard.Application{
			AID:   bytes.Clone(a.AID),
			Label: a.Label,
		}
	}
	return out
}

func (c *simIdentityCache) entryLocked(slot int, iccid string, create bool, now time.Time) *simCachedEntry {
	id := normalizeCacheICCID(iccid)
	if slot == 0 || id == "" {
		return nil
	}
	key := simCacheKey{slot: slot, iccid: id}
	e := c.entries[key]
	if c.isExpiredLocked(e, now) {
		if !create {
			return nil
		}
		if c.entries == nil {
			c.entries = make(map[simCacheKey]*simCachedEntry)
		}
		e = &simCachedEntry{
			attrs:     make(map[string]simcard.FileAttributes),
			trans:     make(map[string][]byte),
			records:   make(map[string][]byte),
			updatedAt: now,
			gen:       c.slotGen[slot],
		}
		c.entries[key] = e
	}
	return e
}

func (c *simIdentityCache) hasSlot(slot int) bool {
	if c == nil || slot == 0 {
		return false
	}
	now := c.nowTime()
	c.mu.RLock()
	defer c.mu.RUnlock()
	for k, e := range c.entries {
		if k.slot == slot && !c.isExpiredLocked(e, now) {
			return true
		}
	}
	return false
}

func (c *simIdentityCache) hasCompleteEntry(slot int, iccid string) bool {
	if c == nil {
		return false
	}
	now := c.nowTime()
	c.mu.RLock()
	defer c.mu.RUnlock()
	e := c.entryLocked(slot, iccid, false, now)
	return e != nil && e.hasApps && len(e.trans) > 0
}

type simExpectedBinder interface {
	simcard.Reader
	setExpectedICCID(string)
}

type simCacheInvalidator interface {
	invalidateSIMCache(clearVerified bool)
}

type cachedSIMReader struct {
	base        simcard.Reader
	cache       *simIdentityCache
	slot        int
	getExpected func() string
	setExpected func(string)
	hasSelector bool

	opMu           sync.Mutex
	mu             sync.Mutex
	verifiedICCID  string
	verifiedGen    uint64
	verifiedAt     time.Time
	pendingApps    []simcard.Application
	pendingAppsGen uint64
}

var (
	_ simExpectedBinder   = (*cachedSIMReader)(nil)
	_ simCacheInvalidator = (*cachedSIMReader)(nil)
)

func newCachedSIMReader(base simcard.Reader, cache *simIdentityCache, slot int, getExpected func() string, setExpected func(string), hasSelector bool) *cachedSIMReader {
	return &cachedSIMReader{
		base:        base,
		cache:       cache,
		slot:        slot,
		getExpected: getExpected,
		setExpected: setExpected,
		hasSelector: hasSelector,
	}
}

func (r *cachedSIMReader) setExpectedICCID(id string) {
	if r.setExpected != nil {
		r.setExpected(normalizeCacheICCID(id))
	}
}

func (r *cachedSIMReader) invalidateSIMCache(clearVerified bool) {
	r.opMu.Lock()
	defer r.opMu.Unlock()
	r.invalidateLocked(clearVerified)
}

func (r *cachedSIMReader) invalidateLocked(clearVerified bool) {
	if r.cache != nil {
		r.cache.invalidateSlot(r.slot)
	}
	r.mu.Lock()
	r.pendingApps = nil
	r.pendingAppsGen = 0
	if clearVerified {
		r.verifiedICCID = ""
		r.verifiedGen = 0
		r.verifiedAt = time.Time{}
	}
	r.mu.Unlock()
}

func (r *cachedSIMReader) cacheGen() uint64 {
	return r.cache.slotGeneration(r.slot)
}

func isEFICCIDRef(file simcard.FileRef) bool {
	return len(file.AID) == 0 && len(file.Path) == 2 && file.Path[0] == 0x2F && file.Path[1] == 0xE2
}

func fileRefCacheKey(file simcard.FileRef) string {
	return strings.ToUpper(hex.EncodeToString(file.AID)) + ":" + strings.ToUpper(hex.EncodeToString(file.Path))
}

func (r *cachedSIMReader) verifiedCacheID() string {
	r.mu.Lock()
	id := r.verifiedICCID
	gen := r.verifiedGen
	at := r.verifiedAt
	r.mu.Unlock()
	if id == "" {
		return ""
	}
	if r.cache != nil {
		if r.cache.slotGeneration(r.slot) != gen || at.IsZero() || r.cache.nowTime().Sub(at) > simIdentityCacheTTL {
			r.mu.Lock()
			if r.verifiedICCID == id && r.verifiedGen == gen && r.verifiedAt.Equal(at) {
				r.verifiedICCID = ""
				r.verifiedGen = 0
				r.verifiedAt = time.Time{}
			}
			r.mu.Unlock()
			return ""
		}
	}
	return id
}

func (r *cachedSIMReader) lookupCacheID() string {
	if id := r.verifiedCacheID(); id != "" {
		return id
	}
	if r.hasSelector && r.getExpected != nil {
		if exp := normalizeCacheICCID(r.getExpected()); exp != "" && r.cache.hasCompleteEntry(r.slot, exp) {
			return exp
		}
	}
	return ""
}

func (r *cachedSIMReader) bindICCIDLocked(id string, iccidReqKey string, raw []byte, startGen uint64) {
	id = normalizeCacheICCID(id)
	if id == "" {
		return
	}
	r.mu.Lock()
	pending := r.pendingApps
	pendingGen := r.pendingAppsGen
	r.pendingApps = nil
	r.pendingAppsGen = 0
	r.mu.Unlock()

	if r.cache == nil {
		r.mu.Lock()
		r.verifiedICCID = id
		r.verifiedGen = 0
		r.verifiedAt = time.Now()
		r.mu.Unlock()
		return
	}

	now := r.cache.nowTime()
	r.cache.mu.Lock()
	genMatch := r.cache.slotGenerationLocked(r.slot) == startGen
	if genMatch {
		e := r.cache.entryLocked(r.slot, id, true, now)
		if e != nil {
			if pending != nil && pendingGen == startGen {
				e.apps = cloneSIMApps(pending)
				e.hasApps = true
			}
			if iccidReqKey != "" && len(raw) > 0 {
				e.trans[iccidReqKey] = bytes.Clone(raw)
			}
		}
	}
	r.cache.mu.Unlock()

	r.mu.Lock()
	if genMatch {
		r.verifiedICCID = id
		r.verifiedGen = startGen
		r.verifiedAt = now
	} else {
		r.verifiedICCID = ""
		r.verifiedGen = 0
		r.verifiedAt = time.Time{}
	}
	r.mu.Unlock()
}

func decodeRawICCID(data []byte) string {
	var id simfile.ICCID
	if id.UnmarshalBinary(data) != nil {
		return ""
	}
	return normalizeCacheICCID(id.String())
}

func (r *cachedSIMReader) ListApplications(ctx context.Context) ([]simcard.Application, error) {
	r.opMu.Lock()
	defer r.opMu.Unlock()

	if r.cache == nil {
		return r.base.ListApplications(ctx)
	}
	startGen := r.cacheGen()
	verifiedBefore := r.verifiedCacheID()
	id := r.lookupCacheID()
	if id != "" {
		now := r.cache.nowTime()
		r.cache.mu.RLock()
		e := r.cache.entryLocked(r.slot, id, false, now)
		var hit []simcard.Application
		ok := e != nil && e.hasApps
		if ok {
			hit = cloneSIMApps(e.apps)
		}
		r.cache.mu.RUnlock()
		if ok {
			return hit, nil
		}
	} else if !r.hasSelector && r.cache.hasSlot(r.slot) {
		iccidReq := simcard.TransparentRead{File: simcard.FileRef{Path: []byte{0x2F, 0xE2}}, Length: 10}
		if raw, err := r.base.ReadTransparent(ctx, iccidReq); err == nil {
			if liveID := decodeRawICCID(raw); liveID != "" {
				key := fmt.Sprintf("%s:%d:%d", fileRefCacheKey(iccidReq.File), iccidReq.Offset, iccidReq.Length)
				r.bindICCIDLocked(liveID, key, raw, startGen)
				now := r.cache.nowTime()
				r.cache.mu.RLock()
				e := r.cache.entryLocked(r.slot, liveID, false, now)
				var hit []simcard.Application
				ok := e != nil && e.hasApps
				if ok {
					hit = cloneSIMApps(e.apps)
				}
				r.cache.mu.RUnlock()
				if ok {
					return hit, nil
				}
			}
		}
	}
	apps, err := r.base.ListApplications(ctx)
	if err != nil {
		return nil, err
	}
	if id := r.verifiedCacheID(); id != "" && (verifiedBefore == "" || id == verifiedBefore) {
		now := r.cache.nowTime()
		r.cache.mu.Lock()
		if r.cache.slotGenerationLocked(r.slot) == startGen {
			if e := r.cache.entryLocked(r.slot, id, true, now); e != nil {
				e.apps = cloneSIMApps(apps)
				e.hasApps = true
			}
		}
		r.cache.mu.Unlock()
	} else if r.cacheGen() == startGen {
		r.mu.Lock()
		r.pendingApps = cloneSIMApps(apps)
		r.pendingAppsGen = startGen
		r.mu.Unlock()
	}
	return cloneSIMApps(apps), nil
}

func (r *cachedSIMReader) FileAttributes(ctx context.Context, file simcard.FileRef) (simcard.FileAttributes, error) {
	r.opMu.Lock()
	defer r.opMu.Unlock()

	if r.cache == nil {
		return r.base.FileAttributes(ctx, file)
	}
	startGen := r.cacheGen()
	verifiedBefore := r.verifiedCacheID()
	key := fileRefCacheKey(file)
	if id := r.lookupCacheID(); id != "" {
		now := r.cache.nowTime()
		r.cache.mu.RLock()
		e := r.cache.entryLocked(r.slot, id, false, now)
		var attrs simcard.FileAttributes
		var ok bool
		if e != nil {
			attrs, ok = e.attrs[key]
		}
		r.cache.mu.RUnlock()
		if ok {
			return attrs, nil
		}
	}
	attrs, err := r.base.FileAttributes(ctx, file)
	if err != nil {
		return attrs, err
	}
	if id := r.verifiedCacheID(); id != "" && (verifiedBefore == "" || id == verifiedBefore) {
		now := r.cache.nowTime()
		r.cache.mu.Lock()
		if r.cache.slotGenerationLocked(r.slot) == startGen {
			if e := r.cache.entryLocked(r.slot, id, true, now); e != nil {
				e.attrs[key] = attrs
			}
		}
		r.cache.mu.Unlock()
	}
	return attrs, nil
}

func (r *cachedSIMReader) ReadTransparent(ctx context.Context, req simcard.TransparentRead) ([]byte, error) {
	r.opMu.Lock()
	defer r.opMu.Unlock()

	if r.cache == nil {
		return r.base.ReadTransparent(ctx, req)
	}
	startGen := r.cacheGen()
	verifiedBefore := r.verifiedCacheID()
	key := fmt.Sprintf("%s:%d:%d", fileRefCacheKey(req.File), req.Offset, req.Length)
	cacheLookupID := ""
	if isEFICCIDRef(req.File) {
		// Identity reads must never trust an unverified expected ICCID across sessions.
		cacheLookupID = verifiedBefore
	} else {
		cacheLookupID = r.lookupCacheID()
	}
	if cacheLookupID != "" {
		now := r.cache.nowTime()
		r.cache.mu.RLock()
		e := r.cache.entryLocked(r.slot, cacheLookupID, false, now)
		var hit []byte
		var ok bool
		if e != nil {
			hit, ok = e.trans[key]
		}
		r.cache.mu.RUnlock()
		if ok {
			return bytes.Clone(hit), nil
		}
	}
	raw, err := r.base.ReadTransparent(ctx, req)
	if err != nil {
		return nil, err
	}
	if isEFICCIDRef(req.File) {
		if liveID := decodeRawICCID(raw); liveID != "" {
			r.bindICCIDLocked(liveID, key, raw, startGen)
			return bytes.Clone(raw), nil
		}
	}
	if id := r.verifiedCacheID(); id != "" && (verifiedBefore == "" || id == verifiedBefore) {
		now := r.cache.nowTime()
		r.cache.mu.Lock()
		if r.cache.slotGenerationLocked(r.slot) == startGen {
			if e := r.cache.entryLocked(r.slot, id, true, now); e != nil {
				e.trans[key] = bytes.Clone(raw)
			}
		}
		r.cache.mu.Unlock()
	}
	return bytes.Clone(raw), nil
}

func (r *cachedSIMReader) ReadRecord(ctx context.Context, req simcard.RecordRead) ([]byte, error) {
	r.opMu.Lock()
	defer r.opMu.Unlock()

	if r.cache == nil {
		return r.base.ReadRecord(ctx, req)
	}
	startGen := r.cacheGen()
	verifiedBefore := r.verifiedCacheID()
	key := fmt.Sprintf("%s:%d:%d", fileRefCacheKey(req.File), req.Record, req.Length)
	if id := r.lookupCacheID(); id != "" {
		now := r.cache.nowTime()
		r.cache.mu.RLock()
		e := r.cache.entryLocked(r.slot, id, false, now)
		var hit []byte
		var ok bool
		if e != nil {
			hit, ok = e.records[key]
		}
		r.cache.mu.RUnlock()
		if ok {
			return bytes.Clone(hit), nil
		}
	}
	raw, err := r.base.ReadRecord(ctx, req)
	if err != nil {
		return nil, err
	}
	if id := r.verifiedCacheID(); id != "" && (verifiedBefore == "" || id == verifiedBefore) {
		now := r.cache.nowTime()
		r.cache.mu.Lock()
		if r.cache.slotGenerationLocked(r.slot) == startGen {
			if e := r.cache.entryLocked(r.slot, id, true, now); e != nil {
				e.records[key] = bytes.Clone(raw)
			}
		}
		r.cache.mu.Unlock()
	}
	return bytes.Clone(raw), nil
}

func (r *cachedSIMReader) Authenticate3G(ctx context.Context, req simcard.AuthenticateRequest) ([]byte, error) {
	r.opMu.Lock()
	defer r.opMu.Unlock()

	res, err := r.base.Authenticate3G(ctx, req)
	if err != nil {
		r.invalidateLocked(true)
		return nil, err
	}
	return res, nil
}

func (r *cachedSIMReader) SMSPPDownload(ctx context.Context, req simcard.SMSPPDownloadRequest) (simcard.SMSPPDownloadResponse, error) {
	r.opMu.Lock()
	defer r.opMu.Unlock()

	resp, err := r.base.SMSPPDownload(ctx, req)
	r.invalidateLocked(true)
	return resp, err
}

func (r *cachedSIMReader) Close() error {
	return r.base.Close()
}

// mu300-atd only accepts answer.<digits>. Readers are recreated on reconnect,
// so the sequence must span all readers to keep late replies isolated.
var atAnswerSequence atomic.Uint64

func nextATAnswerName() string {
	return fmt.Sprintf("answer.%d%020d", os.Getpid(), atAnswerSequence.Add(1))
}

// mu300-sim active prints the zero-based slot, unlike status --json.
func parseActiveSIMSlot(out []byte, err error) int {
	if err == nil {
		switch strings.TrimSpace(string(out)) {
		case "0":
			return 1
		case "1":
			return 2
		}
	}
	return 0
}

func checkATSlot(slot, active int, imeiOnly bool) error {
	if (slot != 1 && slot != 2) || (active != 1 && active != 2) {
		return errors.New("SIM 卡槽未知或正在切卡，已暂停 AT 操作")
	}
	// CGSN reads the modem's IMEI and may fall back to the data slot.
	if !imeiOnly && slot == active {
		return fmt.Errorf("SIM %d 正在提供数据连接，已暂停卡片操作", slot)
	}
	return nil
}

// Keep the original 64-byte read for modems that require it. A card with
// shorter records may require automatic length (6700) or an exact Le (6Cxx).
func readEFDirRecord(read func(int) ([]byte, int, int, error)) ([]byte, int, int, error) {
	data, sw1, sw2, err := read(64)
	if err == nil {
		switch sw1 {
		case 0x67:
			return read(0)
		case 0x6C:
			return read(sw2)
		}
	}
	return data, sw1, sw2, err
}

var reCGLA = regexp.MustCompile(`\+CGLA:\s*\d+\s*,\s*"?([0-9A-Fa-f]+)"?`)

func formatCLAForChannel(ch int, baseCLA byte) byte {
	if ch <= 3 {
		return (baseCLA & 0xFC) | byte(ch)
	}
	return 0x40 | (baseCLA & 0x10) | byte((ch-4)&0x0F)
}

func txAPDU(ctx context.Context, ch int, baseCLA, ins, p1, p2 byte, data []byte, le int, send func(context.Context, string, int) (string, error)) ([]byte, uint16, error) {
	cla := formatCLAForChannel(ch, baseCLA)
	frame := []byte{cla, ins, p1, p2}
	if len(data) > 0 {
		frame = append(frame, byte(len(data)))
		frame = append(frame, data...)
	}
	if le >= 0 {
		frame = append(frame, byte(le))
	}

	// Share the budget across Le corrections and GET RESPONSE, even if
	// the card alternates the two status words or sends empty fragments.
	const maxFrames, maxCorrections, maxBytes = 32, 2, 4096
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	timeout, corrections := 25, 0
	canCorrect := len(data) == 0 // Never replay a command with a payload.
	var body []byte
	for range maxFrames {
		cmd := fmt.Sprintf(`AT+CGLA=%d,%d,"%X"`, ch, 2*len(frame), frame)
		out, err := send(ctx, cmd, timeout)
		if err != nil {
			return nil, 0, err
		}
		m := reCGLA.FindStringSubmatch(out)
		if len(m) < 2 {
			return nil, 0, fmt.Errorf("CGLA error (%02X %02X)", ins, p1)
		}
		if len(m[1]) > 2*(maxBytes-len(body)+2) {
			return nil, 0, errors.New("APDU response too large")
		}
		raw, err := hex.DecodeString(m[1])
		if err != nil || len(raw) < 2 {
			return nil, 0, errors.New("invalid CGLA hex response")
		}
		sw1, sw2 := raw[len(raw)-2], raw[len(raw)-1]
		if sw1 == 0x6C && len(raw) == 2 && canCorrect {
			if corrections >= maxCorrections {
				return nil, 0, errors.New("APDU Le retry limit exceeded")
			}
			corrections++
			frame = append(frame[:4], sw2)
			continue
		}
		body = append(body, raw[:len(raw)-2]...)
		if sw1 != 0x61 {
			return body, uint16(sw1)<<8 | uint16(sw2), nil
		}
		frame = []byte{cla, 0xC0, 0, 0, sw2}
		timeout, canCorrect = 10, true
	}
	return nil, 0, errors.New("APDU continuation limit exceeded")
}
