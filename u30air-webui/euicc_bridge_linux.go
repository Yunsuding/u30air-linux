package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

func init() {
	euPlatformSession = euStartLinux
	euLockDeploy = func(path string) (func(), error) {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
		if err != nil {
			return nil, errors.New("无法打开部署互斥锁，已取消写卡")
		}
		if err = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			f.Close()
			return nil, errors.New("设备正在部署、恢复或写卡，无法操作 eSIM")
		}
		// Never unlink the lock file: installers must open the same inode.
		return func() { f.Close() }, nil
	}
	euControlBusy = func(path string) bool {
		f, e := os.Open(path)
		if e != nil {
			return !os.IsNotExist(e)
		}
		defer f.Close()
		return syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil
	}
}

func euIOCtl(f *os.File, request uintptr, data unsafe.Pointer) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), request, uintptr(data))
	runtime.KeepAlive(f)
	runtime.KeepAlive(data)
	if errno != 0 {
		return errno
	}
	return nil
}

// /dev/ptmx works with the existing Unisoc kernel and needs no C runtime.
func euOpenPTY() (*os.File, *os.File, error) {
	master, e := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY|syscall.O_NONBLOCK, 0)
	if e != nil {
		return nil, nil, e
	}
	var slave *os.File
	fail := func(err error) (*os.File, *os.File, error) {
		if slave != nil {
			slave.Close()
		}
		master.Close()
		return nil, nil, err
	}
	var n uint32
	if e = euIOCtl(master, syscall.TIOCSPTLCK, unsafe.Pointer(&n)); e != nil {
		return fail(e)
	}
	if e = euIOCtl(master, syscall.TIOCGPTN, unsafe.Pointer(&n)); e != nil {
		return fail(e)
	}
	slave, e = os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	if e != nil {
		return fail(e)
	}
	var attr syscall.Termios
	if e = euIOCtl(slave, syscall.TCGETS, unsafe.Pointer(&attr)); e != nil {
		return fail(e)
	}
	attr.Lflag &^= syscall.ECHO | syscall.ICANON
	attr.Iflag &^= syscall.ICRNL | syscall.INLCR | syscall.IGNCR
	attr.Oflag &^= syscall.OPOST
	if e = euIOCtl(slave, syscall.TCSETS, unsafe.Pointer(&attr)); e != nil {
		return fail(e)
	}
	return master, slave, nil
}

func euFlock(file string) (*os.File, error) {
	if err := os.MkdirAll(filepath.Dir(file), 0755); err != nil {
		return nil, err
	}
	f, e := os.OpenFile(file, os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return nil, e
	}
	end := time.Now().Add(45 * time.Second)
	for {
		e = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if e == nil {
			return f, nil
		}
		if !errors.Is(e, syscall.EAGAIN) || time.Now().After(end) {
			f.Close()
			return nil, errors.New("已有另一项 eSIM 写卡或切卡操作正在执行，请稍候")
		}
		time.Sleep(150 * time.Millisecond)
	}
}

// The broker and legacy clients coordinate via mkdir, not flock. Never
// remove a live client's lease on the strength of a timestamp alone.
func euLease(dir string, busy func() bool) (func(), error) {
	lock := filepath.Join(dir, "lock")
	owner := filepath.Join(lock, "pid")
	until := filepath.Join(lock, "until")
	end := time.Now().Add(35 * time.Second)
	pid := strconv.Itoa(os.Getpid())
	clear := func(info os.FileInfo) {
		if current, e := os.Stat(lock); e == nil && info != nil && os.SameFile(info, current) {
			_ = os.Remove(owner)
			_ = os.Remove(until)
			_ = os.Remove(lock)
		}
	}
	for !time.Now().After(end) {
		if busy() {
			return nil, errors.New("正在切卡，请稍后操作")
		}
		err := os.Mkdir(lock, 0700)
		fi, _ := os.Lstat(lock)
		if err == nil {
			if err = os.WriteFile(owner, []byte(pid+"\n"), 0600); err == nil {
				err = os.WriteFile(until, []byte(fmt.Sprintf("%d\n", time.Now().Unix()+120)), 0600)
			}
			if err != nil {
				clear(fi)
				return nil, err
			}
			return func() { clear(fi) }, nil
		}
		if !os.IsExist(err) {
			return nil, err
		}
		if fi != nil && fi.IsDir() {
			raw, _ := os.ReadFile(owner)
			other, _ := strconv.Atoi(strings.TrimSpace(string(raw)))
			stale := other <= 0 && time.Since(fi.ModTime()) > 15*time.Second
			if other > 0 {
				stale = errors.Is(syscall.Kill(other, 0), syscall.ESRCH)
				if !stale && !euExists(filepath.Join(dir, "owner")) && !euExists(until) {
					cmdline, _ := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", other))
					for _, a := range strings.Split(string(cmdline), "\x00") {
						if filepath.Base(a) == "mu300-atd" {
							stale = true
						}
					}
				}
			}
			if stale {
				clear(fi)
			}
		}
		time.Sleep(80 * time.Millisecond)
	}
	return nil, errors.New("AT 通道正忙，请稍后重试")
}

var euAnswerSeq atomic.Uint64

