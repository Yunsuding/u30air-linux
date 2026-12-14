package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	soMarkDirectValue = 0x2d0
	socks5Ver         = 0x05
	socks5AuthNone    = 0x00
	socks5AuthPass    = 0x02
	socks5NoMethods   = 0xff
	socks5CmdConnect  = 0x01
	socks5CmdUDPAssoc = 0x03
	socks5AtypIPv4    = 0x01
	socks5AtypDomain  = 0x03
	socks5AtypIPv6    = 0x04
)

var (
	directDNSServers = []string{
		"223.5.5.5:53",
		"119.29.29.29:53",
		"8.8.8.8:53",
	}
	socks5DNSServers = []string{
		"1.1.1.1:53",
		"8.8.8.8:53",
	}
	fakeIPPrefix = netip.MustParsePrefix("198.18.0.0/15")
	dnsTxSeq     atomic.Uint32
)

type u30Underlay struct {
	epdgNetwork string // "ip4" / "ip6" for DNS lookups, empty for dual stack
	routeMode   string // default | auto | direct | socks5
	socks5Host  string
	socks5Port  int
	socks5User  string
	socks5Pass  string
}

func newUnderlay(routeMode, socks5Host string, socks5Port int, socks5User, socks5Pass string) *u30Underlay {
	rm := strings.ToLower(strings.TrimSpace(routeMode))
	if rm == "" || rm == "auto" {
		rm = "default"
	}
	if socks5Port <= 0 || socks5Port > 65535 {
		socks5Port = 1080
	}
	return &u30Underlay{
		routeMode:  rm,
		socks5Host: strings.TrimSpace(socks5Host),
		socks5Port: socks5Port,
		socks5User: socks5User,
		socks5Pass: socks5Pass,
	}
}

func (u *u30Underlay) LocalIP() netip.Addr {
	return netip.Addr{}
}

func (u *u30Underlay) LookupNetIP(ctx context.Context, network, host string) ([]netip.Addr, error) {
	if network == "ip" && u.epdgNetwork != "" {
		network = u.epdgNetwork
	}
	if ip, err := netip.ParseAddr(strings.TrimSpace(host)); err == nil {
		return []netip.Addr{ip}, nil
	}
	switch u.routeMode {
	case "direct":
		var lastErr error
		for _, dnsAddr := range directDNSServers {
			res := &net.Resolver{
				PreferGo: true,
				Dial: func(dctx context.Context, _, _ string) (net.Conn, error) {
					return u.directDialContext(dctx, "udp", dnsAddr)
				},
			}
			qCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			addrs, err := res.LookupNetIP(qCtx, network, host)
			cancel()
			if err == nil && len(addrs) > 0 {
				return addrs, nil
			}
			lastErr = err
		}
		if lastErr != nil {
			return nil, lastErr
		}
		return nil, fmt.Errorf("direct DNS lookup failed for %q", host)
	case "socks5":
		if addrs, err := u.socks5LookupNetIP(ctx, network, host); err == nil && len(addrs) > 0 {
			return addrs, nil
		}
		addrs, err := net.DefaultResolver.LookupNetIP(ctx, network, host)
		if err != nil {
			return nil, err
		}
		filtered := filterFakeIPs(addrs)
		if len(filtered) == 0 {
			return nil, fmt.Errorf("only fake-ip addresses resolved for %q in socks5 mode", host)
		}
		return filtered, nil
	default:
		return net.DefaultResolver.LookupNetIP(ctx, network, host)
	}
}

func filterFakeIPs(addrs []netip.Addr) []netip.Addr {
	out := make([]netip.Addr, 0, len(addrs))
	for _, a := range addrs {
		if a.IsValid() && !fakeIPPrefix.Contains(a.Unmap()) {
			out = append(out, a)
		}
	}
	return out
}

