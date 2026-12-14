package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"path/filepath"
	"strings"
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

func TestExtractOTPCodeRequiresKeywordGate(t *testing.T) {
	for _, reject := range []string{
		"Your parcel 849201 shipped on 2026-12-14.",
		"Flight PN8123 departs at 14:30 from terminal 2",
		"账单金额 1280 元，订单号 998877",
	} {
		if got := extractOTPCode(reject); got != "" {
			t.Fatalf("extracted false-positive OTP %q from %q", got, reject)
		}
	}
	for raw, want := range map[string]string{
		"Verification code: 928172": "928172",
		"您的校验码是 8821，请勿转发":        "8821",
		"One-time passcode X92B1":   "X92B1",
	} {
		if got := extractOTPCode(raw); got != want {
			t.Fatalf("extractOTPCode(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestSOCKS5TunnelDNSAndFakeIPFilter(t *testing.T) {
	buildDNSReply := func(query []byte, ips ...netip.Addr) []byte {
		var ans bytes.Buffer
		ans.Write(query[:2]) // txID
		ans.Write([]byte{0x81, 0x80})
		binary.Write(&ans, binary.BigEndian, uint16(1))
		binary.Write(&ans, binary.BigEndian, uint16(len(ips)))
		ans.Write([]byte{0, 0, 0, 0})
		ans.Write(query[12:]) // mirror question
		for _, ip := range ips {
			ans.Write([]byte{0xC0, 0x0C}) // name pointer to offset 12
			if ip.Is4() {
				binary.Write(&ans, binary.BigEndian, uint16(1))
				binary.Write(&ans, binary.BigEndian, uint16(1))
				binary.Write(&ans, binary.BigEndian, uint32(60))
				binary.Write(&ans, binary.BigEndian, uint16(4))
				a4 := ip.As4()
				ans.Write(a4[:])
			} else {
				binary.Write(&ans, binary.BigEndian, uint16(28))
				binary.Write(&ans, binary.BigEndian, uint16(1))
				binary.Write(&ans, binary.BigEndian, uint32(60))
				binary.Write(&ans, binary.BigEndian, uint16(16))
				a16 := ip.As16()
				ans.Write(a16[:])
			}
		}
		return ans.Bytes()
	}

	var dnsTarget string
	var fakeOnly bool
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				var h [2]byte
				if _, err := io.ReadFull(conn, h[:]); err != nil {
					return
				}
				m := make([]byte, h[1])
				if _, err := io.ReadFull(conn, m); err != nil {
					return
				}
				_, _ = conn.Write([]byte{socks5Ver, socks5AuthNone})
				var reqHdr [4]byte
				if _, err := io.ReadFull(conn, reqHdr[:]); err != nil || reqHdr[1] != socks5CmdConnect {
					return
				}
				switch reqHdr[3] {
				case socks5AtypIPv4:
					var b [6]byte
					_, _ = io.ReadFull(conn, b[:])
					dnsTarget = fmt.Sprintf("%d.%d.%d.%d:%d", b[0], b[1], b[2], b[3], binary.BigEndian.Uint16(b[4:6]))
				case socks5AtypDomain:
					var l [1]byte
					_, _ = io.ReadFull(conn, l[:])
					b := make([]byte, int(l[0])+2)
					_, _ = io.ReadFull(conn, b)
				case socks5AtypIPv6:
					var b [18]byte
					_, _ = io.ReadFull(conn, b[:])
				}
				_, _ = conn.Write([]byte{socks5Ver, 0x00, 0x00, socks5AtypIPv4, 127, 0, 0, 1, 0, 53})

				var lenBuf [2]byte
				if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
					return
				}
				q := make([]byte, binary.BigEndian.Uint16(lenBuf[:]))
				if _, err := io.ReadFull(conn, q); err != nil {
					return
				}
				ips := []netip.Addr{netip.MustParseAddr("198.18.0.5"), netip.MustParseAddr("198.51.100.42")}
				if fakeOnly {
					ips = []netip.Addr{netip.MustParseAddr("198.18.1.9"), netip.MustParseAddr("198.19.255.1")}
				}
				rep := buildDNSReply(q, ips...)
				var rlen [2]byte
				binary.BigEndian.PutUint16(rlen[:], uint16(len(rep)))
				_, _ = conn.Write(rlen[:])
				_, _ = conn.Write(rep)
			}(c)
		}
	}()

	oldServers := socks5DNSServers
	socks5DNSServers = []string{"9.9.9.9:53"}
	defer func() { socks5DNSServers = oldServers }()

	port := ln.Addr().(*net.TCPAddr).Port
	ul := newUnderlay("socks5", "127.0.0.1", port, "", "")
	addrs, err := ul.LookupNetIP(context.Background(), "ip4", "epdg.epc.example")
	if err != nil || dnsTarget != "9.9.9.9:53" || len(addrs) != 1 || addrs[0].String() != "198.51.100.42" {
		t.Fatalf("expected non-fake IP via SOCKS5 tunnel DNS, got addrs=%v dnsTarget=%q err=%v", addrs, dnsTarget, err)
	}
	fakeOnly = true
	if got, err := ul.LookupNetIP(context.Background(), "ip4", "fake.invalid"); err == nil && len(got) > 0 {
		for _, ip := range got {
			if fakeIPPrefix.Contains(ip.Unmap()) {
				t.Fatalf("fake-ip leaked into LookupNetIP result: %v", got)
			}
		}
	}
}

