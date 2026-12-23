#!/usr/bin/env python3
"""Publish U30Air companion app assets to a GitHub Release safely.

Strictly enforces public distribution rules:
  - Android: ready-to-install split-ABI `.apk` files
  - HarmonyOS NEXT: UNSIGNED `*-ohos-unsigned.hap` ONLY (refuses any signed HAP)
  - iOS: UNSIGNED `*-ios-unsigned.ipa` ONLY (self-signing required)
  - Checksums: `SHA256SUMS-app-v{version}.txt`

Reuses OpenSSL chunked streaming upload and credential resolution from `standalone/`.
"""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import sys
import tempfile
import urllib.error
import urllib.parse

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]
STANDALONE_DIR = REPO_ROOT / "standalone"
if str(STANDALONE_DIR) not in sys.path:
    sys.path.insert(0, str(STANDALONE_DIR))

import fetch_offline_bundles as fetcher  # noqa: E402
import upload_private_release as uploader  # noqa: E402

ANDROID_ABIS = ("arm64-v8a", "armeabi-v7a", "x86_64", "universal")


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def collect_public_app_assets(dist_dir: pathlib.Path, version: str) -> list[pathlib.Path]:
    """Collect safe public release assets for `version` and reject signed OHOS HAPs."""
    assets: list[pathlib.Path] = []
    for abi in ANDROID_ABIS:
        cand = dist_dir / f"u30air-v{version}-{abi}.apk"
        if cand.is_file():
            assets.append(cand.resolve())

    ohos_unsigned = dist_dir / f"u30air-v{version}-ohos-unsigned.hap"
    if not ohos_unsigned.is_file():
        raise FileNotFoundError(
            f"Missing required unsigned HarmonyOS HAP: {ohos_unsigned}"
        )
    assets.append(ohos_unsigned.resolve())

    ios_unsigned = dist_dir / f"u30air-v{version}-ios-unsigned.ipa"
    if not ios_unsigned.is_file():
        raise FileNotFoundError(
            f"Missing required unsigned iOS IPA: {ios_unsigned}"
        )
    assets.append(ios_unsigned.resolve())

    for asset in assets:
        lower_name = asset.name.lower()
        if "ohos-signed" in lower_name or (lower_name.endswith(".hap") and "unsigned" not in lower_name):
            raise ValueError(f"Refusing to publish signed HarmonyOS HAP to GitHub: {asset.name}")
    return assets


def write_checksums_file(assets: list[pathlib.Path], out_path: pathlib.Path) -> pathlib.Path:
    lines = [f"{sha256_file(p)}  {p.name}" for p in assets]
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return out_path


def build_app_release_body(version: str, changelog: str, assets: list[pathlib.Path]) -> str:
    ver_disp = version if version.startswith("v") else f"v{version}"
    rows: list[str] = []
    for p in assets:
        size_mb = p.stat().st_size / 1048576.0
        name = p.name
        if name.endswith(".apk"):
            plat = "Android (可直接安装 / Direct install)"
        elif name.endswith("-ohos-unsigned.hap"):
            plat = "HarmonyOS NEXT (**未签名 · 需自签 / Unsigned, self-sign required**)"
        elif name.endswith("-ios-unsigned.ipa"):
            plat = "iOS (**未签名 · 需自签 / Unsigned, self-sign required**)"
        elif name.startswith("SHA256SUMS"):
            plat = "SHA-256 校验清单 / Checksums"
        else:
            plat = "Asset"
        rows.append(f"| `{name}` | {size_mb:.2f} MiB | {plat} |")

    notes_block = changelog.strip() or f"- Companion app release {ver_disp}."
    return (
        f"## U30Air Companion App {ver_disp}\n\n"
        "> [!IMPORTANT]\n"
        "> **签名说明 / Signing Notice**：本 Release 中**仅 Android 提供可直接安装的 APK**。"
        "**HarmonyOS NEXT (`*-ohos-unsigned.hap`) 与 iOS (`*-ios-unsigned.ipa`) 均为未签名包**，"
        "不包含任何私有或企业签名证书，**下载后请使用自己的个人/企业证书自行签名安装**。\n\n"
        "### 本版更新 / Highlights\n\n"
        f"{notes_block}\n\n"
        "### 资产清单 / Assets\n\n"
        "| 文件 | 大小 | 平台与签名状态 |\n"
        "|---|---|---|\n"
        + "\n".join(rows)
        + "\n\n"
        "### 自签安装指引 / Self-Signing Guides\n\n"
        "- **Android**：下载对应架构的 `.apk`（主流手机选 `arm64-v8a`）直接安装。\n"
        "- **HarmonyOS NEXT (`*-ohos-unsigned.hap`)**：使用 DevEco Studio 或 `hap-sign-tool.jar sign-app` "
        "配合你自己的个人调试证书或企业指定设备发布证书（`.p12` + `.cer` + `.p7b`）签名后，通过 `hdc install -r` "
        "或企业分发清单安装。详见仓库 `mobile-app/docs/HARMONYOS_NEXT_ADAPTATION.md`。\n"
        "- **iOS (`*-ios-unsigned.ipa`)**：使用 AltStore、SideStore、Sideloadly 或 TrollStore 自行签名安装。"
        "详见仓库 `mobile-app/README.md`。\n"
    )


