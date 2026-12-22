#!/usr/bin/env python3
"""Idempotently patch generated Android/iOS scaffolds for U30Air Linux App."""
from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import plistlib
import re
import shutil
import tempfile
import xml.etree.ElementTree as ET

ANDROID_NS = "http://schemas.android.com/apk/res/android"
ET.register_namespace("android", ANDROID_NS)

ANDROID_PERMISSIONS = [
    "android.permission.INTERNET",
    "android.permission.CAMERA",
    "android.permission.RECORD_AUDIO",
    "android.permission.MODIFY_AUDIO_SETTINGS",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_SPECIAL_USE",
    "android.permission.POST_NOTIFICATIONS",
    "android.permission.REQUEST_INSTALL_PACKAGES",
]

ANDROID_UPDATE_FILE_PATHS_XML = """<?xml version="1.0" encoding="utf-8"?>
<paths>
    <cache-path name="u30_updates" path="u30_updates/" />
    <files-path name="u30_recordings" path="u30air_call_recs/" />
    <cache-path name="u30_recordings_cache" path="u30air_call_recs/" />
</paths>
"""

ANDROID_COMPILE_SDK = "36"
ANDROID_MIN_SDK = "23"
ANDROID_NDK_VERSION = "27.0.12077973"
ANDROID_KOTLIN_VERSION = "2.1.0"
IOS_DEPLOYMENT_TARGET = "15.5"


def prepare_android_manifest_bytes(manifest_path: pathlib.Path) -> bytes:
    tree = ET.parse(manifest_path)
    root = tree.getroot()
    name_attr = f"{{{ANDROID_NS}}}name"
    existing = {
        elem.attrib.get(name_attr)
        for elem in root.findall("uses-permission")
    }
    app = root.find("application")
    if app is None:
        raise RuntimeError(f"Missing <application> element in {manifest_path}")
    insert_idx = list(root).index(app)
    for perm in ANDROID_PERMISSIONS:
        if perm not in existing:
            elem = ET.Element("uses-permission", {name_attr: perm})
            root.insert(insert_idx, elem)
            insert_idx += 1
    app.set(f"{{{ANDROID_NS}}}usesCleartextTraffic", "true")
    # Prevent Keystore-backed encrypted preferences from restoring without their key.
    app.set(f"{{{ANDROID_NS}}}allowBackup", "false")
    service = app.find(f"service[@{name_attr}='.CallMonitorService']")
    if service is None:
        service = ET.SubElement(app, "service", {name_attr: ".CallMonitorService"})
    service.set(f"{{{ANDROID_NS}}}exported", "false")
    service.set(f"{{{ANDROID_NS}}}foregroundServiceType", "specialUse")
    subtype = "android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
    prop = service.find(f"property[@{name_attr}='{subtype}']")
    if prop is None:
        prop = ET.SubElement(service, "property", {name_attr: subtype})
    prop.set(f"{{{ANDROID_NS}}}value", "Local VoWiFi incoming call monitor for user-owned U30Air router")
    provider_name = "androidx.core.content.FileProvider"
    provider = app.find(f"provider[@{name_attr}='{provider_name}']")
    if provider is None:
        provider = ET.SubElement(app, "provider", {name_attr: provider_name})
    provider.set(f"{{{ANDROID_NS}}}authorities", "${applicationId}.fileprovider")
    provider.set(f"{{{ANDROID_NS}}}exported", "false")
    provider.set(f"{{{ANDROID_NS}}}grantUriPermissions", "true")
    meta_name = "android.support.FILE_PROVIDER_PATHS"
    meta = provider.find(f"meta-data[@{name_attr}='{meta_name}']")
    if meta is None:
        meta = ET.SubElement(provider, "meta-data", {name_attr: meta_name})
    meta.set(f"{{{ANDROID_NS}}}resource", "@xml/u30_update_file_paths")
    main_act = app.find(f"activity[@{name_attr}='.MainActivity']")
    if main_act is not None:
        # The app routes u30air:// itself (io.u30air/deep_link). Flutter's built-in handler
        # would also push the link as a route and stack a second app shell.
        dl_name = "flutter_deeplinking_enabled"
        dl_meta = main_act.find(f"meta-data[@{name_attr}='{dl_name}']")
        if dl_meta is None:
            dl_meta = ET.SubElement(main_act, "meta-data", {name_attr: dl_name})
        dl_meta.set(f"{{{ANDROID_NS}}}value", "false")
        has_scheme = False
        for filt in main_act.findall("intent-filter"):
            data_el = filt.find("data")
            if data_el is not None and data_el.attrib.get(f"{{{ANDROID_NS}}}scheme") == "u30air":
                has_scheme = True
                break
        if not has_scheme:
            filt = ET.SubElement(main_act, "intent-filter")
            ET.SubElement(filt, "action", {name_attr: "android.intent.action.VIEW"})
            ET.SubElement(filt, "category", {name_attr: "android.intent.category.DEFAULT"})
            ET.SubElement(filt, "category", {name_attr: "android.intent.category.BROWSABLE"})
            ET.SubElement(filt, "data", {f"{{{ANDROID_NS}}}scheme": "u30air"})
    if hasattr(ET, "indent"):
        ET.indent(tree, space="    ")
    return ET.tostring(tree.getroot(), encoding="utf-8", xml_declaration=True)


def patch_android(manifest_path: pathlib.Path) -> None:
    manifest_path.write_bytes(prepare_android_manifest_bytes(manifest_path))


def _replace_unique_line(
    text: str,
    pattern: str,
    replacement: str,
    label: str,
    path: pathlib.Path,
) -> str:
    matches = list(re.finditer(pattern, text, flags=re.MULTILINE))
    if len(matches) != 1:
        raise RuntimeError(
            f"Expected exactly 1 match for {label} in {path}, found {len(matches)}"
        )
    m = matches[0]
    return text[: m.start()] + m.expand(replacement) + text[m.end() :]


def _patch_gradle_file(path: pathlib.Path, *, kts: bool) -> str:
    text = path.read_text(encoding="utf-8")
    all_compile = re.findall(r"^[ \t]*compileSdk(?:Version)?\b", text, flags=re.MULTILINE)
    all_min = re.findall(r"^[ \t]*minSdk(?:Version)?\b", text, flags=re.MULTILINE)
    if len(all_compile) != 1:
        raise RuntimeError(f"Expected 1 compileSdk declaration in {path}, found {len(all_compile)}")
    if len(all_min) != 1:
        raise RuntimeError(f"Expected 1 minSdk declaration in {path}, found {len(all_min)}")
    if kts:
        compile_re = r"^([ \t]*compileSdk[ \t]*=[ \t]*)(?:flutter\.compileSdkVersion|\d+)([ \t]*(?://[^\r\n]*)?)$"
        min_re = r"^([ \t]*minSdk[ \t]*=[ \t]*)(?:flutter\.minSdkVersion|\d+)([ \t]*(?://[^\r\n]*)?)$"
    else:
        compile_re = r"^([ \t]*compileSdk(?:Version)?(?:[ \t]*=[ \t]*|[ \t]+))(?:flutter\.compileSdkVersion|\d+)([ \t]*(?://[^\r\n]*)?)$"
        min_re = r"^([ \t]*minSdk(?:Version)?(?:[ \t]*=[ \t]*|[ \t]+))(?:flutter\.minSdkVersion|\d+)([ \t]*(?://[^\r\n]*)?)$"

    text = _replace_unique_line(
        text, compile_re, rf"\g<1>{ANDROID_COMPILE_SDK}\g<2>", "compileSdk", path
    )
    text = _replace_unique_line(
        text, min_re, rf"\g<1>{ANDROID_MIN_SDK}\g<2>", "minSdk", path
    )
    ndk_pat = r'^([ \t]*ndkVersion[ \t]*=[ \t]*)(?:flutter\.ndkVersion|"[^"\r\n]+")([ \t]*(?://[^\r\n]*)?)$'
    if re.search(ndk_pat, text, flags=re.MULTILINE):
        text = _replace_unique_line(
            text, ndk_pat, rf'\g<1>"{ANDROID_NDK_VERSION}"\g<2>', "ndkVersion", path
        )
    if not re.search(rf"\bcompileSdk(?:Version)?[ \t]*=?[ \t]*{ANDROID_COMPILE_SDK}\b", text):
        raise RuntimeError(f"Post-check failed for compileSdk={ANDROID_COMPILE_SDK} in {path}")
    if not re.search(rf"\bminSdk(?:Version)?[ \t]*=?[ \t]*{ANDROID_MIN_SDK}\b", text):
        raise RuntimeError(f"Post-check failed for minSdk={ANDROID_MIN_SDK} in {path}")
    return text