func TestSOCKS5PacketConnRejectsSpoofedPeer(t *testing.T) {
	relayConn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer relayConn.Close()
	clientConn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer clientConn.Close()
	spoofConn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer spoofConn.Close()

	ctlDummy, ctlPeer := net.Pipe()
	defer ctlDummy.Close()
	defer ctlPeer.Close()

	pc := &socks5PacketConn{
		udp:   clientConn,
		ctl:   ctlDummy,
		relay: relayConn.LocalAddr().(*net.UDPAddr),
	}
	spoofPkt, _ := encodeSOCKS5UDPPacket("198.51.100.1:500", []byte("spoof"))
	validPkt, _ := encodeSOCKS5UDPPacket("198.51.100.2:4500", []byte("authentic"))
	if _, err := spoofConn.WriteTo(spoofPkt, clientConn.LocalAddr()); err != nil {
		t.Fatal(err)
	}
	if _, err := relayConn.WriteTo(validPkt, clientConn.LocalAddr()); err != nil {
		t.Fatal(err)
	}
	_ = pc.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 128)
	n, src, err := pc.ReadFrom(buf)
	if err != nil || string(buf[:n]) != "authentic" || src.String() != "198.51.100.2:4500" {
		t.Fatalf("expected authentic packet after dropping spoofed peer, n=%d body=%q src=%v err=%v", n, buf[:n], src, err)
	}
}

