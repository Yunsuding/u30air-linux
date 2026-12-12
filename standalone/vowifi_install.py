"""Install the Go daemon and unit together. Runs on the target via Python 3."""

import filecmp
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

UNIT = "mu300-vowifi.service"
BINARY = Path("/opt/mu300/bin/mu300-ims-go")
SERVICE = Path("/etc/systemd/system") / UNIT
STATUS = Path("/run/mu300/vowifi-status.json")
REGISTER_TIMEOUT = 120


def systemctl(*args, check=True):
    return subprocess.run(["systemctl", *args], check=check, capture_output=True, text=True, timeout=30)


def main_pid():
    state = systemctl("is-active", "--quiet", UNIT, check=False)
    if state.returncode in (3, 4):
        return 0
    state.check_returncode()
    pid = int(systemctl("show", "-p", "MainPID", "--value", UNIT).stdout.strip())
    if pid <= 0:
        raise RuntimeError("VoWiFi has no main process")
    return pid


def current_status(pid, direct=False):
    # A previous Python launcher may have a Go child writing the status.
    try:
        data = json.loads(STATUS.read_text(encoding="utf-8"))
        writer = int(data["pid"])
        if writer <= 0 or not data.get("state") or data["state"] == "stopped":
            return None
        if direct:
            if writer != pid or data.get("engine") != "ims-go":
                return None
        elif writer != pid:
            proc = Path(f"/proc/{writer}/status").read_text(encoding="utf-8")
            if not any(line.split() == ["PPid:", str(pid)] for line in proc.splitlines()):
                return None
        return data
    except (OSError, KeyError, TypeError, ValueError):
        return None


def guard_calls(status):
    if status and (status.get("voice_call_active") or status.get("active_call")
                   or float(status.get("voice_otp_until") or 0) > time.time()):
        raise RuntimeError("VoWiFi call or timed answer window active, retry when idle")


def wait_ready(registered, direct):
    deadline = time.monotonic() + (REGISTER_TIMEOUT if registered else 20)
    while True:
        pid = main_pid()
        status = current_status(pid, direct) if pid else None
        if status and status["state"] != "error" and (not registered or status.get("registered")):
            return
        if time.monotonic() >= deadline:
            raise RuntimeError("VoWiFi did not recover its previous registration/service state")
        time.sleep(2)


def replace(src, dest, mode):
    # An executing ELF must never be opened for truncation. Rename on the
    # destination filesystem so an interrupted copy leaves a runnable file.
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as tmp:
        temp = Path(tmp.name)
    try:
        shutil.copyfile(src, temp)
        temp.chmod(mode)
        os.replace(temp, dest)
    finally:
        temp.unlink(missing_ok=True)


def install(binary, service, transaction=None):
    with binary.open("rb") as stream:
        header = stream.read(20)
    if header[:6] != b"\x7fELF\x02\x01" or header[18:20] != b"\xb7\x00":
        raise RuntimeError("Invalid ARM64 VoWiFi executable")
    if f"ExecStart={BINARY} run" not in service.read_text(encoding="utf-8").splitlines():
        raise RuntimeError("Incompatible VoWiFi unit")
    files = [(binary, BINARY, 0o755), (service, SERVICE, 0o644)]
    if any(dest.is_symlink() for _, dest, _ in files):
        raise RuntimeError("Refusing to replace a linked VoWiFi executable/unit")
    if all(dest.is_file() and filecmp.cmp(src, dest, shallow=False) for src, dest, _ in files):
        for _, dest, mode in files:
            if dest.stat().st_mode & 0o777 != mode:
                dest.chmod(mode)
        return
    pid = main_pid()
    before = current_status(pid) if pid else None
    if pid and not before:
        raise RuntimeError("Cannot confirm current VoWiFi call state")
    guard_calls(before)
    registered = bool(before and before.get("registered"))
    # deploy.py owns a larger rollback archive. Standalone installers retain
    # just this pair until the old service state has been confirmed.
    with tempfile.TemporaryDirectory(prefix="mu300-ims-") as tmp:
        previous = Path(tmp)
        if transaction is None:
            for _, dest, _ in files:
                if dest.exists():
                    shutil.copy2(dest, previous / dest.name)
        restarted = False
        try:
            if transaction is not None:
                (transaction / "vowifi.updated").touch()
            for src, dest, mode in files:
                replace(src, dest, mode)
            systemctl("daemon-reload")
            if pid != main_pid():
                raise RuntimeError("VoWiFi process changed during deployment")
            if pid:
                status = current_status(pid)
                if not status:
                    raise RuntimeError("VoWiFi state changed during deployment")
                guard_calls(status)
                registered |= bool(status.get("registered"))
                if transaction is not None:
                    if registered:
                        (transaction / "vowifi.registered").touch()
                    (transaction / (UNIT + ".restart")).touch()
                restarted = True
                systemctl("restart", UNIT)
                wait_ready(registered, direct=True)
        except Exception:
            if transaction is not None:
                raise
            for _, dest, _ in files:
                old = previous / dest.name
                if old.exists():
                    replace(old, dest, old.stat().st_mode & 0o777)
                else:
                    dest.unlink(missing_ok=True)
            systemctl("daemon-reload")
            if restarted:
                pid = main_pid()
                if pid:
                    guard_calls(current_status(pid))
                systemctl("restart", UNIT)
                wait_ready(registered, direct=False)
            raise


if __name__ == "__main__":
    if sys.argv[1] == "verify-restore":
        wait_ready(True, direct=False)
    elif sys.argv[1] == "guard-restore":
        pid = main_pid()
        if pid:
            guard_calls(current_status(pid))
    else:
        install(*map(Path, sys.argv[1:]))
