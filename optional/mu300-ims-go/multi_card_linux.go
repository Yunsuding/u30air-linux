//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Match the panel/installer lock order. Do not wait on writes, data-slot
// changes or recovery tasks while holding a lower-level lock.
func (r *atFifoReader) exclusiveProfile(ctx context.Context, fn func() error) error {
	if r.slot != 2 || r.selector == nil || r.selector.blocked() {
		return errProfileGuard
	}
	for _, path := range []string{"/run/u30air-deploy.lock", "/run/mu300/sim-control.lock"} {
		f, err := os.OpenFile(filepath.Join(r.root, path), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0600)
		if err != nil {
			return errProfileGuard
		}
		defer f.Close()
		if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() || syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
			return errors.New("部署、写卡或切卡中，暂停副卡访问")
		}
	}
	if !r.profileSlotReady() {
		return errProfileGuard
	}
	b, err := os.ReadFile(filepath.Join(r.root, "/etc/mu300/webui-euicc-download.json"))
	if !os.IsNotExist(err) && (err != nil || !profileDownloadIdle(b)) {
		return errors.New("副卡写卡任务待核实，暂停多号码鉴权")
	}
	return r.withATLocks(ctx, false, fn)
}

func (r *atFifoReader) profileSlotReady() bool {
	for _, marker := range []string{"/run/u30air-deploy.active", "/run/mu300/sim-switching", "/run/mu300/sim-active-unknown", "/run/mu300/sim-sequence", "/run/mu300/sim-flash-pending.json"} {
		if _, err := os.Lstat(filepath.Join(r.root, marker)); !os.IsNotExist(err) {
			return false
		}
	}
	slot, err := os.ReadFile(filepath.Join(r.root, "/run/mu300/sim-slot"))
	return err == nil && strings.TrimSpace(string(slot)) == "0"
}

// A multi-line client must never evict another AT owner, even if a stale
// timestamp might suggest it can. Release only our own directory inode.
func tryReclaimProfileLockDir(dir string) bool {
	reclaimPath := filepath.Clean(dir) + ".reclaim"
	rf, err := os.OpenFile(reclaimPath, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return false
	}
	defer rf.Close()
	if fi, err := rf.Stat(); err != nil || !fi.Mode().IsRegular() {
		return false
	}
	if syscall.Flock(int(rf.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		return false
	}
	defer syscall.Flock(int(rf.Fd()), syscall.LOCK_UN)

	fiBefore, lerr := os.Lstat(dir)
	if lerr != nil || !fiBefore.IsDir() {
		return false
	}
	rawPID, rerr := os.ReadFile(filepath.Join(dir, "pid"))
	if rerr != nil {
		return false
	}
	pid, perr := strconv.Atoi(strings.TrimSpace(string(rawPID)))
	if perr != nil || pid <= 0 || pid == os.Getpid() {
		return false
	}
	if !errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) {
		return false
	}
	fiAfter, aerr := os.Lstat(dir)
	if aerr != nil || !os.SameFile(fiBefore, fiAfter) {
		return false
	}
	forceRemoveLockDir(dir)
	_, statErr := os.Lstat(dir)
	return os.IsNotExist(statErr)
}

func (r *atFifoReader) profileLease(ctx context.Context) (func(), error) {
	dir := r.atLockDir
	deadline := time.Now().Add(5 * time.Second)
	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		err := os.Mkdir(dir, 0700)
		if err == nil {
			break
		}
		if !os.IsExist(err) {
			return nil, errors.New("副卡 AT 通道已被占用")
		}
		reclaimed := tryReclaimProfileLockDir(dir)
		if time.Now().After(deadline) {
			return nil, errors.New("副卡 AT 通道已被占用")
		}
		if reclaimed {
			continue
		}
		time.Sleep(60 * time.Millisecond)
	}
	fi, err := os.Lstat(dir)
	if err != nil || !fi.IsDir() {
		return nil, errProfileGuard
	}
	release := func() {
		if current, err := os.Lstat(dir); err == nil && os.SameFile(current, fi) {
			forceRemoveLockDir(dir)
		}
	}
	if os.WriteFile(filepath.Join(dir, "pid"), []byte(strconv.Itoa(os.Getpid())+"\n"), 0600) != nil ||
		os.WriteFile(filepath.Join(dir, "until"), []byte(strconv.FormatInt(time.Now().Unix()+120, 10)+"\n"), 0600) != nil {
		release()
		return nil, errProfileGuard
	}
	return release, nil
}

func (r *atFifoReader) ownsProfileLease() bool {
	b, err := os.ReadFile(filepath.Join(r.atLockDir, "pid"))
	return err == nil && strings.TrimSpace(string(b)) == strconv.Itoa(os.Getpid())
}

func (r *atFifoReader) activeProfile(ctx context.Context) (string, error) {
	raw, sw1, sw2, err := r.crsmLocked(ctx, 176, 0x2FE2, 0, 0, 10, "")
	id := decodeProfileID(raw)
	if err != nil || sw1 != 0x90 || sw2 != 0 || id == "" {
		return "", errProfileGuard
	}
	return id, nil
}

