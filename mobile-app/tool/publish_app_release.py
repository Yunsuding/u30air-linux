#!/usr/bin/env python3
"""Build and optionally publish a cross-platform U30Air App update manifest.

Produces a schemaVersion=1 `manifest.json` containing Android split APKs,
iOS unsigned IPA (plus optional SideStore/AltStore `source.json`), and
HarmonyOS NEXT signed HAP metadata with exact byte sizes and SHA-256 digests.

Uses Python standard library only and reads private deployment config from CLI
flags, environment variables, or a local gitignored `.env` file.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from ed25519_util import derive_public_key, load_seed_hex_file, sign_manifest  # noqa: E402
from publish_sidestore_source import (  # noqa: E402
    _fetch_remote_source,
    _load_dotenv,
    _sanitize_token,
    _scp_args,
    _ssh_args,
    build_source_json,
    parse_ipa_metadata,
)

PUBSPEC_VERSION_RE = re.compile(
    r"^[ \t]*version:[ \t]*([0-9]+\.[0-9]+\.[0-9]+(?:[-.][A-Za-z0-9]+)*)\+([0-9]+)[ \t]*$",
    re.MULTILINE,
)
KNOWN_ABIS = ("arm64-v8a", "armeabi-v7a", "x86_64", "universal")
RELEASE_FILE_RE = re.compile(
    r"^u30air-v([0-9]+\.[0-9]+\.[0-9]+(?:[-.][A-Za-z0-9]+)*)-b([0-9]+)-"
    r"(?:arm64-v8a\.apk|armeabi-v7a\.apk|x86_64\.apk|universal\.apk|ios-unsigned\.ipa|ohos-signed\.hap)$"
)


def _cfg_multi(
    cli_val: str | None,
    env_keys: tuple[str, ...],
    dotenv: dict[str, str],
    default: str = "",
) -> str:
    if cli_val:
        return cli_val.strip()
    for key in env_keys:
        val = os.environ.get(key)
        if val and val.strip():
            return val.strip()
    for key in env_keys:
        val = dotenv.get(key)
        if val and val.strip():
            return val.strip()
    return default


def parse_pubspec_version(pubspec_path: pathlib.Path) -> tuple[str, int]:
    """Read `version: X.Y.Z+N` from `pubspec.yaml`."""
    text = pubspec_path.read_text(encoding="utf-8")
    match = PUBSPEC_VERSION_RE.search(text)
    if not match:
        raise ValueError(f"Could not find semantic version+build in {pubspec_path}")
    return match.group(1), int(match.group(2))


def sha256_file(path: pathlib.Path) -> tuple[int, str]:
    """Return `(size_bytes, lowercase_sha256_hex)` for a regular file."""
    if not path.is_file():
        raise FileNotFoundError(f"Artifact not found: {path}")
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return path.stat().st_size, digest.hexdigest()


def validate_base_url(raw: str, *, allow_http: bool = False) -> str:
    cleaned = raw.strip().rstrip("/")
    if not cleaned:
        raise ValueError("base_url is required (pass --base-url or set APP_UPDATE_PUBLIC_BASE_URL)")
    if cleaned.startswith("https://"):
        return cleaned
    if allow_http and cleaned.startswith("http://"):
        return cleaned
    raise ValueError(f"base_url must start with https:// (got: {raw!r})")


def _parse_abi_spec(spec: str) -> tuple[str, pathlib.Path]:
    if "=" not in spec:
        raise ValueError(f"Expected abi=path for --android-apk, got: {spec!r}")
    abi, raw_path = spec.split("=", 1)
    abi = abi.strip()
    if abi not in KNOWN_ABIS:
        raise ValueError(f"Unsupported Android ABI {abi!r}; expected one of {KNOWN_ABIS}")
    return abi, pathlib.Path(raw_path.strip()).resolve()


def _discover_artifacts(
    *,
    dist_dir: pathlib.Path,
    version: str,
    android_specs: list[str],
    ios_ipa_arg: str,
    ohos_hap_arg: str,
) -> tuple[dict[str, pathlib.Path], pathlib.Path | None, pathlib.Path | None]:
    android_apks: dict[str, pathlib.Path] = {}
    if android_specs:
        for spec in android_specs:
            abi, path = _parse_abi_spec(spec)
            if not path.is_file():
                raise FileNotFoundError(f"Android APK not found for {abi}: {path}")
            android_apks[abi] = path
    else:
        for abi in KNOWN_ABIS:
            cand = dist_dir / f"u30air-v{version}-{abi}.apk"
            if cand.is_file():
                android_apks[abi] = cand.resolve()

    ios_ipa: pathlib.Path | None = None
    if ios_ipa_arg:
        ios_ipa = pathlib.Path(ios_ipa_arg).resolve()
        if not ios_ipa.is_file():
            raise FileNotFoundError(f"iOS IPA not found: {ios_ipa}")
    else:
        cand = dist_dir / f"u30air-v{version}-ios-unsigned.ipa"
        if cand.is_file():
            ios_ipa = cand.resolve()

    ohos_hap: pathlib.Path | None = None
    if ohos_hap_arg:
        ohos_hap = pathlib.Path(ohos_hap_arg).resolve()
        if not ohos_hap.is_file():
            raise FileNotFoundError(f"HarmonyOS HAP not found: {ohos_hap}")
    else:
        cand = dist_dir / f"u30air-v{version}-ohos-signed.hap"
        if cand.is_file():
            ohos_hap = cand.resolve()

    if not android_apks and ios_ipa is None and ohos_hap is None:
        raise FileNotFoundError(
            f"No artifacts found for v{version} in {dist_dir} and no explicit artifact flags given"
        )
    return android_apks, ios_ipa, ohos_hap


def build_release_bundle(
    *,
    version: str,
    build_number: int,
    base_url: str,
    release_notes: str,
    min_supported_build: int,
    android_apks: dict[str, pathlib.Path],
    ios_ipa: pathlib.Path | None,
    ohos_hap: pathlib.Path | None,
    icon_path: pathlib.Path | None,
    stage_dir: pathlib.Path,
    existing_source: dict[str, Any] | None = None,
    published_at: str | None = None,
    allow_http: bool = False,
    signing_seed: bytes | None = None,
) -> tuple[dict[str, Any], dict[str, Any] | None, list[str]]:
    """Stage renamed artifacts and generate `manifest.json` (plus optional `source.json`)."""
    clean_base = validate_base_url(base_url, allow_http=allow_http)
    ver_tok = _sanitize_token(version, "0.0.0")
    bld_num = int(build_number)
    if bld_num < 1:
        raise ValueError(f"build_number must be >= 1, got {bld_num}")
    iso_date = published_at or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    stage_dir.mkdir(parents=True, exist_ok=True)
    binary_files: list[str] = []
    platforms: dict[str, Any] = {}

    if android_apks:
        apks_meta: dict[str, Any] = {}
        for abi in KNOWN_ABIS:
            src_path = android_apks.get(abi)
            if src_path is None:
                continue
            fname = f"u30air-v{ver_tok}-b{bld_num}-{abi}.apk"
            dst_path = stage_dir / fname
            if src_path.resolve() != dst_path.resolve():
                shutil.copy2(src_path, dst_path)
            size, digest = sha256_file(dst_path)
            apks_meta[abi] = {
                "url": f"{clean_base}/{fname}",
                "sha256": digest,
                "size": size,
            }
            binary_files.append(fname)
        platforms["android"] = {"apks": apks_meta}

    source_data: dict[str, Any] | None = None
    if ios_ipa is not None:
        fname = f"u30air-v{ver_tok}-b{bld_num}-ios-unsigned.ipa"
        dst_path = stage_dir / fname
        if ios_ipa.resolve() != dst_path.resolve():
            shutil.copy2(ios_ipa, dst_path)
        size, digest = sha256_file(dst_path)
        ios_entry: dict[str, Any] = {
            "ipa": {
                "url": f"{clean_base}/{fname}",
                "sha256": digest,
                "size": size,
            }
        }
        binary_files.append(fname)

        if icon_path is not None and icon_path.is_file():
            icon_filename = "u30air-icon.png"
            dst_icon = stage_dir / icon_filename
            if icon_path.resolve() != dst_icon.resolve():
                shutil.copy2(icon_path, dst_icon)
            binary_files.append(icon_filename)
            ipa_meta = parse_ipa_metadata(dst_path)
            source_data = build_source_json(
                meta=ipa_meta,
                base_url=clean_base,
                ipa_filename=fname,
                icon_filename=icon_filename,
                release_notes=release_notes,
                existing_source=existing_source,
                release_date=iso_date,
            )
            (stage_dir / "source.json").write_text(
                json.dumps(source_data, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            ios_entry["sidestoreSourceUrl"] = f"{clean_base}/source.json"
        platforms["ios"] = ios_entry

    if ohos_hap is not None:
        fname = f"u30air-v{ver_tok}-b{bld_num}-ohos-signed.hap"
        dst_path = stage_dir / fname
        if ohos_hap.resolve() != dst_path.resolve():
            shutil.copy2(ohos_hap, dst_path)
        size, digest = sha256_file(dst_path)
        platforms["ohos"] = {
            "hap": {
                "url": f"{clean_base}/{fname}",
                "sha256": digest,
                "size": size,
            }
        }
        binary_files.append(fname)

    manifest: dict[str, Any] = {
        "schemaVersion": 1,
        "appName": "U30Air",
        "version": version,
        "buildNumber": bld_num,
        "minSupportedBuild": max(1, int(min_supported_build)),
        "publishedAt": iso_date,
        "releaseNotes": release_notes.strip(),
        "platforms": platforms,
    }
    if signing_seed is not None:
        manifest = sign_manifest(manifest, signing_seed)
    (stage_dir / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    return manifest, source_data, binary_files


def select_stale_release_files(
    remote_names: list[str],
    *,
    keep_releases: int,
    protected_names: set[str],
) -> list[str]:
    """Return stale versioned release filenames outside the newest `keep_releases` builds."""
    keep_count = max(1, int(keep_releases))
    by_build: dict[int, list[str]] = {}
    for raw in remote_names:
        name = raw.strip()
        if not name or name in protected_names:
            continue
        match = RELEASE_FILE_RE.match(name)
        if not match:
            continue
        build_num = int(match.group(2))
        by_build.setdefault(build_num, []).append(name)

    keep_builds = set(sorted(by_build.keys(), reverse=True)[:keep_count])
    stale: list[str] = []
    for build_num, files in sorted(by_build.items()):
        if build_num not in keep_builds:
            stale.extend(sorted(files))
    return stale


def _atomic_upload_file(
    *,
    base_ssh: list[str],
    base_scp: list[str],
    remote_target: str,
    remote_clean: str,
    local_file: pathlib.Path,
    remote_name: str,
) -> None:
    remote_tmp = f"{remote_clean}/{remote_name}.tmp"
    remote_final = f"{remote_clean}/{remote_name}"
    subprocess.run(
        [*base_scp, str(local_file), f"{remote_target}:{remote_tmp}"],
        check=True,
    )
    move_cmd = (
        f"chmod 644 {shlex.quote(remote_tmp)} && "
        f"mv -f {shlex.quote(remote_tmp)} {shlex.quote(remote_final)}"
    )
    subprocess.run([*base_ssh, move_cmd], check=True)


def _upload_release_bundle(
    *,
    stage_dir: pathlib.Path,
    binary_files: list[str],
    source_data: dict[str, Any] | None,
    host: str,
    port: str,
    user: str,
    key: str,
    remote_dir: str,
    keep_releases: int,
) -> list[str]:
    if not host or not user or not remote_dir:
        raise ValueError(
            "Upload requires SSH host/user (APP_UPDATE_SSH_*/SIDESTORE_SSH_*/HK_DERP_SSH_*) "
            "and APP_UPDATE_REMOTE_DIR"
        )
    remote_clean = remote_dir.rstrip("/")
    remote_target = f"{user}@{host}"
    base_ssh = _ssh_args(host, port, user, key)
    base_scp = _scp_args(port, key)

    subprocess.run([*base_ssh, f"mkdir -p {shlex.quote(remote_clean)}"], check=True)

    # 1. Upload all binaries and icon first so manifests never reference missing URLs.
    for fname in binary_files:
        _atomic_upload_file(
            base_ssh=base_ssh,
            base_scp=base_scp,
            remote_target=remote_target,
            remote_clean=remote_clean,
            local_file=stage_dir / fname,
            remote_name=fname,
        )

    # 2. Atomically replace source.json (if present) and manifest.json last.
    if source_data is not None and (stage_dir / "source.json").is_file():
        _atomic_upload_file(
            base_ssh=base_ssh,
            base_scp=base_scp,
            remote_target=remote_target,
            remote_clean=remote_clean,
            local_file=stage_dir / "source.json",
            remote_name="source.json",
        )
    _atomic_upload_file(
        base_ssh=base_ssh,
        base_scp=base_scp,
        remote_target=remote_target,
        remote_clean=remote_clean,
        local_file=stage_dir / "manifest.json",
        remote_name="manifest.json",
    )

    # 3. Prune obsolete versioned packages while keeping the newest N builds and active refs.
    protected = set(binary_files)
    if source_data is not None:
        for app in source_data.get("apps", []):
            for entry in app.get("versions", []):
                url = str(entry.get("downloadURL", ""))
                if url:
                    protected.add(pathlib.PurePosixPath(url).name)

    ls_res = subprocess.run(
        [*base_ssh, f"ls -1 {shlex.quote(remote_clean)}"],
        check=True,
        capture_output=True,
        text=True,
    )
    stale = select_stale_release_files(
        ls_res.stdout.splitlines(),
        keep_releases=keep_releases,
        protected_names=protected,
    )
    for name in stale:
        subprocess.run(
            [*base_ssh, f"rm -f {shlex.quote(f'{remote_clean}/{name}')}"],
            check=True,
        )
    return stale


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build/publish U30Air multi-platform update manifest")
    parser.add_argument("--version", default="", help="App version (default: mobile-app/pubspec.yaml)")
    parser.add_argument("--build", type=int, default=0, help="App build number (default: pubspec.yaml)")
    parser.add_argument("--notes", default="", help="Release notes text")
    parser.add_argument("--notes-file", default="", help="Read release notes from UTF-8 file")
    parser.add_argument("--min-supported-build", type=int, default=1)
    parser.add_argument("--dist-dir", default="", help="Directory containing built artifacts (default: <repo>/dist)")
    parser.add_argument("--android-apk", action="append", default=[], help="Explicit abi=path override")
    parser.add_argument("--ios-ipa", default="", help="Explicit unsigned iOS IPA path")
    parser.add_argument("--ohos-hap", default="", help="Explicit signed HarmonyOS HAP path")
    parser.add_argument("--icon", default="", help="App icon PNG for SideStore source.json")
    parser.add_argument("--base-url", default="", help="Public HTTPS base URL (no trailing slash)")
    parser.add_argument("--out-dir", default="", help="Stage output into this directory")
    parser.add_argument("--env-file", default="", help="Optional .env path")
    parser.add_argument("--keep-releases", type=int, default=3)
    parser.add_argument("--allow-http", action="store_true", help="Allow http:// base URL (testing only)")
    parser.add_argument("--signing-key", default="", help="Path to 64-hex Ed25519 signing seed file")
    parser.add_argument("--upload", action="store_true", help="Atomically upload bundle to VPS over SSH/SCP")
    args = parser.parse_args(argv)

    repo_root = pathlib.Path(__file__).resolve().parents[2]
    app_root = repo_root / "mobile-app"
    env_path = pathlib.Path(args.env_file) if args.env_file else repo_root / ".env"
    dotenv = _load_dotenv(env_path)

    pub_ver, pub_build = parse_pubspec_version(app_root / "pubspec.yaml")
    version = args.version.strip() or pub_ver
    build_number = args.build if args.build > 0 else pub_build

    notes = args.notes
    if args.notes_file:
        notes = pathlib.Path(args.notes_file).read_text(encoding="utf-8")

    dist_dir = pathlib.Path(args.dist_dir).resolve() if args.dist_dir else (repo_root / "dist").resolve()
    default_icon = app_root / "assets" / "branding" / "u30air_icon_1024.png"
    icon_path = pathlib.Path(args.icon).resolve() if args.icon else (default_icon if default_icon.is_file() else None)

    base_url = _cfg_multi(
        args.base_url,
        ("APP_UPDATE_PUBLIC_BASE_URL", "SIDESTORE_PUBLIC_BASE_URL"),
        dotenv,
    )
    host = _cfg_multi(
        "",
        ("APP_UPDATE_SSH_HOST", "SIDESTORE_SSH_HOST", "HK_DERP_SSH_HOST"),
        dotenv,
    )
    port = _cfg_multi(
        "",
        ("APP_UPDATE_SSH_PORT", "SIDESTORE_SSH_PORT", "HK_DERP_SSH_PORT"),
        dotenv,
        default="22",
    )
    user = _cfg_multi(
        "",
        ("APP_UPDATE_SSH_USER", "SIDESTORE_SSH_USER", "HK_DERP_SSH_USER"),
        dotenv,
    )
    key = _cfg_multi(
        "",
        ("APP_UPDATE_SSH_KEY", "APP_UPDATE_SSH_KEY_PATH", "SIDESTORE_SSH_KEY", "HK_DERP_SSH_KEY_PATH"),
        dotenv,
    )
    remote_dir = _cfg_multi(
        "",
        ("APP_UPDATE_REMOTE_DIR", "SIDESTORE_REMOTE_DIR"),
        dotenv,
        default="/var/www/u30air-updates",
    )
    signing_key_raw = _cfg_multi(
        args.signing_key,
        ("APP_UPDATE_SIGNING_KEY_PATH",),
        dotenv,
    )
    signing_seed: bytes | None = None
    signing_pubkey = ""
    if signing_key_raw:
        key_path = pathlib.Path(signing_key_raw)
        if not key_path.is_absolute():
            key_path = (repo_root / key_path).resolve()
        signing_seed = load_seed_hex_file(key_path)
        signing_pubkey = derive_public_key(signing_seed).hex()

    android_apks, ios_ipa, ohos_hap = _discover_artifacts(
        dist_dir=dist_dir,
        version=version,
        android_specs=args.android_apk,
        ios_ipa_arg=args.ios_ipa,
        ohos_hap_arg=args.ohos_hap,
    )

    existing_source: dict[str, Any] | None = None
    if args.upload and ios_ipa is not None:
        existing_source = _fetch_remote_source(host, port, user, key, remote_dir)
    elif args.out_dir and ios_ipa is not None:
        local_src = pathlib.Path(args.out_dir) / "source.json"
        if local_src.is_file():
            existing_source = json.loads(local_src.read_text(encoding="utf-8"))

    tmp_ctx = tempfile.TemporaryDirectory(prefix="u30_release_") if not args.out_dir else None
    stage_dir = pathlib.Path(args.out_dir).resolve() if args.out_dir else pathlib.Path(tmp_ctx.name)
    try:
        manifest, source_data, binary_files = build_release_bundle(
            version=version,
            build_number=build_number,
            base_url=base_url,
            release_notes=notes,
            min_supported_build=args.min_supported_build,
            android_apks=android_apks,
            ios_ipa=ios_ipa,
            ohos_hap=ohos_hap,
            icon_path=icon_path,
            stage_dir=stage_dir,
            existing_source=existing_source,
            allow_http=args.allow_http,
            signing_seed=signing_seed,
        )
        removed: list[str] = []
        if args.upload:
            removed = _upload_release_bundle(
                stage_dir=stage_dir,
                binary_files=binary_files,
                source_data=source_data,
                host=host,
                port=port,
                user=user,
                key=key,
                remote_dir=remote_dir,
                keep_releases=args.keep_releases,
            )
        clean_base = validate_base_url(base_url, allow_http=args.allow_http)
        print(f"RELEASE_VERSION={manifest['version']} ({manifest['buildNumber']})")
        print(f"RELEASE_MANIFEST_URL={clean_base}/manifest.json")
        if source_data is not None:
            print(f"RELEASE_SIDESTORE_URL={clean_base}/source.json")
        print(f"RELEASE_FILES={','.join(binary_files)}")
        if signing_pubkey:
            print(f"RELEASE_SIGNING_PUBKEY={signing_pubkey}")
        if args.upload:
            print(f"RELEASE_UPLOADED=YES")
            print(f"RELEASE_PRUNED={','.join(removed) if removed else 'NONE'}")
    finally:
        if tmp_ctx is not None:
            tmp_ctx.cleanup()
    return 0


if __name__ == "__main__":
    sys.exit(main())
