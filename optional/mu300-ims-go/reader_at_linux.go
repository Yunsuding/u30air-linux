//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	simcard "github.com/damonto/wwan-go/sim/card"
	"github.com/damonto/wwan-go/sim/simfile"
)

var (
	reCCHO     = regexp.MustCompile(`\+CCHO:\s*(\d+)`)
	reCCHOLine = regexp.MustCompile(`(?m)^([1-9]\d*)\s*$`)
	reCGLA     = regexp.MustCompile(`\+CGLA:\s*\d+\s*,\s*"?([0-9A-Fa-f]+)"?`)
	reCRSM     = regexp.MustCompile(`\+CRSM:\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*"?([0-9A-Fa-f]*)"?)?`)
	reCGSN     = regexp.MustCompile(`(?:^|[^0-9])([0-9]{14,16})(?:[^0-9]|$)`)
)

// atFifoReader implements damonto/wwan-go/sim/card.Reader using U30 Air's
// AT FIFO broker (/run/mu300-at4 for SIM 2, /run/mu300-at for SIM 1).
// It acquires locks strictly per short command and releases immediately so
// SIM 1 WAN traffic and on-demand euicc actions never collide or deadlock.
type atFifoReader struct {
	root          string // empty on the device; isolated filesystem in FIFO tests
	selector      *profileSelector
	expectedICCID string
	isdrAID       []byte
	slot          int
	atDir         string
	cmdFIFO       string
	atLockDir     string
	seqMu         sync.Mutex
}

var _ simcard.Reader = (*atFifoReader)(nil)

func newATFIFOReader(slot int) *atFifoReader {
	return newATFIFOReaderAt(slot, "")
}

func newATFIFOReaderAt(slot int, root string) *atFifoReader {
	atDir := "/run/mu300-at4"
	if slot == 1 {
		atDir = "/run/mu300-at"
	}
	atDir = filepath.Join(root, atDir)
	return &atFifoReader{
		root:      root,
		slot:      slot,
		atDir:     atDir,
		cmdFIFO:   filepath.Join(atDir, "cmd"),
		atLockDir: filepath.Join(atDir, "lock"),
	}
}

func (r *atFifoReader) acquireLockDir(ctx context.Context, lockDir string, wait time.Duration) error {
	deadline := time.Now().Add(wait)
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		err := os.Mkdir(lockDir, 0o700)
		if err == nil {
			pidBytes := []byte(fmt.Sprintf("%d\n", os.Getpid()))
			untilBytes := []byte(fmt.Sprintf("%d\n", time.Now().Unix()+30))
			_ = os.WriteFile(filepath.Join(lockDir, "pid"), pidBytes, 0o600)
			_ = os.WriteFile(filepath.Join(lockDir, "until"), untilBytes, 0o600)
			return nil
		}
		if !os.IsExist(err) {
			return err
		}
		// Clean up dead/expired stale lock
		if rawPID, rerr := os.ReadFile(filepath.Join(lockDir, "pid")); rerr == nil {
			ownerStr := strings.TrimSpace(string(rawPID))
			if ownerStr != "" {
				alive := false
				if _, stErr := os.Stat(filepath.Join("/proc", ownerStr)); stErr == nil {
					alive = true
				}
				if !alive {
					forceRemoveLockDir(lockDir)
					continue
				}
				if cmdBytes, cerr := os.ReadFile(filepath.Join("/proc", ownerStr, "cmdline")); cerr == nil {
					cmdStr := string(cmdBytes)
					if strings.Contains(cmdStr, "mu300-atd") {
						forceRemoveLockDir(lockDir)
						continue
					}
					if rawUntil, uerr := os.ReadFile(filepath.Join(lockDir, "until")); uerr == nil {
						if due, derr := strconv.ParseInt(strings.TrimSpace(string(rawUntil)), 10, 64); derr == nil && time.Now().Unix() > due && strings.Contains(cmdStr, "mu300-at") {
							if pidInt, perr := strconv.Atoi(ownerStr); perr == nil {
								if proc, pErr := os.FindProcess(pidInt); pErr == nil {
									_ = proc.Kill()
								}
							}
							forceRemoveLockDir(lockDir)
							continue
						}
					}
				}
			}
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("SIM %d AT 串口通道正忙，请稍后重试", r.slot)
		}
		time.Sleep(60 * time.Millisecond)
	}
}

