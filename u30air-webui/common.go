package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

type M = map[string]any
type backend struct {
	handle func(string, M) M
	start  func(context.Context)
}

var backends = map[string]backend{}
var commands = map[string]func([]string) int{}

func registerBackend(name string, handle func(string, M) M, start func(context.Context)) {
	if _, ok := backends[name]; ok {
		panic("duplicate backend " + name)
	}
	backends[name] = backend{handle, start}
}
func registerCLI(name string, fn func([]string) int) {
	if commands[name] != nil {
		panic("duplicate command " + name)
	}
	commands[name] = fn
}
func callBackend(name, method string, q M) M {
	if b, ok := backends[name]; ok {
		return b.handle(method, q)
	}
	return nil
}
func str(v any) string {
	if v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return fmt.Sprint(v)
}
func num(v any, fallback int) int {
	switch n := v.(type) {
	case float64:
		return int(n)
	case int:
		return n
	case bool:
		if n {
			return 1
		}
		return 0
	}
	n, e := strconv.Atoi(strings.TrimSpace(str(v)))
	if e != nil {
		return fallback
	}
	return n
}
func truth(v any) bool {
	switch strings.ToLower(strings.TrimSpace(str(v))) {
	case "", "0", "off", "no", "false", "none", "disabled", "null":
		return false
	}
	return true
}
func obj(v any) M {
	if x, ok := v.(M); ok && x != nil {
		return x
	}
	return M{}
}
func arr(v any) []any {
	switch a := v.(type) {
	case []any:
		return a
	case []M:
		r := make([]any, len(a))
		for i := range a {
			r[i] = a[i]
		}
		return r
	case []string:
		r := make([]any, len(a))
		for i := range a {
			r[i] = a[i]
		}
		return r
	}
	return []any{}
}
func failure(msg string) M { return M{"ok": 0, "error": msg} }

// Only set by isolated tests. Never redirect privileged file paths through environment variables.
var testRoot string
var commandMock func(time.Duration, []byte, string, ...string) (string, error)
var commandEnvMock func(time.Duration, []string, []byte, string, ...string) (string, error)

func pathFor(name string) string {
	if testRoot == "" {
		return name
	}
	name = filepath.Clean(name)
	if path, err := filepath.Rel(testRoot, name); err == nil && (path == "." || filepath.IsLocal(path)) {
		return name
	}
	return filepath.Join(testRoot, filepath.Clean("/"+strings.TrimPrefix(name, filepath.VolumeName(name))))
}
func readText(path string) string {
	b, _ := os.ReadFile(pathFor(path))
	return strings.TrimSpace(string(b))
}

// The eUICC callers also update display snapshots in place. Carry a failed
// read through those map-only APIs so a transient error cannot turn into a
// successful save. A decoded JSON value can never implement error.
const snapshotReadError = "_read_error"

func readJSON(path string) M {
	m, err := readJSONObject(pathFor(path))
	if err != nil {
		if path == simSlotFile || path == euMetaFile {
			return M{snapshotReadError: err}
		}
		return M{}
	}
	return m
}

// The caller resolves the path (panel or VPN root). Only a missing file
// can start an empty read-modify-write transaction.
func readJSONObject(path string) (M, error) {
	return readJSONObjectOr(path, M{})
}

func readJSONObjectOr(path string, missing M) (M, error) {
	b, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		if _, statErr := os.Lstat(path); os.IsNotExist(statErr) {
			return missing, nil
		}
	}
	if err != nil {
		return nil, err
	}
	var m M
	if json.Unmarshal(b, &m) != nil || m == nil {
		return nil, errors.New("JSON 文件格式无效")
	}
	return m, nil
}
func saveJSON(path string, v any) error {
	if doc, ok := v.(M); ok {
		if err, failed := doc[snapshotReadError].(error); failed {
			return err
		}
	}
	b, e := json.Marshal(v)
	if e != nil {
		return e
	}
	return writeAtomic(path, append(b, '\n'), 0600)
}

