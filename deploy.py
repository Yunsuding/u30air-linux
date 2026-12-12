#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
PC-side One-Click SFTP Deployment Script for u30air-webui & Standalone Runtime.
Default gateway: 192.168.78.1 (Wi-Fi / USB RNDIS), customizable via `.env` (e.g. Tailscale IP).
Supports:
  python deploy.py                  Deploy :8080 WebUI + SQC 0mA limiter + Mihomo helper
  python deploy.py --with-runtime   Also sync standalone/device-runtime core & patched VPN scripts
  python deploy.py --check          Read-only syntax & device compatibility check
"""

import argparse
import io
import os
import shlex
import sys
from pathlib import Path

import paramiko

ROOT_DIR = Path(__file__).resolve().parent
LOCAL_DIR = ROOT_DIR / "u30air-webui"
RUNTIME_BASE = ROOT_DIR / "standalone" / "device-runtime"
REMOTE_TMP_DIR = "/tmp/u30air-webui-deploy"


def load_env(env_path: Path = None) -> dict:
    env_path = env_path or (ROOT_DIR / ".env")
    env = {}
    if env_path.exists():
        with open(env_path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip().strip("'\"")
    return env


def run_sudo(ssh: paramiko.SSHClient, password: str, cmd: str):
    full_cmd = f"sudo -S -p '' -- bash -lc {shlex.quote(cmd)}"
    stdin, stdout, stderr = ssh.exec_command(full_cmd, timeout=60)
    stdin.write(password + "\n")
    stdin.flush()
    stdin.channel.shutdown_write()
    out = stdout.read().decode("utf-8", errors="replace").strip()
    err = stderr.read().decode("utf-8", errors="replace").strip()
    rc = stdout.channel.recv_exit_status()
    if out:
        print(out)
    if rc != 0:
        clean_err = "\n".join(l for l in err.splitlines() if "[sudo]" not in l)
        raise RuntimeError(f"Remote command failed (rc={rc}): {clean_err}")
    return out


def sftp_mkdir_p(sftp: paramiko.SFTPClient, remote_dir: str):
    dirs = []
    cur = remote_dir
    while len(cur) > 1:
        dirs.append(cur)
        cur = os.path.dirname(cur)
    for d in reversed(dirs):
        try:
            sftp.stat(d)
        except IOError:
            sftp.mkdir(d)


def upload_text_lf(sftp: paramiko.SFTPClient, local_path: Path, remote_path: str):
    data = local_path.read_bytes().replace(b"\r\n", b"\n")
    with io.BytesIO(data) as bio:
        sftp.putfo(bio, remote_path)


def upload_tree(sftp: paramiko.SFTPClient, local_dir: Path, remote_dir: str):
    sftp_mkdir_p(sftp, remote_dir)
    for root, _, files in os.walk(local_dir):
        rel = os.path.relpath(root, local_dir)
        target_dir = remote_dir if rel == "." else f"{remote_dir}/{rel.replace(os.sep, '/')}"
        sftp_mkdir_p(sftp, target_dir)
        for fname in files:
            if fname.endswith(".pyc") or "__pycache__" in root:
                continue
            l_path = Path(root) / fname
            r_path = f"{target_dir}/{fname}"
            if (
                not fname.endswith(".min.js")
                and (fname.endswith((".py", ".sh", ".service", ".conf", ".html", ".css", ".js")) or "bin" in root)
            ):
                upload_text_lf(sftp, l_path, r_path)
            else:
                sftp.put(str(l_path), r_path)


def deploy(target_host: str = None, check_only: bool = False, with_runtime: bool = False):
    for py_file in (
        LOCAL_DIR / "server.py",
        *(LOCAL_DIR / "modules").glob("*.py"),
        LOCAL_DIR / "bin" / "mu300-mihomo",
        RUNTIME_BASE / "opt-mu300/bin/mu300-vowifi",
        *(RUNTIME_BASE / "opt-mu300/lib/vowifi").glob("*.py"),
    ):
        if py_file.exists():
            compile(py_file.read_bytes(), str(py_file), "exec")

    env = load_env()
    host = target_host or os.environ.get("SSH_HOST") or env.get("SSH_HOST", "192.168.78.1")
    port = int(os.environ.get("SSH_PORT") or env.get("SSH_PORT", "22"))
    user = os.environ.get("SSH_USER") or env.get("SSH_USER", "ubuntu")
    password = os.environ.get("SSH_PASSWORD") or env.get("SSH_PASSWORD") or env.get("SSH_KEY_PASS", "")

    if not password:
        print("[!] Missing SSH_PASSWORD. Please copy .env.example to .env and fill in SSH_PASSWORD.")
        sys.exit(1)

    print(f"[*] Connecting to {user}@{host}:{port} ...")
    # Pinned host key (TOFU); only fall back to the LAN/USB gateway when TCP is unreachable.
    from ssh_pin import connect_pinned
    candidates = [host] if target_host or host == "192.168.78.1" else [host, "192.168.78.1"]
    ssh, host = connect_pinned(env, candidates, port=port, user=user, password=password, timeout=10)

    try:
        if check_only:
            run_sudo(ssh, password, "uname -r && /opt/mu300/bin/mu300-update status 2>/dev/null || true")
            print("[CHECK OK] Local syntax & remote read-only check passed.")
            return

        runtime_sync_list = [
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sqc-charge", "/opt/mu300/bin/mu300-sqc-charge", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-nfc", "/opt/mu300/bin/mu300-nfc", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-power", "/opt/mu300/bin/mu300-power", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-api", "/opt/mu300/bin/mu300-api", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/lan-start", "/opt/mu300/bin/lan-start", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/u30air-wait-uplink", "/opt/mu300/bin/u30air-wait-uplink", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-update", "/opt/mu300/bin/mu300-update", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-extra", "/opt/mu300/bin/mu300-extra", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-at", "/opt/mu300/bin/mu300-at", "755"),
            (RUNTIME_BASE / "opt-mu300/lib/sim-config.sh", "/opt/mu300/lib/sim-config.sh", "644"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sim", "/opt/mu300/bin/mu300-sim", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sim-u30", "/opt/mu300/bin/mu300-sim-u30", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sim2-start", "/opt/mu300/bin/mu300-sim2-start", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sim2-warmup", "/opt/mu300/bin/mu300-sim2-warmup", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sim-boot-prep", "/opt/mu300/bin/mu300-sim-boot-prep", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mobile-data", "/opt/mu300/bin/mobile-data", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/sms", "/opt/mu300/bin/sms", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-sms-forward", "/opt/mu300/bin/mu300-sms-forward", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-ussd", "/opt/mu300/bin/mu300-ussd", "755"),
            (RUNTIME_BASE / "opt-mu300/bin/mu300-vowifi", "/opt/mu300/bin/mu300-vowifi", "755"),
            (RUNTIME_BASE / "systemd/mu300-atd4.service", "/etc/systemd/system/mu300-atd4.service", "644"),
            (RUNTIME_BASE / "systemd/mu300-atd5.service", "/etc/systemd/system/mu300-atd5.service", "644"),
            (RUNTIME_BASE / "systemd/mu300-sim-prepare.service", "/etc/systemd/system/mu300-sim-prepare.service", "644"),
            (RUNTIME_BASE / "systemd/mu300-sim-warmup.service", "/etc/systemd/system/mu300-sim-warmup.service", "644"),
            (RUNTIME_BASE / "systemd/mu300-vowifi.service", "/etc/systemd/system/mu300-vowifi.service", "644"),
            (RUNTIME_BASE / "systemd/mu300-atd.service.d/u30air-slot0.conf", "/etc/systemd/system/mu300-atd.service.d/u30air-slot0.conf", "644"),
            (RUNTIME_BASE / "systemd/mu300-atd2.service.d/u30air-slot0.conf", "/etc/systemd/system/mu300-atd2.service.d/u30air-slot0.conf", "644"),
            (RUNTIME_BASE / "systemd/mu300-mobile-data.service.d/fast-redial.conf", "/etc/systemd/system/mu300-mobile-data.service.d/fast-redial.conf", "644"),
            (RUNTIME_BASE / "system-tuning/sysctl.d/90-u30air-emmc.conf", "/etc/sysctl.d/90-u30air-emmc.conf", "644"),
            (RUNTIME_BASE / "extra-vpn/bin/mu300-vpn", "/mnt/mu300-disk/extra/vpn/bin/mu300-vpn", "755"),
            (RUNTIME_BASE / "extra-vpn/lib/vpn/mihomo.sh", "/mnt/mu300-disk/extra/vpn/lib/vpn/mihomo.sh", "755"),
        ]

        stage_out = run_sudo(
            ssh,
            password,
            f"STAGE=$(mktemp -d {REMOTE_TMP_DIR}.XXXXXX) && mkdir -p \"$STAGE/runtime\" && "
            f"chown -R {shlex.quote(user)}:{shlex.quote(user)} \"$STAGE\" && echo \"STAGE_DIR=$STAGE\"",
        )
        remote_tmp = ""
        for ln in stage_out.splitlines():
            if ln.startswith("STAGE_DIR="):
                remote_tmp = ln.split("=", 1)[1].strip()
        if not remote_tmp or not remote_tmp.startswith(f"{REMOTE_TMP_DIR}."):
            raise RuntimeError(f"Failed to allocate remote staging directory: {stage_out}")
        try:
            sftp = ssh.open_sftp()
            try:
                print(f"[*] Uploading WebUI package to {remote_tmp} ...")
                upload_text_lf(sftp, ROOT_DIR / "install.sh", f"{remote_tmp}/install.sh")
                upload_text_lf(sftp, ROOT_DIR / "uninstall.sh", f"{remote_tmp}/uninstall.sh")
                upload_tree(sftp, LOCAL_DIR, f"{remote_tmp}/u30air-webui")
                src_euicc = RUNTIME_BASE / "opt-mu300/bin/mu300-euicc"
                src_lpac = RUNTIME_BASE / "opt-mu300/bin/lpac"
                src_vowifi = RUNTIME_BASE / "opt-mu300/bin/mu300-vowifi"
                src_vowifi_lib = RUNTIME_BASE / "opt-mu300/lib/vowifi"
                src_vowifi_svc = RUNTIME_BASE / "systemd/mu300-vowifi.service"
                if src_euicc.exists():
                    upload_text_lf(sftp, src_euicc, f"{remote_tmp}/mu300-euicc")
                if src_lpac.exists():
                    sftp.put(str(src_lpac), f"{remote_tmp}/lpac")
                if src_vowifi.exists():
                    upload_text_lf(sftp, src_vowifi, f"{remote_tmp}/mu300-vowifi")
                if src_vowifi_svc.exists():
                    upload_text_lf(sftp, src_vowifi_svc, f"{remote_tmp}/mu300-vowifi.service")
                vowifi_lib_files = sorted(src_vowifi_lib.glob("*.py")) if src_vowifi_lib.exists() else []
                if vowifi_lib_files:
                    sftp_mkdir_p(sftp, f"{remote_tmp}/vowifi_lib")
                    for vf in vowifi_lib_files:
                        upload_text_lf(sftp, vf, f"{remote_tmp}/vowifi_lib/{vf.name}")
                if with_runtime and RUNTIME_BASE.exists():
                    print("[*] Uploading standalone runtime & patched VPN scripts ...")
                    for idx, (lpath, _, _) in enumerate(runtime_sync_list):
                        if lpath.exists():
                            upload_text_lf(sftp, lpath, f"{remote_tmp}/runtime/item_{idx}")
            finally:
                sftp.close()

            rt_install_cmds = ""
            if with_runtime and RUNTIME_BASE.exists():
                lines = []
                for idx, (lpath, rdest, mode) in enumerate(runtime_sync_list):
                    if lpath.exists():
                        if rdest.startswith("/mnt/mu300-disk/extra/vpn/"):
                            rdir = os.path.dirname(rdest)
                            lines.append(
                                f"if [ -d {shlex.quote(rdir)} ]; then install -D -o root -g root -m {mode} {remote_tmp}/runtime/item_{idx} {shlex.quote(rdest)}; fi"
                            )
                        else:
                            lines.append(
                                f"install -D -o root -g root -m {mode} {remote_tmp}/runtime/item_{idx} {shlex.quote(rdest)}"
                            )
                lines.append("rm -rf /etc/cockpit /mnt/mu300-disk/extra/panel /usr/local/bin/mu300-panel")
                lines.append("systemctl daemon-reload")
                lines.append("systemctl enable mu300-atd4.service mu300-atd5.service mu300-sim-prepare.service mu300-sim-warmup.service 2>/dev/null || true")
                lines.append("if [ -x /opt/mu300/bin/mu300-sim-boot-prep ]; then /opt/mu300/bin/mu300-sim-boot-prep enable-live || true; fi")
                rt_install_cmds = " && ".join(lines) + " && "

            print("[*] Running installer on device ...")
            euicc_install_cmd = (
                f"mkdir -p /opt/mu300/bin /opt/mu300/lib/vowifi && "
                f"if [ -f {remote_tmp}/mu300-euicc ]; then install -o root -g root -m 755 {remote_tmp}/mu300-euicc /opt/mu300/bin/mu300-euicc && ln -sf /opt/mu300/bin/mu300-euicc /usr/local/bin/mu300-euicc; fi && "
                f"if [ -f {remote_tmp}/lpac ]; then install -o root -g root -m 755 {remote_tmp}/lpac /opt/mu300/bin/lpac; fi && "
                f"if [ -d {remote_tmp}/vowifi_lib ]; then for vf in {remote_tmp}/vowifi_lib/*.py; do install -o root -g root -m 644 \"$vf\" \"/opt/mu300/lib/vowifi/$(basename \"$vf\")\"; done; fi && "
                f"if [ -f {remote_tmp}/mu300-vowifi ]; then install -o root -g root -m 755 {remote_tmp}/mu300-vowifi /opt/mu300/bin/mu300-vowifi && ln -sf /opt/mu300/bin/mu300-vowifi /usr/local/bin/mu300-vowifi; fi && "
                f"if [ -f {remote_tmp}/mu300-vowifi.service ]; then install -o root -g root -m 644 {remote_tmp}/mu300-vowifi.service /etc/systemd/system/mu300-vowifi.service; fi && "
            )
            run_sudo(ssh, password, f"{rt_install_cmds}{euicc_install_cmd}bash {remote_tmp}/install.sh --all -y")
        finally:
            try:
                run_sudo(ssh, password, f"rm -rf {shlex.quote(remote_tmp)}")
            except Exception:
                pass
        print(f"\n[OK] Deployment finished! Open http://{host}:8080/ in your browser.")
    finally:
        ssh.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Deploy u30air-webui & optional standalone runtime over SFTP.")
    parser.add_argument("--host", default=None, help="Override target SSH host")
    parser.add_argument("--check", action="store_true", help="Syntax & read-only connectivity check")
    parser.add_argument("--with-runtime", action="store_true", help="Also sync standalone/device-runtime scripts")
    args = parser.parse_args()
    deploy(target_host=args.host, check_only=args.check, with_runtime=args.with_runtime)