func forceRemoveLockDir(lockDir string) {
	_ = os.Remove(filepath.Join(lockDir, "pid"))
	_ = os.Remove(filepath.Join(lockDir, "until"))
	_ = os.Remove(lockDir)
}

func acquireEuiccFlock(ctx context.Context, euiccLockFile string, wait time.Duration) (*os.File, error) {
	if err := os.MkdirAll(filepath.Dir(euiccLockFile), 0o755); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(euiccLockFile, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	deadline := time.Now().Add(wait)
	for {
		if ctx.Err() != nil {
			_ = f.Close()
			return nil, ctx.Err()
		}
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return f, nil
		}
		if time.Now().After(deadline) {
			_ = f.Close()
			return nil, errors.New("eSIM / SIM 通道正忙，请稍后重试")
		}
		time.Sleep(80 * time.Millisecond)
	}
}

func (r *atFifoReader) withLocks(ctx context.Context, imeiOnly bool, fn func() error) error {
	if r.selector != nil {
		if imeiOnly {
			// The modem IMEI does not require selecting a profile, but
			// still respect deployment, SIM control and recovery locks.
			return r.exclusiveProfile(ctx, fn)
		}
		return r.selector.withProfile(ctx, r.slot, r.expectedICCID, r, fn)
	}
	return r.withATLocks(ctx, imeiOnly, fn)
}

func (r *atFifoReader) withATLocks(ctx context.Context, imeiOnly bool, fn func() error) error {
	r.seqMu.Lock()
	defer r.seqMu.Unlock()

	ef, err := acquireEuiccFlock(ctx, filepath.Join(r.root, "/run/mu300/euicc.lock"), 20*time.Second)
	if err != nil {
		return err
	}
	defer func() {
		_ = syscall.Flock(int(ef.Fd()), syscall.LOCK_UN)
		_ = ef.Close()
	}()

	if r.selector != nil {
		release, err := r.profileLease(ctx)
		if err != nil {
			return err
		}
		defer release()
	} else {
		if err := r.acquireLockDir(ctx, r.atLockDir, 20*time.Second); err != nil {
			return err
		}
		defer forceRemoveLockDir(r.atLockDir)
	}

	// Multi-line mode holds sim-control.lock and reads the runtime slot
	// directly. Unlike mu300-sim active, it must not create a missing pin.
	if r.selector != nil {
		if !r.profileSlotReady() {
			return errProfileGuard
		}
	} else if err := checkATSlot(r.slot, activeSimSlotNum(), imeiOnly); err != nil {
		return err
	}
	return fn()
}