def _patch_settings_gradle_file(path: pathlib.Path, *, kts: bool) -> str:
    text = path.read_text(encoding="utf-8")
    all_kotlin = re.findall(r"org\.jetbrains\.kotlin\.android", text)
    if len(all_kotlin) != 1:
        raise RuntimeError(
            f"Expected exactly 1 org.jetbrains.kotlin.android occurrence in {path}, found {len(all_kotlin)}"
        )
    if kts:
        kotlin_re = (
            r'^([ \t]*id\("org\.jetbrains\.kotlin\.android"\)[ \t]+version[ \t]+")'
            r'[^"\r\n]+("(?:[ \t]+apply[ \t]+false)?[ \t]*(?://[^\r\n]*)?)$'
        )
        post_re = (
            rf'^[ \t]*id\("org\.jetbrains\.kotlin\.android"\)[ \t]+version[ \t]+'
            rf'"{re.escape(ANDROID_KOTLIN_VERSION)}"(?:[ \t]+apply[ \t]+false)?[ \t]*(?://[^\r\n]*)?$'
        )
    else:
        kotlin_re = (
            r"""^([ \t]*id[ \t]+(["'])org\.jetbrains\.kotlin\.android\2[ \t]+version[ \t]+(["']))"""
            r"""[^"'\r\n]+(\3(?:[ \t]+apply[ \t]+false)?[ \t]*(?://[^\r\n]*)?)$"""
        )
        post_re = (
            rf"""^[ \t]*id[ \t]+(["'])org\.jetbrains\.kotlin\.android\1[ \t]+version[ \t]+"""
            rf"""(["']){re.escape(ANDROID_KOTLIN_VERSION)}\2(?:[ \t]+apply[ \t]+false)?[ \t]*(?://[^\r\n]*)?$"""
        )
    text = _replace_unique_line(
        text,
        kotlin_re,
        rf"\g<1>{ANDROID_KOTLIN_VERSION}\g<2>" if kts else rf"\g<1>{ANDROID_KOTLIN_VERSION}\g<4>",
        "org.jetbrains.kotlin.android version",
        path,
    )
    if len(re.findall(post_re, text, flags=re.MULTILINE)) != 1:
        raise RuntimeError(
            f"Post-check failed for org.jetbrains.kotlin.android={ANDROID_KOTLIN_VERSION} in {path}"
        )
    return text


def patch_ios_plist_data(plist_path: pathlib.Path) -> bytes:
    with plist_path.open("rb") as fh:
        data = plistlib.load(fh)
    data["NSCameraUsageDescription"] = "用于扫描 eSIM 二维码（LPA 激活码）并写入随身路由器芯片"
    data["NSMicrophoneUsageDescription"] = "用于发起或接听 VoWiFi 实时双向语音通话"
    data["NSLocalNetworkUsageDescription"] = "用于连接局域网内的 U30Air Linux 随身路由器控制台"
    ats = data.get("NSAppTransportSecurity")
    if not isinstance(ats, dict):
        ats = {}
    ats["NSAllowsLocalNetworking"] = True
    ats["NSAllowsArbitraryLoads"] = False
    data["NSAppTransportSecurity"] = ats
    url_types = data.get("CFBundleURLTypes")
    if not isinstance(url_types, list):
        url_types = []
    has_u30 = any(
        isinstance(item, dict) and "u30air" in item.get("CFBundleURLSchemes", [])
        for item in url_types
    )
    if not has_u30:
        url_types.append({
            "CFBundleTypeRole": "Editor",
            "CFBundleURLName": "io.u30air.app",
            "CFBundleURLSchemes": ["u30air"],
        })
    data["CFBundleURLTypes"] = url_types
    # u30air:// is routed by VoiceAudioBridge; keep Flutter from also pushing it as a route.
    data["FlutterDeepLinkingEnabled"] = False
    return plistlib.dumps(data, sort_keys=True)


def _prepare_ios_deployment_patches(root: pathlib.Path) -> list[tuple[pathlib.Path, str]]:
    updates: list[tuple[pathlib.Path, str]] = []
    podfile = root / "ios/Podfile"
    if podfile.exists():
        text = podfile.read_text(encoding="utf-8")
        # Count ALL active (uncommented) `platform :ios` starts first so multi-line forms fail cleanly.
        all_active_starts = re.findall(r"^[ \t]*platform[ \t]+:ios\b", text, flags=re.MULTILINE)
        active_re = r"""^([ \t]*platform[ \t]+:ios,[ \t]*(['"]))[^'"\r\n]+(\2[ \t]*(?:#[^\r\n]*)?)$"""
        commented_re = r"""^[ \t]*#[ \t]*(platform[ \t]+:ios,[ \t]*(['"]))[^'"\r\n]+(\2[ \t]*(?:#[^\r\n]*)?)$"""
        if len(all_active_starts) > 1:
            raise RuntimeError(f"Multiple active platform :ios lines in {podfile}")
        if len(all_active_starts) == 1:
            active_matches = list(re.finditer(active_re, text, flags=re.MULTILINE))
            if len(active_matches) != 1:
                raise RuntimeError(f"Unsupported active platform :ios syntax in {podfile}")
            m = active_matches[0]
            text = text[: m.start()] + m.expand(rf"\g<1>{IOS_DEPLOYMENT_TARGET}\g<3>") + text[m.end() :]
        else:
            c_matches = list(re.finditer(commented_re, text, flags=re.MULTILINE))
            if not c_matches:
                raise RuntimeError(f"Missing platform :ios declaration in {podfile}")
            m = c_matches[0]
            text = text[: m.start()] + m.expand(rf"\g<1>{IOS_DEPLOYMENT_TARGET}\g<3>") + text[m.end() :]
        post_starts = re.findall(r"^[ \t]*platform[ \t]+:ios\b", text, flags=re.MULTILINE)
        post_target = re.findall(
            rf"""^[ \t]*platform[ \t]+:ios,[ \t]*(['"]){re.escape(IOS_DEPLOYMENT_TARGET)}\1[ \t]*(?:#[^\r\n]*)?$""",
            text,
            flags=re.MULTILINE,
        )
        if len(post_starts) != 1 or len(post_target) != 1:
            raise RuntimeError(f"Post-check failed for platform :ios={IOS_DEPLOYMENT_TARGET} in {podfile}")
        updates.append((podfile, text))

    pbxproj = root / "ios/Runner.xcodeproj/project.pbxproj"
    if not pbxproj.exists():
        raise RuntimeError(f"Missing {pbxproj}")
    pbx_text = pbxproj.read_text(encoding="utf-8")
    all_targets = re.findall(r"^[ \t]*IPHONEOS_DEPLOYMENT_TARGET[ \t]*=[^\r\n]*$", pbx_text, flags=re.MULTILINE)
    pbx_patched, count = re.subn(
        r"^([ \t]*IPHONEOS_DEPLOYMENT_TARGET[ \t]*=[ \t]*)[0-9.]+(;[ \t]*)$",
        rf"\g<1>{IOS_DEPLOYMENT_TARGET}\g<2>",
        pbx_text,
        flags=re.MULTILINE,
    )
    if count == 0 or count != len(all_targets):
        raise RuntimeError(
            f"Expected all {len(all_targets)} IPHONEOS_DEPLOYMENT_TARGET lines to match in {pbxproj}, patched {count}"
        )
    remaining_bad = [
        line
        for line in re.findall(r"^[ \t]*IPHONEOS_DEPLOYMENT_TARGET[ \t]*=[^\r\n]*$", pbx_patched, flags=re.MULTILINE)
        if not re.match(
            rf"^[ \t]*IPHONEOS_DEPLOYMENT_TARGET[ \t]*=[ \t]*{re.escape(IOS_DEPLOYMENT_TARGET)};[ \t]*$",
            line,
        )
    ]
    if remaining_bad:
        raise RuntimeError(f"Post-check failed for IPHONEOS_DEPLOYMENT_TARGET in {pbxproj}: {remaining_bad}")
    updates.append((pbxproj, pbx_patched))
    return updates


