package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"path/filepath"
	"testing"
	"time"
)

func TestSOCKS5UDPPacketRoundTrip(t *testing.T) {
	payload := []byte("IKEv2-PROBE-HELLO")

	// IPv4 target
	pkt4, err := encodeSOCKS5UDPPacket("198.51.100.10:4500", payload)
	if err != nil {
		t.Fatalf("encode IPv4 failed: %v", err)
	}
	addr4, got4, err := decodeSOCKS5UDPPacket(pkt4)
	if err != nil {
		t.Fatalf("decode IPv4 failed: %v", err)
	}
	if addr4.IP.String() != "198.51.100.10" || addr4.Port != 4500 || string(got4) != string(payload) {
		t.Fatalf("unexpected IPv4 roundtrip: addr=%v payload=%q", addr4, got4)
	}

	// IPv6 target
	pkt6, err := encodeSOCKS5UDPPacket("[2001:db8::9]:500", payload)
	if err != nil {
		t.Fatalf("encode IPv6 failed: %v", err)
	}
	addr6, got6, err := decodeSOCKS5UDPPacket(pkt6)
	if err != nil {
		t.Fatalf("decode IPv6 failed: %v", err)
	}
	if addr6.IP.String() != "2001:db8::9" || addr6.Port != 500 || string(got6) != string(payload) {
		t.Fatalf("unexpected IPv6 roundtrip: addr=%v payload=%q", addr6, got6)
	}

	// Domain target
	var domPkt []byte
	domPkt = append(domPkt, 0, 0, 0, socks5AtypDomain, byte(len("127.0.0.1")))
	domPkt = append(domPkt, "127.0.0.1"...)
	var pbuf [2]byte
	binary.BigEndian.PutUint16(pbuf[:], 4500)
	domPkt = append(domPkt, pbuf[:]...)
	domPkt = append(domPkt, payload...)
	addrDom, gotDom, err := decodeSOCKS5UDPPacket(domPkt)
	if err != nil || addrDom.Port != 4500 || string(gotDom) != string(payload) {
		t.Fatalf("domain packet decode failed: addr=%v err=%v", addrDom, err)
	}

	// Reject fragmented packet (FRAG != 0)
	pkt4[2] = 0x01
	if _, _, err := decodeSOCKS5UDPPacket(pkt4); err == nil {
		t.Fatalf("expected error on fragmented SOCKS5 UDP packet")
	}
}