func (u *u30Underlay) socks5LookupNetIP(ctx context.Context, network, host string) ([]netip.Addr, error) {
	var qtypes []uint16
	switch network {
	case "ip4":
		qtypes = []uint16{1}
	case "ip6":
		qtypes = []uint16{28}
	default:
		qtypes = []uint16{1, 28}
	}
	var lastErr error
	for _, srv := range socks5DNSServers {
		var collected []netip.Addr
		for _, qt := range qtypes {
			qCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			addrs, err := u.socks5QueryDNS(qCtx, srv, host, qt)
			cancel()
			if err != nil {
				lastErr = err
				continue
			}
			collected = append(collected, addrs...)
		}
		filtered := filterFakeIPs(collected)
		if len(filtered) > 0 {
			return filtered, nil
		}
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return nil, fmt.Errorf("socks5 DNS lookup returned no valid addresses for %q", host)
}

func (u *u30Underlay) socks5QueryDNS(ctx context.Context, server, host string, qtype uint16) ([]netip.Addr, error) {
	txID := uint16(dnsTxSeq.Add(1))
	query, err := buildDNSQuery(txID, host, qtype)
	if err != nil {
		return nil, err
	}
	conn, err := u.socks5DialTCP(ctx, server)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	frame := make([]byte, 2+len(query))
	binary.BigEndian.PutUint16(frame[:2], uint16(len(query)))
	copy(frame[2:], query)
	if _, err := conn.Write(frame); err != nil {
		return nil, err
	}
	var lenBuf [2]byte
	if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
		return nil, err
	}
	msgLen := int(binary.BigEndian.Uint16(lenBuf[:]))
	if msgLen < 12 || msgLen > 65535 {
		return nil, fmt.Errorf("invalid DNS TCP frame length %d", msgLen)
	}
	msg := make([]byte, msgLen)
	if _, err := io.ReadFull(conn, msg); err != nil {
		return nil, err
	}
	return parseDNSResponse(msg, host, txID, qtype)
}

func buildDNSQuery(txID uint16, host string, qtype uint16) ([]byte, error) {
	h := strings.TrimSuffix(strings.TrimSpace(host), ".")
	if h == "" || len(h) > 253 {
		return nil, fmt.Errorf("invalid DNS host %q", host)
	}
	var buf bytes.Buffer
	var hdr [12]byte
	binary.BigEndian.PutUint16(hdr[0:2], txID)
	binary.BigEndian.PutUint16(hdr[2:4], 0x0100) // RD=1
	binary.BigEndian.PutUint16(hdr[4:6], 1)      // QDCOUNT=1
	buf.Write(hdr[:])
	for _, label := range strings.Split(h, ".") {
		if len(label) == 0 || len(label) > 63 {
			return nil, fmt.Errorf("invalid DNS label in %q", host)
		}
		buf.WriteByte(byte(len(label)))
		buf.WriteString(label)
	}
	buf.WriteByte(0)
	var tail [4]byte
	binary.BigEndian.PutUint16(tail[0:2], qtype)
	binary.BigEndian.PutUint16(tail[2:4], 1) // IN
	buf.Write(tail[:])
	return buf.Bytes(), nil
}

func readDNSName(msg []byte, pos int) (string, int, error) {
	if pos < 0 || pos >= len(msg) {
		return "", 0, errors.New("DNS name offset out of range")
	}
	var labels []string
	cur := pos
	nextPos := -1
	jumped := false
	jumps := 0
	totalLen := 0
	var visited map[int]bool

	for steps := 0; steps < 256; steps++ {
		if cur < 0 || cur >= len(msg) {
			return "", 0, errors.New("truncated DNS name")
		}
		b := msg[cur]
		if b == 0 {
			if !jumped {
				nextPos = cur + 1
			}
			return strings.Join(labels, "."), nextPos, nil
		}
		if b&0xC0 == 0xC0 {
			if cur+1 >= len(msg) {
				return "", 0, errors.New("truncated DNS pointer")
			}
			ptr := (int(b&0x3F) << 8) | int(msg[cur+1])
			if ptr < 12 || ptr >= len(msg) {
				return "", 0, errors.New("invalid DNS pointer offset")
			}
			if !jumped {
				nextPos = cur + 2
				jumped = true
			}
			jumps++
			if jumps > 32 {
				return "", 0, errors.New("too many DNS pointer jumps")
			}
			if visited == nil {
				visited = make(map[int]bool)
			}
			if visited[cur] {
				return "", 0, errors.New("DNS pointer loop")
			}
			visited[cur] = true
			cur = ptr
			continue
		}
		if b&0xC0 != 0 {
			return "", 0, errors.New("invalid DNS label tag")
		}
		l := int(b)
		if cur+1+l > len(msg) {
			return "", 0, errors.New("truncated DNS label")
		}
		totalLen += 1 + l
		if totalLen+1 > 255 {
			return "", 0, errors.New("DNS name too long")
		}
		rawLabel := msg[cur+1 : cur+1+l]
		if bytes.IndexByte(rawLabel, 0) >= 0 || bytes.IndexByte(rawLabel, '.') >= 0 {
			return "", 0, errors.New("invalid DNS label character")
		}
		labels = append(labels, string(rawLabel))
		cur += 1 + l
	}
	return "", 0, errors.New("DNS name too deep")
}