EXPECTED_ANDROID_PACKAGE = "io.u30air.u30air_app"
ANDROID_BRIDGE_FILES = (
    "AppUpdateBridge.kt",
    "CallMonitorBridge.kt",
    "CallMonitorService.kt",
    "RecordingPlayerBridge.kt",
    "VoiceAudioBridge.kt",
    "VoiceAudioRouting.kt",
    "VoiceAudioPipeline.kt",
)
ANDROID_BRIDGE_MANAGED_HEADER_PREFIX = "// U30AIR_MANAGED_ANDROID_BRIDGE sha256="
LEGACY_UNMARKED_ANDROID_BRIDGE_SHA256: dict[str, tuple[str, ...]] = {
    "VoiceAudioBridge.kt": (
        "8873f008c4bea6ab4fee43c8cbfc99ecfa7040d44d5fc0c12e0229755f8c29b4",
    ),
}
KNOWN_MANAGED_MAIN_ACTIVITY_SHA256: tuple[str, ...] = (
    "39ccd3eaa069a06ac95782ba92a28d79b9f0f269fc120611add5d1e145a38796",
    "2dba791b8c93daad619d2eec6e10e65d6acbf8663668e14f6df917d1f27171d1",
    "b6472886c0561e3a483dc612b0d05411fd7060a343de1290e50ae0d9e848ab32",
    "b063b4e1badcf6b0de4733a1549e552682e10ccac2f7794ce682e3bc992c15ba",
)
KNOWN_STALE_ANDROID_BRIDGE_FILES: dict[str, tuple[str, ...]] = {}
IOS_BRIDGE_BUILD_FILE_ID = "A1B2C3D4E5F60718293A4B5C"
IOS_BRIDGE_FILE_REF_ID = "A1B2C3D4E5F60718293A4B5D"


def _snapshot_file_state(path: pathlib.Path) -> tuple[bool, str | None]:
    if not path.exists():
        return False, None
    if not path.is_file():
        raise RuntimeError(f"Expected regular file at {path}")
    return True, hashlib.sha256(path.read_bytes()).hexdigest()


def _verify_expected_state(
    path: pathlib.Path,
    expected: tuple[bool, str | None],
    label: str,
) -> None:
    exp_exists, exp_sha = expected
    cur_exists, cur_sha = _snapshot_file_state(path)
    if cur_exists != exp_exists or cur_sha != exp_sha:
        raise RuntimeError(
            f"Target changed since pre-check ({label}): {path} "
            f"(expected exists={exp_exists}, sha={exp_sha}; got exists={cur_exists}, sha={cur_sha})"
        )


def _validate_kotlin_package(text: str, expected_pkg: str, path: pathlib.Path) -> None:
    stripped = _strip_swift_comments_and_strings(text)
    first_stmt: str | None = None
    for line in stripped.splitlines():
        if not line.strip():
            continue
        if re.match(r"^[ \t]*@file:[^\r\n]*$", line):
            if re.search(r"\bpackage\b", line):
                raise RuntimeError(
                    f"Unexpected package token on @file annotation line in {path}: {line.strip()!r}"
                )
            continue
        first_stmt = line
        break
    if first_stmt is None:
        raise RuntimeError(f"Missing package declaration in {path}")
    pkg_re = rf"[ \t]*package[ \t]+{re.escape(expected_pkg)}[ \t]*;?[ \t]*"
    if not re.fullmatch(pkg_re, first_stmt):
        raise RuntimeError(
            f"Kotlin package mismatch in {path}: expected {expected_pkg}, found {first_stmt.strip()!r}"
        )
    pkg_hits = re.findall(r"\bpackage\b", stripped)
    if len(pkg_hits) != 1:
        raise RuntimeError(
            f"Expected exactly 1 package declaration in {path}, found {len(pkg_hits)}"
        )


def _build_managed_android_bridge_bytes(src_bytes: bytes) -> bytes:
    digest = hashlib.sha256(src_bytes).hexdigest()
    return f"{ANDROID_BRIDGE_MANAGED_HEADER_PREFIX}{digest}\n".encode("utf-8") + src_bytes


def _is_managed_android_bridge_bytes(
    dst_bytes: bytes,
    src_bytes: bytes,
    planned_bytes: bytes,
    name: str,
) -> bool:
    if dst_bytes == planned_bytes or dst_bytes == src_bytes:
        return True
    dst_sha = hashlib.sha256(dst_bytes).hexdigest()
    if dst_sha in LEGACY_UNMARKED_ANDROID_BRIDGE_SHA256.get(name, ()):
        return True
    nl = dst_bytes.find(b"\n")
    if nl >= 0:
        try:
            first_line = dst_bytes[:nl].rstrip(b"\r").decode("ascii")
        except UnicodeDecodeError:
            return False
        m = re.fullmatch(
            rf"{re.escape(ANDROID_BRIDGE_MANAGED_HEADER_PREFIX)}([0-9a-f]{{64}})",
            first_line,
        )
        if m and hashlib.sha256(dst_bytes[nl + 1 :]).hexdigest() == m.group(1):
            return True
    return False


def _is_approved_stale_bridge_bytes(
    stale_bytes: bytes,
    approved_shas: tuple[str, ...],
) -> bool:
    if hashlib.sha256(stale_bytes).hexdigest() in approved_shas:
        return True
    nl = stale_bytes.find(b"\n")
    if nl >= 0:
        try:
            first_line = stale_bytes[:nl].rstrip(b"\r").decode("ascii")
        except UnicodeDecodeError:
            return False
        m = re.fullmatch(
            rf"{re.escape(ANDROID_BRIDGE_MANAGED_HEADER_PREFIX)}([0-9a-f]{{64}})",
            first_line,
        )
        if m:
            body_sha = hashlib.sha256(stale_bytes[nl + 1 :]).hexdigest()
            if body_sha == m.group(1) and body_sha in approved_shas:
                return True
    return False


def _prepare_android_native_bridges(
    root: pathlib.Path, script_dir: pathlib.Path
) -> tuple[list[tuple[pathlib.Path, bytes]], list[pathlib.Path], dict[pathlib.Path, tuple[bool, str | None]]]:
    src_dir = script_dir / "native/android"
    main_src = src_dir / "MainActivity.kt"
    bridge_sources = [(name, src_dir / name) for name in ANDROID_BRIDGE_FILES]
    missing = [str(p) for _, p in bridge_sources if not p.is_file()]
    if not main_src.is_file():
        missing.append(str(main_src))
    if missing:
        raise RuntimeError(f"Missing Android native bridge templates: {', '.join(missing)}")

    kotlin_root = root / "android/app/src/main/kotlin"
    candidates = sorted(kotlin_root.rglob("MainActivity.kt")) if kotlin_root.exists() else []
    if len(candidates) != 1:
        raise RuntimeError(
            f"Expected exactly 1 MainActivity.kt under {kotlin_root}, found {len(candidates)}"
        )
    main_dst = candidates[0]
    main_src_bytes = main_src.read_bytes()
    _validate_kotlin_package(
        main_src_bytes.decode("utf-8"), EXPECTED_ANDROID_PACKAGE, main_src
    )
    main_dst_bytes = main_dst.read_bytes()
    existing_text = main_dst_bytes.decode("utf-8")
    _validate_kotlin_package(existing_text, EXPECTED_ANDROID_PACKAGE, main_dst)
    stripped = _strip_swift_comments_and_strings(existing_text)
    main_dst_sha = hashlib.sha256(main_dst_bytes).hexdigest()
    is_exact_managed = (
        main_dst_bytes == main_src_bytes
        or main_dst_sha in KNOWN_MANAGED_MAIN_ACTIVITY_SHA256
    )
    is_stock = bool(
        re.fullmatch(
            rf"\s*package\s+{re.escape(EXPECTED_ANDROID_PACKAGE)}\s+"
            r"import\s+io\.flutter\.embedding\.android\.FlutterActivity\s+"
            r"class\s+MainActivity\s*:\s*FlutterActivity\(\s*\)(?:\s*\{\s*\})?\s*",
            stripped,
        )
    )
    if not is_exact_managed and not is_stock:
        raise RuntimeError(
            f"Refusing to overwrite customized MainActivity.kt at {main_dst}; integrate VoiceAudioBridge manually"
        )

    writes: list[tuple[pathlib.Path, bytes]] = []
    expected_states: dict[pathlib.Path, tuple[bool, str | None]] = {}
    target_dir = main_dst.parent
    for name, src_path in bridge_sources:
        src_bytes = src_path.read_bytes()
        _validate_kotlin_package(
            src_bytes.decode("utf-8"), EXPECTED_ANDROID_PACKAGE, src_path
        )
        planned_bytes = _build_managed_android_bridge_bytes(src_bytes)
        dst_path = target_dir / name
        if dst_path.exists():
            if not dst_path.is_file():
                raise RuntimeError(f"Expected regular file at {dst_path}")
            dst_bytes = dst_path.read_bytes()
            if not _is_managed_android_bridge_bytes(dst_bytes, src_bytes, planned_bytes, name):
                raise RuntimeError(
                    f"Refusing to overwrite customized {name} at {dst_path}; integrate manually"
                )
            expected_states[dst_path] = (True, hashlib.sha256(dst_bytes).hexdigest())
        else:
            expected_states[dst_path] = (False, None)
        writes.append((dst_path, planned_bytes))

    writes.append((main_dst, main_src_bytes))
    expected_states[main_dst] = (True, main_dst_sha)
    remove_paths: list[pathlib.Path] = []
    for name, approved_shas in KNOWN_STALE_ANDROID_BRIDGE_FILES.items():
        stale_path = target_dir / name
        if not stale_path.exists():
            continue
        if not stale_path.is_file():
            raise RuntimeError(f"Expected regular file at stale path {stale_path}")
        stale_bytes = stale_path.read_bytes()
        stale_sha = hashlib.sha256(stale_bytes).hexdigest()
        if not _is_approved_stale_bridge_bytes(stale_bytes, approved_shas):
            raise RuntimeError(
                f"Refusing to delete customized stale file {stale_path}; remove manually"
            )
        expected_states[stale_path] = (True, stale_sha)
        remove_paths.append(stale_path)
    return writes, remove_paths, expected_states


