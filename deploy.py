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


def _has_no_symlink_under(base: Path, rel: str | Path, expect_dir: bool = False) -> bool:
    if base.is_symlink() or not base.is_dir():
        return False
    cur = base
    for part in Path(rel).parts:
        if part in ("", ".", ".."):
            return False
        cur = cur / part
        if cur.is_symlink():
            return False
    return cur.is_dir() if expect_dir else cur.is_file()


def _require_safe_path(base: Path, rel: str | Path, expect_dir: bool = False) -> Path:
    parts = Path(rel).parts
    if base.is_symlink() or any((base / Path(*parts[:i])).is_symlink() for i in range(1, len(parts) + 1)):
        raise RuntimeError(f"Untrusted symlink in standalone path: {base / rel}")
    if not _has_no_symlink_under(base, rel, expect_dir=expect_dir):
        target = base / rel
        if expect_dir:
            raise RuntimeError(f"Untrusted or missing standalone directory: {target}")
        raise FileNotFoundError(target)
    return base / rel


def _is_valid_standalone_dir(cand: Path, require_manifest: bool = True) -> bool:
    if not _has_no_symlink_under(cand, "device-runtime", expect_dir=True):
        return False
    rels = [
        "legacy-panel.sh",
        "runtime_files.py",
        "vowifi_install.py",
        "device-runtime/opt-mu300/bin/mu300-ims-go",
        "device-runtime/systemd/mu300-vowifi.service",
    ]
    if require_manifest:
        rels.append("device-runtime/manifest.json")
    return all(_has_no_symlink_under(cand, rel) for rel in rels)


def resolve_standalone_dir(allow_parent: bool = False) -> Path:
    local = ROOT_DIR / "standalone"
    if not local.is_symlink() and local.is_dir():
        return local
    if (allow_parent or os.environ.get("U30_ALLOW_PARENT_STANDALONE") == "1") and ROOT_DIR.name == "open-source":
        parent = ROOT_DIR.parent / "standalone"
        if _is_valid_standalone_dir(parent, require_manifest=True):
            return parent
    return local


STANDALONE_DIR = resolve_standalone_dir()
STANDALONE_ROOT = STANDALONE_DIR.parent
RUNTIME_BASE = STANDALONE_DIR / "device-runtime"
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


def run_sudo(ssh: paramiko.SSHClient, password: str, cmd: str, timeout=60):
    full_cmd = f"sudo -S -p '' -- bash -lc {shlex.quote(cmd)}"
    stdin, stdout, stderr = ssh.exec_command(full_cmd, timeout=timeout)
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


