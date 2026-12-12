#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
U30Air Linux Ultra-Lightweight WebUI Daemon (Shared-Namespace Modular Loader)
- Resident RSS ~15MB (replaces 110MB+ Cockpit; Mihomo geodata-loader: memconservative)
- Native Linux shadow/libcrypt authentication, session cookies, strict CSP & CSRF guards
- Loads domain modules under modules/ into a single module namespace for zero-overhead IPC & full mock.patch compatibility
"""

import ast
import builtins
import collections
import contextlib
import ctypes
import ctypes.util
import gzip
import hashlib
import hmac
import http.client
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, HTTPServer
import ipaddress
import json
import mimetypes
import os
import re
import secrets
import socket
from socketserver import ThreadingMixIn
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import warnings

try:
    import fcntl
except ImportError:
    fcntl = None

try:
    import pwd
except ImportError:
    pwd = None

try:
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        import spwd
        import crypt
except ImportError:
    spwd = None
    crypt = None

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
MODULES_DIR = os.path.join(BASE_DIR, "modules")
MODULE_ORDER = (
    "core.py",
    "power_perf.py",
    "lan_wifi.py",
    "vpn.py",
    "cellular_sim.py",
    "comm_push.py",
    "euicc_vowifi.py",
    "http_routes.py",
)


def iter_webui_ast_trees():
    """Return parsed AST trees across server.py and all domain modules in MODULE_ORDER."""
    paths = [os.path.abspath(__file__)] + [os.path.join(MODULES_DIR, m) for m in MODULE_ORDER]
    trees = []
    for p in paths:
        with open(p, "r", encoding="utf-8") as fh:
            trees.append(ast.parse(fh.read(), filename=p))
    return trees


for _mod_name in MODULE_ORDER:
    _mod_path = os.path.join(MODULES_DIR, _mod_name)
    with open(_mod_path, "rb") as _mf:
        _code = compile(_mf.read(), _mod_path, "exec")
    exec(_code, globals())

if __name__ == "__main__":
    run_server()
