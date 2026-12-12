package main

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"sync/atomic"
)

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
