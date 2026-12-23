#!/usr/bin/env python3
"""End-to-end multi-platform release orchestrator for U30Air mobile app.

Reads all host/path/domain settings from CLI flags, environment variables, or
a local gitignored `.env` file (zero hardcoded private hosts or paths):
  - APP_UPDATE_PUBLIC_BASE_URL (e.g. https://updates.example.test/app-updates)
  - OHOS_BUILD_DIR (optional HarmonyOS staging directory)
  - DEVECO_SDK_HOME / OHOS_PUB_CACHE / OHOS_FLUTTER_BIN / DEVECO_HOME
  - MAC_BUILD_SSH_TARGET / MAC_BUILD_REMOTE_DIR (optional remote macOS builder)
  - HDC_BIN / HDC_WIRELESS_TARGET (optional wireless HarmonyOS install target)
  - IOS_DESKTOP_COPY_PATH (optional local convenience copy for signed/unsigned IPA)
"""

from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import sys
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from ed25519_util import derive_public_key, load_seed_hex_file  # noqa: E402
from publish_app_release import (  # noqa: E402
    _redact_secrets,
    load_ohos_signing_config,
    parse_pubspec_version,
)
from publish_sidestore_source import _load_dotenv  # noqa: E402

PUBSPEC_VER_RE = re.compile(r"^version:\s*[^\r\n]+$", re.MULTILINE)
INFO_VER_RE = re.compile(r"(static const String version = ')([^']+)(';)")
INFO_BUILD_RE = re.compile(r"(static const int buildNumber = )(\d+)(;)")


def _cfg(cli: str, env_key: str, dotenv: dict[str, str], default: str = "") -> str:
    if cli:
        return cli.strip()
    if os.environ.get(env_key):
        return os.environ[env_key].strip()
    return dotenv.get(env_key, default).strip()


def update_app_version_files(app_root: pathlib.Path, version: str, build: int) -> None:
    """Update both `pubspec.yaml` and `lib/core/config/app_build_info.dart` atomically."""
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:[-.][A-Za-z0-9]+)*", version):
        raise ValueError(f"Invalid semantic version: {version!r}")
    if build < 1:
        raise ValueError(f"Build number must be >= 1, got {build}")

    pubspec = app_root / "pubspec.yaml"
    p_text = pubspec.read_text(encoding="utf-8")
    p_new, p_cnt = PUBSPEC_VER_RE.subn(f"version: {version}+{build}", p_text, count=1)
    if p_cnt != 1:
        raise RuntimeError(f"Expected 1 version line in {pubspec}, found {p_cnt}")
    pubspec.write_text(p_new, encoding="utf-8")

    info = app_root / "lib" / "core" / "config" / "app_build_info.dart"
    i_text = info.read_text(encoding="utf-8")
    i_new, v_cnt = INFO_VER_RE.subn(rf"\g<1>{version}\g<3>", i_text, count=1)
    i_new, b_cnt = INFO_BUILD_RE.subn(rf"\g<1>{build}\g<3>", i_new, count=1)
    if v_cnt != 1 or b_cnt != 1:
        raise RuntimeError(f"Failed to patch version/buildNumber in {info}")
    info.write_text(i_new, encoding="utf-8")


def parse_platforms(raw: str) -> list[str]:
    valid = {"android", "ohos", "ios"}
    items = [part.strip().lower() for part in raw.split(",") if part.strip()]
    if not items:
        raise ValueError("At least one platform is required")
    for item in items:
        if item not in valid:
            raise ValueError(f"Unsupported platform {item!r}; expected subset of {sorted(valid)}")
    return list(dict.fromkeys(items))


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def build_android(
    app_root: pathlib.Path,
    dist_dir: pathlib.Path,
    version: str,
    manifest_url: str,
    manifest_pubkey: str = "",
) -> None:
    subprocess.run(
        [
            sys.executable,
            str(SCRIPT_DIR / "patch_platforms.py"),
            "--android",
            "--root",
            str(app_root),
        ],
        cwd=app_root,
        check=True,
    )
    cmd = ["cmd", "/c", "flutter"] if sys.platform == "win32" else ["flutter"]
    cmd += ["build", "apk", "--release", "--split-per-abi"]
    if manifest_url:
        cmd.append(f"--dart-define=U30_UPDATE_MANIFEST_URL={manifest_url}")
    if manifest_pubkey:
        cmd.append(f"--dart-define=U30_UPDATE_MANIFEST_PUBKEY={manifest_pubkey}")
    subprocess.run(cmd, cwd=app_root, check=True)
    src_dir = app_root / "build" / "app" / "outputs" / "flutter-apk"
    dist_dir.mkdir(parents=True, exist_ok=True)
    for abi in ("arm64-v8a", "armeabi-v7a", "x86_64"):
        src = src_dir / f"app-{abi}-release.apk"
        dst = dist_dir / f"u30air-v{version}-{abi}.apk"
        shutil.copy2(src, dst)
        print(f"ANDROID_APK[{abi}]={dst.stat().st_size} sha256={sha256_file(dst)}")


