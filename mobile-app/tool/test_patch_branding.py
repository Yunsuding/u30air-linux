import json
from pathlib import Path
import plistlib
import shutil
import struct
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

if __package__:
    from . import patch_branding as branding
else:
    import patch_branding as branding


class BrandingTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.pubspec = self.root / "pubspec.yaml"
        self.pubspec.write_text("version: 1.2.0+3\n")
        self.assets = self.root / "assets/branding"
        shutil.copytree(Path(__file__).resolve().parents[1] / "assets/branding", self.assets)
        self.master = self.assets / "u30air_icon_1024.png"
        self.layer = self.assets / "u30air_icon_foreground_1024.png"
        self.android = self.root / "android/app/src/main"
        self.res = self.android / "res"
        self.res.mkdir(parents=True)
        self.manifest = self.android / "AndroidManifest.xml"
        self.manifest.write_text(
            '<manifest xmlns:android="http://schemas.android.com/apk/res/android">'
            '<application android:label="old" android:allowBackup="false">'
            '<activity android:name=".MainActivity"/></application></manifest>'
        )
        runner = self.root / "ios/Runner"
        self.catalog = runner / "Assets.xcassets/AppIcon.appiconset"
        self.catalog.mkdir(parents=True)
        self.plist = runner / "Info.plist"
        self.plist.write_bytes(plistlib.dumps({"NSCameraUsageDescription": "keep"}))
        self.contents = self.catalog / "Contents.json"
        ipad = dict(filename="tablet.png", size="83.5x83.5", scale="2x")
        self.contents.write_text(json.dumps({"images": [
            ipad, ipad, dict(filename="phone.png", size="60x60", scale="3x"),
            dict(size="20x20", scale="2x"),
        ]}))
        self.ohos = self.root / "ohos"
        self.scope = self.ohos / "AppScope"
        base = self.scope / "resources/base"
        entry = self.ohos / "entry/src/main/resources"
        self.icons = [base / "media/app_icon.png", entry / "base/media/icon.png"]
        for path in self.icons:
            path.parent.mkdir(parents=True)
            path.write_bytes(b"old")
        self.app = self.scope / "app.json5"
        self.app.write_text(
            """{app: { // versionCode: 42
  versionName: '0.0.1', /* "versionName": "unchanged" */
  "versionCode" : 1, description: "versionCode: 123",
}}""")
        self.resources = [(base, "string", "app_name", "U30Air"),
                          (entry / "base", "color", "start_window_background", "#0B1220")]
        for locale in ("base", "en_US", "zh_CN"):
            self.resources.append((entry / locale, "string", "EntryAbility_label", "U30Air"))
        for folder, kind, key, _ in self.resources:
            target = folder / f"element/{kind}.json"
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(json.dumps({kind: [
                dict(name="other", value="keep"), dict(name=key, value="old"),
            ]}))

    def patch(self, *flags):
        branding.main(["--root", str(self.root), "--ohos-root", str(self.ohos), *flags])

    def snapshot(self):
        return {p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()}

    def twice(self, *flags):
        self.patch(*flags)
        first = self.snapshot()
        self.patch(*flags)
        self.assertEqual(first, self.snapshot())

    def png(self, path, side, color=2):
        data = path.read_bytes()
        self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(struct.unpack_from(">II", data, 16), (side, side))
        self.assertEqual(data[25], color)

    @unittest.skipIf(branding.Image is None, "Android requires Pillow")
    def test_android(self):
        self.twice("--android")
        ns = branding.ANDROID
        app = ET.parse(self.manifest).find("application")
        self.assertEqual(app.get(ns + "label"), "U30Air")
        self.assertEqual(app.get(ns + "icon"), "@mipmap/ic_launcher")
        self.assertEqual(app.get(ns + "roundIcon"), "@mipmap/ic_launcher_round")
        self.assertEqual(app.get(ns + "allowBackup"), "false")
        self.assertEqual(app.find("activity").get(ns + "name"), ".MainActivity")
        color = ET.parse(self.res / "values/ic_launcher_background.xml").find("color")
        self.assertEqual((color.get("name"), color.text), ("ic_launcher_background", "#0B1220"))
        for name in ("ic_launcher", "ic_launcher_round"):
            xml = ET.parse(self.res / f"mipmap-anydpi-v26/{name}.xml")
            for tag, value in (("background", "@color/ic_launcher_background"),
                               ("foreground", "@mipmap/ic_launcher_foreground")):
                self.assertEqual(xml.find(tag).get(ns + "drawable"), value)
        for density, scale in zip(("mdpi", "hdpi", "xhdpi", "xxhdpi", "xxxhdpi"), (1, 1.5, 2, 3, 4)):
            folder = self.res / f"mipmap-{density}"
            self.png(folder / "ic_launcher.png", 48 * scale)
            self.png(folder / "ic_launcher_round.png", 48 * scale)
            foreground = folder / "ic_launcher_foreground.png"
            self.png(foreground, 108 * scale, 6)
            with branding.Image.open(foreground) as image:
                self.assertEqual(image.getpixel((0, 0))[3], 0)

    def test_ios(self):
        self.layer.unlink()
        self.twice("--ios")
        self.png(self.catalog / "tablet.png", 167)
        self.png(self.catalog / "phone.png", 180)
        self.assertEqual(plistlib.loads(self.plist.read_bytes()), {
            "CFBundleDisplayName": "U30Air", "CFBundleName": "U30Air",
            "NSCameraUsageDescription": "keep",
        })

    def test_ios_sips_only(self):
        self.contents.write_text(json.dumps({"images": [
            dict(filename="store.png", size="1024x1024", scale="1x"),
        ]}))

        def sips(args, **kwargs):
            self.assertEqual(args, ["/usr/bin/sips", "-z", "1024", "1024", "--setProperty",
                                    "format", "png", str(self.master), "--out", args[-1]])
            shutil.copyfile(self.master, args[-1])

        with mock.patch.object(branding, "Image", None), \
                mock.patch.object(branding.shutil, "which", return_value=branding.SIPS), \
                mock.patch.object(branding.subprocess, "run", side_effect=sips) as command:
            self.patch("--ios")
            command.assert_called_once()
        self.png(self.catalog / "store.png", 1024)

    def test_missing_resizer(self):
        with mock.patch.object(branding, "Image", None), \
                mock.patch.object(branding.shutil, "which", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "Pillow or macOS"):
                self.patch("--ios")

    def test_ohos(self):
        previous = self.app.read_text()
        self.twice("--ohos")
        for path in self.icons:
            self.png(path, 192)
        self.assertEqual(self.app.read_text(), previous.replace("'0.0.1'", "'1.2.0'")
                         .replace('"versionCode" : 1,', '"versionCode" : 1020003,'))
        for folder, kind, key, value in self.resources:
            data = json.loads((folder / f"element/{kind}.json").read_bytes())
            self.assertEqual(data[kind], [dict(name="other", value="keep"), dict(name=key, value=value)])

    def test_alpha_master(self):
        shutil.copyfile(self.layer, self.master)
        with self.assertRaisesRegex(RuntimeError, "RGB without alpha"):
            self.patch("--ios")

    @unittest.skipIf(branding.Image is None, "Android requires Pillow")
    def test_opaque_corner(self):
        with branding.Image.open(self.layer) as image:
            image.putpixel((1023, 0), (0, 0, 0, 255))
            image.save(self.layer)
        with self.assertRaisesRegex(RuntimeError, "transparent corners"):
            self.patch("--android")

    def test_missing_targets_no_partial_writes(self):
        for target, flags in ((self.manifest, ["--android"]), (self.contents, ["--ios"]),
                              (self.icons[-1], ["--ios", "--ohos"])):
            with self.subTest(target=target):
                original = target.read_bytes()
                target.unlink()
                before = self.snapshot()
                with self.assertRaisesRegex(RuntimeError, "Missing required file"):
                    self.patch(*flags)
                self.assertEqual(before, self.snapshot())
                target.write_bytes(original)

    def test_invalid_version(self):
        for text in ("", "version: 1.2.0", "version: 1.2.0+3oops"):
            self.pubspec.write_text(text)
            with self.assertRaisesRegex(RuntimeError, "version"):
                self.patch("--ios")


if __name__ == "__main__":
    unittest.main()