def deploy(
    target_host: str = None,
    check_only: bool = False,
    with_runtime: bool = False,
    allow_parent_standalone: bool = False,
):
    runtime_base = (resolve_standalone_dir(allow_parent=True) / "device-runtime") if allow_parent_standalone else RUNTIME_BASE
    standalone_dir = runtime_base.parent
    if standalone_dir.is_symlink() or not standalone_dir.is_dir():
        raise RuntimeError(f"Untrusted or missing standalone directory: {standalone_dir}")
    _require_safe_path(standalone_dir, runtime_base.name, expect_dir=True)
    src_ims = _require_safe_path(standalone_dir, f"{runtime_base.name}/opt-mu300/bin/mu300-ims-go")
    src_vowifi_svc = _require_safe_path(standalone_dir, f"{runtime_base.name}/systemd/mu300-vowifi.service")
    installer = _require_safe_path(standalone_dir, "vowifi_install.py")
    guard_path = _require_safe_path(standalone_dir, "legacy-panel.sh")
    _require_safe_path(standalone_dir, "runtime_files.py")
    for opt_rel in ("opt-mu300/bin/mu300-euicc", "opt-mu300/bin/lpac", "opt-mu300/bin/mu300-vowifi"):
        opt_path = runtime_base / opt_rel
        if opt_path.exists() or opt_path.is_symlink():
            _require_safe_path(runtime_base, opt_rel)
    vowifi_lib_dir = runtime_base / "opt-mu300/lib/vowifi"
    if vowifi_lib_dir.exists() or vowifi_lib_dir.is_symlink():
        _require_safe_path(runtime_base, "opt-mu300/lib/vowifi", expect_dir=True)
        for vf in sorted(vowifi_lib_dir.glob("*.py")):
            _require_safe_path(runtime_base, Path("opt-mu300/lib/vowifi") / vf.name)
    for py_file in (
        installer,
        LOCAL_DIR / "server.py",
        *(LOCAL_DIR / "modules").glob("*.py"),
        LOCAL_DIR / "bin" / "mu300-mihomo",
        runtime_base / "opt-mu300/bin/mu300-vowifi",
        *(runtime_base / "opt-mu300/lib/vowifi").glob("*.py"),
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

        guard_path = runtime_base.parent / "legacy-panel.sh"
        guard = guard_path.read_text(encoding="utf-8")
        run_sudo(ssh, password, guard + "\nlegacy_panel_check")

        runtime_sync_list = []
        if with_runtime:
            if not runtime_base.is_dir():
                raise RuntimeError("The standalone runtime is missing from this checkout")
            rf_path = _require_safe_path(standalone_dir, "runtime_files.py")
            rf_ns = {"__file__": str(rf_path), "__name__": "_u30_runtime_files"}
            exec(compile(rf_path.read_bytes(), str(rf_path), "exec"), rf_ns)
            IMS_TARGETS, runtime_files = rf_ns["IMS_TARGETS"], rf_ns["runtime_files"]
            runtime_sync_list = [item for item in runtime_files(runtime_base)
                                 if item[1] not in (*IMS_TARGETS, "/opt/mu300/bin/mu300-vowifi")]
            for lpath, _, _ in runtime_sync_list:
                if lpath.exists() or lpath.is_symlink():
                    _require_safe_path(runtime_base, lpath.relative_to(runtime_base))

        stage_out = run_sudo(
            ssh,
            password,
            f"STAGE=$(mktemp -d {REMOTE_TMP_DIR}.XXXXXX) && mkdir -p \"$STAGE/runtime\" \"$STAGE/standalone\" && "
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
                upload_text_lf(sftp, guard_path, f"{remote_tmp}/standalone/legacy-panel.sh")
                upload_text_lf(sftp, ROOT_DIR / "install.sh", f"{remote_tmp}/install.sh")
                upload_text_lf(sftp, ROOT_DIR / "uninstall.sh", f"{remote_tmp}/uninstall.sh")
                upload_tree(sftp, LOCAL_DIR, f"{remote_tmp}/u30air-webui")
                src_euicc = runtime_base / "opt-mu300/bin/mu300-euicc"
                src_lpac = runtime_base / "opt-mu300/bin/lpac"
                src_vowifi = runtime_base / "opt-mu300/bin/mu300-vowifi"
                src_vowifi_lib = runtime_base / "opt-mu300/lib/vowifi"
                if src_euicc.exists():
                    upload_text_lf(sftp, src_euicc, f"{remote_tmp}/mu300-euicc")
                if src_lpac.exists():
                    sftp.put(str(src_lpac), f"{remote_tmp}/lpac")
                if src_vowifi.exists():
                    upload_text_lf(sftp, src_vowifi, f"{remote_tmp}/mu300-vowifi")
                sftp.put(str(src_ims), f"{remote_tmp}/mu300-ims-go")
                upload_text_lf(sftp, src_vowifi_svc, f"{remote_tmp}/mu300-vowifi.service")
                upload_text_lf(sftp, installer, f"{remote_tmp}/vowifi_install.py")
                vowifi_lib_files = sorted(src_vowifi_lib.glob("*.py")) if src_vowifi_lib.exists() else []
                if vowifi_lib_files:
                    sftp_mkdir_p(sftp, f"{remote_tmp}/vowifi_lib")
                    for vf in vowifi_lib_files:
                        upload_text_lf(sftp, vf, f"{remote_tmp}/vowifi_lib/{vf.name}")
                if with_runtime and runtime_base.exists():
                    print("[*] Uploading standalone runtime & patched VPN scripts ...")
                    for idx, (lpath, _, _) in enumerate(runtime_sync_list):
                        if lpath.exists():
                            upload_text_lf(sftp, lpath, f"{remote_tmp}/runtime/item_{idx}")
            finally:
                sftp.close()

            rt_install_cmds = ""
            if with_runtime and runtime_base.exists():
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
                lines.append("if systemctl is-active --quiet mu300-vpn-subscriptions.timer; then systemctl restart mu300-vpn-subscriptions.timer; fi")
                lines.append("systemctl enable mu300-atd4.service mu300-atd5.service mu300-sim-prepare.service mu300-sim-warmup.service 2>/dev/null || true")
                lines.append("if [ -x /opt/mu300/bin/mu300-sim-boot-prep ]; then /opt/mu300/bin/mu300-sim-boot-prep enable-live || true; fi")
                rt_install_cmds = " && ".join(lines) + " && "

            print("[*] Running installer on device ...")
            ims_install_cmd = (
                f"python3 {remote_tmp}/vowifi_install.py {remote_tmp}/mu300-ims-go "
                f"{remote_tmp}/mu300-vowifi.service && "
            )
            euicc_install_cmd = (
                f"mkdir -p /opt/mu300/bin /opt/mu300/lib/vowifi && "
                f"if [ -f {remote_tmp}/mu300-euicc ]; then install -o root -g root -m 755 {remote_tmp}/mu300-euicc /opt/mu300/bin/mu300-euicc && ln -sf /opt/mu300/bin/mu300-euicc /usr/local/bin/mu300-euicc; fi && "
                f"if [ -f {remote_tmp}/lpac ]; then install -o root -g root -m 755 {remote_tmp}/lpac /opt/mu300/bin/lpac; fi && "
                f"if [ -d {remote_tmp}/vowifi_lib ]; then for vf in {remote_tmp}/vowifi_lib/*.py; do install -o root -g root -m 644 \"$vf\" \"/opt/mu300/lib/vowifi/$(basename \"$vf\")\"; done; fi && "
                f"if [ -f {remote_tmp}/mu300-vowifi ]; then install -o root -g root -m 755 {remote_tmp}/mu300-vowifi /opt/mu300/bin/mu300-vowifi && ln -sf /opt/mu300/bin/mu300-vowifi /usr/local/bin/mu300-vowifi; fi"
            )
            # Recheck under the shared lock after uploading and before replacing
            # any IMS/CLI files. Only the final installer inherits the lock.
            run_sudo(ssh, password, guard + "\nlegacy_panel_lock\n"
                                    f"({ims_install_cmd}{rt_install_cmds}{euicc_install_cmd}) 9>&- && "
                                    f"bash {remote_tmp}/install.sh --all -y", timeout=420)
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
    parser.add_argument(
        "--allow-parent-standalone",
        action="store_true",
        help="Allow fallback to ../standalone from open-source/ checkout (or U30_ALLOW_PARENT_STANDALONE=1)",
    )
    args = parser.parse_args()
    deploy(
        target_host=args.host,
        check_only=args.check,
        with_runtime=args.with_runtime,
        allow_parent_standalone=args.allow_parent_standalone,
    )