def _apply_file_replacements(
    file_writes: list[tuple[pathlib.Path, bytes]],
    remove_paths: tuple[pathlib.Path, ...] | list[pathlib.Path] = (),
    expected_states: dict[pathlib.Path, tuple[bool, str | None]] | None = None,
) -> None:
    write_targets = [p for p, _ in file_writes]
    if len(set(write_targets)) != len(write_targets):
        raise RuntimeError("Duplicate destination path in file_writes")
    overlap = set(write_targets) & set(remove_paths)
    if overlap:
        raise RuntimeError(f"Paths appear in both writes and removals: {sorted(map(str, overlap))}")
    for target in write_targets:
        if not target.parent.is_dir():
            raise RuntimeError(f"Destination parent directory missing: {target.parent}")

    if expected_states is None:
        states: dict[pathlib.Path, tuple[bool, str | None]] = {
            p: _snapshot_file_state(p) for p in [*write_targets, *remove_paths]
        }
    else:
        states = dict(expected_states)
        for p in [*write_targets, *remove_paths]:
            if p not in states:
                raise RuntimeError(f"Missing expected pre-check state for {p}")

    # Re-verify EVERY target before staging or creating any backup.
    for p in [*write_targets, *remove_paths]:
        _verify_expected_state(p, states[p], "before staging")

    existing_removals = [p for p in remove_paths if states[p][0]]
    staged: list[tuple[pathlib.Path, pathlib.Path | None, bytes, tuple[bool, str | None]]] = []
    temp_paths: list[pathlib.Path] = []
    consumed_temps: set[pathlib.Path] = set()
    backups: dict[pathlib.Path, tuple[bool, pathlib.Path | None]] = {}
    failed_backups: set[pathlib.Path] = set()
    applied: list[pathlib.Path] = []
    committed_meta: dict[
        pathlib.Path,
        tuple[str, tuple[int, int] | None, str | None, bytes | None],
    ] = {}
    in_flight: tuple[
        str,
        pathlib.Path,
        pathlib.Path | None,
        tuple[int, int] | None,
        str | None,
        bytes | None,
        tuple[bool, str | None],
    ] | None = None
    rollback_errors: list[str] = []

    def _file_identity(st: os.stat_result) -> tuple[int, int] | None:
        return (st.st_dev, st.st_ino) if st.st_ino else None

    try:
        for target, data in file_writes:
            exp_state = states[target]
            exp_exists, exp_sha = exp_state
            if exp_exists:
                _verify_expected_state(target, exp_state, "before backup")
                fd, tmp_name = tempfile.mkstemp(
                    dir=str(target.parent),
                    prefix=f".{target.name}.",
                    suffix=".tmp",
                )
                tmp_path = pathlib.Path(tmp_name)
                temp_paths.append(tmp_path)
                fh_owned = False
                try:
                    fh = os.fdopen(fd, "wb")
                    fh_owned = True
                    with fh:
                        fh.write(data)
                        fh.flush()
                except BaseException:
                    if not fh_owned:
                        try:
                            os.close(fd)
                        except OSError:
                            pass
                    raise
                shutil.copymode(target, tmp_path)
                bfd, bkp_name = tempfile.mkstemp(
                    dir=str(target.parent),
                    prefix=f".{target.name}.",
                    suffix=".bak",
                )
                os.close(bfd)
                bkp_path = pathlib.Path(bkp_name)
                backups[target] = (True, bkp_path)
                shutil.copy2(target, bkp_path)
                if hashlib.sha256(bkp_path.read_bytes()).hexdigest() != exp_sha:
                    raise RuntimeError(f"Backup hash mismatch (TOCTOU) for {target}")
                staged.append((target, tmp_path, data, exp_state))
            else:
                backups[target] = (False, None)
                staged.append((target, None, data, exp_state))

        for rem_path in existing_removals:
            exp_state = states[rem_path]
            _verify_expected_state(rem_path, exp_state, "before removal backup")
            bfd, bkp_name = tempfile.mkstemp(
                dir=str(rem_path.parent),
                prefix=f".{rem_path.name}.",
                suffix=".bak",
            )
            os.close(bfd)
            bkp_path = pathlib.Path(bkp_name)
            backups[rem_path] = (True, bkp_path)
            shutil.copy2(rem_path, bkp_path)
            if hashlib.sha256(bkp_path.read_bytes()).hexdigest() != exp_state[1]:
                raise RuntimeError(f"Removal backup hash mismatch (TOCTOU) for {rem_path}")

        try:
            for target, tmp_path, data, exp_state in staged:
                _verify_expected_state(target, exp_state, "before commit")
                planned_sha = hashlib.sha256(data).hexdigest()
                if exp_state[0]:
                    if tmp_path is None:
                        raise RuntimeError(f"Missing temp file for existing target {target}")
                    tmp_id = _file_identity(os.stat(tmp_path))
                    committed_meta[target] = ("replace", tmp_id, planned_sha, None)
                    in_flight = ("replace", target, tmp_path, tmp_id, planned_sha, None, exp_state)
                    os.replace(tmp_path, target)
                    consumed_temps.add(tmp_path)
                    if target not in applied:
                        applied.append(target)
                    in_flight = None
                else:
                    committed_meta[target] = ("create_empty", None, None, None)
                    in_flight = ("create", target, None, None, None, None, exp_state)
                    cfd = -1
                    c_id: tuple[int, int] | None = None
                    fh_owned = False
                    try:
                        cfd = os.open(
                            str(target),
                            os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                            0o644,
                        )
                        c_id = _file_identity(os.fstat(cfd))
                        committed_meta[target] = ("create_empty", c_id, None, None)
                        in_flight = ("create", target, None, c_id, None, None, exp_state)
                        fh = os.fdopen(cfd, "wb")
                        fh_owned = True
                        with fh:
                            committed_meta[target] = ("create_unknown", c_id, planned_sha, None)
                            in_flight = ("create", target, None, c_id, planned_sha, None, exp_state)
                            fh.write(data)
                            fh.flush()
                        committed_meta[target] = ("create", c_id, planned_sha, None)
                    except BaseException:
                        if cfd >= 0:
                            if not fh_owned:
                                try:
                                    os.close(cfd)
                                except OSError:
                                    pass
                            if target not in applied:
                                applied.append(target)
                            in_flight = None
                        raise
                    if target not in applied:
                        applied.append(target)
                    in_flight = None

            for rem_path in existing_removals:
                exp_state = states[rem_path]
                _verify_expected_state(rem_path, exp_state, "before unlink")
                committed_meta[rem_path] = ("remove", None, None, None)
                in_flight = ("remove", rem_path, None, None, None, None, exp_state)
                rem_path.unlink()
                if rem_path not in applied:
                    applied.append(rem_path)
                in_flight = None
        except BaseException as orig_exc:
            if in_flight is not None:
                op, t_path, tmp_p, op_id, op_sha, data_bytes, exp_state = in_flight
                in_flight = None
                try:
                    if op == "replace":
                        if tmp_p is not None and not tmp_p.exists():
                            consumed_temps.add(tmp_p)
                            committed_meta[t_path] = ("replace", op_id, op_sha, None)
                            if t_path not in applied:
                                applied.append(t_path)
                        else:
                            # tmp_p still exists: our os.replace did NOT complete, so any live change belongs to another writer.
                            cur_ok, cur_sha = _snapshot_file_state(t_path)
                            if not cur_ok or cur_sha != exp_state[1]:
                                _, bkp_p = backups.get(t_path, (False, None))
                                if bkp_p is not None:
                                    failed_backups.add(bkp_p)
                                rollback_errors.append(
                                    f"{t_path}: rollback conflict (target modified externally while replace did not complete)"
                                )
                    elif op == "create":
                        if committed_meta.get(t_path, (None,))[0] == "create":
                            if t_path not in applied:
                                applied.append(t_path)
                        elif not isinstance(orig_exc, FileExistsError) and t_path.exists():
                            if op_id is not None and _file_identity(os.stat(t_path)) == op_id:
                                if t_path not in applied:
                                    applied.append(t_path)
                            else:
                                rollback_errors.append(
                                    f"{t_path}: rollback conflict (interrupted create without matching file identity)"
                                )
                    elif op == "remove":
                        if not t_path.exists():
                            committed_meta[t_path] = ("remove", None, None, None)
                            if t_path not in applied:
                                applied.append(t_path)
                        else:
                            cur_ok, cur_sha = _snapshot_file_state(t_path)
                            if not cur_ok or cur_sha != exp_state[1]:
                                _, bkp_p = backups.get(t_path, (False, None))
                                if bkp_p is not None:
                                    failed_backups.add(bkp_p)
                                rollback_errors.append(
                                    f"{t_path}: rollback conflict (removed path recreated externally during interrupted unlink)"
                                )
                except BaseException as probe_exc:
                    _, bkp_p = backups.get(t_path, (False, None))
                    if bkp_p is not None:
                        failed_backups.add(bkp_p)
                    rollback_errors.append(f"{t_path}: unable to verify in-flight {op}: {probe_exc}")

            for target in reversed(applied):
                existed, bkp_path = backups[target]
                meta_kind, exp_id, exp_sha, _ = committed_meta.get(
                    target,
                    ("replace" if existed else "create", None, None, None),
                )
                try:
                    if meta_kind == "replace":
                        if bkp_path is None:
                            raise RuntimeError("Missing backup path for pre-existing target")
                        if not target.exists() or not target.is_file():
                            failed_backups.add(bkp_path)
                            rollback_errors.append(
                                f"{target}: rollback conflict (committed target missing or non-regular)"
                            )
                            continue
                        cur_id = _file_identity(os.stat(target))
                        cur_sha = hashlib.sha256(target.read_bytes()).hexdigest()
                        if (exp_id is not None and cur_id != exp_id) or cur_sha != exp_sha:
                            failed_backups.add(bkp_path)
                            rollback_errors.append(
                                f"{target}: rollback conflict (committed target modified externally)"
                            )
                            continue
                        os.replace(bkp_path, target)
                    elif meta_kind in ("create", "create_empty", "create_unknown"):
                        if not target.exists():
                            continue
                        if not target.is_file():
                            rollback_errors.append(
                                f"{target}: rollback conflict (created target is no longer a regular file)"
                            )
                            continue
                        cur_id = _file_identity(os.stat(target))
                        cur_bytes = target.read_bytes()
                        if exp_id is None or cur_id != exp_id:
                            rollback_errors.append(
                                f"{target}: rollback conflict (created target identity mismatch)"
                            )
                            continue
                        if meta_kind == "create":
                            if hashlib.sha256(cur_bytes).hexdigest() != exp_sha:
                                rollback_errors.append(
                                    f"{target}: rollback conflict (created target modified externally)"
                                )
                                continue
                        elif meta_kind == "create_empty":
                            if cur_bytes:
                                rollback_errors.append(
                                    f"{target}: rollback conflict (new empty file modified externally before write)"
                                )
                                continue
                        elif cur_bytes and hashlib.sha256(cur_bytes).hexdigest() != exp_sha:
                            rollback_errors.append(
                                f"{target}: rollback conflict (unconfirmed write left non-matching content)"
                            )
                            continue
                        target.unlink(missing_ok=True)
                    elif meta_kind == "remove":
                        if bkp_path is None:
                            raise RuntimeError("Missing backup path for removed target")
                        if target.exists():
                            failed_backups.add(bkp_path)
                            rollback_errors.append(
                                f"{target}: rollback conflict (removed path recreated externally)"
                            )
                            continue
                        os.replace(bkp_path, target)
                except BaseException as rb_exc:
                    if bkp_path is not None:
                        failed_backups.add(bkp_path)
                    rollback_errors.append(f"{target}: {rb_exc}")
            if rollback_errors:
                preserved = [str(p) for p in sorted(failed_backups)]
                raise RuntimeError(
                    f"Atomic file replacement failed ({orig_exc}); "
                    f"rollback errors: {'; '.join(rollback_errors)}; "
                    f"preserved backups: {preserved}"
                ) from orig_exc
            raise
    finally:
        for tmp_path in temp_paths:
            if tmp_path not in consumed_temps:
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError:
                    pass
        for _, bkp_path in backups.values():
            if bkp_path is not None and bkp_path not in failed_backups:
                try:
                    bkp_path.unlink(missing_ok=True)
                except OSError:
                    pass


