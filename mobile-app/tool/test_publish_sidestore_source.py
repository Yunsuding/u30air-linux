import json
import pathlib
import plistlib
import tempfile
import unittest
import zipfile

from publish_sidestore_source import (
    build_source_json,
    parse_ipa_metadata,
)


def _make_ipa(path: pathlib.Path, info: dict) -> pathlib.Path:
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr("Payload/Runner.app/Info.plist", plistlib.dumps(info))
        zf.writestr("Payload/Runner.app/Runner", b"fake-mach-o")
    return path


class PublishSideStoreSourceTests(unittest.TestCase):
    def test_parse_ipa_metadata_extracts_fields_and_privacy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ipa = _make_ipa(
                pathlib.Path(tmp) / "app.ipa",
                {
                    "CFBundleIdentifier": "io.example.testApp",
                    "CFBundleDisplayName": "TestApp",
                    "CFBundleShortVersionString": "1.2.1",
                    "CFBundleVersion": "4",
                    "MinimumOSVersion": "15.5",
                    "NSCameraUsageDescription": "Scan QR",
                    "NSMicrophoneUsageDescription": "Voice call",
                    "NSOtherEmptyUsageDescription": "   ",
                },
            )
            meta = parse_ipa_metadata(ipa)
            self.assertEqual(meta["bundleIdentifier"], "io.example.testApp")
            self.assertEqual(meta["name"], "TestApp")
            self.assertEqual(meta["version"], "1.2.1")
            self.assertEqual(meta["buildVersion"], "4")
            self.assertEqual(meta["minOSVersion"], "15.5")
            self.assertEqual(meta["size"], ipa.stat().st_size)
            self.assertEqual(len(meta["sha256"]), 64)
            self.assertEqual(
                meta["privacy"],
                {
                    "NSCameraUsageDescription": "Scan QR",
                    "NSMicrophoneUsageDescription": "Voice call",
                },
            )

    def test_parse_ipa_metadata_rejects_missing_plist(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad = pathlib.Path(tmp) / "bad.ipa"
            with zipfile.ZipFile(bad, "w") as zf:
                zf.writestr("Payload/Runner.app/Runner", b"x")
            with self.assertRaises(ValueError):
                parse_ipa_metadata(bad)

    def test_build_source_json_prepends_dedups_and_caps_versions(self) -> None:
        base_meta = {
            "name": "U30Air",
            "bundleIdentifier": "io.u30air.u30airApp",
            "version": "1.2.1",
            "buildVersion": "4",
            "minOSVersion": "15.5",
            "size": 12345,
            "sha256": "a" * 64,
            "privacy": {"NSMicrophoneUsageDescription": "Calls"},
        }
        existing = {
            "apps": [
                {
                    "bundleIdentifier": "io.u30air.u30airApp",
                    "versions": [
                        {"version": "1.2.1", "buildVersion": "4", "downloadURL": "https://src.example/old.ipa"},
                        {"version": "1.2.0", "buildVersion": "3", "downloadURL": "https://src.example/v1.2.0.ipa"},
                        {"version": "1.1.0", "buildVersion": "2", "downloadURL": "https://src.example/v1.1.0.ipa"},
                    ],
                }
            ]
        }
        src = build_source_json(
            meta=base_meta,
            base_url="https://src.example/secret/",
            ipa_filename="u30air-v1.2.1-b4.ipa",
            icon_filename="u30air-icon.png",
            release_notes="First-screen dialer & recording",
            existing_source=existing,
            release_date="2026-12-22T01:00:00Z",
            max_versions=2,
        )
        # Ensure strict JSON serializability.
        parsed = json.loads(json.dumps(src))
        app = parsed["apps"][0]
        self.assertEqual(app["version"], "1.2.1")
        self.assertEqual(app["downloadURL"], "https://src.example/secret/u30air-v1.2.1-b4.ipa")
        self.assertEqual(app["size"], 12345)
        self.assertEqual(len(app["versions"]), 2)
        self.assertEqual(app["versions"][0]["version"], "1.2.1")
        self.assertEqual(app["versions"][0]["buildVersion"], "4")
        self.assertEqual(app["versions"][1]["version"], "1.2.0")
        self.assertEqual(app["iconURL"], "https://src.example/secret/u30air-icon.png")
        self.assertEqual(app["appPermissions"]["privacy"], {"NSMicrophoneUsageDescription": "Calls"})

    def test_build_source_json_rejects_invalid_scheme(self) -> None:
        with self.assertRaises(ValueError):
            build_source_json(
                meta={
                    "name": "A",
                    "bundleIdentifier": "io.a",
                    "version": "1.0",
                    "buildVersion": "1",
                    "minOSVersion": "15.0",
                    "size": 1,
                    "privacy": {},
                },
                base_url="ftp://bad.example",
                ipa_filename="a.ipa",
                icon_filename="i.png",
                release_notes="",
            )


if __name__ == "__main__":
    unittest.main()
