#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Build static linux/arm64 binary for optional mu300-ims-go (GPL-3.0)."""

import hashlib
import os
import pathlib
import shutil
import subprocess
import sys

BASE = pathlib.Path(__file__).resolve().parent
DIST_DIR = BASE / "dist"
OUT_BIN = DIST_DIR / "mu300-ims-go-linux-arm64"


def find_go_exe() -> str:
    in_path = shutil.which("go")
    if in_path:
        return in_path
    home = pathlib.Path.home()
    cands = sorted((home / "sdk").glob("go*/bin/go*"), reverse=True)
    for c in cands:
        if c.is_file() and c.name in ("go", "go.exe"):
            return str(c)
    for fixed in (r"C:\Program Files\Go\bin\go.exe", r"C:\Go\bin\go.exe", "/usr/local/go/bin/go"):
        if os.path.isfile(fixed):
            return fixed
    raise SystemExit("Go toolchain (>= 1.26.3) not found in PATH or ~/sdk/go*")


def main():
    go_exe = find_go_exe()
    DIST_DIR.mkdir(parents=True, exist_ok=True)

    env = dict(os.environ)
    env["GOOS"] = "linux"
    env["GOARCH"] = "arm64"
    env["CGO_ENABLED"] = "0"
    env["GOTOOLCHAIN"] = "local"

    cmd = [go_exe, "build", "-trimpath", "-ldflags=-s -w", "-o", str(OUT_BIN), "."]
    print("[*] Building:", " ".join(cmd))
    res = subprocess.run(cmd, cwd=str(BASE), env=env)
    if res.returncode != 0:
        sys.exit(res.returncode)

    raw = OUT_BIN.read_bytes()
    if len(raw) < 64 or raw[:4] != b"\x7fELF":
        raise SystemExit(f"Invalid ELF output: {OUT_BIN}")
    e_machine = int.from_bytes(raw[18:20], "little")
    if e_machine != 183:
        raise SystemExit(f"Unexpected ELF e_machine={e_machine} (expected 183 AArch64)")

    sha = hashlib.sha256(raw).hexdigest()
    print(f"[OK] Built {OUT_BIN}: {len(raw) / (1024 * 1024):.2f} MB (AArch64 ELF, sha256={sha})")


if __name__ == "__main__":
    main()