func parseDNSResponse(msg []byte, wantHost string, txID, wantType uint16) ([]netip.Addr, error) {
	if len(msg) < 12 {
		return nil, errors.New("short DNS response")
	}
	if binary.BigEndian.Uint16(msg[0:2]) != txID {
		return nil, errors.New("DNS txid mismatch")
	}
	if msg[2]&0x80 == 0 {
		return nil, errors.New("DNS packet is not a response")
	}
	if msg[2]&0x02 != 0 {
		return nil, errors.New("DNS response truncated")
	}
	if rcode := msg[3] & 0x0F; rcode != 0 {
		return nil, fmt.Errorf("DNS rcode=%d", rcode)
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	if qd != 1 {
		return nil, fmt.Errorf("unexpected DNS question count %d", qd)
	}
	qname, pos, err := readDNSName(msg, 12)
	if err != nil || pos+4 > len(msg) {
		return nil, errors.New("malformed DNS question")
	}
	qtype := binary.BigEndian.Uint16(msg[pos : pos+2])
	qclass := binary.BigEndian.Uint16(msg[pos+2 : pos+4])
	pos += 4

	normalizedWantHost := strings.TrimSuffix(strings.TrimSpace(wantHost), ".")
	if normalizedWantHost == "" || !strings.EqualFold(qname, normalizedWantHost) || qtype != wantType || qclass != 1 {
		return nil, errors.New("DNS question mismatch")
	}

	cnames := make(map[string]string)
	nonCNAMETypes := make(map[string]bool)
	type addrRecord struct {
		owner string
		addr  netip.Addr
	}
	var candidates []addrRecord

	for range an {
		var owner string
		owner, pos, err = readDNSName(msg, pos)
		if err != nil || pos+10 > len(msg) {
			return nil, errors.New("malformed DNS answer")
		}
		rtype := binary.BigEndian.Uint16(msg[pos : pos+2])
		rclass := binary.BigEndian.Uint16(msg[pos+2 : pos+4])
		rdlen := int(binary.BigEndian.Uint16(msg[pos+8 : pos+10]))
		pos += 10
		if pos+rdlen > len(msg) {
			return nil, errors.New("truncated DNS rdata")
		}
		rdataStart := pos
		rdata := msg[pos : pos+rdlen]
		pos += rdlen
		if rclass != 1 {
			continue
		}
		ownerLower := strings.ToLower(owner)
		switch rtype {
		case 5: // CNAME
			if nonCNAMETypes[ownerLower] {
				return nil, errors.New("DNS owner has both CNAME and other RR")
			}
			target, targetEnd, cerr := readDNSName(msg, rdataStart)
			if cerr != nil || targetEnd != rdataStart+rdlen || target == "" {
				return nil, errors.New("malformed DNS CNAME rdata")
			}
			targetLower := strings.ToLower(target)
			if prev, exists := cnames[ownerLower]; exists && prev != targetLower {
				return nil, errors.New("conflicting DNS CNAME records")
			}
			cnames[ownerLower] = targetLower
		default:
			if _, hasCNAME := cnames[ownerLower]; hasCNAME {
				return nil, errors.New("DNS owner has both CNAME and other RR")
			}
			nonCNAMETypes[ownerLower] = true
			if rtype == wantType {
				if rtype == 1 && rdlen == 4 {
					candidates = append(candidates, addrRecord{
						owner: ownerLower,
						addr:  netip.AddrFrom4([4]byte(rdata)),
					})
				} else if rtype == 28 && rdlen == 16 {
					candidates = append(candidates, addrRecord{
						owner: ownerLower,
						addr:  netip.AddrFrom16([16]byte(rdata)),
					})
				}
			}
		}
	}

	terminal := strings.ToLower(normalizedWantHost)
	visited := map[string]bool{terminal: true}
	for depth := 0; depth < 8; depth++ {
		next, ok := cnames[terminal]
		if !ok {
			break
		}
		if visited[next] {
			return nil, errors.New("DNS CNAME loop")
		}
		visited[next] = true
		terminal = next
	}
	if _, stillCNAME := cnames[terminal]; stillCNAME {
		return nil, errors.New("DNS CNAME chain exceeds max depth")
	}

	var addrs []netip.Addr
	for _, rec := range candidates {
		if rec.owner == terminal {
			addrs = append(addrs, rec.addr)
		}
	}
	return addrs, nil
}

func (u *u30Underlay) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	switch u.routeMode {
	case "direct":
		return u.directDialContext(ctx, network, address)
	case "socks5":
		if strings.HasPrefix(strings.ToLower(network), "udp") {
			pc, err := u.ListenPacket(ctx, network, ":0")
			if err != nil {
				return nil, err
			}
			raddr, err := net.ResolveUDPAddr(network, address)
			if err != nil {
				_ = pc.Close()
				return nil, err
			}
			return &udpConnectedConn{PacketConn: pc, remote: raddr}, nil
		}
		return u.socks5DialTCP(ctx, address)
	default:
		return (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, network, address)
	}
}

