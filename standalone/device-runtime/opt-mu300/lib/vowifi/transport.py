#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
UDP transport layer for SWu IKEv2 / ESP-in-UDP supporting:
- default: standard kernel routing (follows Mihomo/VPN policy if active)
- direct: Linux SO_MARK=0x2d0 (bypasses proxy TUN, uses cellular WAN directly)
- socks5: RFC 1928 / RFC 1929 SOCKS5 UDP ASSOCIATE relay
"""

import ipaddress
import os
import secrets
import select
import socket
import struct
import time

SO_MARK = 36
DIRECT_FWMARK = 0x2D0
DIRECT_DNS_SERVERS = ("223.5.5.5", "119.29.29.29", "1.1.1.1")


def _encode_dns_query(qname: str, qtype: int) -> bytes:
    txid = secrets.randbits(16)
    hdr = struct.pack("!HHHHHH", txid, 0x0100, 1, 0, 0, 0)
    labels = b"".join(bytes([len(p)]) + p.encode("ascii") for p in qname.strip(".").split(".") if p) + b"\x00"
    return hdr + labels + struct.pack("!HH", qtype, 1)


def _skip_dns_name(buf: bytes, off: int) -> int:
    while off < len(buf):
        ln = buf[off]
        if ln == 0:
            return off + 1
        if (ln & 0xC0) == 0xC0:
            return off + 2
        off += 1 + ln
    return len(buf)


def _parse_dns_addrs(pkt: bytes, want_qtype: int) -> list:
    if len(pkt) < 12:
        return []
    qd, an = struct.unpack("!HH", pkt[4:8])
    off = 12
    for _ in range(qd):
        off = _skip_dns_name(pkt, off) + 4
    addrs = []
    for _ in range(an):
        off = _skip_dns_name(pkt, off)
        if off + 10 > len(pkt):
            break
        rtype, _rclass, _ttl, rdlen = struct.unpack("!HHIH", pkt[off:off + 10])
        off += 10
        rdata = pkt[off:off + rdlen]
        off += rdlen
        if rtype == 1 and want_qtype == 1 and len(rdata) == 4:
            addrs.append(socket.inet_ntop(socket.AF_INET, rdata))
        elif rtype == 28 and want_qtype == 28 and len(rdata) == 16:
            addrs.append(socket.inet_ntop(socket.AF_INET6, rdata))
    return addrs


def resolve_host_udp(host: str, family: str = "ipv4", route_mode: str = "default", timeout: float = 3.0) -> list:
    """Resolve host to IP list for ipv4/ipv6, optionally forcing SO_MARK=0x2d0 DNS."""
    h = str(host or "").strip().strip("[]")
    if not h:
        return []
    try:
        ip_obj = ipaddress.ip_address(h)
        if family == "ipv6" and ip_obj.version == 6:
            return [str(ip_obj)]
        if family != "ipv6" and ip_obj.version == 4:
            return [str(ip_obj)]
        return [str(ip_obj)]
    except ValueError:
        pass

    want_v6 = (str(family or "ipv4").lower() == "ipv6")
    if route_mode == "direct" and os.name != "nt":
        qtype = 28 if want_v6 else 1
        query = _encode_dns_query(h, qtype)
        for dns_ip in DIRECT_DNS_SERVERS:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.settimeout(min(1.5, float(timeout)))
            try:
                s.setsockopt(socket.SOL_SOCKET, SO_MARK, DIRECT_FWMARK)
                s.sendto(query, (dns_ip, 53))
                resp, _ = s.recvfrom(2048)
                ips = _parse_dns_addrs(resp, qtype)
                if ips:
                    return list(dict.fromkeys(ips))
            except OSError:
                continue
            finally:
                s.close()

    af = socket.AF_INET6 if want_v6 else socket.AF_INET
    infos = socket.getaddrinfo(h, 500, af, socket.SOCK_DGRAM)
    ips = []
    for info in infos:
        ip_s = info[4][0]
        if ip_s not in ips:
            ips.append(ip_s)
    return ips


def encode_socks5_udp_packet(dst_ip: str, dst_port: int, payload: bytes) -> bytes:
    """Encode RFC 1928 SOCKS5 UDP request header + payload."""
    ip_obj = ipaddress.ip_address(dst_ip)
    if ip_obj.version == 4:
        hdr = struct.pack("!HB", 0, 0) + b"\x01" + ip_obj.packed + struct.pack("!H", int(dst_port))
    else:
        hdr = struct.pack("!HB", 0, 0) + b"\x04" + ip_obj.packed + struct.pack("!H", int(dst_port))
    return hdr + payload


def decode_socks5_udp_packet(pkt: bytes):
    """Decode RFC 1928 SOCKS5 UDP packet -> ((src_ip, src_port), payload)."""
    if len(pkt) < 10:
        raise ValueError("Truncated SOCKS5 UDP datagram")
    _rsv, frag, atyp = struct.unpack("!HBB", pkt[:4])
    if frag != 0:
        raise ValueError("Fragmented SOCKS5 UDP datagrams unsupported")
    pos = 4
    if atyp == 1:
        ip_s = socket.inet_ntop(socket.AF_INET, pkt[pos:pos + 4])
        pos += 4
    elif atyp == 4:
        ip_s = socket.inet_ntop(socket.AF_INET6, pkt[pos:pos + 16])
        pos += 16
    elif atyp == 3:
        dlen = pkt[pos]
        pos += 1
        ip_s = pkt[pos:pos + dlen].decode("ascii", errors="ignore")
        pos += dlen
    else:
        raise ValueError(f"Unsupported SOCKS5 ATYP: {atyp}")
    port = struct.unpack("!H", pkt[pos:pos + 2])[0]
    pos += 2
    return (ip_s, port), pkt[pos:]


class UdpEndpointTransport:
    """
    Unified UDP socket wrapper supporting:
    - default
    - direct (SO_MARK=0x2d0)
    - socks5 (TCP control + UDP ASSOCIATE relay)
    """

    def __init__(self, route_mode: str = "default", family: str = "ipv4", socks5_cfg: dict = None, timeout: float = 5.0):
        self.route_mode = str(route_mode or "default").lower()
        self.family = "ipv6" if str(family or "ipv4").lower() == "ipv6" else "ipv4"
        self.socks5_cfg = dict(socks5_cfg or {})
        self.timeout = float(timeout)
        self.af = socket.AF_INET6 if self.family == "ipv6" else socket.AF_INET
        self.sock = None
        self.ctl_sock = None
        self.relay_addr = None
        self.mark_applied = False
        self._open()

    def _open(self):
        if self.route_mode == "socks5":
            self._open_socks5()
            return
        s = socket.socket(self.af, socket.SOCK_DGRAM)
        s.settimeout(self.timeout)
        if self.route_mode == "direct" and os.name != "nt":
            s.setsockopt(socket.SOL_SOCKET, SO_MARK, DIRECT_FWMARK)
            self.mark_applied = True
        self.sock = s

    def _open_socks5(self):
        proxy_host = str(self.socks5_cfg.get("host") or self.socks5_cfg.get("socks5_host") or "127.0.0.1").strip()
        proxy_port = int(self.socks5_cfg.get("port") or self.socks5_cfg.get("socks5_port") or 1080)
        user = str(self.socks5_cfg.get("user") or self.socks5_cfg.get("socks5_user") or "")
        password = str(self.socks5_cfg.get("password") or self.socks5_cfg.get("socks5_pass") or "")

        ctl = socket.create_connection((proxy_host, proxy_port), timeout=self.timeout)
        try:
            methods = [0x00, 0x02] if (user or password) else [0x00]
            ctl.sendall(bytes([0x05, len(methods)]) + bytes(methods))
            rep = self._recv_exact(ctl, 2)
            if rep[0] != 0x05 or rep[1] == 0xFF:
                raise RuntimeError("SOCKS5 代理拒绝认证方式")
            if rep[1] == 0x02:
                ub = user.encode("utf-8")[:255]
                pb = password.encode("utf-8")[:255]
                ctl.sendall(bytes([0x01, len(ub)]) + ub + bytes([len(pb)]) + pb)
                auth_rep = self._recv_exact(ctl, 2)
                if auth_rep[1] != 0x00:
                    raise RuntimeError("SOCKS5 用户名或密码认证失败")

            # CMD = 0x03 (UDP ASSOCIATE) with unspecified client addr 0.0.0.0:0
            ctl.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
            hdr = self._recv_exact(ctl, 4)
            if hdr[1] != 0x00:
                raise RuntimeError(f"SOCKS5 UDP ASSOCIATE 失败 (REP=0x{hdr[1]:02x})")
            atyp = hdr[3]
            if atyp == 1:
                bnd_ip = socket.inet_ntop(socket.AF_INET, self._recv_exact(ctl, 4))
            elif atyp == 4:
                bnd_ip = socket.inet_ntop(socket.AF_INET6, self._recv_exact(ctl, 16))
            elif atyp == 3:
                dlen = self._recv_exact(ctl, 1)[0]
                bnd_ip = self._recv_exact(ctl, dlen).decode("ascii", errors="ignore")
            else:
                raise RuntimeError(f"SOCKS5 返回不支持的 ATYP: {atyp}")
            bnd_port = struct.unpack("!H", self._recv_exact(ctl, 2))[0]
            if bnd_ip in ("0.0.0.0", "::", ""):
                bnd_ip = ctl.getpeername()[0]
            if bnd_port <= 0:
                raise RuntimeError("SOCKS5 返回无效 UDP 中继端口")

            relay_af = socket.AF_INET6 if ":" in bnd_ip else socket.AF_INET
            udp_s = socket.socket(relay_af, socket.SOCK_DGRAM)
            udp_s.settimeout(self.timeout)
            self.ctl_sock = ctl
            self.sock = udp_s
            self.relay_addr = (bnd_ip, bnd_port)
        except Exception:
            ctl.close()
            raise

    @staticmethod
    def _recv_exact(sock, n: int) -> bytes:
        buf = bytearray()
        while len(buf) < n:
            chunk = sock.recv(n - len(buf))
            if not chunk:
                raise EOFError("SOCKS5 connection closed")
            buf.extend(chunk)
        return bytes(buf)

    def fileno(self) -> int:
        return self.sock.fileno()

    def setblocking(self, flag: bool):
        self.sock.setblocking(flag)

    def settimeout(self, timeout):
        self.sock.settimeout(timeout)

    def local_addr(self, peer_ip: str = "") -> tuple:
        if self.route_mode == "socks5":
            return ("10.0.0.1" if self.family == "ipv4" else "fd00::1", 45000)
        try:
            name = self.sock.getsockname()
            if name and name[0] not in ("0.0.0.0", "::", ""):
                return (name[0], name[1])
        except OSError:
            pass
        # Probe outbound local address via connect() on transient UDP socket
        if peer_ip:
            tmp = socket.socket(self.af, socket.SOCK_DGRAM)
            try:
                if self.route_mode == "direct" and os.name != "nt":
                    tmp.setsockopt(socket.SOL_SOCKET, SO_MARK, DIRECT_FWMARK)
                tmp.connect((peer_ip, 500))
                return tmp.getsockname()[:2]
            except OSError:
                pass
            finally:
                tmp.close()
        return ("127.0.0.1" if self.family == "ipv4" else "::1", 45000)

    def sendto(self, data: bytes, addr: tuple) -> int:
        if self.route_mode == "socks5":
            wrapped = encode_socks5_udp_packet(addr[0], addr[1], data)
            return self.sock.sendto(wrapped, self.relay_addr)
        return self.sock.sendto(data, addr)

    def recvfrom(self, bufsize: int = 8192):
        raw, src = self.sock.recvfrom(bufsize)
        if self.route_mode == "socks5":
            orig_addr, inner = decode_socks5_udp_packet(raw)
            return inner, orig_addr
        return raw, src

    def check_ctl_alive(self) -> bool:
        if not self.ctl_sock:
            return True
        r, _, _ = select.select([self.ctl_sock], [], [], 0)
        if r:
            peek = self.ctl_sock.recv(1, socket.MSG_PEEK)
            return bool(peek)
        return True

    def close(self):
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        if self.ctl_sock:
            try:
                self.ctl_sock.close()
            except OSError:
                pass
            self.ctl_sock = None