func (r *atFifoReader) sendATLocked(ctx context.Context, cmd string, timeoutSec int) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if strings.ContainsAny(cmd, "\r\n\x00") {
		return "", errors.New("invalid control char in AT command")
	}
	if timeoutSec < 1 {
		timeoutSec = 1
	} else if timeoutSec > 90 {
		timeoutSec = 90
	}
	ansPath := filepath.Join(r.atDir, nextATAnswerName())
	_ = os.Remove(ansPath)
	_ = os.Remove(ansPath + ".part")
	defer func() {
		_ = os.Remove(ansPath)
		_ = os.Remove(ansPath + ".part")
	}()

	reqLine := fmt.Sprintf("%d %s %s\n", timeoutSec, ansPath, cmd)
	if r.selector != nil {
		if !r.ownsProfileLease() || !r.profileSlotReady() {
			return "", errProfileGuard
		}
		if err := writeProfileFIFO(ctx, r.cmdFIFO, reqLine); err != nil {
			return "", err
		}
	} else {
		fd, err := os.OpenFile(r.cmdFIFO, os.O_RDWR, 0)
		if err != nil {
			return "", fmt.Errorf("opening AT FIFO %s: %w", r.cmdFIFO, err)
		}
		defer fd.Close()
		if _, err := fd.WriteString(reqLine); err != nil {
			return "", fmt.Errorf("writing AT FIFO: %w", err)
		}
	}

	deadline := time.Now().Add(time.Duration(timeoutSec+31) * time.Second)
	for {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		if raw, err := os.ReadFile(ansPath); err == nil {
			reply := strings.TrimSpace(strings.ReplaceAll(string(raw), "\r", ""))
			if reply == "" {
				return "", errors.New("AT command timeout")
			}
			return reply, nil
		}
		if time.Now().After(deadline) {
			return "", errors.New("AT command timeout")
		}
		time.Sleep(8 * time.Millisecond)
	}
}

func activeSimSlotNum() int {
	return activeSimSlotNumAt("/", func() int {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		return parseActiveSIMSlot(exec.CommandContext(ctx, "/opt/mu300/bin/mu300-sim", "active").Output())
	})
}

func (r *atFifoReader) ensureSimReadyLocked(ctx context.Context) error {
	out, err := r.sendATLocked(ctx, "AT+CPIN?", 4)
	if err == nil && strings.Contains(out, "+CPIN: READY") {
		return nil
	}
	if r.selector != nil {
		return errProfileGuard
	}
	if err := checkATSlot(r.slot, activeSimSlotNum(), false); err != nil {
		return err
	}
	_, _ = r.sendATLocked(ctx, "AT+SFUN=2", 10)
	time.Sleep(1100 * time.Millisecond)
	out, err = r.sendATLocked(ctx, "AT+CPIN?", 4)
	if err == nil && strings.Contains(out, "+CPIN: READY") {
		return nil
	}
	return fmt.Errorf("SIM %d 未就绪 (%s)", r.slot, strings.TrimSpace(out))
}

func (r *atFifoReader) ReadIMEI(ctx context.Context) (string, error) {
	var imei string
	err := r.withLocks(ctx, true, func() error {
		out, err := r.sendATLocked(ctx, "AT+CGSN", 4)
		if err != nil {
			return err
		}
		m := reCGSN.FindStringSubmatch(out)
		if len(m) < 2 {
			return fmt.Errorf("parsing AT+CGSN response: %q", out)
		}
		imei = m[1]
		return nil
	})
	return imei, err
}

func (r *atFifoReader) crsmLocked(ctx context.Context, cmd int, fid, p1, p2, p3 int, path string) ([]byte, int, int, error) {
	at := fmt.Sprintf("AT+CRSM=%d,%d,%d,%d,%d", cmd, fid, p1, p2, p3)
	if path != "" {
		at = fmt.Sprintf(`AT+CRSM=%d,%d,%d,%d,%d,,"%s"`, cmd, fid, p1, p2, p3, path)
	}
	out, err := r.sendATLocked(ctx, at, 6)
	if err != nil {
		return nil, 0, 0, err
	}
	if r.selector != nil && (strings.Contains(out, "ERROR") || len(reCRSM.FindAllStringSubmatch(out, 2)) != 1) {
		return nil, 0, 0, errProfileGuard
	}
	m := reCRSM.FindStringSubmatch(out)
	if len(m) < 3 {
		return nil, 0, 0, fmt.Errorf("CRSM failed (%s): %s", at, out)
	}
	sw1, _ := strconv.Atoi(m[1])
	sw2, _ := strconv.Atoi(m[2])
	var data []byte
	if len(m) >= 4 && m[3] != "" {
		data, err = hex.DecodeString(m[3])
		if err != nil {
			return nil, sw1, sw2, err
		}
	}
	return data, sw1, sw2, nil
}