func (u *u30Underlay) ListenPacket(ctx context.Context, network, address string) (net.PacketConn, error) {
	switch u.routeMode {
	case "direct":
		lc := net.ListenConfig{Control: directSocketControl}
		return lc.ListenPacket(ctx, network, address)
	case "socks5":
		return u.socks5ListenUDP(ctx, network, address)
	default:
		return (&net.ListenConfig{}).ListenPacket(ctx, network, address)
	}
}

func (u *u30Underlay) directDialContext(ctx context.Context, network, address string) (net.Conn, error) {
	d := net.Dialer{
		Timeout: 10 * time.Second,
		Control: directSocketControl,
	}
	return d.DialContext(ctx, network, address)
}

func (u *u30Underlay) socks5ProxyAddr() (string, error) {
	if u.socks5Host == "" {
		return "", errors.New("socks5 route mode configured without socks5_host")
	}
	return net.JoinHostPort(u.socks5Host, strconv.Itoa(u.socks5Port)), nil
}

func (u *u30Underlay) socks5Handshake(ctx context.Context) (net.Conn, net.IP, error) {
	proxyAddr, err := u.socks5ProxyAddr()
	if err != nil {
		return nil, nil, err
	}
	d := net.Dialer{Timeout: 10 * time.Second}
	conn, err := d.DialContext(ctx, "tcp", proxyAddr)
	if err != nil {
		return nil, nil, fmt.Errorf("dialing SOCKS5 proxy %s: %w", proxyAddr, err)
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	} else {
		_ = conn.SetDeadline(time.Now().Add(12 * time.Second))
	}

	var methods []byte
	if u.socks5User != "" || u.socks5Pass != "" {
		methods = []byte{socks5AuthNone, socks5AuthPass}
	} else {
		methods = []byte{socks5AuthNone}
	}
	hello := append([]byte{socks5Ver, byte(len(methods))}, methods...)
	if _, err := conn.Write(hello); err != nil {
		_ = conn.Close()
		return nil, nil, fmt.Errorf("writing SOCKS5 greeting: %w", err)
	}
	var resp [2]byte
	if _, err := io.ReadFull(conn, resp[:]); err != nil {
		_ = conn.Close()
		return nil, nil, fmt.Errorf("reading SOCKS5 greeting reply: %w", err)
	}
	if resp[0] != socks5Ver || resp[1] == socks5NoMethods {
		_ = conn.Close()
		return nil, nil, errors.New("SOCKS5 authentication negotiation failed")
	}
	switch resp[1] {
	case socks5AuthNone:
	case socks5AuthPass:
		if len(u.socks5User) > 255 || len(u.socks5Pass) > 255 {
			_ = conn.Close()
			return nil, nil, errors.New("SOCKS5 credentials exceed 255 bytes")
		}
		authReq := make([]byte, 0, 3+len(u.socks5User)+len(u.socks5Pass))
		authReq = append(authReq, 0x01, byte(len(u.socks5User)))
		authReq = append(authReq, u.socks5User...)
		authReq = append(authReq, byte(len(u.socks5Pass)))
		authReq = append(authReq, u.socks5Pass...)
		if _, err := conn.Write(authReq); err != nil {
			_ = conn.Close()
			return nil, nil, fmt.Errorf("writing SOCKS5 auth: %w", err)
		}
		var authResp [2]byte
		if _, err := io.ReadFull(conn, authResp[:]); err != nil {
			_ = conn.Close()
			return nil, nil, fmt.Errorf("reading SOCKS5 auth reply: %w", err)
		}
		if authResp[1] != 0x00 {
			_ = conn.Close()
			return nil, nil, errors.New("SOCKS5 username/password authentication rejected")
		}
	default:
		_ = conn.Close()
		return nil, nil, fmt.Errorf("unsupported SOCKS5 auth method 0x%02x", resp[1])
	}

	var proxyIP net.IP
	if ta, ok := conn.RemoteAddr().(*net.TCPAddr); ok {
		proxyIP = ta.IP
	}
	return conn, proxyIP, nil
}