def _strip_swift_comments_and_strings(text: str) -> str:
    """Strip // comments, nested /* */ comments, and string/raw/multiline/interpolated literals while preserving newlines."""
    out: list[str] = []
    n = len(text)
    pos = 0

    def emit_newlines(chunk: str) -> None:
        nl = chunk.count("\n")
        if nl:
            out.append("\n" * nl)

    def scan_string(hashes: int, is_multi: bool) -> None:
        nonlocal pos
        close_delim = ('"""' if is_multi else '"') + ("#" * hashes)
        esc_prefix = "\\" + ("#" * hashes)
        out.append(" ")
        closed = False
        while pos < n:
            if text.startswith(esc_prefix, pos):
                after = pos + len(esc_prefix)
                if after < n and text[after] == "(":
                    pos = after + 1
                    out.append(" ")
                    scan_code(until_interp_close=True)
                    out.append(" ")
                    continue
                step_end = min(after + 1, n)
                emit_newlines(text[pos:step_end])
                pos = step_end
                continue
            if text.startswith(close_delim, pos):
                pos += len(close_delim)
                closed = True
                break
            if text[pos] == "\n":
                out.append("\n")
            pos += 1
        if not closed:
            raise RuntimeError("Unterminated string literal while parsing native source")

    def scan_code(*, until_interp_close: bool) -> None:
        nonlocal pos
        paren_depth = 0
        while pos < n:
            ch = text[pos]
            nxt = text[pos + 1] if pos + 1 < n else ""
            if until_interp_close:
                if ch == "(":
                    paren_depth += 1
                    out.append(" ")
                    pos += 1
                    continue
                if ch == ")":
                    if paren_depth == 0:
                        pos += 1
                        return
                    paren_depth -= 1
                    out.append(" ")
                    pos += 1
                    continue
            # Single-line comment
            if ch == "/" and nxt == "/":
                pos += 2
                while pos < n and text[pos] != "\n":
                    pos += 1
                continue
            # Nested block comment (Swift and Kotlin both support nested /* */)
            if ch == "/" and nxt == "*":
                depth = 1
                pos += 2
                while pos < n and depth > 0:
                    if text[pos] == "/" and pos + 1 < n and text[pos + 1] == "*":
                        depth += 1
                        pos += 2
                    elif text[pos] == "*" and pos + 1 < n and text[pos + 1] == "/":
                        depth -= 1
                        pos += 2
                    else:
                        if text[pos] == "\n":
                            out.append("\n")
                        pos += 1
                if depth != 0:
                    raise RuntimeError("Unterminated block comment while parsing native source")
                out.append(" ")
                continue
            # Raw Swift string literal: #"..."# or #"""..."""#
            if ch == "#":
                j = pos
                while j < n and text[j] == "#":
                    j += 1
                hashes = j - pos
                if j < n and text[j] == '"':
                    is_multi = text[j : j + 3] == '"""'
                    pos = j + (3 if is_multi else 1)
                    scan_string(hashes, is_multi)
                    continue
            # Multi-line string literal """..."""
            if text.startswith('"""', pos):
                pos += 3
                scan_string(0, True)
                continue
            # Standard string literal "..."
            if ch == '"':
                pos += 1
                scan_string(0, False)
                continue
            out.append(" " if until_interp_close and ch != "\n" else ch)
            pos += 1
        if until_interp_close:
            raise RuntimeError("Unterminated string interpolation while parsing native source")

    scan_code(until_interp_close=False)
    return "".join(out)


