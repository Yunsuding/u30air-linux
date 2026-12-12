#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Build static linux/arm64 binary for optional mu300-ims-go (GPL-3.0)."""

import argparse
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


def offline_env():
    root = BASE.parents[1]
    # In the development tree the public sources share standalone/ with the main tree.
    if root.name == "open-source" and not (root / "standalone").is_dir():
        root = root.parent
    proxy = root / "standalone" / "offline-deps" / "go"
    for line in (BASE / "go.sum").read_text(encoding="utf-8").splitlines():
        module, version, _ = line.split()
        if version.endswith("/go.mod"):
            continue
        for suffix in ("info", "mod", "zip"):
            entry = proxy / module / "@v" / f"{version}.{suffix}"
            if not entry.is_file():
                raise SystemExit(f"Missing offline Go dependency: {entry}. Restore standalone/offline-deps/go.")
    # GONOPROXY must override even a host GOPRIVATE=* that would bypass GOPROXY.
    return dict(os.environ, GOENV="off", GOFLAGS="", GOWORK="off", GO111MODULE="on",
                GOPROXY=proxy.as_uri(), GONOPROXY="none", GOVCS="*:off",
                GOSUMDB="off", GOTOOLCHAIN="local", CGO_ENABLED="0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--test", action="store_true", help="Run offline tests on the host instead of building")
    args = parser.parse_args()
    go_exe = find_go_exe()
    env = offline_env()
    if args.test:
        env.pop("GOOS", None)
        env.pop("GOARCH", None)
        sys.exit(subprocess.call([go_exe, "test", "-mod=readonly", "-count=1", "./..."], cwd=BASE, env=env))

    DIST_DIR.mkdir(parents=True, exist_ok=True)
    env["GOOS"] = "linux"
    env["GOARCH"] = "arm64"

    cmd = [go_exe, "build", "-mod=readonly", "-buildvcs=false", "-trimpath", "-ldflags=-s -w", "-o", str(OUT_BIN), "."]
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