func writeSOCKS5Request(conn net.Conn, cmd byte, addr string) error {
	host, port, err := splitHostPortNum(addr)
	if err != nil {
		return err
	}
	var pkt bytes.Buffer
	pkt.WriteByte(socks5Ver)
	pkt.WriteByte(cmd)
	pkt.WriteByte(0x00)
	if ip := net.ParseIP(host); ip != nil {
		if ip4 := ip.To4(); ip4 != nil {
			pkt.WriteByte(socks5AtypIPv4)
			pkt.Write(ip4)
		} else {
			pkt.WriteByte(socks5AtypIPv6)
			pkt.Write(ip.To16())
		}
	} else {
		if len(host) > 255 {
			return errors.New("SOCKS5 target domain too long")
		}
		pkt.WriteByte(socks5AtypDomain)
		pkt.WriteByte(byte(len(host)))
		pkt.WriteString(host)
	}
	var pbuf [2]byte
	binary.BigEndian.PutUint16(pbuf[:], uint16(port))
	pkt.Write(pbuf[:])
	_, err = conn.Write(pkt.Bytes())
	return err
}

func readSOCKS5Reply(conn net.Conn) (string, int, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return "", 0, err
	}
	if hdr[0] != socks5Ver {
		return "", 0, fmt.Errorf("unexpected SOCKS5 reply version %d", hdr[0])
	}
	if hdr[1] != 0x00 {
		return "", 0, fmt.Errorf("SOCKS5 command failed with code %d", hdr[1])
	}
	var host string
	switch hdr[3] {
	case socks5AtypIPv4:
		var ip [4]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return "", 0, err
		}
		host = net.IP(ip[:]).String()
	case socks5AtypIPv6:
		var ip [16]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return "", 0, err
		}
		host = net.IP(ip[:]).String()
	case socks5AtypDomain:
		var lb [1]byte
		if _, err := io.ReadFull(conn, lb[:]); err != nil {
			return "", 0, err
		}
		dbuf := make([]byte, int(lb[0]))
		if _, err := io.ReadFull(conn, dbuf); err != nil {
			return "", 0, err
		}
		host = string(dbuf)
	default:
		return "", 0, fmt.Errorf("unsupported SOCKS5 ATYP 0x%02x", hdr[3])
	}
	var pbuf [2]byte
	if _, err := io.ReadFull(conn, pbuf[:]); err != nil {
		return "", 0, err
	}
	port := int(binary.BigEndian.Uint16(pbuf[:]))
	return host, port, nil
}

