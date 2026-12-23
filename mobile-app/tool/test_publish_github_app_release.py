#!/usr/bin/env python3
"""Unit tests for publish_github_app_release.py."""

from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest

TOOL_DIR = pathlib.Path(__file__).resolve().parent
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import publish_github_app_release as ghr  # noqa: E402


class PublishGithubAppReleaseTest(unittest.TestCase):
    def test_collects_only_apk_and_unsigned_ohos_ios(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = pathlib.Path(tmp)
            for name in (
                "u30air-v1.2.9-arm64-v8a.apk",
                "u30air-v1.2.9-armeabi-v7a.apk",
                "u30air-v1.2.9-x86_64.apk",
                "u30air-v1.2.9-ohos-unsigned.hap",
                "u30air-v1.2.9-ohos-signed.hap",  # must be ignored!
                "u30air-v1.2.9-ios-unsigned.ipa",
            ):
                (dist / name).write_bytes(b"data-" + name.encode("utf-8"))

            assets = ghr.collect_public_app_assets(dist, "1.2.9")
            names = [p.name for p in assets]
            self.assertIn("u30air-v1.2.9-arm64-v8a.apk", names)
            self.assertIn("u30air-v1.2.9-ohos-unsigned.hap", names)
            self.assertIn("u30air-v1.2.9-ios-unsigned.ipa", names)
            self.assertNotIn("u30air-v1.2.9-ohos-signed.hap", names)

            sums = ghr.write_checksums_file(assets, dist / "SHA256SUMS-app-v1.2.9.txt")
            body = ghr.build_app_release_body("1.2.9", "- 优化 VPN 顶栏", [*assets, sums])
            self.assertIn("仅 Android 提供可直接安装的 APK", body)
            self.assertIn("未签名", body)
            self.assertIn("ohos-unsigned.hap", body)
            self.assertIn("ios-unsigned.ipa", body)
            self.assertNotIn("ohos-signed.hap", body)

    def test_missing_unsigned_hap_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = pathlib.Path(tmp)
            (dist / "u30air-v1.2.9-arm64-v8a.apk").write_bytes(b"apk")
            (dist / "u30air-v1.2.9-ios-unsigned.ipa").write_bytes(b"ipa")
            with self.assertRaises(FileNotFoundError):
                ghr.collect_public_app_assets(dist, "1.2.9")


if __name__ == "__main__":
    unittest.main()