def ensure_app_release(repo: str, tag: str, version: str, body: str, token: str) -> dict:
    try:
        rel = uploader.gh_api_json(
            "GET", f"https://api.github.com/repos/{repo}/releases/tags/{tag}", token
        )
        return uploader.gh_api_json(
            "PATCH",
            f"https://api.github.com/repos/{repo}/releases/{rel['id']}",
            token,
            {"name": f"U30Air App v{version}", "body": body},
        )
    except urllib.error.HTTPError as exc:
        if exc.code != 404:
            raise
    return uploader.gh_api_json(
        "POST",
        f"https://api.github.com/repos/{repo}/releases",
        token,
        {
            "tag_name": tag,
            "target_commitish": "main",
            "name": f"U30Air App v{version}",
            "body": body,
            "draft": False,
            "prerelease": False,
        },
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Upload Android APK + unsigned OHOS/iOS app assets to GitHub Release")
    parser.add_argument("--repo", required=True, help="Target GitHub repository (owner/repo)")
    parser.add_argument("--version", required=True, help="Semantic app version (e.g. 1.2.9)")
    parser.add_argument("--tag", default="", help="Release tag (default: app-v<version>)")
    parser.add_argument("--dist-dir", default="", help="Directory containing release artifacts (default: <repo>/dist)")
    parser.add_argument("--notes", default="", help="Release changelog text")
    parser.add_argument("--notes-file", default="", help="Read release changelog from UTF-8 file")
    parser.add_argument("--dry-run", action="store_true", help="Print assets and release body without uploading")
    args = parser.parse_args(argv)

    version = args.version.strip().lstrip("v")
    tag = args.tag.strip() or f"app-v{version}"
    dist_dir = pathlib.Path(args.dist_dir).resolve() if args.dist_dir else (REPO_ROOT / "dist").resolve()
    changelog = args.notes
    if args.notes_file:
        changelog = pathlib.Path(args.notes_file).read_text(encoding="utf-8")

    raw_assets = collect_public_app_assets(dist_dir, version)

    with tempfile.TemporaryDirectory(prefix="u30_gh_app_") as td:
        sums_path = write_checksums_file(
            raw_assets, pathlib.Path(td) / f"SHA256SUMS-app-v{version}.txt"
        )
        all_assets = [*raw_assets, sums_path]
        body = build_app_release_body(version, changelog, all_assets)

        if args.dry_run:
            print(f"DRY_RUN repo={args.repo} tag={tag}")
            print("ASSETS:", [p.name for p in all_assets])
            print(body)
            return 0

        token = fetcher.resolve_github_token(args.repo)
        if not token:
            raise SystemExit("No GitHub token found (GITHUB_TOKEN / GH_TOKEN / git credential).")

        rel = ensure_app_release(args.repo, tag, version, body, token)
        rel_id = rel["id"]
        existing = {a["name"]: a for a in rel.get("assets", [])}

        for asset_path in all_assets:
            name = asset_path.name
            size = asset_path.stat().st_size
            if name in existing:
                if existing[name].get("size") == size and existing[name].get("state") == "uploaded":
                    print(f"[SKIP] {name} already uploaded ({size / 1048576:.2f} MiB)", flush=True)
                    continue
                uploader.gh_api_json("DELETE", existing[name]["url"], token)

            qname = urllib.parse.quote(name)
            upload_url = f"https://uploads.github.com/repos/{args.repo}/releases/{rel_id}/assets?name={qname}"
            print(f"[UP  ] {name} ({size / 1048576:.2f} MiB) -> {args.repo}@{tag}", flush=True)
            uploader.upload_asset_openssl_stream(upload_url, asset_path, token)
            print(f"[ OK ] {name}", flush=True)

    print(f"[SUCCESS] https://github.com/{args.repo}/releases/tag/{tag}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