func (r *atFifoReader) isdrCandidates(ctx context.Context) [][]byte {
	var out [][]byte
	seen := make(map[string]bool)
	add := func(b []byte) {
		if len(b) == 0 {
			return
		}
		key := strings.ToUpper(hex.EncodeToString(b))
		if !seen[key] {
			seen[key] = true
			out = append(out, b)
		}
	}
	if len(r.isdrAID) > 0 {
		add(r.isdrAID)
	}
	for rec := 1; rec <= 8; rec++ {
		data, sw1, _, err := readEFDirRecord(func(size int) ([]byte, int, int, error) {
			return r.crsmLocked(ctx, 178, 12032, rec, 4, size, "")
		})
		if err != nil || sw1 != 0x90 || len(data) == 0 {
			break
		}
		for _, app := range parseEFDirRecord(data) {
			if strings.HasPrefix(strings.ToUpper(hex.EncodeToString(app.AID)), isdRAIDPrefix) {
				add(app.AID)
			}
		}
	}
	for _, s := range isdRFallbackAIDs {
		if b, err := hex.DecodeString(s); err == nil {
			add(b)
		}
	}
	return out
}

func (r *atFifoReader) withISDR(ctx context.Context, fn func(string, int) (bool, error)) error {
	if err := r.ensureSimReadyLocked(ctx); err != nil {
		return errProfileGuard
	}
	defaultAID, _ := hex.DecodeString(isdRAID)
	firstAID := defaultAID
	if len(r.isdrAID) > 0 {
		firstAID = r.isdrAID
	}
	ch, err := r.openChannelLocked(ctx, firstAID)
	var openedAID []byte
	if err == nil {
		openedAID = firstAID
	} else {
		for _, cand := range r.isdrCandidates(ctx) {
			if bytes.Equal(cand, firstAID) {
				continue
			}
			if c, cerr := r.openChannelLocked(ctx, cand); cerr == nil {
				ch, openedAID, err = c, cand, nil
				break
			}
		}
	}
	if err != nil {
		return errProfileGuard
	}
	r.isdrAID = bytes.Clone(openedAID)
	skipClose := false
	defer func() {
		if !skipClose {
			r.closeChannelLocked(ctx, ch)
		}
	}()
	data, err := profileStore(ctx, ch, []byte(profileGetEID), r.sendATLocked)
	if err != nil {
		return err
	}
	eid, err := parseProfileEID(data)
	if err != nil {
		return err
	}
	var fnErr error
	skipClose, fnErr = fn(eid, ch)
	return fnErr
}

func (r *atFifoReader) profileList(ctx context.Context) (view profileInventory, err error) {
	err = r.withISDR(ctx, func(eid string, ch int) (bool, error) {
		data, e := profileStore(ctx, ch, []byte(profileGetList), r.sendATLocked)
		if e != nil {
			return false, e
		}
		view, e = parseProfileList(data)
		view.eid = eid
		return false, e
	})
	return view, err
}

func (r *atFifoReader) enableProfile(ctx context.Context, expectedEID, id string) error {
	if r.slot != 2 || r.selector == nil || !r.selector.switching.Load() || !r.selector.allowed[id] {
		return errProfileGuard
	}
	refreshed := false
	err := r.withISDR(ctx, func(eid string, ch int) (bool, error) {
		if eid != expectedEID {
			return false, errProfileGuard
		}
		data, err := profileEnableRequestWithRefresh(id, true)
		if err != nil {
			return false, err
		}
		reply, err := profileStore(ctx, ch, data, r.sendATLocked)
		if err != nil {
			return false, errProfileUncertain
		}
		code, perr := parseProfileEnableReply(reply)
		if perr != nil {
			return false, errProfileUncertain
		}
		if code == 0 {
			// Skip AT+CCHC right after refresh=true succeeds so we do not collide
			// with the eUICC proactive REFRESH / UICC RESET window.
			refreshed = true
			return true, nil
		}
		if code >= 1 && code <= 4 {
			return false, fmt.Errorf("%w (%d)", errProfileRefused, code)
		}
		if code != 5 && code != 6 {
			return false, errProfileUncertain
		}
		dataNoRefresh, err := profileEnableRequestWithRefresh(id, false)
		if err != nil {
			return false, err
		}
		reply2, err := profileStore(ctx, ch, dataNoRefresh, r.sendATLocked)
		if err != nil {
			return false, errProfileUncertain
		}
		code2, perr2 := parseProfileEnableReply(reply2)
		if perr2 != nil {
			return false, errProfileUncertain
		}
		if code2 == 0 {
			return false, nil
		}
		if code2 < 1 || code2 > 6 {
			return false, errProfileUncertain
		}
		return false, fmt.Errorf("%w (%d)", errProfileRefused, code2)
	})
	if err != nil {
		return err
	}
	if refreshed && r.refreshSettle > 0 {
		timer := time.NewTimer(r.refreshSettle)
		select {
		case <-ctx.Done():
			timer.Stop()
			return errProfileUncertain
		case <-timer.C:
		}
	}
	return nil
}

// Avoid leaving a request in a FIFO with no reader, following a symlink,
// or blocking shutdown on a full pipe. Never replay a partial/failed write.
func writeProfileFIFO(ctx context.Context, path, line string) error {
	// mu300-atd reopens the read end between requests. Wait for it only
	// before writing any bytes. A failed write is always final.
	var fd int
	var err error
	deadline := time.Now().Add(2 * time.Second)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		fd, err = syscall.Open(path, syscall.O_WRONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
		if err == nil {
			break
		}
		if !errors.Is(err, syscall.ENXIO) || time.Now().After(deadline) {
			return errProfileGuard
		}
		time.Sleep(8 * time.Millisecond)
	}
	defer syscall.Close(fd)
	var stat syscall.Stat_t
	if syscall.Fstat(fd, &stat) != nil || stat.Mode&syscall.S_IFMT != syscall.S_IFIFO || len(line) > 4096 {
		return errProfileGuard
	}
	n, err := syscall.Write(fd, []byte(line))
	if err != nil || n != len(line) {
		return errProfileGuard
	}
	return nil
}