func (r *atFifoReader) openChannelLocked(ctx context.Context, aid []byte) (int, error) {
	aidHex := strings.ToUpper(hex.EncodeToString(aid))
	if aidHex == "" {
		return -1, errors.New("empty AID for CCHO")
	}
	out, err := r.sendATLocked(ctx, fmt.Sprintf(`AT+CCHO="%s"`, aidHex), 6)
	if err != nil {
		return -1, err
	}
	if r.selector != nil {
		return parseProfileChannel(out)
	}
	ch := parseCCHO(out)
	if ch <= 0 {
		for _, stale := range []int{1, 2, 3, 4} {
			_, _ = r.sendATLocked(ctx, fmt.Sprintf("AT+CCHC=%d", stale), 3)
		}
		out, err = r.sendATLocked(ctx, fmt.Sprintf(`AT+CCHO="%s"`, aidHex), 6)
		if err != nil {
			return -1, err
		}
		ch = parseCCHO(out)
	}
	if ch <= 0 {
		return -1, fmt.Errorf("AT+CCHO(%s) failed: %s", aidHex, out)
	}
	return ch, nil
}

func (r *atFifoReader) closeChannelLocked(ctx context.Context, ch int) {
	if ch > 0 {
		cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_, _ = r.sendATLocked(cctx, fmt.Sprintf("AT+CCHC=%d", ch), 4)
	}
}

func formatCLAForChannel(ch int, baseCLA byte) byte {
	if ch <= 3 {
		return (baseCLA & 0xFC) | byte(ch)
	}
	return 0x40 | (baseCLA & 0x10) | byte((ch-4)&0x0F)
}

func (r *atFifoReader) txAPDULocked(ctx context.Context, ch int, baseCLA, ins, p1, p2 byte, data []byte, le int) ([]byte, uint16, error) {
	cla := formatCLAForChannel(ch, baseCLA)
	var apdu []byte
	if len(data) > 0 {
		apdu = make([]byte, 0, 5+len(data)+1)
		apdu = append(apdu, cla, ins, p1, p2, byte(len(data)))
		apdu = append(apdu, data...)
		if le >= 0 {
			apdu = append(apdu, byte(le))
		}
	} else if le >= 0 {
		apdu = []byte{cla, ins, p1, p2, byte(le)}
	} else {
		apdu = []byte{cla, ins, p1, p2}
	}

	txHex := strings.ToUpper(hex.EncodeToString(apdu))
	out, err := r.sendATLocked(ctx, fmt.Sprintf(`AT+CGLA=%d,%d,"%s"`, ch, len(txHex), txHex), 25)
	if err != nil {
		return nil, 0, err
	}
	m := reCGLA.FindStringSubmatch(out)
	if len(m) < 2 {
		return nil, 0, fmt.Errorf("CGLA error (%02X %02X)", ins, p1)
	}
	raw, err := hex.DecodeString(m[1])
	if err != nil || len(raw) < 2 {
		return nil, 0, errors.New("invalid CGLA hex response")
	}
	sw := uint16(raw[len(raw)-2])<<8 | uint16(raw[len(raw)-1])
	body := raw[:len(raw)-2]

	// Handle chained T=0 0x61xx GET RESPONSE and 0x6Cxx wrong-Le automatically
	if sw>>8 == 0x6C && len(body) == 0 && len(data) == 0 {
		return r.txAPDULocked(ctx, ch, baseCLA, ins, p1, p2, nil, int(sw&0xFF))
	}
	for sw>>8 == 0x61 {
		rem := int(sw & 0xFF)
		getResp := []byte{cla, 0xC0, 0x00, 0x00, byte(rem)}
		grHex := strings.ToUpper(hex.EncodeToString(getResp))
		grOut, err := r.sendATLocked(ctx, fmt.Sprintf(`AT+CGLA=%d,%d,"%s"`, ch, len(grHex), grHex), 10)
		if err != nil {
			return body, sw, err
		}
		gm := reCGLA.FindStringSubmatch(grOut)
		if len(gm) < 2 {
			return body, sw, errors.New("GET RESPONSE failed")
		}
		gRaw, err := hex.DecodeString(gm[1])
		if err != nil || len(gRaw) < 2 {
			return body, sw, errors.New("invalid GET RESPONSE hex")
		}
		body = append(body, gRaw[:len(gRaw)-2]...)
		sw = uint16(gRaw[len(gRaw)-2])<<8 | uint16(gRaw[len(gRaw)-1])
	}
	return body, sw, nil
}

