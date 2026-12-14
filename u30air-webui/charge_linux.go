package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

const chargeNode = "/dev/sqc_chg_node"
const chargeOffset = 273

func init() { registerCLI("mu300-sqc-charge", chargeCLI) }
func chargeOpen(write bool) (*os.File, error) {
	if os.Geteuid() != 0 || readText("/proc/sys/kernel/osrelease") != "5.4.254-gb50db5b6224c" || testRoot != "" {
		return nil, errors.New("unsupported SQC ABI or access denied")
	}
	mode := os.O_RDONLY
	if write {
		mode = os.O_RDWR
	}
	f, e := os.OpenFile(chargeNode, mode|syscall.O_NOFOLLOW, 0)
	if e != nil {
		return nil, e
	}
	var st syscall.Stat_t
	if syscall.Fstat(int(f.Fd()), &st) == nil && st.Mode&syscall.S_IFMT == syscall.S_IFCHR {
		d := uint64(st.Rdev)
		maj := d>>8&0xfff | d>>32&0xfffff000
		minr := d&255 | d>>12&0xffffff00
		if fmt.Sprintf("%d:%d", maj, minr) == readText("/sys/class/sqc_chg_node/sqc_chg_node/dev") {
			return f, nil
		}
	}
	f.Close()
	return nil, errors.New("SQC device mismatch")
}
func chargeRead(f *os.File) (int, error) {
	if _, e := f.Seek(chargeOffset, 0); e != nil {
		return -1, e
	}
	var data [4]byte
	n, e := f.Read(data[:])
	v := binary.LittleEndian.Uint32(data[:])
	if e != nil || n != 4 || v > 1 {
		return -1, errors.New("invalid SQC state")
	}
	return int(v), nil
}
func chargeObserve() int {
	f, e := chargeOpen(false)
	if e != nil {
		return -1
	}
	defer f.Close()
	v, _ := chargeRead(f)
	return v
}
func chargeWrite(f *os.File, v int) error {
	if _, e := f.Seek(chargeOffset, 0); e != nil {
		return e
	}
	var data [4]byte
	binary.LittleEndian.PutUint32(data[:], uint32(v))
	if n, e := f.Write(data[:]); e != nil || n != 4 {
		return errors.New("SQC write failed")
	}
	return nil
}
func updateRegister(addr, v int) error {
	return writeKnob(regPath, fmt.Sprintf("0 %02x %02x", addr, v))
}
func chargeTune(enabled bool) error {
	r, e := checkedRegs()
	if e != nil || r[0]&128 != 0 || r[1]&32 != 0 {
		return e
	}
	for _, dev := range []string{"bq2560x_charger", "battery"} {
		usb := readText(supplyDir + dev + "/usb_type")
		if strings.Contains(usb, "[SDP]") {
			if r[0]&31 > 4 {
				if e = updateRegister(0, r[0]&^31|4); e != nil {
					return e
				}
			}
			break
		}
		if strings.Contains(usb, "[DCP]") || strings.Contains(usb, "[CDP]") || strings.Contains(usb, "[C]") || strings.Contains(usb, "[PD]") || strings.Contains(usb, "[PD_DRP]") || strings.Contains(usb, "[BrickID]") {
			if r[0]&31 < 14 {
				if e = updateRegister(0, r[0]&^31|14); e != nil {
					return e
				}
			}
			break
		}
	}
	if v, ok := r[2]; enabled && ok {
		full := truth(powerConfig()["FULL_ONCE"])
		if full && v&63 == 16 {
			return updateRegister(2, v&^63|34)
		}
		if !full && v&63 > 16 {
			return updateRegister(2, v&^63|16)
		}
	}
	return nil
}
func setCharge(f *os.File, v int) (err error) {
	r, e := checkedRegs()
	if e != nil {
		return e
	}
	if v == 1 && r[1]&32 != 0 {
		return errors.New("USB OTG active")
	}
	if v == 1 && r[0]&128 != 0 {
		if e = updateRegister(0, r[0]&^128); e != nil {
			return e
		}
		r, e = checkedRegs()
		if e != nil || r[0]&128 != 0 {
			return errors.New("HIZ still active")
		}
	}
	current, e := chargeRead(f)
	if e != nil {
		return e
	}
	defer func() {
		if err != nil && v == 1 {
			_ = chargeWrite(f, 0)
		}
	}()
	if current == v && ((r[1]>>4)&1) == v {
		if v == 1 && r[5]&48 != 0 {
			if e = updateRegister(5, r[5]&^48); e != nil {
				return e
			}
			after, e := checkedRegs()
			if e != nil {
				return e
			}
			got, e := chargeRead(f)
			if e != nil || got != v || after[1]>>4&1 != v || after[0]&128 != r[0]&128 || after[1]&32 != r[1]&32 || after[5]&48 != 0 {
				return errors.New("SQC hardware verification failed")
			}
		}
		return chargeTune(v == 1)
	}
	if e = chargeWrite(f, v); e != nil {
		return e
	}
	after, e := checkedRegs()
	if e != nil {
		return e
	}
	if v == 1 && after[5]&48 != 0 {
		if e = updateRegister(5, after[5]&^48); e != nil {
			return e
		}
		after, e = checkedRegs()
		if e != nil {
			return e
		}
	}
	got, e := chargeRead(f)
	if e != nil || got != v || after[1]>>4&1 != v || after[0]&128 != r[0]&128 || after[1]&32 != r[1]&32 || v == 1 && after[5]&48 != 0 {
		return errors.New("SQC hardware verification failed")
	}
	return chargeTune(v == 1)
}
func chargeRun(cmd string) (int, error) {
	write := cmd != "get" && cmd != "hiz-get"
	if write {
		lockPath := pathFor("/run/mu300-sqc-charge.lock")
		if e := os.MkdirAll(filepath.Dir(lockPath), 0755); e != nil {
			return -1, e
		}
		lf, e := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0600)
		if e != nil {
			return -1, e
		}
		defer lf.Close()
		if e = syscall.Flock(int(lf.Fd()), syscall.LOCK_EX); e != nil {
			return -1, e
		}
	}
	f, e := chargeOpen(write)
	if e != nil {
		return -1, e
	}
	defer f.Close()
	r, e := checkedRegs()
	if e != nil {
		return -1, e
	}
	switch cmd {
	case "get":
		return chargeRead(f)
	case "on", "off":
		if e = setCharge(f, num(cmd == "on", 0)); e != nil {
			return -1, e
		}
		return chargeRead(f)
	case "hiz-get":
		return r[0] >> 7, nil
	case "hiz-on", "hiz-off":
		on := cmd == "hiz-on"
		if on {
			if r[1]&32 != 0 {
				return -1, errors.New("USB OTG active")
			}
			if e = setCharge(f, 0); e != nil {
				return -1, e
			}
			r, e = checkedRegs()
			if e != nil {
				return -1, e
			}
		}
		target := r[0] &^ 128
		if on {
			target = target&^31 | 14 | 128
		}
		if target != r[0] {
			if e = updateRegister(0, target); e != nil {
				return -1, e
			}
		}
		r, e = checkedRegs()
		if e != nil || (r[0]&128 != 0) != on {
			return -1, errors.New("HIZ verification failed")
		}
		if !on {
			v, e := chargeRead(f)
			if e != nil {
				return -1, e
			}
			if e = chargeTune(v == 1); e != nil {
				return -1, e
			}
		}
		return r[0] >> 7, nil
	}
	return -1, errors.New("invalid command")
}
func chargeCLI(args []string) int {
	if len(args) != 1 {
		return 2
	}
	v, e := chargeRun(args[0])
	if e != nil {
		fmt.Fprintln(os.Stderr, e)
		return 1
	}
	fmt.Println(v)
	return 0
}
