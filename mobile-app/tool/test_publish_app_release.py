#!/usr/bin/env python3
"""Unit tests for publish_app_release.py."""

from __future__ import annotations

import hashlib
import json
import pathlib
import plistlib
import sys
import tempfile
import unittest
import zipfile

TOOL_DIR = pathlib.Path(__file__).resolve().parent
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import ed25519_util as ed  # noqa: E402
import publish_app_release as pub  # noqa: E402


def _make_fake_ipa(path: pathlib.Path, version: str = "1.2.5", build: str = "8") -> None:
    info = {
        "CFBundleIdentifier": "io.u30air.app",
        "CFBundleDisplayName": "U30Air",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "MinimumOSVersion": "15.5",
        "NSCameraUsageDescription": "Scan QR codes",
    }
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr("Payload/Runner.app/Info.plist", plistlib.dumps(info))
        zf.writestr("Payload/Runner.app/Runner", b"fake-mach-o")


class PublishAppReleaseTest(unittest.TestCase):
    def test_parse_pubspec_version(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "pubspec.yaml"
            p.write_text("name: demo\nversion: 1.2.5+8\n", encoding="utf-8")
            self.assertEqual(pub.parse_pubspec_version(p), ("1.2.5", 8))

    def test_validate_base_url_enforces_https(self) -> None:
        self.assertEqual(
            pub.validate_base_url("https://updates.example.test/app-updates/"),
            "https://updates.example.test/app-updates",
        )
        with self.assertRaises(ValueError):
            pub.validate_base_url("http://updates.example.test/app-updates")
        self.assertEqual(
            pub.validate_base_url("http://127.0.0.1:8080/updates", allow_http=True),
            "http://127.0.0.1:8080/updates",
        )

    def test_build_release_bundle_generates_manifest_and_sidestore_source(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            apk64 = root / "u30air-v1.2.5-arm64-v8a.apk"
            apk32 = root / "u30air-v1.2.5-armeabi-v7a.apk"
            ipa = root / "u30air-v1.2.5-ios-unsigned.ipa"
            hap = root / "u30air-v1.2.5-ohos-signed.hap"
            icon = root / "icon.png"
            stage = root / "stage"

            apk64.write_bytes(b"apk-arm64-bytes")
            apk32.write_bytes(b"apk-arm32-bytes")
            _make_fake_ipa(ipa)
            hap.write_bytes(b"hap-ohos-bytes")
            icon.write_bytes(b"\x89PNG\r\n\x1a\n")

            manifest, source, files = pub.build_release_bundle(
                version="1.2.5",
                build_number=8,
                base_url="https://updates.example.test/app-updates/",
                release_notes="Line 1\nLine 2",
                min_supported_build=5,
                android_apks={"arm64-v8a": apk64, "armeabi-v7a": apk32},
                ios_ipa=ipa,
                ohos_hap=hap,
                icon_path=icon,
                stage_dir=stage,
                published_at="2026-12-22T14:00:00Z",
            )

            self.assertEqual(manifest["schemaVersion"], 1)
            self.assertEqual(manifest["version"], "1.2.5")
            self.assertEqual(manifest["buildNumber"], 8)
            self.assertEqual(manifest["minSupportedBuild"], 5)
            self.assertEqual(
                manifest["platforms"]["android"]["apks"]["arm64-v8a"]["sha256"],
                hashlib.sha256(b"apk-arm64-bytes").hexdigest(),
            )
            self.assertEqual(
                manifest["platforms"]["android"]["apks"]["armeabi-v7a"]["size"],
                len(b"apk-arm32-bytes"),
            )
            self.assertEqual(
                manifest["platforms"]["ios"]["sidestoreSourceUrl"],
                "https://updates.example.test/app-updates/source.json",
            )
            self.assertEqual(
                manifest["platforms"]["ohos"]["hap"]["url"],
                "https://updates.example.test/app-updates/u30air-v1.2.5-b8-ohos-signed.hap",
            )
            self.assertIsNotNone(source)
            self.assertTrue((stage / "manifest.json").is_file())
            self.assertTrue((stage / "source.json").is_file())
            self.assertIn("u30air-icon.png", files)

            loaded = json.loads((stage / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(loaded["releaseNotes"], "Line 1\nLine 2")

    def test_build_release_bundle_signs_manifest_with_ed25519(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            apk64 = root / "u30air-v1.2.8-arm64-v8a.apk"
            apk64.write_bytes(b"signed-apk-bytes")
            stage = root / "stage"
            seed = ed.generate_seed()
            pub_key = ed.derive_public_key(seed)
            manifest, _, _ = pub.build_release_bundle(
                version="1.2.8",
                build_number=11,
                base_url="https://updates.example.test/app-updates/",
                release_notes="Ed25519 签名验证",
                min_supported_build=1,
                android_apks={"arm64-v8a": apk64},
                ios_ipa=None,
                ohos_hap=None,
                icon_path=None,
                stage_dir=stage,
                published_at="2026-12-23T00:00:00Z",
                signing_seed=seed,
            )
            self.assertEqual(manifest["signature"]["alg"], "ed25519")
            loaded = json.loads((stage / "manifest.json").read_text(encoding="utf-8"))
            sig = bytes.fromhex(loaded["signature"]["sig"])
            self.assertTrue(ed.verify(pub_key, ed.canonical_manifest_bytes(loaded), sig))
            loaded["releaseNotes"] = "篡改"
            self.assertFalse(ed.verify(pub_key, ed.canonical_manifest_bytes(loaded), sig))

    def test_select_stale_release_files_keeps_recent_and_protected(self) -> None:
        remote = [
            "manifest.json",
            "source.json",
            "u30air-icon.png",
            "u30air-v1.2.2-b5-arm64-v8a.apk",
            "u30air-v1.2.2-b5-ios-unsigned.ipa",
            "u30air-v1.2.3-b6-arm64-v8a.apk",
            "u30air-v1.2.4-b7-arm64-v8a.apk",
            "u30air-v1.2.5-b8-arm64-v8a.apk",
            "u30air-v1.2.5-b8-ohos-signed.hap",
            "custom-note.txt",
        ]
        stale = pub.select_stale_release_files(
            remote,
            keep_releases=3,
            protected_names={"u30air-v1.2.2-b5-ios-unsigned.ipa"},
        )
        self.assertEqual(stale, ["u30air-v1.2.2-b5-arm64-v8a.apk"])

    def test_decode_ohos_api_version(self) -> None:
        self.assertEqual(pub.decode_ohos_api_version(50005017), "5.0.5(17)")
        self.assertEqual(pub.decode_ohos_api_version(260000026), "26.0.0")
        self.assertEqual(pub.decode_ohos_api_version("5.0.5(17)"), "5.0.5(17)")

    def test_parse_hap_metadata_and_enterprise_manifest_and_html(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            hap = pathlib.Path(tmp) / "entry-signed.hap"
            mod_json = {
                "app": {
                    "bundleName": "com.example.demo",
                    "bundleType": "app",
                    "versionCode": 11,
                    "versionName": "1.2.8",
                    "minAPIVersion": 50005017,
                    "targetAPIVersion": 260000026,
                },
                "module": {
                    "name": "entry",
                    "type": "entry",
                    "deviceTypes": ["phone"],
                },
            }
            with zipfile.ZipFile(hap, "w") as zf:
                zf.writestr("module.json", json.dumps(mod_json))

            meta = pub.parse_hap_metadata(hap)
            self.assertEqual(meta["bundleName"], "com.example.demo")
            self.assertEqual(meta["versionCode"], 11)
            self.assertEqual(meta["minAPIVersion"], "5.0.5(17)")
            self.assertEqual(meta["targetAPIVersion"], "26.0.0")
            self.assertEqual(meta["modules"][0]["deviceTypes"], ["phone"])

            digest = "a" * 64
            ent = pub.build_ohos_enterprise_manifest_dict(
                hap_meta=meta,
                base_url="https://updates.example.test:8443/app-updates/",
                hap_filename="u30air-v1.2.8-b11-ohos-signed.hap",
                hap_sha256=digest,
            )
            self.assertEqual(ent["app"]["deployDomain"], "updates.example.test")
            self.assertEqual(
                ent["app"]["icons"]["normal"],
                "https://updates.example.test:8443/app-updates/u30air-icon.png",
            )
            self.assertEqual(
                ent["app"]["modules"][0]["packageUrl"],
                "https://updates.example.test:8443/app-updates/u30air-v1.2.8-b11-ohos-signed.hap",
            )
            self.assertEqual(ent["app"]["modules"][0]["packageHash"], digest)

            page = pub.build_ohos_install_html(
                app_name="U30Air",
                version="1.2.8",
                build_number=11,
                hap_size_bytes=28_000_000,
                hap_sha256=digest,
                release_notes="修复问题\n<script>alert(1)</script>",
                published_at="2026-12-23T00:00:00Z",
                icon_url="https://updates.example.test/app-updates/u30air-icon.png",
                enterprise_manifest_url="https://updates.example.test/app-updates/ohos-manifest.json5",
                hap_url="https://updates.example.test/app-updates/u30air-v1.2.8-b11-ohos-signed.hap",
            )
            self.assertIn(
                "store://enterprise/manifest?url=https%3A%2F%2Fupdates.example.test%2Fapp-updates%2Fohos-manifest.json5",
                page,
            )
            self.assertNotIn("<script>alert(1)</script>", page)
            self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", page)


if __name__ == "__main__":
    unittest.main()
