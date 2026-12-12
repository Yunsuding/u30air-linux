package main

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"sync/atomic"

	"github.com/damonto/wwan-go/sim/simfile"
)

func matchesICCID(expected string, data []byte) bool {
	var id simfile.ICCID
	return expected != "" && id.UnmarshalBinary(data) == nil && strings.EqualFold(id.String(), expected)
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
