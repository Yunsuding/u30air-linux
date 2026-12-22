#!/usr/bin/env python3
"""Unit tests for release_all.py."""

from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest

TOOL_DIR = pathlib.Path(__file__).resolve().parent
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import release_all as ra  # noqa: E402


class ReleaseAllTest(unittest.TestCase):
    def test_parse_platforms_dedups_and_validates(self) -> None:
        self.assertEqual(ra.parse_platforms("android, ohos, android"), ["android", "ohos"])
        with self.assertRaises(ValueError):
            ra.parse_platforms("android,windows")

    def test_update_app_version_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            app_root = pathlib.Path(tmp)
            cfg_dir = app_root / "lib" / "core" / "config"
            cfg_dir.mkdir(parents=True)
            pubspec = app_root / "pubspec.yaml"
            info = cfg_dir / "app_build_info.dart"
            pubspec.write_text("name: u30air_app\nversion: 1.2.5+8\n", encoding="utf-8")
            info.write_text(
                "class AppBuildInfo {\n"
                "  static const String version = '1.2.5';\n"
                "  static const int buildNumber = 8;\n"
                "}\n",
                encoding="utf-8",
            )
            ra.update_app_version_files(app_root, "1.2.6", 9)
            self.assertIn("version: 1.2.6+9", pubspec.read_text(encoding="utf-8"))
            updated_info = info.read_text(encoding="utf-8")
            self.assertIn("version = '1.2.6';", updated_info)
            self.assertIn("buildNumber = 9;", updated_info)


    def test_remote_path_expr_expands_tilde(self) -> None:
        self.assertEqual(ra._remote_path_expr("~"), '"$HOME"')
        self.assertEqual(
            ra._remote_path_expr("~/u30air-ios-build/mobile-app"),
            '"$HOME/"u30air-ios-build/mobile-app',
        )
        self.assertEqual(ra._remote_path_expr("/opt/build dir"), "'/opt/build dir'")


if __name__ == "__main__":
    unittest.main()