def build_ohos(
    app_root: pathlib.Path,
    dist_dir: pathlib.Path,
    version: str,
    build: int,
    manifest_url: str,
    ohos_dir: pathlib.Path,
    dotenv: dict[str, str],
    manifest_pubkey: str = "",
) -> None:
    if not ohos_dir.is_dir():
        raise FileNotFoundError(f"OHOS_BUILD_DIR not found: {ohos_dir}")
    src_lib = app_root / "lib"
    dst_lib = ohos_dir / "lib"
    if dst_lib.exists():
        shutil.rmtree(dst_lib)
    shutil.copytree(src_lib, dst_lib)

    src_assets = app_root / "assets"
    dst_assets = ohos_dir / "assets"
    if src_assets.is_dir():
        if dst_assets.exists():
            shutil.rmtree(dst_assets)
        shutil.copytree(src_assets, dst_assets)

    ohos_pubspec = ohos_dir / "pubspec.yaml"
    p_text = ohos_pubspec.read_text(encoding="utf-8")
    if "flutter_secure_storage_ohos" not in p_text:
        raise RuntimeError("OHOS pubspec.yaml missing flutter_secure_storage_ohos!")
    if "mobile_scanner" in p_text:
        raise RuntimeError("OHOS pubspec.yaml must not contain mobile_scanner!")
    p_new, cnt = PUBSPEC_VER_RE.subn(f"version: {version}+{build}", p_text, count=1)
    if cnt != 1:
        raise RuntimeError("Failed to patch version in OHOS pubspec.yaml")
    ohos_pubspec.write_text(p_new, encoding="utf-8")

    # Sync optional enterprise bundleName into ohos/AppScope/app.json5.
    bundle_name = _cfg("", "OHOS_BUNDLE_NAME", dotenv)
    if bundle_name:
        app_json5 = ohos_dir / "ohos" / "AppScope" / "app.json5"
        if app_json5.is_file():
            a_text = app_json5.read_text(encoding="utf-8")
            a_new, a_cnt = re.subn(
                r'("bundleName"\s*:\s*")[^"]*(")',
                rf"\g<1>{bundle_name}\g<2>",
                a_text,
                count=1,
            )
            if a_cnt != 1:
                raise RuntimeError(f"Expected 1 bundleName field in {app_json5}, found {a_cnt}")
            if a_new != a_text:
                app_json5.write_text(a_new, encoding="utf-8")
            print(f"OHOS_BUNDLE_NAME={bundle_name}")

    # Sync OHOS native bridge plugins when present.
    native_ohos = app_root / "tool" / "native" / "ohos"
    dst_plugins = ohos_dir / "ohos" / "entry" / "src" / "main" / "ets" / "plugins"
    if native_ohos.is_dir() and dst_plugins.is_dir():
        for ets in native_ohos.glob("*.ets"):
            shutil.copy2(ets, dst_plugins / ets.name)

    env = os.environ.copy()
    deveco = _cfg("", "DEVECO_HOME", dotenv)
    pub_cache = _cfg("", "OHOS_PUB_CACHE", dotenv)
    sdk_home = _cfg("", "DEVECO_SDK_HOME", dotenv, default=f"{deveco}\\sdk" if deveco else "")
    ohos_flutter = _cfg("", "OHOS_FLUTTER_BIN", dotenv)
    if pub_cache:
        env["PUB_CACHE"] = pub_cache
    if sdk_home:
        env["DEVECO_SDK_HOME"] = sdk_home
    extra = [p for p in (ohos_flutter,) if p]
    if deveco:
        extra.extend([
            str(pathlib.Path(deveco) / "tools" / "ohpm" / "bin"),
            str(pathlib.Path(deveco) / "tools" / "hvigor" / "bin"),
            str(pathlib.Path(deveco) / "tools" / "node"),
        ])
    if sdk_home:
        extra.append(str(pathlib.Path(sdk_home) / "default" / "openharmony" / "toolchains"))
    if extra:
        env["PATH"] = os.pathsep.join([*extra, env.get("PATH", "")])

    signing = load_ohos_signing_config(dotenv, require_manifest_tool=False)
    use_external_sign = bool(signing and signing.get("cert") and signing.get("profile"))

    cmd = ["cmd", "/c", "flutter"] if sys.platform == "win32" else ["flutter"]
    cmd += ["build", "hap", "--release"]
    if use_external_sign:
        cmd.append("--no-codesign")
    cmd += ["-t", "lib/main_ohos.dart"]
    if manifest_url:
        cmd.append(f"--dart-define=U30_UPDATE_MANIFEST_URL={manifest_url}")
    if manifest_pubkey:
        cmd.append(f"--dart-define=U30_UPDATE_MANIFEST_PUBKEY={manifest_pubkey}")
    subprocess.run(cmd, cwd=ohos_dir, env=env, check=True)

    reg = ohos_dir / "ohos/entry/src/main/ets/plugins/GeneratedPluginRegistrant.ets"
    if "FlutterSecureStorageOhosPlugin" not in reg.read_text(encoding="utf-8"):
        raise RuntimeError("GeneratedPluginRegistrant.ets missing FlutterSecureStorageOhosPlugin!")
    print("OHOS_REGISTRANT_CHECK=OK")

    out_dir = ohos_dir / "ohos/entry/build/default/outputs/default"
    unsigned_hap = out_dir / "entry-default-unsigned.hap"
    dist_dir.mkdir(parents=True, exist_ok=True)
    if unsigned_hap.is_file():
        unsigned_dst = dist_dir / f"u30air-v{version}-ohos-unsigned.hap"
        shutil.copy2(unsigned_hap, unsigned_dst)
        print(
            f"OHOS_HAP_UNSIGNED={unsigned_dst.stat().st_size} "
            f"sha256={sha256_file(unsigned_dst)}"
        )

    hap_src = out_dir / "entry-default-signed.hap"
    if use_external_sign and signing is not None:
        if not unsigned_hap.is_file():
            raise FileNotFoundError(f"Unsigned HAP not found for signing: {unsigned_hap}")
        if not sdk_home:
            raise ValueError("DEVECO_SDK_HOME must be set to locate hap-sign-tool.jar")
        hap_sign_tool = (
            pathlib.Path(sdk_home)
            / "default"
            / "openharmony"
            / "toolchains"
            / "lib"
            / "hap-sign-tool.jar"
        )
        if not hap_sign_tool.is_file():
            raise FileNotFoundError(f"hap-sign-tool.jar not found: {hap_sign_tool}")
        java_bin = signing.get("java_bin") or "java"
        if java_bin == "java" and deveco:
            cand_java = pathlib.Path(deveco) / "jbr" / "bin" / ("java.exe" if sys.platform == "win32" else "java")
            if cand_java.is_file():
                java_bin = str(cand_java)
        secrets = (str(signing["store_password"]), str(signing["key_password"]))
        sign_cmd = [
            java_bin, "-jar", str(hap_sign_tool),
            "sign-app",
            "-keyAlias", str(signing["alias"]),
            "-signAlg", "SHA256withECDSA",
            "-mode", "localSign",
            "-appCertFile", str(signing["cert"]),
            "-profileFile", str(signing["profile"]),
            "-inFile", str(unsigned_hap),
            "-keystoreFile", str(signing["keystore"]),
            "-outFile", str(hap_src),
            "-keyPwd", str(signing["key_password"]),
            "-keystorePwd", str(signing["store_password"]),
            "-signCode", "1",
        ]
        r_sign = subprocess.run(sign_cmd, capture_output=True, timeout=120)
        sign_out = _redact_secrets(
            (r_sign.stdout + r_sign.stderr).decode("utf-8", errors="replace"),
            secrets,
        ).strip()
        if r_sign.returncode != 0 or not hap_src.is_file() or hap_src.stat().st_size == 0:
            raise RuntimeError(f"hap-sign-tool sign-app failed (rc={r_sign.returncode}): {sign_out}")
        print("OHOS_ENTERPRISE_SIGN=OK")

    if not hap_src.is_file():
        raise FileNotFoundError(f"Signed HAP not found: {hap_src}")
    dist_dir.mkdir(parents=True, exist_ok=True)
    hap_dst = dist_dir / f"u30air-v{version}-ohos-signed.hap"
    shutil.copy2(hap_src, hap_dst)
    print(f"OHOS_HAP={hap_dst.stat().st_size} sha256={sha256_file(hap_dst)}")