// The temporary file has already been synced. Persist the rename before
// continuing an eSIM submission or consuming a durable SMS reference.
func saveDurableJSON(name string, value any) error {
	if err := saveJSON(name, value); err != nil || runtime.GOOS != "linux" {
		return err
	}
	dir, err := os.Open(filepath.Dir(pathFor(name)))
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func writeAtomic(path string, data []byte, mode os.FileMode) error {
	path = pathFor(path)
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}
	f, e := os.CreateTemp(dir, ".u30tmp-")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if _, e = f.Write(data); e == nil {
		e = f.Chmod(mode)
	}
	if e == nil {
		e = f.Sync()
	}
	if err := f.Close(); e == nil {
		e = err
	}
	if e != nil {
		return e
	}
	return os.Rename(f.Name(), path)
}
func runCmd(t time.Duration, name string, args ...string) (string, error) {
	return runInput(t, nil, name, args...)
}
func runInput(t time.Duration, input []byte, name string, args ...string) (string, error) {
	return runEnv(t, nil, input, name, args...)
}
func runEnv(t time.Duration, env []string, input []byte, name string, args ...string) (string, error) {
	if commandEnvMock != nil {
		return commandEnvMock(t, env, input, name, args...)
	}
	if commandMock != nil {
		return commandMock(t, input, name, args...)
	}
	if testRoot != "" {
		return "", errors.New("command disabled under test root")
	}
	ctx, cancel := context.WithTimeout(context.Background(), t)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.WaitDelay = 2 * time.Second
	if env != nil {
		cmd.Env = append(os.Environ(), env...)
	}
	if input != nil {
		cmd.Stdin = bytes.NewReader(input)
	}
	b, e := cmd.Output()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	return strings.TrimSpace(string(b)), e
}
func activeSlot() int {
	if _, err := os.Stat(pathFor("/run/mu300/sim-active-unknown")); err == nil {
		return 0
	}
	for _, p := range []string{"/run/mu300/sim-slot", "/etc/mu300/sim-slot", "/etc/mu300-sim-slot"} {
		switch readText(p) {
		case "0":
			return 1
		case "1":
			return 2
		}
	}
	return 0
}

const maxBackupRequest = 6 << 20 // mu300-api limit after JSON escaping

var backupImportLock sync.Mutex

// The system has one replaceable job, and its "started" field has only second
// precision. The marker is rewritten once per job, even for two of the same kind.
func backupJobRevision() string {
	info, err := os.Stat(pathFor("/run/mu300-api/job/started"))
	if os.IsNotExist(err) {
		return "none"
	}
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		return ""
	}
	return strconv.FormatInt(info.ModTime().UnixNano(), 10)
}