func (u *u30Underlay) socks5DialTCP(ctx context.Context, address string) (net.Conn, error) {
	conn, _, err := u.socks5Handshake(ctx)
	if err != nil {
		return nil, err
	}
	if err := writeSOCKS5Request(conn, socks5CmdConnect, address); err != nil {
		_ = conn.Close()
		return nil, err
	}
	if _, _, err := readSOCKS5Reply(conn); err != nil {
		_ = conn.Close()
		return nil, err
	}
	_ = conn.SetDeadline(time.Time{})
	return conn, nil
}

func (u *u30Underlay) socks5ListenUDP(ctx context.Context, network, address string) (net.PacketConn, error) {
	ctl, proxyIP, err := u.socks5Handshake(ctx)
	if err != nil {
		return nil, err
	}
	zeroTarget := "0.0.0.0:0"
	if proxyIP != nil && proxyIP.To4() == nil {
		zeroTarget = "[::]:0"
	}
	if err := writeSOCKS5Request(ctl, socks5CmdUDPAssoc, zeroTarget); err != nil {
		_ = ctl.Close()
		return nil, err
	}
	relayHost, relayPort, err := readSOCKS5Reply(ctl)
	if err != nil {
		_ = ctl.Close()
		return nil, err
	}
	_ = ctl.SetDeadline(time.Time{})

	rip := net.ParseIP(relayHost)
	if (rip == nil || rip.IsUnspecified()) && proxyIP != nil {
		relayHost = proxyIP.String()
	}
	relayAddr, err := net.ResolveUDPAddr("udp", net.JoinHostPort(relayHost, strconv.Itoa(relayPort)))
	if err != nil {
		_ = ctl.Close()
		return nil, fmt.Errorf("resolving SOCKS5 UDP relay %s:%d: %w", relayHost, relayPort, err)
	}

	bindNet := network
	if bindNet == "" {
		bindNet = "udp"
	}
	udpConn, err := net.ListenPacket(bindNet, address)
	if err != nil {
		_ = ctl.Close()
		return nil, fmt.Errorf("listening local UDP socket for SOCKS5: %w", err)
	}
	sc := &socks5PacketConn{
		udp:   udpConn,
		ctl:   ctl,
		relay: relayAddr,
	}
	// Watch control TCP connection; close UDP association if proxy tears down control channel
	go func() {
		var tmp [1]byte
		_, _ = ctl.Read(tmp[:])
		_ = sc.Close()
	}()
	return sc, nil
}

type socks5PacketConn struct {
	udp       net.PacketConn
	ctl       net.Conn
	relay     *net.UDPAddr
	closeOnce sync.Once
}

func encodeSOCKS5UDPPacket(targetAddr string, payload []byte) ([]byte, error) {
	host, port, err := splitHostPortNum(targetAddr)
	if err != nil {
		return nil, err
	}
	var buf bytes.Buffer
	buf.Write([]byte{0x00, 0x00, 0x00})
	if ip := net.ParseIP(host); ip != nil {
		if ip4 := ip.To4(); ip4 != nil {
			buf.WriteByte(socks5AtypIPv4)
			buf.Write(ip4)
		} else {
			buf.WriteByte(socks5AtypIPv6)
			buf.Write(ip.To16())
		}
	} else {
		if len(host) > 255 {
			return nil, errors.New("SOCKS5 UDP target domain too long")
		}
		buf.WriteByte(socks5AtypDomain)
		buf.WriteByte(byte(len(host)))
		buf.WriteString(host)
	}
	var pbuf [2]byte
	binary.BigEndian.PutUint16(pbuf[:], uint16(port))
	buf.Write(pbuf[:])
	buf.Write(payload)
	return buf.Bytes(), nil
}

