#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Isolated Linux TUN interface (`vwifi0`) for Phase 3 VoWiFi.
Places inner IP + P-CSCF host routes strictly inside routing table 218
with ip rule priorities 5190/5191, leaving SIM 1 5G, Tailscale (table 52),
br-lan (192.168.78.0/24), and Mihomo (table 2022) untouched.
"""

import os
import struct
import subprocess

try:
    import fcntl
except ImportError:
    fcntl = None

TUNSETIFF = 0x400454CA
IFF_TUN = 0x0001
IFF_NO_PI = 0x1000


def _run_ip(args, check: bool = False):
    proc = subprocess.run(["/usr/sbin/ip", *args], capture_output=True, text=True, timeout=5)
    if check and proc.returncode != 0:
        raise RuntimeError(f"ip {' '.join(args)} failed: {proc.stderr.strip() or proc.stdout.strip()}")
    return proc


class VwifiTun:
    """Manage `/dev/net/tun` device and isolated routing table 218."""

    def __init__(self, ifname: str = "vwifi0", table_id: int = 218, rule_pref: int = 5190, mtu: int = 1280):
        self.ifname = str(ifname or "vwifi0")
        self.table_id = int(table_id)
        self.rule_pref = int(rule_pref)
        self.mtu = int(mtu)
        self.fd = None
        self.inner_ip4 = ""
        self.inner_ip6 = ""

    def open(self):
        if self.fd is not None:
            return self.fd
        if fcntl is None or not os.path.exists("/dev/net/tun"):
            raise RuntimeError("当前系统不支持 /dev/net/tun")
        fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
        try:
            ifr = struct.pack("16sH", self.ifname.encode("ascii"), IFF_TUN | IFF_NO_PI)
            fcntl.ioctl(fd, TUNSETIFF, ifr)
            self.fd = fd
            return fd
        except Exception:
            os.close(fd)
            raise

    def fileno(self) -> int:
        if self.fd is None:
            raise RuntimeError("TUN device is closed")
        return self.fd

    def cleanup_routes(self):
        """Idempotently remove vwifi0 routing rules (prefs 5190/5191) and flush table 218."""
        if os.name == "nt" or not os.path.exists("/usr/sbin/ip"):
            return
        for fam in ("-4", "-6"):
            for pref in (self.rule_pref, self.rule_pref + 1):
                for _ in range(4):
                    res = _run_ip([fam, "rule", "del", "pref", str(pref)])
                    if res.returncode != 0:
                        break
            _run_ip([fam, "route", "flush", "table", str(self.table_id)])

    def configure(self, inner_ip4: str = "", inner_ip6: str = "", pcscf4=(), pcscf6=()):
        """Bring up `vwifi0`, assign tunnel IPs, and add only P-CSCF host routes to table 218."""
        self.open()
        self.cleanup_routes()
        self.inner_ip4 = str(inner_ip4 or "").strip()
        self.inner_ip6 = str(inner_ip6 or "").strip()

        _run_ip(["addr", "flush", "dev", self.ifname])
        _run_ip(["link", "set", "dev", self.ifname, "mtu", str(self.mtu), "up"], check=True)

        if self.inner_ip4:
            _run_ip(["-4", "addr", "add", f"{self.inner_ip4}/32", "dev", self.ifname], check=True)
            for p_ip in (pcscf4 or ()):
                p_clean = str(p_ip or "").strip()
                if p_clean:
                    _run_ip(["-4", "route", "replace", f"{p_clean}/32", "dev", self.ifname, "src", self.inner_ip4, "table", str(self.table_id)], check=True)
            _run_ip(["-4", "rule", "add", "pref", str(self.rule_pref), "oif", self.ifname, "lookup", str(self.table_id)], check=True)
            _run_ip(["-4", "rule", "add", "pref", str(self.rule_pref + 1), "from", f"{self.inner_ip4}/32", "lookup", str(self.table_id)], check=True)

        if self.inner_ip6:
            _run_ip(["-6", "addr", "add", f"{self.inner_ip6}/128", "dev", self.ifname, "nodad"], check=True)
            for p_ip in (pcscf6 or ()):
                p_clean = str(p_ip or "").strip()
                if p_clean:
                    _run_ip(["-6", "route", "replace", f"{p_clean}/128", "dev", self.ifname, "src", self.inner_ip6, "table", str(self.table_id)], check=True)
            _run_ip(["-6", "rule", "add", "pref", str(self.rule_pref), "oif", self.ifname, "lookup", str(self.table_id)], check=True)
            _run_ip(["-6", "rule", "add", "pref", str(self.rule_pref + 1), "from", f"{self.inner_ip6}/128", "lookup", str(self.table_id)], check=True)

    def read_packet(self) -> bytes:
        if self.fd is None:
            return b""
        try:
            return os.read(self.fd, 4096)
        except BlockingIOError:
            return b""

    def write_packet(self, pkt: bytes) -> int:
        if self.fd is None or not pkt:
            return 0
        return os.write(self.fd, pkt)

    def teardown(self):
        try:
            self.cleanup_routes()
        finally:
            if self.fd is not None:
                try:
                    os.close(self.fd)
                except OSError:
                    pass
                self.fd = None
