#!/usr/bin/env python3
"""Generate and optionally publish an AltStore/SideStore v2 source.json for an iOS IPA.

Uses Python standard library only. Reads private publishing configuration from CLI
flags, environment variables, or a local gitignored `.env` file (`SIDESTORE_*` keys).
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import zipfile
from typing import Any

SAFE_NAME_RE = re.compile(r"[^A-Za-z0-9._-]+")


def _load_dotenv(env_path: pathlib.Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not env_path.is_file():
        return values
    for raw_line in env_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in {"'", '"'}:
            val = val[1:-1]
        values[key] = val
    return values


def _cfg(
    cli_val: str | None,
    env_key: str,
    dotenv: dict[str, str],
    default: str = "",
) -> str:
    if cli_val:
        return cli_val.strip()
    if os.environ.get(env_key):
        return os.environ[env_key].strip()
    return dotenv.get(env_key, default).strip()


def _sanitize_token(raw: str, fallback: str) -> str:
    cleaned = SAFE_NAME_RE.sub("-", raw.strip()).strip("-.")
    return cleaned or fallback


def parse_ipa_metadata(ipa_path: pathlib.Path) -> dict[str, Any]:
    """Read Info.plist, exact byte size, and SHA-256 digest from an IPA archive."""
    if not ipa_path.is_file():
        raise FileNotFoundError(f"IPA not found: {ipa_path}")
    if not zipfile.is_zipfile(ipa_path):
        raise ValueError(f"Not a valid IPA zip archive: {ipa_path}")

    plist_member = ""
    with zipfile.ZipFile(ipa_path, "r") as zf:
        names = zf.namelist()
        if "Payload/Runner.app/Info.plist" in names:
            plist_member = "Payload/Runner.app/Info.plist"
        else:
            for name in names:
                parts = name.split("/")
                if (
                    len(parts) == 3
                    and parts[0] == "Payload"
                    and parts[1].endswith(".app")
                    and parts[2] == "Info.plist"
                ):
                    plist_member = name
                    break
        if not plist_member:
            raise ValueError("IPA is missing Payload/<App>.app/Info.plist")
        info = plistlib.loads(zf.read(plist_member))

    if not isinstance(info, dict):
        raise ValueError("Info.plist root must be a dictionary")

    bundle_id = str(info.get("CFBundleIdentifier") or "").strip()
    name = str(
        info.get("CFBundleDisplayName") or info.get("CFBundleName") or ""
    ).strip()
    version = str(info.get("CFBundleShortVersionString") or "").strip()
    build_version = str(info.get("CFBundleVersion") or "").strip()
    min_os = str(info.get("MinimumOSVersion") or "15.0").strip()
    if not bundle_id or not name or not version or not build_version:
        raise ValueError("Info.plist is missing required bundle/version metadata")

    privacy: dict[str, str] = {}
    for key, val in sorted(info.items()):
        if key.startswith("NS") and key.endswith("UsageDescription"):
            text = str(val or "").strip()
            if text:
                privacy[key] = text

    digest = hashlib.sha256()
    with ipa_path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)

    return {
        "name": name,
        "bundleIdentifier": bundle_id,
        "version": version,
        "buildVersion": build_version,
        "minOSVersion": min_os,
        "size": ipa_path.stat().st_size,
        "sha256": digest.hexdigest(),
        "privacy": privacy,
    }


def build_source_json(
    *,
    meta: dict[str, Any],
    base_url: str,
    ipa_filename: str,
    icon_filename: str,
    release_notes: str,
    existing_source: dict[str, Any] | None = None,
    release_date: str | None = None,
    source_name: str = "U30Air Private Source",
    developer_name: str = "U30Air",
    max_versions: int = 10,
) -> dict[str, Any]:
    """Merge a new IPA version entry into an AltStore/SideStore v2 source manifest."""
    clean_base = base_url.rstrip("/")
    if not clean_base.startswith("https://") and not clean_base.startswith("http://"):
        raise ValueError("base_url must start with https:// or http://")

    iso_date = release_date or dt.datetime.now(dt.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )
    download_url = f"{clean_base}/{ipa_filename}"
    icon_url = f"{clean_base}/{icon_filename}"

    new_entry: dict[str, Any] = {
        "version": meta["version"],
        "buildVersion": meta["buildVersion"],
        "date": iso_date,
        "localizedDescription": release_notes.strip() or f"{meta['name']} v{meta['version']}",
        "downloadURL": download_url,
        "size": meta["size"],
        "minOSVersion": meta["minOSVersion"],
    }

    prev_versions: list[dict[str, Any]] = []
    if isinstance(existing_source, dict):
        for app in existing_source.get("apps", []):
            if (
                isinstance(app, dict)
                and app.get("bundleIdentifier") == meta["bundleIdentifier"]
            ):
                for entry in app.get("versions", []):
                    if not isinstance(entry, dict):
                        continue
                    if (
                        str(entry.get("version", "")) == meta["version"]
                        and str(entry.get("buildVersion", "")) == meta["buildVersion"]
                    ):
                        continue
                    prev_versions.append(entry)
                break

    versions = [new_entry, *prev_versions][: max(1, max_versions)]
    app_entry: dict[str, Any] = {
        "name": meta["name"],
        "bundleIdentifier": meta["bundleIdentifier"],
        "developerName": developer_name,
        "subtitle": "U30Air Linux 随身路由器原生客户端",
        "localizedDescription": (
            "U30Air Linux 原生移动端：设备监控、VPN 策略切换、双卡/eSIM 管理、"
            "短信与 VoWiFi 实时语音及本地通话录音。"
        ),
        "iconURL": icon_url,
        "tintColor": "06B6D4",
        "category": "utilities",
        "appPermissions": {
            "entitlements": [],
            "privacy": meta["privacy"],
        },
        # Legacy top-level mirrors matching versions[0] for older AltStore/SideStore parsers.
        "version": new_entry["version"],
        "versionDate": new_entry["date"],
        "versionDescription": new_entry["localizedDescription"],
        "downloadURL": new_entry["downloadURL"],
        "size": new_entry["size"],
        "versions": versions,
    }

    return {
        "name": source_name,
        "identifier": f"{meta['bundleIdentifier']}.sidestore",
        "subtitle": "U30Air 私有自动更新源",
        "description": "用于 SideStore 订阅更新与自动续签 U30Air iOS 客户端。",
        "iconURL": icon_url,
        "tintColor": "06B6D4",
        "apps": [app_entry],
        "news": [],
    }


def _ssh_args(host: str, port: str, user: str, key: str) -> list[str]:
    args = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-p", port]
    if key:
        args.extend(["-i", key])
    args.append(f"{user}@{host}")
    return args


def _scp_args(port: str, key: str) -> list[str]:
    args = ["scp", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-P", port]
    if key:
        args.extend(["-i", key])
    return args


def _upload_bundle(
    *,
    stage_dir: pathlib.Path,
    ipa_filename: str,
    icon_filename: str,
    source_data: dict[str, Any],
    host: str,
    port: str,
    user: str,
    key: str,
    remote_dir: str,
) -> None:
    if not host or not user or not remote_dir:
        raise ValueError("Upload requires SIDESTORE_SSH_HOST, USER, and REMOTE_DIR")
    remote_clean = remote_dir.rstrip("/")
    remote_target = f"{user}@{host}"
    base_ssh = _ssh_args(host, port, user, key)
    base_scp = _scp_args(port, key)

    mkdir_cmd = f"mkdir -p {shlex.quote(remote_clean)}"
    subprocess.run([*base_ssh, mkdir_cmd], check=True)

    for fname in (ipa_filename, icon_filename):
        local_file = stage_dir / fname
        remote_tmp = f"{remote_clean}/{fname}.tmp"
        remote_final = f"{remote_clean}/{fname}"
        subprocess.run([*base_scp, str(local_file), f"{remote_target}:{remote_tmp}"], check=True)
        move_cmd = (
            f"chmod 644 {shlex.quote(remote_tmp)} && "
            f"mv -f {shlex.quote(remote_tmp)} {shlex.quote(remote_final)}"
        )
        subprocess.run([*base_ssh, move_cmd], check=True)

    src_tmp = f"{remote_clean}/source.json.tmp"
    src_final = f"{remote_clean}/source.json"
    subprocess.run(
        [*base_scp, str(stage_dir / "source.json"), f"{remote_target}:{src_tmp}"],
        check=True,
    )
    subprocess.run(
        [
            *base_ssh,
            f"chmod 644 {shlex.quote(src_tmp)} && mv -f {shlex.quote(src_tmp)} {shlex.quote(src_final)}",
        ],
        check=True,
    )

    keep_names = {
        pathlib.PurePosixPath(str(v.get("downloadURL", ""))).name
        for app in source_data.get("apps", [])
        for v in app.get("versions", [])
        if str(v.get("downloadURL", "")).endswith(".ipa")
    }
    keep_names.add(ipa_filename)
    ls_res = subprocess.run(
        [*base_ssh, f"ls -1 {shlex.quote(remote_clean)}"],
        check=True,
        capture_output=True,
        text=True,
    )
    stale = [
        line.strip()
        for line in ls_res.stdout.splitlines()
        if line.strip().startswith("u30air-v")
        and line.strip().endswith(".ipa")
        and line.strip() not in keep_names
    ]
    for name in stale:
        subprocess.run(
            [*base_ssh, f"rm -f {shlex.quote(f'{remote_clean}/{name}')}"],
            check=True,
        )


def _fetch_remote_source(
    host: str, port: str, user: str, key: str, remote_dir: str
) -> dict[str, Any] | None:
    remote_file = f"{remote_dir.rstrip('/')}/source.json"
    res = subprocess.run(
        [*_ssh_args(host, port, user, key), f"cat {shlex.quote(remote_file)} 2>/dev/null || true"],
        check=False,
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    if res.returncode != 0 or not res.stdout.strip():
        return None
    try:
        parsed = json.loads(res.stdout)
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build/publish SideStore source.json")
    parser.add_argument("--ipa", required=True, help="Path to unsigned iOS .ipa")
    parser.add_argument("--icon", required=True, help="Path to 1024x1024 app icon PNG")
    parser.add_argument("--notes", default="", help="Release notes for versions[0]")
    parser.add_argument("--base-url", default="", help="Public HTTPS base URL (no trailing slash)")
    parser.add_argument("--out-dir", default="", help="Write staged files here (--build-only)")
    parser.add_argument("--env-file", default="", help="Optional .env path")
    parser.add_argument("--max-versions", type=int, default=10)
    parser.add_argument("--upload", action="store_true", help="Upload to remote VPS via SSH/SCP")
    args = parser.parse_args(argv)

    repo_root = pathlib.Path(__file__).resolve().parents[2]
    env_path = pathlib.Path(args.env_file) if args.env_file else repo_root / ".env"
    dotenv = _load_dotenv(env_path)

    base_url = _cfg(args.base_url, "SIDESTORE_PUBLIC_BASE_URL", dotenv)
    host = _cfg("", "SIDESTORE_SSH_HOST", dotenv)
    port = _cfg("", "SIDESTORE_SSH_PORT", dotenv, default="22")
    user = _cfg("", "SIDESTORE_SSH_USER", dotenv)
    key = _cfg("", "SIDESTORE_SSH_KEY", dotenv)
    remote_dir = _cfg("", "SIDESTORE_REMOTE_DIR", dotenv)

    ipa_path = pathlib.Path(args.ipa).resolve()
    icon_path = pathlib.Path(args.icon).resolve()
    if not icon_path.is_file():
        raise FileNotFoundError(f"Icon not found: {icon_path}")

    meta = parse_ipa_metadata(ipa_path)
    ver_tok = _sanitize_token(meta["version"], "0.0.0")
    bld_tok = _sanitize_token(meta["buildVersion"], "1")
    ipa_filename = f"u30air-v{ver_tok}-b{bld_tok}.ipa"
    icon_filename = "u30air-icon.png"

    existing: dict[str, Any] | None = None
    if args.upload:
        existing = _fetch_remote_source(host, port, user, key, remote_dir)
    elif args.out_dir:
        local_src = pathlib.Path(args.out_dir) / "source.json"
        if local_src.is_file():
            existing = json.loads(local_src.read_text(encoding="utf-8"))

    source_data = build_source_json(
        meta=meta,
        base_url=base_url,
        ipa_filename=ipa_filename,
        icon_filename=icon_filename,
        release_notes=args.notes,
        existing_source=existing,
        max_versions=args.max_versions,
    )

    tmp_ctx = tempfile.TemporaryDirectory(prefix="u30_sidestore_") if not args.out_dir else None
    stage_dir = pathlib.Path(args.out_dir) if args.out_dir else pathlib.Path(tmp_ctx.name)
    try:
        stage_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ipa_path, stage_dir / ipa_filename)
        shutil.copy2(icon_path, stage_dir / icon_filename)
        (stage_dir / "source.json").write_text(
            json.dumps(source_data, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        if args.upload:
            _upload_bundle(
                stage_dir=stage_dir,
                ipa_filename=ipa_filename,
                icon_filename=icon_filename,
                source_data=source_data,
                host=host,
                port=port,
                user=user,
                key=key,
                remote_dir=remote_dir,
            )
        print(f"SIDESTORE_VERSION={meta['version']} ({meta['buildVersion']})")
        print(f"SIDESTORE_IPA={ipa_filename}")
        print(f"SIDESTORE_SIZE={meta['size']}")
        print(f"SIDESTORE_SHA256={meta['sha256']}")
        print(f"SIDESTORE_URL={base_url.rstrip('/')}/source.json")
    finally:
        if tmp_ctx is not None:
            tmp_ctx.cleanup()
    return 0


if __name__ == "__main__":
    sys.exit(main())