func (r *atFifoReader) selectPathLocked(ctx context.Context, ch int, path []byte) ([]byte, uint16, error) {
	if len(path) == 0 {
		return nil, 0x6A86, errors.New("empty file path")
	}
	var body []byte
	var sw uint16
	var err error
	if len(path) == 2 {
		body, sw, err = r.txAPDULocked(ctx, ch, 0x00, 0xA4, 0x00, 0x04, path, 0x00)
		if err == nil && sw == 0x9000 {
			return body, sw, nil
		}
	}
	// Stepwise selection by 2-byte DF/EF FIDs from current ADF
	for i := 0; i+2 <= len(path); i += 2 {
		seg := path[i : i+2]
		body, sw, err = r.txAPDULocked(ctx, ch, 0x00, 0xA4, 0x00, 0x04, seg, 0x00)
		if err != nil || sw != 0x9000 {
			break
		}
	}
	if err == nil && sw == 0x9000 {
		return body, sw, nil
	}
	// Fallback: SELECT by path from current ADF (P1=0x09) then MF (P1=0x08)
	for _, p1 := range []byte{0x09, 0x08} {
		body, sw, err = r.txAPDULocked(ctx, ch, 0x00, 0xA4, p1, 0x04, path, 0x00)
		if err == nil && sw == 0x9000 {
			return body, sw, nil
		}
	}
	if err != nil {
		return nil, sw, err
	}
	return body, sw, fmt.Errorf("SELECT %X failed (SW=0x%04X)", path, sw)
}

func parseCCHO(out string) int {
	if m := reCCHO.FindStringSubmatch(out); len(m) >= 2 {
		if v, err := strconv.Atoi(m[1]); err == nil {
			return v
		}
	}
	if m := reCCHOLine.FindStringSubmatch(out); len(m) >= 2 {
		if v, err := strconv.Atoi(m[1]); err == nil {
			return v
		}
	}
	return -1
}

func (r *atFifoReader) ListApplications(ctx context.Context) ([]simcard.Application, error) {
	var apps []simcard.Application
	err := r.withLocks(ctx, false, func() error {
		if err := r.ensureSimReadyLocked(ctx); err != nil {
			return err
		}
		seen := map[string]struct{}{}
		for rec := 1; rec <= 8; rec++ {
			data, sw1, _, err := readEFDirRecord(func(size int) ([]byte, int, int, error) {
				return r.crsmLocked(ctx, 178, 12032, rec, 4, size, "")
			})
			if err != nil || sw1 != 0x90 || len(data) == 0 {
				break
			}
			for _, app := range parseEFDirRecord(data) {
				key := strings.ToUpper(hex.EncodeToString(app.AID))
				if _, dup := seen[key]; !dup {
					seen[key] = struct{}{}
					apps = append(apps, app)
				}
			}
		}
		if len(apps) == 0 {
			return errors.New("EF_DIR yielded no applications")
		}
		return nil
	})
	return apps, err
}

