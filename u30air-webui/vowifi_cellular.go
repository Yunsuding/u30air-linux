package main

import (
	"maps"
	"os"
	"slices"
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
	standby      bool
	id           string
	activation   os.FileInfo
	at, lastPoll time.Time
	items        []M
	timer        *time.Timer
	pending      chan struct{}
}

var voCellCache struct {
	sync.Mutex
	entries [3]*voCellEntry // indexed by panel slot (1 or 2)
}

func voCellDropLocked(slot int) {
	if s := voCellCache.entries[slot]; s != nil && s.timer != nil {
		s.timer.Stop()
	}
	voCellCache.entries[slot] = nil
}

func voCellInvalidate(slot int) {
	voCellCache.Lock()
	defer voCellCache.Unlock()
	for i := 1; i <= 2; i++ {
		if slot == 0 || slot == i {
			voCellDropLocked(i)
		}
	}
}

// mu300-sim-u30 replaces the runtime slot marker on each switch, including
// a switch away and back between polls. A saved boot preference is not proof.
func voCellCurrentLocked(slot int) *voCellEntry {
	marker, err := os.Stat(pathFor("/run/mu300/sim-slot"))
	if err != nil || euSwitchBusy(pathFor) || commBusy(slot) {
		voCellDropLocked(slot)
		return nil
	}
	standby := slot == 2 && simStandbyActive()
	if standby && !commStandbyReady() || !standby && simActive() != slot {
		voCellDropLocked(slot)
		return nil
	}
	id := ""
	if standby {
		// The state marker fences a new standby start. Identity comes only
		// from the live, locked SM snapshot, never from sim-slot-cache.
		marker, err = os.Stat(pathFor(standbyState))
		if err != nil {
			voCellDropLocked(slot)
			return nil
		}
	} else {
		card := obj(simSlotCache()[strconv.Itoa(slot-1)])
		id = strings.ToUpper(str(card["iccid"]))
		if pin := str(card["cpin"]); !simCIDRE.MatchString(id) || pin != "" && pin != "READY" {
			voCellDropLocked(slot)
			return nil
		}
	}
	s := voCellCache.entries[slot]
	if s == nil || s.standby != standby || s.id != id || !os.SameFile(s.activation, marker) || s.activation.ModTime() != marker.ModTime() {
		voCellDropLocked(slot)
		s = &voCellEntry{slot: slot, id: id, activation: marker, standby: standby}
		voCellCache.entries[slot] = s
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
	if voCellCache.entries[s.slot] != s || voCellCurrentLocked(s.slot) != s {
		return failure("卡槽状态已变化，请刷新重试")
	}
	if !truth(r["ok"]) {
		voCellDropLocked(s.slot)
		return r
	}
	rows := commListOf(r["messages"])
	items := make([]M, len(rows))
	mask := simMaskICCID(s.id)
	if s.standby {
		mask = str(r["iccid_masked"])
	}
	for i, row := range rows {
		if id, masked := str(row["iccid"]), str(row["iccid_masked"]); id != "" && strings.ToUpper(id) != s.id || masked != "" && masked != mask {
			voCellDropLocked(s.slot)
			return failure("短信与卡片身份不匹配，请刷新重试")
		}
		items[i] = maps.Clone(row)
		items[i]["channel"], items[i]["iccid_masked"] = "cellular", mask
	}
	s.at, s.items = time.Now(), items
	return r
}

func (s *voCellEntry) prefetch() {
	voCellCache.Lock()
	if voCellCache.entries[s.slot] != s || s.timer == nil || voCellCurrentLocked(s.slot) != s {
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
	s := voCellCache.entries[slot]
	if slot == 2 && simStandbyActive() {
		s = voCellCurrentLocked(slot)
		if s == nil {
			voCellCache.Unlock()
			return failure("SIM 2 双待通道未就绪")
		}
		if pending := s.pending; pending != nil {
			voCellCache.Unlock()
			<-pending
			return voCellWatchList(slot)
		}
		s.beginLocked()
		voCellCache.Unlock()
		return s.read()
	}
	if s != nil && s.pending == nil && time.Since(s.lastPoll) < voCellTTL && voCellCurrentLocked(slot) == s {
		s.beginLocked()
		voCellCache.Unlock()
		return s.read()
	}
	voCellCache.Unlock()
	return commList(slot)
}

func voCellular(force bool) ([]M, bool) {
	if marker := readText("/run/mu300/sim-slot"); marker != "0" && marker != "1" {
		voCellInvalidate(0)
		return nil, false
	}
	slot := simActive()
	if slot == 0 {
		voCellInvalidate(0)
		return nil, false
	}
	rows, ok := voCellSlot(slot, force)
	if slot != 1 || !simStandbyActive() {
		return rows, ok
	}
	secondary, ready := voCellSlot(2, force)
	// Never drop a healthy primary inbox when the standby radio is missing.
	return slices.Concat(rows, secondary), ok && ready
}

func voCellSlot(slot int, force bool) ([]M, bool) {
	voCellCache.Lock()
	s := voCellCurrentLocked(slot)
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
	if s.standby {
		if s.pending == nil {
			s.beginLocked()
			go s.read()
		}
		pending := s.pending
		voCellCache.Unlock()
		// A stalled secondary broker must not hold the primary/IMS inbox.
		select {
		case <-pending:
		case <-time.After(2 * time.Second):
			return nil, false
		}
	} else if pending := s.pending; pending != nil {
		voCellCache.Unlock()
		<-pending
	} else {
		s.beginLocked()
		voCellCache.Unlock()
		s.read()
	}
	voCellCache.Lock()
	defer voCellCache.Unlock()
	if voCellCache.entries[slot] != s || voCellCurrentLocked(slot) != s || time.Since(s.at) >= voCellTTL {
		return nil, false
	}
	return s.items, true
}