func TestSOCKS5LoopbackConnectAndUDPAssociate(t *testing.T) {
	// Spin up local UDP relay echo server
	relayUDP, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen relay UDP: %v", err)
	}
	defer relayUDP.Close()
	relayPort := relayUDP.LocalAddr().(*net.UDPAddr).Port

	go func() {
		buf := make([]byte, 2048)
		for {
			n, clientAddr, err := relayUDP.ReadFrom(buf)
			if err != nil {
				return
			}
			// Echo wrapped SOCKS5 UDP packet straight back to caller
			_, _ = relayUDP.WriteTo(buf[:n], clientAddr)
		}
	}()

	// Mock SOCKS5 TCP server requiring username/password auth
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock socks5: %v", err)
	}
	defer ln.Close()
	proxyPort := ln.Addr().(*net.TCPAddr).Port

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				var greet [2]byte
				if _, err := io.ReadFull(conn, greet[:]); err != nil {
					return
				}
				methods := make([]byte, int(greet[1]))
				if _, err := io.ReadFull(conn, methods); err != nil {
					return
				}
				_, _ = conn.Write([]byte{0x05, 0x02}) // Select user/pass

				var ah [2]byte
				if _, err := io.ReadFull(conn, ah[:]); err != nil {
					return
				}
				ubuf := make([]byte, int(ah[1]))
				if _, err := io.ReadFull(conn, ubuf); err != nil {
					return
				}
				var pl [1]byte
				if _, err := io.ReadFull(conn, pl[:]); err != nil {
					return
				}
				pbuf := make([]byte, int(pl[0]))
				if _, err := io.ReadFull(conn, pbuf); err != nil {
					return
				}
				if string(ubuf) != "demo" || string(pbuf) != "pass123" {
					_, _ = conn.Write([]byte{0x01, 0x01})
					return
				}
				_, _ = conn.Write([]byte{0x01, 0x00})

				var reqHdr [4]byte
				if _, err := io.ReadFull(conn, reqHdr[:]); err != nil {
					return
				}
				// Drain address + port
				switch reqHdr[3] {
				case socks5AtypIPv4:
					var tmp [6]byte
					_, _ = io.ReadFull(conn, tmp[:])
				case socks5AtypIPv6:
					var tmp [18]byte
					_, _ = io.ReadFull(conn, tmp[:])
				}
				if reqHdr[1] == socks5CmdConnect {
					_, _ = conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x13, 0xc4})
					_, _ = conn.Write([]byte("TCP-OK"))
					return
				}
				if reqHdr[1] == socks5CmdUDPAssoc {
					// Reply with 0.0.0.0 relay host to test proxy IP substitution
					rep := []byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, byte(relayPort >> 8), byte(relayPort & 0xff)}
					_, _ = conn.Write(rep)
					var hold [4]byte
					_, _ = conn.Read(hold[:])
				}
			}(c)
		}
	}()

	ul := newUnderlay("socks5", "127.0.0.1", proxyPort, "demo", "pass123")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. Test SOCKS5 TCP CONNECT
	tc, err := ul.DialContext(ctx, "tcp", "198.51.100.20:5060")
	if err != nil {
		t.Fatalf("SOCKS5 DialContext failed: %v", err)
	}
	var tcpMsg [6]byte
	if _, err := io.ReadFull(tc, tcpMsg[:]); err != nil || string(tcpMsg[:]) != "TCP-OK" {
		_ = tc.Close()
		t.Fatalf("SOCKS5 TCP read mismatch: %q, err=%v", tcpMsg[:], err)
	}
	_ = tc.Close()

	// 2. Test SOCKS5 UDP ASSOCIATE PacketConn
	pc, err := ul.ListenPacket(ctx, "udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("SOCKS5 ListenPacket failed: %v", err)
	}
	defer pc.Close()
	_ = pc.SetDeadline(time.Now().Add(3 * time.Second))

	target := &net.UDPAddr{IP: net.ParseIP("198.51.100.30"), Port: 4500}
	if _, err := pc.WriteTo([]byte("PING-ESP"), target); err != nil {
		t.Fatalf("SOCKS5 UDP WriteTo failed: %v", err)
	}
	rx := make([]byte, 256)
	n, src, err := pc.ReadFrom(rx)
	if err != nil {
		t.Fatalf("SOCKS5 UDP ReadFrom failed: %v", err)
	}
	if string(rx[:n]) != "PING-ESP" || src == nil {
		t.Fatalf("SOCKS5 UDP echo mismatch: payload=%q src=%v", rx[:n], src)
	}
}

func TestStoreHelpersAndMasks(t *testing.T) {
	if got := maskICCID("89441000000000001234"); got != "894410••••••1234" {
		t.Fatalf("unexpected maskICCID: %s", got)
	}
	if got := extractOTPCode("OTP for your request is '3B1AH'."); got != "3B1AH" {
		t.Fatalf("unexpected alphanumeric OTP: %s", got)
	}
	if got := extractOTPCode("您的验证码是 849201，切勿泄露"); got != "849201" {
		t.Fatalf("unexpected numeric OTP: %s", got)
	}

	tmp := t.TempDir()
	msgFile := filepath.Join(tmp, "messages.json")
	evFile := filepath.Join(tmp, "events.jsonl")

	if err := appendMessage(msgFile, MessageRecord{
		Direction:   "inbound",
		Kind:        "sms",
		Slot:        2,
		ICCIDMasked: "894410••••••1234",
		Peer:        "+447000111222",
		Text:        "Code 123456",
		OTPCode:     "123456",
	}); err != nil {
		t.Fatalf("appendMessage failed: %v", err)
	}
	msgs := loadMessages(msgFile)
	if len(msgs) != 1 || msgs[0].OTPCode != "123456" {
		t.Fatalf("unexpected loaded messages: %+v", msgs)
	}

	if err := appendEventJSONL(evFile, PushEventRecord{
		Category: "sms",
		Title:    "Test",
		Body:     "Hello",
		OTPCode:  "123456",
		Slot:     2,
	}); err != nil {
		t.Fatalf("appendEventJSONL failed: %v", err)
	}
	raw, err := osReadFileCompat(evFile)
	if err != nil {
		t.Fatalf("read event file failed: %v", err)
	}
	var parsed PushEventRecord
	if err := json.Unmarshal(raw, &parsed); err != nil || parsed.OTPCode != "123456" {
		t.Fatalf("invalid event JSONL line: %q, err=%v", raw, err)
	}
}
