package main

import (
	"github.com/damonto/ims-go/swu/ike"
	"testing"
)

func TestInspectionDoesNotRequireDevice(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	if len(describeEngine()["presets"].([]map[string]any)) < 9 || inspectSIM(inspection{Slot: 3})["ok"] != 0 {
		t.Fatal("profiles or invalid slot")
	}
	for group, size := range map[int]int{2: 128, 5: 192, 14: 256, 15: 384, 16: 512, 19: 64, 20: 96, 21: 132} {
		pub, err := probePublic(group)
		if err != nil || len(pub) != size {
			t.Fatalf("%d size %d %v", group, len(pub), err)
		}
		wire, spi, err := probePacket(group, pub, 4500)
		var pkt ike.Packet
		if err != nil || pkt.UnmarshalBinary(wire[4:]) != nil || pkt.Header.InitiatorSPI != spi || len(pkt.Payloads) != 3 {
			t.Fatal("malformed probe")
		}
		result := map[string]any{}
		if probeReply(wire, spi, 4500, result) {
			t.Fatal("reflected packet must not match")
		}
		pkt.Header.Flags = 0x20
		reply, err := pkt.MarshalBinary()
		if err != nil || !probeReply(reply, spi, 500, result) || probeReply(reply, spi+1, 500, result) {
			t.Fatal("reply not correlated")
		}
	}
}