func TestParseDNSResponseValidationAndCNAME(t *testing.T) {
	encodeDNSName := func(host string) []byte {
		var buf bytes.Buffer
		for _, label := range strings.Split(strings.TrimSuffix(host, "."), ".") {
			buf.WriteByte(byte(len(label)))
			buf.WriteString(label)
		}
		buf.WriteByte(0)
		return buf.Bytes()
	}
	appendRR := func(buf *bytes.Buffer, ownerWire []byte, rtype uint16, rdata []byte) {
		buf.Write(ownerWire)
		binary.Write(buf, binary.BigEndian, rtype)
		binary.Write(buf, binary.BigEndian, uint16(1)) // IN
		binary.Write(buf, binary.BigEndian, uint32(60))
		binary.Write(buf, binary.BigEndian, uint16(len(rdata)))
		buf.Write(rdata)
	}

	const host = "epdg.epc.example"
	const txID = uint16(0x4242)
	q, err := buildDNSQuery(txID, host, 1)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Reject QR=0 query packet even if answers are present.
	qr0 := bytes.Clone(q)
	qr0[2] = 0x01 // QR=0
	binary.BigEndian.PutUint16(qr0[6:8], 1)
	var qr0Buf bytes.Buffer
	qr0Buf.Write(qr0)
	appendRR(&qr0Buf, []byte{0xC0, 0x0C}, 1, []byte{198, 51, 100, 1})
	if _, err := parseDNSResponse(qr0Buf.Bytes(), host, txID, 1); err == nil {
		t.Fatal("accepted QR=0 query packet as DNS response")
	}

	// 2. Reject TC=1 truncated response.
	tc1 := bytes.Clone(qr0Buf.Bytes())
	tc1[2] = 0x83 // QR=1, TC=1, RD=1
	if _, err := parseDNSResponse(tc1, host, txID, 1); err == nil {
		t.Fatal("accepted truncated TC=1 DNS response")
	}

	// 3. Reject QDCOUNT=0 response.
	var qd0 bytes.Buffer
	var hdr [12]byte
	binary.BigEndian.PutUint16(hdr[0:2], txID)
	hdr[2], hdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(hdr[4:6], 0) // QDCOUNT=0
	binary.BigEndian.PutUint16(hdr[6:8], 1) // ANCOUNT=1
	qd0.Write(hdr[:])
	appendRR(&qd0, encodeDNSName(host), 1, []byte{198, 51, 100, 2})
	if _, err := parseDNSResponse(qd0.Bytes(), host, txID, 1); err == nil {
		t.Fatal("accepted QDCOUNT=0 DNS response")
	}

	// 4. Reject mismatched question host.
	otherQ, err := buildDNSQuery(txID, "wrong.example", 1)
	if err != nil {
		t.Fatal(err)
	}
	otherQ[2], otherQ[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(otherQ[6:8], 1)
	var badQ bytes.Buffer
	badQ.Write(otherQ)
	appendRR(&badQ, []byte{0xC0, 0x0C}, 1, []byte{198, 51, 100, 3})
	if _, err := parseDNSResponse(badQ.Bytes(), host, txID, 1); err == nil {
		t.Fatal("accepted DNS response with mismatched question host")
	}

	// 5. Reject answer owned by an unrelated name (cache-poisoning attempt) while accepting legitimate CNAME -> A.
	var cnameResp bytes.Buffer
	respHdr := bytes.Clone(q)
	respHdr[2], respHdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(respHdr[6:8], 4) // ANCOUNT=4
	cnameResp.Write(respHdr)

	// Poisoned answer for unrelated owner + poisoned unrelated CNAME chain
	appendRR(&cnameResp, encodeDNSName("evil.example"), 1, []byte{203, 0, 113, 99})
	appendRR(&cnameResp, encodeDNSName("poison-alias.example"), 5, encodeDNSName("poison-target.example"))
	// Legitimate CNAME using compression pointer from owner offset 12 -> canonical target (with suffix pointer to .epc.example at offset 17)
	cnameTarget := append([]byte{3, 'c', 'd', 'n'}, 0xC0, 0x11) // "cdn.epc.example"
	appendRR(&cnameResp, []byte{0xC0, 0x0C}, 5, cnameTarget)
	// A record owned by canonical target "CDN.EPC.EXAMPLE" (case-insensitive ownership match)
	appendRR(&cnameResp, encodeDNSName("CDN.EPC.EXAMPLE"), 1, []byte{198, 51, 100, 42})

	addrs, err := parseDNSResponse(cnameResp.Bytes(), "EPDG.EPC.EXAMPLE.", txID, 1)
	if err != nil {
		t.Fatalf("expected valid CNAME -> A response, got err=%v", err)
	}
	if len(addrs) != 1 || addrs[0].String() != "198.51.100.42" {
		t.Fatalf("expected only legitimate CNAME target IP 198.51.100.42, got %v", addrs)
	}

	// 6. Reject solely poisoned answer owner (returns empty slice, never poisoned IP).
	var onlyPoison bytes.Buffer
	pHdr := bytes.Clone(q)
	pHdr[2], pHdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(pHdr[6:8], 1)
	onlyPoison.Write(pHdr)
	appendRR(&onlyPoison, encodeDNSName("attacker.example"), 1, []byte{203, 0, 113, 66})
	addrs, err = parseDNSResponse(onlyPoison.Bytes(), host, txID, 1)
	if err != nil || len(addrs) != 0 {
		t.Fatalf("expected mismatched answer owner to be ignored, got addrs=%v err=%v", addrs, err)
	}

	// 7. Reject DNS compression pointer loop cleanly.
	var loopPkt bytes.Buffer
	loopHdr := bytes.Clone(q)
	loopHdr[2], loopHdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(loopHdr[6:8], 1)
	loopPkt.Write(loopHdr)
	loopOffset := uint16(loopPkt.Len())
	loopPkt.Write([]byte{byte(0xC0 | (loopOffset >> 8)), byte(loopOffset & 0xFF)}) // self-pointer
	binary.Write(&loopPkt, binary.BigEndian, uint16(1))
	binary.Write(&loopPkt, binary.BigEndian, uint16(1))
	binary.Write(&loopPkt, binary.BigEndian, uint32(60))
	binary.Write(&loopPkt, binary.BigEndian, uint16(4))
	loopPkt.Write([]byte{198, 51, 100, 99})
	if _, err := parseDNSResponse(loopPkt.Bytes(), host, txID, 1); err == nil {
		t.Fatal("accepted DNS packet with compression pointer loop")
	}

	// 8. Enforce max CNAME depth 8 (9th CNAME target must not be accepted).
	var deepPkt bytes.Buffer
	deepHdr := bytes.Clone(q)
	deepHdr[2], deepHdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(deepHdr[6:8], 10) // 9 CNAMEs + 1 A
	deepPkt.Write(deepHdr)
	curName := host
	for i := 1; i <= 9; i++ {
		nextName := fmt.Sprintf("c%d.example", i)
		appendRR(&deepPkt, encodeDNSName(curName), 5, encodeDNSName(nextName))
		curName = nextName
	}
	appendRR(&deepPkt, encodeDNSName(curName), 1, []byte{198, 51, 100, 77})
	if addrs, perr := parseDNSResponse(deepPkt.Bytes(), host, txID, 1); perr == nil || len(addrs) != 0 {
		t.Fatalf("expected CNAME depth > 8 to be rejected, got addrs=%v err=%v", addrs, perr)
	}

	// 9. Reject conflicting CNAME targets for the same owner.
	var conflictPkt bytes.Buffer
	conflictHdr := bytes.Clone(q)
	conflictHdr[2], conflictHdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(conflictHdr[6:8], 2)
	conflictPkt.Write(conflictHdr)
	appendRR(&conflictPkt, encodeDNSName(host), 5, encodeDNSName("a.example"))
	appendRR(&conflictPkt, encodeDNSName(host), 5, encodeDNSName("b.example"))
	if _, perr := parseDNSResponse(conflictPkt.Bytes(), host, txID, 1); perr == nil {
		t.Fatal("accepted conflicting CNAME records for same owner")
	}

	// 10. Reject owner having both CNAME and A records, and ignore intermediate owner A records.
	var mixedPkt bytes.Buffer
	mixedHdr := bytes.Clone(q)
	mixedHdr[2], mixedHdr[3] = 0x81, 0x80
	binary.BigEndian.PutUint16(mixedHdr[6:8], 2)
	mixedPkt.Write(mixedHdr)
	appendRR(&mixedPkt, encodeDNSName(host), 5, encodeDNSName("final.example"))
	appendRR(&mixedPkt, encodeDNSName(host), 1, []byte{198, 51, 100, 88})
	if _, perr := parseDNSResponse(mixedPkt.Bytes(), host, txID, 1); perr == nil {
		t.Fatal("accepted owner having both CNAME and A record")
	}
}
