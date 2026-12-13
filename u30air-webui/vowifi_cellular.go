package main

import (
	"maps"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	voCellTTL  = 20 * time.Second
	voCellPoll = 6 * time.Second
)

// Each entry belongs to a single activation of one card. Dropping the
// pointer also fences any in-flight read, even if the same card returns.
type voCellEntry struct {
	slot         int
	id           string
	activation   os.FileInfo
	at, lastPoll time.Time
	items        []M
	timer        *time.Timer
	pending      chan struct{}
}

var voCellCache struct {
	sync.Mutex
	entry *voCellEntry
}

func voCellDropLocked() {
	if s := voCellCache.entry; s != nil && s.timer != nil {
		s.timer.Stop()
	}
	voCellCache.entry = nil
}

func voCellInvalidate(slot int) {
	voCellCache.Lock()
	defer voCellCache.Unlock()
	if s := voCellCache.entry; s != nil && (slot == 0 || s.slot == slot) {
		voCellDropLocked()
	}
}

// mu300-sim-u30 replaces the runtime slot marker on each switch, including
// a switch away and back between polls. A saved boot preference is not proof.
func voCellCurrentLocked() *voCellEntry {
	marker, err := os.Stat(pathFor("/run/mu300/sim-slot"))
	if err != nil || euSwitchBusy(pathFor) {
		voCellDropLocked()
		return nil
	}
	slot := simActive()
	if slot == 0 || commBusy(slot) {
		voCellDropLocked()
		return nil
	}
	card := obj(simSlotCache()[strconv.Itoa(slot-1)])
	id := strings.ToUpper(str(card["iccid"]))
	if pin := str(card["cpin"]); !simCIDRE.MatchString(id) || pin != "" && pin != "READY" {
		voCellDropLocked()
		return nil
	}
	s := voCellCache.entry
	if s == nil || s.slot != slot || s.id != id || !os.SameFile(s.activation, marker) || s.activation.ModTime() != marker.ModTime() {
		voCellDropLocked()
		s = &voCellEntry{slot: slot, id: id, activation: marker}
		voCellCache.entry = s
	}
	return s
}

func (s *voCellEntry) beginLocked() {
	if s.timer != nil {
		s.timer.Stop()
		s.timer = nil
	}
	s.pending = make(chan struct{})
}

// Never hold the cache lock over the modem call. Readers can use a still
// valid snapshot while it runs. A failed read invalidates even that snapshot.
func (s *voCellEntry) read() M {
	r := commList(s.slot)
	voCellCache.Lock()
	defer voCellCache.Unlock()
	close(s.pending)
	s.pending = nil
	if voCellCache.entry != s || voCellCurrentLocked() != s {
		return r
	}
	if !truth(r["ok"]) {
		voCellDropLocked()
		return r
	}
	rows := commListOf(r["messages"])
	items := make([]M, len(rows))
	mask := simMaskICCID(s.id)
	for i, row := range rows {
		if id, masked := str(row["iccid"]), str(row["iccid_masked"]); id != "" && strings.ToUpper(id) != s.id || masked != "" && masked != mask {
			voCellDropLocked()
			return r
		}
		items[i] = maps.Clone(row)
		items[i]["channel"], items[i]["iccid_masked"] = "cellular", mask
	}
	s.at, s.items = time.Now(), items
	return r
}

func (s *voCellEntry) prefetch() {
	voCellCache.Lock()
	if voCellCache.entry != s || s.timer == nil || voCellCurrentLocked() != s {
		voCellCache.Unlock()
		return
	}
	s.beginLocked()
	voCellCache.Unlock()
	s.read()
}

// A notification may postdate an earlier inbox read. Always sample the modem
// for the watcher, but let an active inbox benefit from that fresh sample.
func voCellWatchList(slot int) M {
	voCellCache.Lock()
	s := voCellCache.entry
	if s != nil && s.slot == slot && s.pending == nil && time.Since(s.lastPoll) < voCellTTL && voCellCurrentLocked() == s {
		s.beginLocked()
		voCellCache.Unlock()
		return s.read()
	}
	voCellCache.Unlock()
	return commList(slot)
}

func voCellular(force bool) ([]M, bool) {
	voCellCache.Lock()
	s := voCellCurrentLocked()
	if s == nil {
		voCellCache.Unlock()
		return nil, false
	}
	now := time.Now()
	age, interval := now.Sub(s.at), now.Sub(s.lastPoll)
	s.lastPoll = now
	if !force && age < voCellTTL {
		// If the next poll would miss, start one read 2 s before that poll.
		// An earlier forced or expired request takes over the timer. This
		// keeps the 6 s panel cadence at one sample per four requests.
		if interval <= voCellPoll+2*time.Second && age+interval >= voCellTTL && s.timer == nil && s.pending == nil {
			s.timer = time.AfterFunc(min(interval, voCellPoll)-2*time.Second, s.prefetch)
		}
		items := s.items
		voCellCache.Unlock()
		return items, true
	}
	if pending := s.pending; pending != nil {
		voCellCache.Unlock()
		<-pending
	} else {
		s.beginLocked()
		voCellCache.Unlock()
		s.read()
	}
	voCellCache.Lock()
	defer voCellCache.Unlock()
	if voCellCache.entry != s || voCellCurrentLocked() != s || time.Since(s.at) >= voCellTTL {
		return nil, false
	}
	return s.items, true
}