func parseEFDirRecord(raw []byte) []simcard.Application {
	var apps []simcard.Application
	for i := 0; i < len(raw); {
		if raw[i] == 0xFF || raw[i] == 0x00 {
			i++
			continue
		}
		if i+1 >= len(raw) {
			break
		}
		tag := raw[i]
		ln := int(raw[i+1])
		if i+2+ln > len(raw) {
			break
		}
		val := raw[i+2 : i+2+ln]
		i += 2 + ln
		if tag != 0x61 {
			continue
		}
		var aid []byte
		var label string
		for j := 0; j+1 < len(val); {
			t := val[j]
			l := int(val[j+1])
			if j+2+l > len(val) {
				break
			}
			v := val[j+2 : j+2+l]
			if t == 0x4F && len(v) > 0 {
				aid = bytes.Clone(v)
			} else if t == 0x50 && len(v) > 0 {
				label = strings.TrimSpace(string(v))
			}
			j += 2 + l
		}
		if len(aid) > 0 {
			apps = append(apps, simcard.Application{AID: aid, Label: label})
		}
	}
	return apps
}

func (r *atFifoReader) FileAttributes(ctx context.Context, file simcard.FileRef) (simcard.FileAttributes, error) {
	var attrs simcard.FileAttributes
	err := r.withLocks(ctx, false, func() error {
		if len(file.AID) == 0 && len(file.Path) == 2 {
			fid := int(file.Path[0])<<8 | int(file.Path[1])
			fcp, sw1, _, err := r.crsmLocked(ctx, 192, fid, 0, 0, 0, "")
			if err == nil && sw1 == 0x90 && len(fcp) > 0 {
				var parsed simfile.FCI
				if perr := parsed.UnmarshalBinary(fcp); perr == nil {
					attrs = simcard.FileAttributes{
						FileStructure: parsed.FileStructure,
						FileType:      parsed.FileType,
						RecordSize:    parsed.RecordSize,
						RecordCount:   uint16(parsed.RecordCount),
						FileSize:      parsed.FileSize,
					}
					return nil
				}
			}
			if fid == 0x2FE2 {
				attrs = simcard.FileAttributes{
					FileStructure: simfile.StructureTransparent,
					FileType:      simfile.FileTypeWorkingEF,
					FileSize:      10,
				}
				return nil
			}
			return fmt.Errorf("CRSM GET RESPONSE failed for %X", file.Path)
		}

		ch, err := r.openChannelLocked(ctx, file.AID)
		if err != nil {
			return err
		}
		defer r.closeChannelLocked(ctx, ch)

		fcp, _, err := r.selectPathLocked(ctx, ch, file.Path)
		if err != nil {
			return err
		}
		var parsed simfile.FCI
		if err := parsed.UnmarshalBinary(fcp); err != nil {
			return fmt.Errorf("decoding FCI for %X: %w", file.Path, err)
		}
		attrs = simcard.FileAttributes{
			FileStructure: parsed.FileStructure,
			FileType:      parsed.FileType,
			RecordSize:    parsed.RecordSize,
			RecordCount:   uint16(parsed.RecordCount),
			FileSize:      parsed.FileSize,
		}
		return nil
	})
	return attrs, err
}

func (r *atFifoReader) ReadTransparent(ctx context.Context, req simcard.TransparentRead) ([]byte, error) {
	var result []byte
	err := r.withLocks(ctx, false, func() error {
		if len(req.File.AID) == 0 && len(req.File.Path) == 2 {
			fid := int(req.File.Path[0])<<8 | int(req.File.Path[1])
			readLen := int(req.Length)
			if readLen == 0 {
				readLen = 10
			}
			data, sw1, _, err := r.crsmLocked(ctx, 176, fid, int(req.Offset>>8), int(req.Offset&0xFF), readLen, "")
			if err != nil || sw1 != 0x90 {
				return fmt.Errorf("CRSM READ BINARY %X failed (sw1=%d): %w", req.File.Path, sw1, err)
			}
			result = data
			return nil
		}

		ch, err := r.openChannelLocked(ctx, req.File.AID)
		if err != nil {
			return err
		}
		defer r.closeChannelLocked(ctx, ch)

		fcp, _, err := r.selectPathLocked(ctx, ch, req.File.Path)
		if err != nil {
			return err
		}
		total := int(req.Length)
		if total == 0 {
			var parsed simfile.FCI
			if err := parsed.UnmarshalBinary(fcp); err != nil {
				return err
			}
			if int(parsed.FileSize) > int(req.Offset) {
				total = int(parsed.FileSize) - int(req.Offset)
			}
		}
		if total == 0 {
			return nil
		}

		out := make([]byte, 0, total)
		off := int(req.Offset)
		for len(out) < total {
			chunk := min(240, total-len(out))
			part, sw, err := r.txAPDULocked(ctx, ch, 0x00, 0xB0, byte(off>>8), byte(off&0xFF), nil, chunk)
			if err != nil {
				return err
			}
			if sw != 0x9000 || len(part) == 0 {
				break
			}
			out = append(out, part...)
			off += len(part)
		}
		result = out
		return nil
	})
	return result, err
}

