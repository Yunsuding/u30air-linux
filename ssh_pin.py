#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Pinned SSH connection helper for deploy.py / manage.py.

- Trust-on-first-use: the device host key is recorded once in `.ssh_known_hosts`
  (gitignored) under a fixed alias, so the Tailscale IP and the LAN/USB gateway
  must present the *same* key.
- Falls back to the next candidate address only when TCP is unreachable.
  Authentication failures or host-key mismatches abort immediately, so the
  password is never replayed to an unverified host.
"""
import os
import socket
from pathlib import Path

import paramiko

BASE_DIR = Path(__file__).resolve().parent
DEFAULT_KNOWN_HOSTS = ".ssh_known_hosts"
DEFAULT_HOST_KEY_ALIAS = "u30air-device"


def _known_hosts_path(config):
    raw = os.environ.get("SSH_KNOWN_HOSTS_FILE") or config.get("SSH_KNOWN_HOSTS_FILE") or DEFAULT_KNOWN_HOSTS
    p = Path(raw).expanduser()
    return p if p.is_absolute() else BASE_DIR / p


class _TrustOnFirstUse(paramiko.MissingHostKeyPolicy):
    def __init__(self, path):
        self.path = path

    def missing_host_key(self, client, hostname, key):
        hk = client.get_host_keys()
        print(f"[!] First connection: pinning device host key {key.get_name()} {key.fingerprint} -> {self.path}")
        hk.add(hostname, key.get_name(), key)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        hk.save(str(self.path))


def connect_pinned(config, hosts, port=22, user="ubuntu", password="", timeout=8):
    """Return (client, host). Raises on auth / host-key errors; ConnectionError if all unreachable."""
    known = _known_hosts_path(config)
    alias = os.environ.get("SSH_HOST_KEY_ALIAS") or config.get("SSH_HOST_KEY_ALIAS") or DEFAULT_HOST_KEY_ALIAS
    last_err = None
    for host in dict.fromkeys(h for h in hosts if h):
        try:
            sock = socket.create_connection((host, int(port)), timeout=timeout)
        except OSError as exc:
            last_err = exc
            print(f"[!] {host}:{port} unreachable ({exc})")
            continue
        client = paramiko.SSHClient()
        if known.exists():
            client.load_host_keys(str(known))
        client.set_missing_host_key_policy(_TrustOnFirstUse(known))
        try:
            client.connect(alias, port=int(port), sock=sock, username=user, password=password or None,
                           timeout=timeout, auth_timeout=timeout, banner_timeout=timeout)
        except paramiko.BadHostKeyException:
            sock.close(); client.close()
            print("[-] Device host key does NOT match the pinned key (possible MITM or reinstalled device).")
            print(f"    If you reinstalled the device, delete {known} and retry.")
            raise
        except Exception:
            sock.close(); client.close()
            raise
        return client, host
    raise ConnectionError(f"No reachable address among {list(hosts)} ({last_err})")
