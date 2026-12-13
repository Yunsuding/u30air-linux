//go:build linux

package main

import (
	"context"
	"encoding/hex"
	"errors"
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
		if !os.IsExist(err) || time.Now().After(deadline) {
			return nil, errors.New("副卡 AT 通道已被占用")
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

func (r *atFifoReader) withISDR(ctx context.Context, fn func(string, int) error) error {
	if err := r.ensureSimReadyLocked(ctx); err != nil {
		return errProfileGuard
	}
	aid, _ := hex.DecodeString(isdRAID)
	ch, err := r.openChannelLocked(ctx, aid)
	if err != nil {
		return errProfileGuard
	}
	defer r.closeChannelLocked(ctx, ch)
	data, err := profileStore(ctx, ch, []byte(profileGetEID), r.sendATLocked)
	if err != nil {
		return err
	}
	eid, err := parseProfileEID(data)
	if err != nil {
		return err
	}
	return fn(eid, ch)
}

func (r *atFifoReader) profileList(ctx context.Context) (view profileInventory, err error) {
	err = r.withISDR(ctx, func(eid string, ch int) error {
		data, e := profileStore(ctx, ch, []byte(profileGetList), r.sendATLocked)
		if e != nil {
			return e
		}
		view, e = parseProfileList(data)
		view.eid = eid
		return e
	})
	return view, err
}

func (r *atFifoReader) enableProfile(ctx context.Context, expectedEID, id string) error {
	if r.slot != 2 || r.selector == nil || !r.selector.switching.Load() || !r.selector.allowed[id] {
		return errProfileGuard
	}
	return r.withISDR(ctx, func(eid string, ch int) error {
		if eid != expectedEID {
			return errProfileGuard
		}
		data, err := profileEnableRequest(id)
		if err != nil {
			return err
		}
		reply, err := profileStore(ctx, ch, data, r.sendATLocked)
		if err != nil || string(reply) != "\xBF\x31\x03\x80\x01\x00" {
			return errProfileUncertain
		}
		return nil
	})
}

// Avoid leaving a request in a FIFO with no reader, following a symlink,
// or blocking shutdown on a full pipe. Never replay a partial/failed write.
func writeProfileFIFO(ctx context.Context, path, line string) error {
	// mu300-atd reopens the read end between requests. Wait for it only
	// before writing any bytes. A failed write is always final.
	var fd int
	var err error
	deadline := time.Now().Add(250 * time.Millisecond)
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