func (r *atFifoReader) ReadRecord(ctx context.Context, req simcard.RecordRead) ([]byte, error) {
	var result []byte
	err := r.withLocks(ctx, false, func() error {
		ch, err := r.openChannelLocked(ctx, req.File.AID)
		if err != nil {
			return err
		}
		defer r.closeChannelLocked(ctx, ch)

		fcp, _, err := r.selectPathLocked(ctx, ch, req.File.Path)
		if err != nil {
			return err
		}
		recLen := int(req.Length)
		if recLen == 0 {
			var parsed simfile.FCI
			if err := parsed.UnmarshalBinary(fcp); err == nil && parsed.RecordSize > 0 {
				recLen = int(parsed.RecordSize)
			} else {
				recLen = 64
			}
		}
		part, sw, err := r.txAPDULocked(ctx, ch, 0x00, 0xB2, byte(req.Record), 0x04, nil, recLen)
		if err != nil {
			return err
		}
		if sw != 0x9000 {
			return fmt.Errorf("READ RECORD %d for %X failed (SW=0x%04X)", req.Record, req.File.Path, sw)
		}
		result = part
		return nil
	})
	return result, err
}

func (r *atFifoReader) Authenticate3G(ctx context.Context, req simcard.AuthenticateRequest) ([]byte, error) {
	if len(req.Rand) != 16 || len(req.AUTN) != 16 {
		return nil, errors.New("RAND and AUTN must each be 16 bytes")
	}
	var payload []byte
	err := r.withLocks(ctx, false, func() error {
		// Bind AKA to the same card as the selected policy. A profile may
		// change between IMS registration and a later network challenge.
		if r.expectedICCID != "" {
			data, sw1, _, err := r.crsmLocked(ctx, 176, 0x2FE2, 0, 0, 10, "")
			if err != nil || sw1 != 0x90 || !matchesICCID(r.expectedICCID, data) {
				return errors.New("无法确认当前 SIM 与会话一致，已停止本次认证")
			}
		}
		ch, err := r.openChannelLocked(ctx, req.AID)
		if err != nil {
			return err
		}
		defer r.closeChannelLocked(ctx, ch)

		data := make([]byte, 0, 34)
		data = append(data, byte(len(req.Rand)))
		data = append(data, req.Rand...)
		data = append(data, byte(len(req.AUTN)))
		data = append(data, req.AUTN...)

		body, sw, err := r.txAPDULocked(ctx, ch, 0x00, 0x88, 0x00, 0x81, data, 0x00)
		if err != nil {
			return err
		}
		if sw != 0x9000 {
			return fmt.Errorf("USIM AUTHENTICATE failed (SW=0x%04X)", sw)
		}
		payload = body
		return nil
	})
	return payload, err
}

func (r *atFifoReader) SMSPPDownload(_ context.Context, _ simcard.SMSPPDownloadRequest) (simcard.SMSPPDownloadResponse, error) {
	return simcard.SMSPPDownloadResponse{SW1: 0x90, SW2: 0x00}, nil
}

func (r *atFifoReader) Close() error {
	return nil
}