func decodeSOCKS5UDPPacket(raw []byte) (*net.UDPAddr, []byte, error) {
	if len(raw) < 7 {
		return nil, nil, errors.New("short SOCKS5 UDP packet")
	}
	if raw[2] != 0x00 {
		return nil, nil, fmt.Errorf("fragmented SOCKS5 UDP packet unsupported (frag=%d)", raw[2])
	}
	var host string
	pos := 4
	switch raw[3] {
	case socks5AtypIPv4:
		if len(raw) < pos+4+2 {
			return nil, nil, errors.New("truncated IPv4 SOCKS5 UDP header")
		}
		host = net.IP(raw[pos : pos+4]).String()
		pos += 4
	case socks5AtypIPv6:
		if len(raw) < pos+16+2 {
			return nil, nil, errors.New("truncated IPv6 SOCKS5 UDP header")
		}
		host = net.IP(raw[pos : pos+16]).String()
		pos += 16
	case socks5AtypDomain:
		if len(raw) < pos+1 {
			return nil, nil, errors.New("truncated domain SOCKS5 UDP header")
		}
		dlen := int(raw[pos])
		pos++
		if len(raw) < pos+dlen+2 {
			return nil, nil, errors.New("truncated domain SOCKS5 UDP body")
		}
		host = string(raw[pos : pos+dlen])
		pos += dlen
	default:
		return nil, nil, fmt.Errorf("unsupported SOCKS5 UDP ATYP 0x%02x", raw[3])
	}
	port := int(binary.BigEndian.Uint16(raw[pos : pos+2]))
	pos += 2
	addr := &net.UDPAddr{IP: net.ParseIP(host), Port: port}
	if addr.IP == nil {
		addr.Zone = ""
		resolved, err := net.ResolveUDPAddr("udp", net.JoinHostPort(host, strconv.Itoa(port)))
		if err == nil {
			addr = resolved
		}
	}
	return addr, raw[pos:], nil
}

func sameUDPRelayPeer(raddr net.Addr, relay *net.UDPAddr) bool {
	if relay == nil {
		return false
	}
	uaddr, ok := raddr.(*net.UDPAddr)
	if !ok || uaddr.Port != relay.Port {
		return false
	}
	a1, ok1 := netip.AddrFromSlice(uaddr.IP)
	a2, ok2 := netip.AddrFromSlice(relay.IP)
	if !ok1 || !ok2 {
		return false
	}
	return a1.Unmap() == a2.Unmap()
}

func (c *socks5PacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	tmp := make([]byte, len(p)+320)
	for {
		n, raddr, err := c.udp.ReadFrom(tmp)
		if err != nil {
			return 0, nil, err
		}
		if !sameUDPRelayPeer(raddr, c.relay) {
			continue
		}
		src, payload, derr := decodeSOCKS5UDPPacket(tmp[:n])
		if derr != nil {
			continue
		}
		copied := copy(p, payload)
		return copied, src, nil
	}
}

func (c *socks5PacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	pkt, err := encodeSOCKS5UDPPacket(addr.String(), p)
	if err != nil {
		return 0, err
	}
	if _, err := c.udp.WriteTo(pkt, c.relay); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (c *socks5PacketConn) Close() error {
	var err1, err2 error
	c.closeOnce.Do(func() {
		err1 = c.udp.Close()
		err2 = c.ctl.Close()
	})
	if err1 != nil {
		return err1
	}
	return err2
}

func (c *socks5PacketConn) LocalAddr() net.Addr                { return c.udp.LocalAddr() }
func (c *socks5PacketConn) SetDeadline(t time.Time) error      { return c.udp.SetDeadline(t) }
func (c *socks5PacketConn) SetReadDeadline(t time.Time) error  { return c.udp.SetReadDeadline(t) }
func (c *socks5PacketConn) SetWriteDeadline(t time.Time) error { return c.udp.SetWriteDeadline(t) }

type udpConnectedConn struct {
	net.PacketConn
	remote net.Addr
}

func (u *udpConnectedConn) Read(b []byte) (int, error) {
	n, _, err := u.PacketConn.ReadFrom(b)
	return n, err
}

func (u *udpConnectedConn) Write(b []byte) (int, error) {
	return u.PacketConn.WriteTo(b, u.remote)
}

func (u *udpConnectedConn) RemoteAddr() net.Addr {
	return u.remote
}

func splitHostPortNum(addr string) (string, int, error) {
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return "", 0, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return "", 0, fmt.Errorf("invalid port %q", portStr)
	}
	return host, port, nil
}