func muAPI(method string, q M) M {
	var env []string
	targetSlot := 0
	if q == nil {
		q = M{}
	}
	group, _, _ := strings.Cut(method, ".")
	if group == "sms" || group == "ussd" || group == "at" {
		if (group == "sms" || group == "ussd") && q["slot"] == nil && simStandbyProtected() {
			q = maps.Clone(q)
			q["slot"] = simActive()
		}
		if slot, ok := q["slot"]; ok {
			targetSlot = simSlot(q, 0)
			q = maps.Clone(q)
			delete(q, "slot")
			if str(slot) != "1" && str(slot) != "2" {
				return failure("invalid_slot")
			}
			dir := "/run/mu300-at"
			if str(slot) == "2" {
				if group == "sms" || group == "ussd" {
					if deny := commStandbyGuard(method, 2); deny != nil {
						return deny
					}
					if method == "sms.read" && simStandbyProtected() {
						return failure("SIM 2 双待时请通过短信列表读取")
					}
					if commBusy(2) {
						return failure("SIM 2 独立通道未就绪")
					}
					dir = cellBrokerDir(2)
				} else if commFile(dir+"4/cmd") || commFile("/run/mu300-radio-freeze") {
					dir += "4"
				}
			}
			env = []string{"MU300_SIM_SLOT=" + strconv.Itoa(num(slot, 1)-1), "MU300_AT_DIR=" + dir}
			if method == "sms.list" && str(slot) == "2" && simStandbyProtected() {
				if !commStandbyReady() {
					return failure("SIM 2 双待通道未就绪")
				}
				env = append(env, "MU300_SMS_STANDBY=1")
			}
		}
	}
	timeout := 25 * time.Second
	switch group {
	case "ussd", "sms", "radio", "sim", "at":
		timeout = 95 * time.Second
	case "backup":
		timeout = 145 * time.Second
	}
	var revision string
	if method == "backup.import" {
		if !backupImportLock.TryLock() {
			return M{"ok": 0, "accepted": false, "error": "busy"}
		}
		defer backupImportLock.Unlock()
		file, _ := q["file"].(string)
		if len(file) == 0 || len(file) > 4<<20 {
			return M{"ok": 0, "accepted": false, "error": "invalid_backup_size"}
		}
		revision = backupJobRevision()
		if expected, exists := q["expected_job"]; exists {
			if revision == "" || expected != revision {
				return M{"ok": 0, "accepted": false, "error": "job_changed"}
			}
			q = maps.Clone(q)
			delete(q, "expected_job")
		}
	} else if method == "job.status" || method == "vpn.engine_install" {
		revision = backupJobRevision()
	}
	b, e := json.Marshal(q)
	if e != nil {
		return failure("invalid_request")
	}
	if method == "backup.import" && len(b) > maxBackupRequest {
		return M{"ok": 0, "accepted": false, "error": "payload_too_large"}
	}
	invalidateCache := func(res M) {
		switch method {
		case "at.send":
			if targetSlot == 1 || targetSlot == 2 {
				euCachePut(targetSlot, nil)
			} else {
				euCacheInvalidateAll()
			}
		case "backup.import":
			if !truth(q["dry_run"]) && res != nil && truth(res["ok"]) {
				euCacheInvalidateAll()
			}
		case "job.status":
			job := obj(res["job"])
			if job["kind"] == "backup-import" && !truth(job["running"]) {
				euCacheInvalidateAll()
			}
		}
	}
	out, e := runEnv(timeout, env, b, "/usr/local/bin/mu300-api", method)
	if errors.Is(e, context.DeadlineExceeded) {
		invalidateCache(nil)
		return failure("timeout")
	}
	lines := strings.Split(out, "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		var result M
		if json.Unmarshal([]byte(lines[i]), &result) == nil && result != nil {
			if method == "backup.import" {
				after := backupJobRevision()
				switch {
				case !truth(result["ok"]):
					result["accepted"] = false
				case truth(q["dry_run"]):
					if after == "" || after != revision {
						return M{"ok": 0, "accepted": false, "error": "job_changed"}
					}
					result["job_revision"] = after
				case result["job"] == "backup-import":
					if after == "" || after == "none" || after == revision {
						return M{"ok": 0, "needs_confirmation": true, "error": "unknown_job"}
					}
					result["job_revision"] = after
				}
			} else if method == "vpn.engine_install" && truth(result["ok"]) && result["job"] == "vpn-engine" {
				after := backupJobRevision()
				if revision == "" || after == "" || after == "none" || after == revision {
					return M{"ok": 0, "needs_confirmation": true, "error": "unknown_job"}
				}
				result["job_revision"] = after
			} else if kind := obj(result["job"])["kind"]; method == "job.status" && (kind == "backup-import" || kind == "vpn-engine") {
				if revision != "" && revision != "none" && revision == backupJobRevision() {
					result["job_revision"] = revision
				}
			}
			invalidateCache(result)
			return result
		}
	}
	invalidateCache(nil)
	if e != nil {
		return failure(e.Error())
	}
	if out != "" {
		return M{"ok": 1, "text": out}
	}
	return failure("empty_response")
}