def _patch_ios_app_delegate(path: pathlib.Path) -> str:
    if not path.exists():
        raise RuntimeError(f"Missing iOS AppDelegate.swift: {path}")
    text = path.read_text(encoding="utf-8")
    marker = "VoiceAudioBridge.shared.attach(controller: controller)"
    active_marker_re = r"^[ \t]*VoiceAudioBridge\.shared\.attach\(controller:[ \t]*controller\)[ \t]*$"
    stripped_existing = _strip_swift_comments_and_strings(text)
    existing_hits = re.findall(active_marker_re, stripped_existing, flags=re.MULTILINE)
    if len(existing_hits) == 1:
        updated = text
    elif len(existing_hits) > 1:
        raise RuntimeError(f"Expected single active VoiceAudioBridge registration in {path}")
    else:
        reg_re = r"^([ \t]*)(GeneratedPluginRegistrant\.register\(with:[ \t]*self\)[ \t]*)$"
        matches = list(re.finditer(reg_re, stripped_existing, flags=re.MULTILINE))
        if len(matches) != 1:
            raise RuntimeError(
                f"Expected exactly 1 active GeneratedPluginRegistrant.register(with: self) in {path}, found {len(matches)}"
            )
        # Locate the matching line in the original text (line numbers are preserved by the stripper).
        line_idx = stripped_existing[: matches[0].start()].count("\n")
        orig_lines = text.splitlines(keepends=True)
        orig_line = orig_lines[line_idx]
        indent = matches[0].group(1)
        newline = "\r\n" if orig_line.endswith("\r\n") else ("\n" if orig_line.endswith("\n") else "")
        stripped_orig_line = orig_line.rstrip("\r\n")
        snippet = (
            f"{stripped_orig_line}{newline}"
            f"{indent}if let controller = window?.rootViewController as? FlutterViewController {{{newline}"
            f"{indent}  {marker}{newline}"
            f"{indent}}}{newline}"
        )
        orig_lines[line_idx] = snippet
        updated = "".join(orig_lines)
        if len(re.findall(active_marker_re, _strip_swift_comments_and_strings(updated), flags=re.MULTILINE)) != 1:
            raise RuntimeError(f"Post-check failed for active VoiceAudioBridge registration in {path}")
    if "VoiceAudioBridge.shared.handleIncomingUrl(url)" not in updated:
        last_brace = updated.rfind("}")
        if last_brace < 0:
            raise RuntimeError(f"Missing closing brace in {path}")
        open_url_method = (
            "\n  override func application(\n"
            "    _ app: UIApplication,\n"
            "    open url: URL,\n"
            "    options: [UIApplication.OpenURLOptionsKey : Any] = [:]\n"
            "  ) -> Bool {\n"
            "    if VoiceAudioBridge.shared.handleIncomingUrl(url) {\n"
            "      return true\n"
            "    }\n"
            "    return super.application(app, open: url, options: options)\n"
            "  }\n"
        )
        updated = updated[:last_brace] + open_url_method + updated[last_brace:]
    return updated


_PBX_ATOM_RE = re.compile(r"[A-Za-z0-9_./$:+-]+")


def _tokenize_pbx(pbx_text: str, pbxproj: pathlib.Path) -> list[tuple[str, str]]:
    """Tokenize an OpenStep ASCII project.pbxproj, stripping // and /* */ comments strictly."""
    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(pbx_text)
    while i < n:
        ch = pbx_text[i]
        if ch.isspace():
            i += 1
            continue
        if ch == "/" and i + 1 < n and pbx_text[i + 1] == "/":
            i += 2
            while i < n and pbx_text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and pbx_text[i + 1] == "*":
            end = pbx_text.find("*/", i + 2)
            if end < 0:
                raise RuntimeError(f"Unterminated block comment in {pbxproj}")
            i = end + 2
            continue
        if ch in "{}()=;,":
            tokens.append(("PUNCT", ch))
            i += 1
            continue
        if ch == '"':
            i += 1
            buf: list[str] = []
            closed = False
            while i < n:
                c = pbx_text[i]
                if c == "\\":
                    i += 1
                    if i >= n:
                        raise RuntimeError(f"Unterminated escape in string in {pbxproj}")
                    esc = pbx_text[i]
                    if esc == "n":
                        buf.append("\n")
                    elif esc == "r":
                        buf.append("\r")
                    elif esc == "t":
                        buf.append("\t")
                    else:
                        buf.append(esc)
                    i += 1
                    continue
                if c == '"':
                    i += 1
                    closed = True
                    break
                buf.append(c)
                i += 1
            if not closed:
                raise RuntimeError(f"Unterminated quoted string in {pbxproj}")
            tokens.append(("STR", "".join(buf)))
            continue
        m = _PBX_ATOM_RE.match(pbx_text, i)
        if m:
            tokens.append(("ATOM", m.group(0)))
            i = m.end()
            continue
        raise RuntimeError(f"Unexpected character {ch!r} in {pbxproj} at offset {i}")
    return tokens


def _parse_pbx_plist(pbx_text: str, pbxproj: pathlib.Path) -> tuple[dict[str, object], dict[str, dict[str, object]]]:
    """Parse OpenStep plist and reject duplicate dictionary keys anywhere (including same-line duplicates)."""
    tokens = _tokenize_pbx(pbx_text, pbxproj)
    pos = 0
    total = len(tokens)

    def peek() -> tuple[str, str] | None:
        return tokens[pos] if pos < total else None

    def expect_punct(ch: str) -> None:
        nonlocal pos
        tok = peek()
        if tok != ("PUNCT", ch):
            raise RuntimeError(f"Expected {ch!r} in {pbxproj}, got {tok}")
        pos += 1

    def parse_value() -> object:
        nonlocal pos
        tok = peek()
        if tok is None:
            raise RuntimeError(f"Unexpected EOF in {pbxproj}")
        kind, val = tok
        if kind == "PUNCT" and val == "{":
            return parse_dict()
        if kind == "PUNCT" and val == "(":
            return parse_array()
        if kind in ("STR", "ATOM"):
            pos += 1
            return val
        raise RuntimeError(f"Unexpected token {tok} in {pbxproj}")

    def parse_dict() -> dict[str, object]:
        nonlocal pos
        expect_punct("{")
        out: dict[str, object] = {}
        while True:
            tok = peek()
            if tok is None:
                raise RuntimeError(f"Unterminated dict in {pbxproj}")
            if tok == ("PUNCT", "}"):
                pos += 1
                return out
            if tok[0] not in ("STR", "ATOM"):
                raise RuntimeError(f"Expected dict key in {pbxproj}, got {tok}")
            key = tok[1]
            pos += 1
            if key in out:
                raise RuntimeError(f"Duplicate PBX key {key!r} in {pbxproj}")
            expect_punct("=")
            out[key] = parse_value()
            expect_punct(";")

    def parse_array() -> list[object]:
        nonlocal pos
        expect_punct("(")
        items: list[object] = []
        while True:
            tok = peek()
            if tok is None:
                raise RuntimeError(f"Unterminated array in {pbxproj}")
            if tok == ("PUNCT", ")"):
                pos += 1
                return items
            items.append(parse_value())
            nxt = peek()
            if nxt == ("PUNCT", ","):
                pos += 1
            elif nxt == ("PUNCT", ")"):
                continue
            else:
                raise RuntimeError(f"Expected ',' or ')' in array in {pbxproj}, got {nxt}")

    root = parse_value()
    if pos != total:
        raise RuntimeError(f"Trailing tokens in {pbxproj}: {tokens[pos]}")
    if not isinstance(root, dict):
        raise RuntimeError(f"Root plist must be a dict in {pbxproj}")
    raw_objects = root.get("objects")
    if not isinstance(raw_objects, dict):
        raise RuntimeError(f"Missing objects dict in {pbxproj}")
    objects: dict[str, dict[str, object]] = {}
    for oid, val in raw_objects.items():
        if not isinstance(val, dict):
            raise RuntimeError(f"PBX object {oid} must be a dict in {pbxproj}")
        objects[oid] = val
    return root, objects


def _pbx_str(obj: dict[str, object], key: str) -> str | None:
    v = obj.get(key)
    return v if isinstance(v, str) else None


def _pbx_list(obj: dict[str, object], key: str) -> list[str]:
    v = obj.get(key)
    if not isinstance(v, list):
        return []
    return [x for x in v if isinstance(x, str)]