def _remote_path_expr(path: str) -> str:
    if path == "~":
        return '"$HOME"'
    if path.startswith("~/"):
        return '"$HOME/"' + shlex.quote(path[2:])
    return shlex.quote(path)


def build_ios_remote(
    app_root: pathlib.Path,
    dist_dir: pathlib.Path,
    version: str,
    manifest_url: str,
    ssh_target: str,
    remote_dir: str,
    desktop_copy: str,
    manifest_pubkey: str = "",
) -> None:
    if not ssh_target or not remote_dir:
        raise ValueError("MAC_BUILD_SSH_TARGET and MAC_BUILD_REMOTE_DIR are required for remote iOS build")

    remote_expr = _remote_path_expr(remote_dir)
    resolved_remote = subprocess.check_output(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", ssh_target,
            f"cd {remote_expr} && pwd",
        ],
        text=True,
    ).strip()
    if not resolved_remote:
        raise RuntimeError(f"Failed to resolve remote directory: {remote_dir}")

    tar_proc = subprocess.Popen(
        ["tar", "-cf", "-", "-C", str(app_root), "lib", "pubspec.yaml", "tool"],
        stdout=subprocess.PIPE,
    )
    assert tar_proc.stdout is not None
    unpack = subprocess.run(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", ssh_target,
            f"rm -rf {shlex.quote(resolved_remote + '/lib')} && tar -xf - -C {shlex.quote(resolved_remote)}",
        ],
        stdin=tar_proc.stdout,
        check=True,
    )
    tar_proc.stdout.close()
    if tar_proc.wait() != 0 or unpack.returncode != 0:
        raise RuntimeError("Failed syncing mobile-app sources to remote macOS host")

    env_parts = []
    if manifest_url:
        env_parts.append(f"U30_UPDATE_MANIFEST_URL={shlex.quote(manifest_url)}")
    if manifest_pubkey:
        env_parts.append(f"U30_UPDATE_MANIFEST_PUBKEY={shlex.quote(manifest_pubkey)}")
    env_prefix = (" ".join(env_parts) + " ") if env_parts else ""
    remote_script = (
        "set -euo pipefail\n"
        'export PATH="$HOME/flutter/bin:$HOME/.pub-cache/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"\n'
        f"cd {shlex.quote(resolved_remote)}\n"
        "chmod +x tool/build_ios_unsigned_ipa.sh\n"
        f"{env_prefix}bash tool/build_ios_unsigned_ipa.sh\n"
    )
    subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", ssh_target, "bash -s"],
        input=remote_script.encode("utf-8"),
        check=True,
    )
    dist_dir.mkdir(parents=True, exist_ok=True)
    dst_ipa = dist_dir / f"u30air-v{version}-ios-unsigned.ipa"
    subprocess.run(
        [
            "scp", "-o", "BatchMode=yes",
            f"{ssh_target}:{resolved_remote}/build/ios/u30air-ios-unsigned.ipa",
            str(dst_ipa),
        ],
        check=True,
    )
    shutil.copy2(dst_ipa, dist_dir / "u30air-ios-unsigned.ipa")
    if desktop_copy:
        shutil.copy2(dst_ipa, pathlib.Path(desktop_copy))
    print(f"IOS_IPA={dst_ipa.stat().st_size} sha256={sha256_file(dst_ipa)}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Orchestrate U30Air mobile release build & publish")
    parser.add_argument("--version", default="", help="Optional version override (updates pubspec + app_build_info)")
    parser.add_argument("--build", type=int, default=0, help="Optional build number override")
    parser.add_argument("--platforms", default="android,ohos,ios", help="Comma-separated platforms")
    parser.add_argument("--notes", default="", help="Release notes text")
    parser.add_argument("--notes-file", default="", help="Read release notes from UTF-8 file")
    parser.add_argument("--skip-tests", action="store_true")
    parser.add_argument("--no-upload", action="store_true")
    parser.add_argument("--install-ohos", action="store_true", help="Attempt wireless HDC install after build")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--env-file", default="")
    args = parser.parse_args(argv)

    repo_root = pathlib.Path(__file__).resolve().parents[2]
    app_root = repo_root / "mobile-app"
    dist_dir = repo_root / "dist"
    env_path = pathlib.Path(args.env_file) if args.env_file else repo_root / ".env"
    dotenv = _load_dotenv(env_path)

    platforms = parse_platforms(args.platforms)
    pub_ver, pub_build = parse_pubspec_version(app_root / "pubspec.yaml")
    version = args.version.strip() or pub_ver
    build = args.build if args.build > 0 else pub_build

    base_url = _cfg("", "APP_UPDATE_PUBLIC_BASE_URL", dotenv).rstrip("/")
    manifest_url = f"{base_url}/manifest.json" if base_url else ""
    signing_key_raw = _cfg("", "APP_UPDATE_SIGNING_KEY_PATH", dotenv)
    manifest_pubkey = _cfg("", "APP_UPDATE_MANIFEST_PUBKEY", dotenv)
    signing_key_path = ""
    if signing_key_raw:
        kp = pathlib.Path(signing_key_raw)
        if not kp.is_absolute():
            kp = (repo_root / kp).resolve()
        signing_key_path = str(kp)
        if not manifest_pubkey and kp.is_file():
            manifest_pubkey = derive_public_key(load_seed_hex_file(kp)).hex()
    ohos_dir_str = _cfg("", "OHOS_BUILD_DIR", dotenv)
    mac_target = _cfg("", "MAC_BUILD_SSH_TARGET", dotenv)
    mac_remote_dir = _cfg("", "MAC_BUILD_REMOTE_DIR", dotenv)
    hdc_bin = _cfg("", "HDC_BIN", dotenv)
    hdc_target = _cfg("", "HDC_WIRELESS_TARGET", dotenv)
    desktop_copy = _cfg("", "IOS_DESKTOP_COPY_PATH", dotenv)

    if args.dry_run:
        print(f"DRY_RUN version={version}+{build} platforms={','.join(platforms)}")
        print(f"DRY_RUN manifest_configured={bool(manifest_url)} upload={not args.no_upload}")
        return 0

    if args.version or args.build > 0:
        update_app_version_files(app_root, version, build)
        print(f"VERSION_UPDATED={version}+{build}")

    if not args.skip_tests:
        fl = ["cmd", "/c", "flutter"] if sys.platform == "win32" else ["flutter"]
        subprocess.run([*fl, "analyze"], cwd=app_root, check=True)
        subprocess.run([*fl, "test", "-j", "4"], cwd=app_root, check=True)
        subprocess.run(
            [
                sys.executable, "-m", "unittest",
                "mobile-app/tool/test_ed25519_util.py",
                "mobile-app/tool/test_publish_app_release.py",
                "mobile-app/tool/test_publish_sidestore_source.py",
                "mobile-app/tool/test_patch_branding.py",
                "mobile-app/tool/test_patch_platforms.py",
                "mobile-app/tool/test_release_all.py",
            ],
            cwd=repo_root,
            check=True,
        )

    if "android" in platforms:
        build_android(app_root, dist_dir, version, manifest_url, manifest_pubkey)
    if "ohos" in platforms:
        if not ohos_dir_str:
            raise ValueError("OHOS_BUILD_DIR must be set in .env to build ohos")
        build_ohos(app_root, dist_dir, version, build, manifest_url, pathlib.Path(ohos_dir_str), dotenv, manifest_pubkey)
    if "ios" in platforms:
        build_ios_remote(app_root, dist_dir, version, manifest_url, mac_target, mac_remote_dir, desktop_copy, manifest_pubkey)

    if not args.no_upload:
        pub_cmd = [
            sys.executable,
            str(SCRIPT_DIR / "publish_app_release.py"),
            "--version", version,
            "--build", str(build),
            "--upload",
        ]
        if signing_key_path:
            pub_cmd += ["--signing-key", signing_key_path]
        if args.notes:
            pub_cmd += ["--notes", args.notes]
        if args.notes_file:
            pub_cmd += ["--notes-file", args.notes_file]
        subprocess.run(pub_cmd, cwd=repo_root, check=True)

    if args.install_ohos and "ohos" in platforms and hdc_bin and hdc_target:
        hap_path = dist_dir / f"u30air-v{version}-ohos-signed.hap"
        subprocess.run([hdc_bin, "tconn", hdc_target], check=False)
        res = subprocess.run([hdc_bin, "-t", hdc_target, "install", "-r", str(hap_path)], check=False)
        print(f"OHOS_INSTALL_RC={res.returncode}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