func euSendFIFO(ctx context.Context, dir, cmd string, seconds int, busy func() bool) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if busy() {
		return "", errors.New("正在切卡，已停止 eSIM 操作")
	}
	if strings.ContainsAny(cmd, "\r\n\x00") || seconds < 1 || seconds > 90 {
		return "", errors.New("非法 AT 命令")
	}
	lease := filepath.Join(dir, "lock")
	raw, err := os.ReadFile(filepath.Join(lease, "pid"))
	if err != nil || strings.TrimSpace(string(raw)) != strconv.Itoa(os.Getpid()) {
		return "", errors.New("AT 通道锁已失效")
	}
	if err = os.WriteFile(filepath.Join(lease, "until"), []byte(fmt.Sprintf("%d\n", time.Now().Unix()+int64(seconds)+60)), 0600); err != nil {
		return "", err
	}
	// A late response from a previous request must not satisfy this one.
	answer := filepath.Join(dir, fmt.Sprintf("answer.%d%020d", os.Getpid(), euAnswerSeq.Add(1)))
	defer os.Remove(answer)
	defer os.Remove(answer + ".part")
	fd, err := syscall.Open(filepath.Join(dir, "cmd"), syscall.O_RDWR|syscall.O_CLOEXEC|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return "", err
	}
	defer syscall.Close(fd)
	var mode syscall.Stat_t
	if syscall.Fstat(fd, &mode) != nil || mode.Mode&syscall.S_IFMT != syscall.S_IFIFO {
		return "", errors.New("AT 通道不是命名管道")
	}
	request := []byte(fmt.Sprintf("%d %s %s\n", seconds, answer, cmd))
	if len(request) > 4096 {
		return "", errors.New("AT 命令过长")
	}
	n, err := syscall.Write(fd, request)
	if err != nil || n != len(request) {
		return "", errors.New("AT 通道写入失败")
	}
	expires := time.NewTimer(time.Duration(seconds+31) * time.Second)
	defer expires.Stop()
	tick := time.NewTicker(8 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-expires.C:
			return "", errors.New("AT 命令响应超时")
		case <-tick.C:
			data, e := os.ReadFile(answer)
			if e == nil {
				reply := strings.TrimSpace(strings.ReplaceAll(string(data), "\r", ""))
				if reply == "" {
					return "", errors.New("AT 命令响应超时")
				}
				return reply, nil
			}
			if !os.IsNotExist(e) {
				return "", e
			}
		}
	}
}

func euStartLinux(path func(string) string, slot int, active func() int, progress euProgress) (euSession, error) {
	var binary string
	for _, p := range []string{os.Getenv("MU300_LPAC_BIN"), "/opt/mu300/bin/lpac", "/usr/local/bin/lpac", "/usr/bin/lpac"} {
		if filepath.IsAbs(p) {
			if resolved, e := exec.LookPath(path(p)); e == nil {
				binary = resolved
				break
			}
		}
	}
	if binary == "" {
		return nil, errors.New("未找到 lpac 核心组件")
	}
	dir := path(cellBrokerDir(slot))
	busy := func() bool { return euSwitchBusy(path) }
	if busy() {
		return nil, errors.New("当前正在执行双卡切换")
	}
	if !euExists(filepath.Join(dir, "cmd")) {
		return nil, fmt.Errorf("SIM %d 独立 AT 通道未就绪，请先开启热备", slot)
	}
	lock, e := euFlock(path("/run/mu300/euicc.lock"))
	if e != nil {
		return nil, e
	}
	release, e := euLease(dir, busy)
	if e != nil {
		lock.Close()
		return nil, e
	}
	unlock := func() { release(); lock.Close() }
	ctx, cancel := context.WithCancel(context.Background())
	fail := func(e error) (euSession, error) { cancel(); unlock(); return nil, e }
	send := func(cmd string, sec int) (string, error) { return euSendFIFO(ctx, dir, cmd, sec, busy) }
	pin, e := send("AT+CPIN?", 4)
	if e != nil {
		return fail(e)
	}
	if !strings.Contains(pin, "+CPIN: READY") && active != nil && active() == 3-slot {
		if _, e = send("AT+SFUN=2", 10); e != nil {
			return fail(e)
		}
		time.Sleep(1200 * time.Millisecond)
		pin, e = send("AT+CPIN?", 4)
	}
	if e != nil || !strings.Contains(pin, "+CPIN: READY") {
		return fail(fmt.Errorf("SIM %d 未检测到就绪卡片", slot))
	}
	master, slave, e := euOpenPTY()
	if e != nil {
		return fail(e)
	}
	b := &euBridge{send: send, progress: progress}
	stopped := make(chan struct{})
	go func() { defer close(stopped); b.serve(master) }()
	return &euNative{bridge: b, lpac: binary, slave: slave.Name(), prepare: func(cmd *exec.Cmd) {
		cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	}, release: func() {
		cancel()
		slave.Close()
		master.Close()
		<-stopped
		// CCHC must never run after the lock is released or during a SIM switch.
		for ch := range b.channels {
			_, _ = euSendFIFO(context.Background(), dir, fmt.Sprintf("AT+CCHC=%d", ch), 3, busy)
		}
		unlock()
	}}, nil
}