def _find_runner_graph(
    root: dict[str, object],
    objects: dict[str, dict[str, object]],
    pbxproj: pathlib.Path,
) -> tuple[str, str, str, str]:
    """Return (runner_group_id, app_delegate_ref_id, runner_sources_phase_id, app_delegate_build_id)."""
    root_obj_id = _pbx_str(root, "rootObject")
    if not root_obj_id or root_obj_id not in objects or _pbx_str(objects[root_obj_id], "isa") != "PBXProject":
        raise RuntimeError(f"Project rootObject missing or does not reference a valid PBXProject in {pbxproj}")
    proj_obj = objects[root_obj_id]

    main_group_id = _pbx_str(proj_obj, "mainGroup")
    if not main_group_id or main_group_id not in objects:
        raise RuntimeError(f"PBXProject missing valid mainGroup in {pbxproj}")

    target_ids = _pbx_list(proj_obj, "targets")
    runner_targets = [
        (tid, objects[tid])
        for tid in target_ids
        if tid in objects
        and _pbx_str(objects[tid], "isa") == "PBXNativeTarget"
        and (
            _pbx_str(objects[tid], "name") == "Runner"
            or _pbx_str(objects[tid], "productName") == "Runner"
        )
    ]
    if len(runner_targets) != 1:
        raise RuntimeError(f"Expected exactly 1 Runner PBXNativeTarget in {pbxproj}, found {len(runner_targets)}")
    runner_target_id, runner_target_obj = runner_targets[0]
    phase_ids = _pbx_list(runner_target_obj, "buildPhases")
    source_phases = [
        (pid, objects[pid])
        for pid in phase_ids
        if pid in objects and _pbx_str(objects[pid], "isa") == "PBXSourcesBuildPhase"
    ]
    if len(source_phases) != 1:
        raise RuntimeError(
            f"Expected exactly 1 PBXSourcesBuildPhase on Runner target in {pbxproj}, found {len(source_phases)}"
        )
    sources_phase_id, sources_phase_obj = source_phases[0]
    sources_phase_owners = [
        oid
        for oid, obj in objects.items()
        if isinstance(obj.get("buildPhases"), list)
        and sources_phase_id in _pbx_list(obj, "buildPhases")
    ]
    if sources_phase_owners != [runner_target_id]:
        raise RuntimeError(
            f"Runner PBXSourcesBuildPhase ({sources_phase_id}) must belong exclusively to Runner target ({runner_target_id}), found owners: {sources_phase_owners}"
        )

    app_del_refs = [
        oid
        for oid, obj in objects.items()
        if _pbx_str(obj, "isa") == "PBXFileReference" and _pbx_str(obj, "path") == "AppDelegate.swift"
    ]
    if len(app_del_refs) != 1:
        raise RuntimeError(f"Expected exactly 1 PBXFileReference for AppDelegate.swift in {pbxproj}")
    app_del_ref_id = app_del_refs[0]

    def _clean_rel_parts(raw_path: str) -> tuple[str, ...] | None:
        norm = raw_path.replace("\\", "/")
        if norm.startswith("/"):
            return None
        segs: list[str] = []
        for seg in norm.split("/"):
            if seg in ("", "."):
                continue
            if seg == "..":
                return None
            segs.append(seg)
        return tuple(segs)

    main_obj = objects[main_group_id]
    if _pbx_str(main_obj, "isa") != "PBXGroup":
        raise RuntimeError(f"PBXProject mainGroup ({main_group_id}) is not a PBXGroup in {pbxproj}")
    main_tree = _pbx_str(main_obj, "sourceTree")
    main_path = _pbx_str(main_obj, "path")
    if main_tree not in ("<group>", "SOURCE_ROOT") or (main_path not in (None, "", ".")):
        raise RuntimeError(
            f"PBXProject mainGroup ({main_group_id}) must resolve to project root (got sourceTree={main_tree!r}, path={main_path!r}) in {pbxproj}"
        )

    # Build global parent map across ALL PBXGroups so multi-parent conflicts/cycles are rejected strictly.
    group_parents: dict[str, set[str]] = {}
    for oid, obj in objects.items():
        if _pbx_str(obj, "isa") != "PBXGroup":
            continue
        for child_id in _pbx_list(obj, "children"):
            if child_id in objects and _pbx_str(objects[child_id], "isa") == "PBXGroup":
                group_parents.setdefault(child_id, set()).add(oid)

    candidate_runner_groups = [
        oid
        for oid, obj in objects.items()
        if _pbx_str(obj, "isa") == "PBXGroup"
        and (
            _pbx_str(obj, "path") == "Runner"
            or _pbx_str(obj, "name") == "Runner"
        )
        and app_del_ref_id in _pbx_list(obj, "children")
    ]
    if len(candidate_runner_groups) != 1:
        raise RuntimeError(
            f"Expected exactly 1 Runner PBXGroup containing AppDelegate.swift in {pbxproj}, found {len(candidate_runner_groups)}"
        )
    runner_group_id = candidate_runner_groups[0]

    # Walk upward from runner_group_id -> main_group_id, forbidding multi-parent nodes and cycles.
    up_chain: list[str] = []
    seen_up: set[str] = set()
    cur = runner_group_id
    while True:
        if cur in seen_up:
            raise RuntimeError(f"Cycle detected in PBXGroup ancestry of Runner ({runner_group_id}) in {pbxproj}")
        seen_up.add(cur)
        up_chain.append(cur)
        if cur == main_group_id:
            if group_parents.get(cur):
                raise RuntimeError(f"PBXProject mainGroup ({main_group_id}) unexpectedly has parent groups in {pbxproj}")
            break
        ps = group_parents.get(cur, set())
        if len(ps) != 1:
            raise RuntimeError(
                f"Ambiguous or detached PBXGroup ancestry at {cur} (parents={sorted(ps)}) in {pbxproj}"
            )
        cur = next(iter(ps))

    # Walk downward along the unique ancestry chain and verify exact resolution to ios/Runner.
    down_chain = list(reversed(up_chain))
    cur_parts: tuple[str, ...] = ()
    for gid in down_chain[1:]:
        gobj = objects[gid]
        gtree = _pbx_str(gobj, "sourceTree")
        gpath = _pbx_str(gobj, "path")
        if gtree not in ("<group>", "SOURCE_ROOT"):
            raise RuntimeError(f"Unsupported sourceTree {gtree!r} on PBXGroup {gid} in {pbxproj}")
        base = () if gtree == "SOURCE_ROOT" else cur_parts
        if gpath in (None, ""):
            cur_parts = base
        else:
            rel = _clean_rel_parts(gpath)
            if rel is None:
                raise RuntimeError(f"Invalid relative path {gpath!r} on PBXGroup {gid} in {pbxproj}")
            cur_parts = base + rel

    if cur_parts != ("Runner",):
        raise RuntimeError(
            f"Runner PBXGroup ({runner_group_id}) must resolve strictly to ios/Runner (got {cur_parts!r}) in {pbxproj}"
        )
    if _pbx_str(objects[app_del_ref_id], "sourceTree") != "<group>":
        raise RuntimeError(
            f"AppDelegate.swift PBXFileReference ({app_del_ref_id}) must use sourceTree '<group>' in {pbxproj}"
        )

    app_del_builds = [
        bid
        for bid in _pbx_list(sources_phase_obj, "files")
        if bid in objects
        and _pbx_str(objects[bid], "isa") == "PBXBuildFile"
        and _pbx_str(objects[bid], "fileRef") == app_del_ref_id
    ]
    if len(app_del_builds) != 1:
        raise RuntimeError(
            f"Expected exactly 1 AppDelegate.swift PBXBuildFile in Runner Sources phase in {pbxproj}"
        )
    return runner_group_id, app_del_ref_id, sources_phase_id, app_del_builds[0]


def _is_bridge_path(val: str | None) -> bool:
    if not val:
        return False
    norm = val.replace("\\", "/")
    return norm == "VoiceAudioBridge.swift" or norm.endswith("/VoiceAudioBridge.swift")


