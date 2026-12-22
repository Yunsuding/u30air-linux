package main

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"
)

// All clients on SIM 2 share this selector. A session keeps its own USIM
// reader. Ordinary network traffic does not acquire the selector or touch
// the card. Never cache a successful AKA result for another client.
type profileSelector struct {
	gate      chan struct{}
	hub       *voiceHub
	allowed   map[string]bool
	marker    string
	switching atomic.Bool

	// Protected by gate. A manual card/profile change invalidates this group.
	eid, current string
	recent       []time.Time
}

const profilePendingPath = "/etc/mu300/ims-profile-pending.json"

var (
	errProfileGuard     = errors.New("副卡身份、配置或状态不符，已停止多号码鉴权")
	errProfileUncertain = errors.New("副卡启用结果待核对，已暂停用卡，勿重复切换")
	errProfileRefused   = errors.New("副卡拒绝启用所选配置")
)

func validProfileID(id string) bool {
	if len(id) > 20 {
		return false
	}
	trimmed := strings.TrimRight(id, "F")
	return len(trimmed) >= 18 && len(trimmed) <= 20 && strings.Trim(trimmed, "0123456789") == ""
}

func newProfileSelector(allowed []string, hub *voiceHub) *profileSelector {
	s := &profileSelector{gate: make(chan struct{}, 1), hub: hub, marker: profilePendingPath, allowed: make(map[string]bool)}
	for _, id := range allowed {
		norm := normalizeProfileID(id)
		if norm == "" || s.allowed[norm] {
			s.allowed = nil
			break
		}
		s.allowed[norm] = true
	}
	return s
}

func (s *profileSelector) blocked() bool {
	if s == nil || s.switching.Load() {
		return false
	}
	_, err := os.Lstat(s.marker)
	return !os.IsNotExist(err)
}

// Persist before dispatch. A timeout, kill or power loss must not cause
// another EnableProfile when the daemon restarts. Only an independently
// verified result can clear the marker. No subscription identifiers here.
func (s *profileSelector) markPending() error {
	f, err := os.OpenFile(s.marker, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	if _, err = f.WriteString("{\"version\":1,\"slot\":2}\n"); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return s.syncDir()
}

func (s *profileSelector) syncDir() error {
	dir, err := os.Open(filepath.Dir(s.marker))
	if err != nil {
		return err
	}
	defer dir.Close()
	return syncInbox(dir)
}

type profileInventory struct {
	eid, enabled string
	// Only operational profiles whose policy permits switching.
	selectable map[string]string // full ICCID -> ISD-P AID
}

type profileCard interface {
	exclusiveProfile(context.Context, func() error) error
	activeProfile(context.Context) (string, error)
	profileList(context.Context) (profileInventory, error)
	enableProfile(context.Context, string, string) error
}

func (s *profileSelector) matches(view profileInventory, active string) bool {
	if view.eid == "" || (s.eid != "" && s.eid != view.eid) || view.enabled != active {
		return false
	}
	for id := range s.allowed {
		if view.selectable[id] == "" {
			return false
		}
	}
	return true
}

func (s *profileSelector) withProfile(ctx context.Context, slot int, id string, card profileCard, fn func() error) error {
	if slot != 2 || len(s.allowed) < 2 || !s.allowed[id] {
		return errProfileGuard
	}
	select {
	case s.gate <- struct{}{}:
		defer func() { <-s.gate }()
	case <-ctx.Done():
		return ctx.Err()
	}
	if s.blocked() {
		return errProfileUncertain
	}
	return card.exclusiveProfile(ctx, func() error {
		if err := s.selectLocked(ctx, id, card); err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		// Keep all locks through the requested file read or AKA exchange.
		return fn()
	})
}

func (s *profileSelector) selectLocked(ctx context.Context, id string, card profileCard) error {
	active, err := card.activeProfile(ctx)
	if err != nil || !s.allowed[active] || (s.current != "" && active != s.current) {
		return errProfileGuard
	}
	if active == id && s.current == id {
		return nil
	}
	before, err := card.profileList(ctx)
	if err != nil || !s.matches(before, active) {
		return errProfileGuard
	}
	s.eid, s.current = before.eid, active
	if active == id {
		return nil
	}

	now := time.Now()
	for len(s.recent) != 0 && now.Sub(s.recent[0]) >= 5*time.Minute {
		s.recent = s.recent[1:]
	}
	if len(s.recent) >= 2*len(s.allowed) {
		return errors.New("副卡近期切换频繁，已暂停切换，请检查线路注册状态")
	}
	if !s.hub.beginSwitch() {
		return errors.New("通话期间暂停切换副卡配置")
	}
	defer s.hub.endSwitch()
	if err := ctx.Err(); err != nil {
		return err
	}
	s.switching.Store(true)
	defer s.switching.Store(false)
	if s.markPending() != nil {
		return errProfileUncertain
	}
	s.recent = append(s.recent, now)
	if err := card.enableProfile(ctx, before.eid, id); err != nil {
		if errors.Is(err, errProfileRefused) {
			if after, lerr := card.profileList(ctx); lerr == nil {
				if got, aerr := card.activeProfile(ctx); aerr == nil && got == active &&
					s.matches(after, active) && maps.Equal(before.selectable, after.selectable) {
					if os.Remove(s.marker) != nil || s.syncDir() != nil {
						return errProfileUncertain
					}
					return err
				}
			}
		}
		return errProfileUncertain
	}

	// A successful ES10c result can precede the modem's automatic REFRESH.
	// Poll only reads. Never retry EnableProfile, toggle SFUN or reset a slot.
	wait, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	for {
		got, err := card.activeProfile(wait)
		if err == nil && got == id {
			break
		}
		if err == nil && got != active {
			return errProfileUncertain
		}
		select {
		case <-wait.Done():
			return errProfileUncertain
		case <-time.After(400 * time.Millisecond):
		}
	}
	after, err := card.profileList(ctx)
	if err != nil || !s.matches(after, id) {
		return errProfileUncertain
	}
	if !maps.Equal(before.selectable, after.selectable) {
		return errProfileUncertain
	}
	if got, err := card.activeProfile(ctx); err != nil || got != id {
		return errProfileUncertain
	}
	s.current = id
	if os.Remove(s.marker) != nil || s.syncDir() != nil {
		return errProfileUncertain
	}
	return nil
}

func profileDownloadIdle(b []byte) bool {
	var journal struct {
		ID    string
		Phase string
	}
	if json.Unmarshal(b, &journal) != nil || journal.ID == "" {
		return false
	}
	switch journal.Phase {
	case "done", "failed", "checked":
		return true
	}
	return false
}