def _patch_ios_pbxproj_bridge(pbx_text: str, pbxproj: pathlib.Path) -> str:
    root, objects = _parse_pbx_plist(pbx_text, pbxproj)
    runner_group_id, app_del_ref_id, sources_phase_id, app_del_build_id = _find_runner_graph(root, objects, pbxproj)

    build_line = (
        f"\t\t{IOS_BRIDGE_BUILD_FILE_ID} /* VoiceAudioBridge.swift in Sources */ = "
        f"{{isa = PBXBuildFile; fileRef = {IOS_BRIDGE_FILE_REF_ID} /* VoiceAudioBridge.swift */; }};"
    )
    ref_line = (
        f"\t\t{IOS_BRIDGE_FILE_REF_ID} /* VoiceAudioBridge.swift */ = "
        f"{{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
        f"path = VoiceAudioBridge.swift; sourceTree = \"<group>\"; }};"
    )
    existing_bridge_refs = [
        oid
        for oid, obj in objects.items()
        if _pbx_str(obj, "isa") == "PBXFileReference"
        and (_is_bridge_path(_pbx_str(obj, "path")) or _is_bridge_path(_pbx_str(obj, "name")))
    ]
    if not existing_bridge_refs:
        pbx_text = _replace_unique_line(
            pbx_text,
            r"^(/\* Begin PBXBuildFile section \*/[ \t]*)$",
            rf"\g<1>\n{build_line}",
            "PBXBuildFile section",
            pbxproj,
        )
        pbx_text = _replace_unique_line(
            pbx_text,
            r"^(/\* Begin PBXFileReference section \*/[ \t]*)$",
            rf"\g<1>\n{ref_line}",
            "PBXFileReference section",
            pbxproj,
        )
        pbx_text = _replace_unique_line(
            pbx_text,
            rf"^([ \t]*{re.escape(app_del_ref_id)}(?:[ \t]*/\*[^*]*\*/)?,[ \t]*)$",
            rf"\g<1>\n\t\t\t\t{IOS_BRIDGE_FILE_REF_ID} /* VoiceAudioBridge.swift */,",
            f"Runner PBXGroup ({runner_group_id}) AppDelegate.swift entry",
            pbxproj,
        )
        pbx_text = _replace_unique_line(
            pbx_text,
            rf"^([ \t]*{re.escape(app_del_build_id)}(?:[ \t]*/\*[^*]*\*/)?,[ \t]*)$",
            rf"\g<1>\n\t\t\t\t{IOS_BRIDGE_BUILD_FILE_ID} /* VoiceAudioBridge.swift in Sources */,",
            f"Runner PBXSourcesBuildPhase ({sources_phase_id}) AppDelegate.swift entry",
            pbxproj,
        )

    # Re-parse strictly with comment/string stripping and verify exclusive global ownership.
    root, objects = _parse_pbx_plist(pbx_text, pbxproj)
    runner_group_id, _, sources_phase_id, _ = _find_runner_graph(root, objects, pbxproj)

    bridge_refs = [
        (oid, obj)
        for oid, obj in objects.items()
        if _pbx_str(obj, "isa") == "PBXFileReference"
        and (_is_bridge_path(_pbx_str(obj, "path")) or _is_bridge_path(_pbx_str(obj, "name")))
    ]
    if len(bridge_refs) != 1:
        raise RuntimeError(
            f"Post-check failed: expected exactly 1 PBXFileReference for VoiceAudioBridge.swift in {pbxproj}, found {len(bridge_refs)}"
        )
    ref_id, ref_obj = bridge_refs[0]
    if _pbx_str(ref_obj, "path") != "VoiceAudioBridge.swift":
        raise RuntimeError(f"Post-check failed: PBXFileReference {ref_id} path must be VoiceAudioBridge.swift")
    if _pbx_str(ref_obj, "lastKnownFileType") != "sourcecode.swift":
        raise RuntimeError(f"Post-check failed: PBXFileReference {ref_id} lastKnownFileType must be sourcecode.swift")
    if _pbx_str(ref_obj, "sourceTree") != "<group>":
        raise RuntimeError(f"Post-check failed: PBXFileReference {ref_id} sourceTree must be '<group>'")

    bridge_builds = [
        (oid, obj)
        for oid, obj in objects.items()
        if _pbx_str(obj, "isa") == "PBXBuildFile" and _pbx_str(obj, "fileRef") == ref_id
    ]
    if len(bridge_builds) != 1:
        raise RuntimeError(
            f"Post-check failed: expected exactly 1 PBXBuildFile for {ref_id} in {pbxproj}, found {len(bridge_builds)}"
        )
    build_id = bridge_builds[0][0]

    # Exclusive PBXGroup ownership: ref_id appears once in Runner group and 0 times in every other group.
    for gid, gobj in objects.items():
        if _pbx_str(gobj, "isa") != "PBXGroup":
            continue
        hits = _pbx_list(gobj, "children").count(ref_id)
        if gid == runner_group_id:
            if hits != 1:
                raise RuntimeError(
                    f"Post-check failed: {ref_id} expected exactly once in Runner PBXGroup ({runner_group_id}), found {hits}"
                )
        elif hits != 0:
            raise RuntimeError(
                f"Post-check failed: {ref_id} unexpectedly attached to non-Runner PBXGroup ({gid})"
            )

    # Exclusive build-phase ownership: build_id appears once in Runner Sources phase and 0 times in every other phase.
    for pid, pobj in objects.items():
        if not isinstance(pobj.get("files"), list):
            continue
        hits = _pbx_list(pobj, "files").count(build_id)
        if pid == sources_phase_id:
            if hits != 1:
                raise RuntimeError(
                    f"Post-check failed: {build_id} expected exactly once in Runner PBXSourcesBuildPhase ({sources_phase_id}), found {hits}"
                )
        elif hits != 0:
            raise RuntimeError(
                f"Post-check failed: {build_id} unexpectedly attached to non-Runner build phase ({pid})"
            )
    return pbx_text


def _prepare_ios_native_bridge_patches(root: pathlib.Path, script_dir: pathlib.Path) -> tuple[pathlib.Path, pathlib.Path, str]:
    src = script_dir / "native/ios/VoiceAudioBridge.swift"
    if not src.exists():
        raise RuntimeError(f"Missing iOS native bridge template: {src}")
    target_dir = root / "ios/Runner"
    if not target_dir.exists():
        raise RuntimeError(f"Missing iOS Runner directory: {target_dir}")
    app_delegate = target_dir / "AppDelegate.swift"
    app_delegate_text = _patch_ios_app_delegate(app_delegate)
    return src, app_delegate, app_delegate_text


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--android", action="store_true")
    parser.add_argument("--ios", action="store_true")
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path("."))
    args = parser.parse_args()
    script_dir = pathlib.Path(__file__).resolve().parent

    if not args.android and not args.ios:
        parser.error("specify --android and/or --ios")

    # Prepare and validate ALL selected platforms before performing ANY file write.
    file_writes: list[tuple[pathlib.Path, bytes]] = []
    remove_paths: list[pathlib.Path] = []
    expected_states: dict[pathlib.Path, tuple[bool, str | None]] = {}

    if args.android:
        manifest = args.root / "android/app/src/main/AndroidManifest.xml"
        gradle_kts = args.root / "android/app/build.gradle.kts"
        gradle_groovy = args.root / "android/app/build.gradle"
        settings_kts = args.root / "android/settings.gradle.kts"
        settings_groovy = args.root / "android/settings.gradle"

        if gradle_kts.exists():
            gradle_target = gradle_kts
            expected_states[gradle_target] = _snapshot_file_state(gradle_target)
            gradle_text = _patch_gradle_file(gradle_target, kts=True)
        elif gradle_groovy.exists():
            gradle_target = gradle_groovy
            expected_states[gradle_target] = _snapshot_file_state(gradle_target)
            gradle_text = _patch_gradle_file(gradle_target, kts=False)
        else:
            raise RuntimeError(f"Missing android/app/build.gradle(.kts) under {args.root}")

        if settings_kts.exists():
            settings_target = settings_kts
            expected_states[settings_target] = _snapshot_file_state(settings_target)
            settings_text = _patch_settings_gradle_file(settings_target, kts=True)
        elif settings_groovy.exists():
            settings_target = settings_groovy
            expected_states[settings_target] = _snapshot_file_state(settings_target)
            settings_text = _patch_settings_gradle_file(settings_target, kts=False)
        else:
            raise RuntimeError(f"Missing android/settings.gradle(.kts) under {args.root}")

        expected_states[manifest] = _snapshot_file_state(manifest)
        manifest_bytes = prepare_android_manifest_bytes(manifest)
        file_paths_xml = args.root / "android/app/src/main/res/xml/u30_update_file_paths.xml"
        file_paths_xml.parent.mkdir(parents=True, exist_ok=True)
        expected_states[file_paths_xml] = _snapshot_file_state(file_paths_xml)
        bridge_writes, bridge_removals, bridge_states = _prepare_android_native_bridges(args.root, script_dir)
        file_writes.extend(
            [
                (manifest, manifest_bytes),
                (file_paths_xml, ANDROID_UPDATE_FILE_PATHS_XML.encode("utf-8")),
                (gradle_target, gradle_text.encode("utf-8")),
                (settings_target, settings_text.encode("utf-8")),
                *bridge_writes,
            ]
        )
        remove_paths.extend(bridge_removals)
        expected_states.update(bridge_states)

    if args.ios:
        plist_path = args.root / "ios/Runner/Info.plist"
        expected_states[plist_path] = _snapshot_file_state(plist_path)
        plist_bytes = patch_ios_plist_data(plist_path)
        for p_cand in (args.root / "ios/Podfile", args.root / "ios/Runner.xcodeproj/project.pbxproj"):
            if p_cand.exists():
                expected_states[p_cand] = _snapshot_file_state(p_cand)
        ios_updates = _prepare_ios_deployment_patches(args.root)
        app_delegate_cand = args.root / "ios/Runner/AppDelegate.swift"
        expected_states[app_delegate_cand] = _snapshot_file_state(app_delegate_cand)
        ios_bridge_src, app_delegate_path, app_delegate_text = _prepare_ios_native_bridge_patches(args.root, script_dir)
        file_writes.append((plist_path, plist_bytes))
        for path, text in ios_updates:
            if path.name == "project.pbxproj":
                text = _patch_ios_pbxproj_bridge(text, path)
            file_writes.append((path, text.encode("utf-8")))
        ios_bridge_dst = args.root / "ios/Runner/VoiceAudioBridge.swift"
        expected_states[ios_bridge_dst] = _snapshot_file_state(ios_bridge_dst)
        file_writes.append((ios_bridge_dst, ios_bridge_src.read_bytes()))
        file_writes.append((app_delegate_path, app_delegate_text.encode("utf-8")))

    _apply_file_replacements(file_writes, remove_paths, expected_states)


if __name__ == "__main__":
    main()
