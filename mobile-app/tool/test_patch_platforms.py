from pathlib import Path
import plistlib
import tempfile
import unittest
import xml.etree.ElementTree as ET

if __package__:
    from . import patch_platforms as platforms
else:
    import patch_platforms as platforms

A = "{http://schemas.android.com/apk/res/android}"


class DeepLinkOwnershipTest(unittest.TestCase):
    """u30air:// is routed by the app; Flutter must not push it as a second route."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_android_disables_flutter_deep_linking_once(self):
        manifest = self.root / "AndroidManifest.xml"
        manifest.write_text(
            '<manifest xmlns:android="http://schemas.android.com/apk/res/android"><application>'
            '<activity android:name=".MainActivity">'
            '<meta-data android:name="flutter_deeplinking_enabled" android:value="true"/>'
            "</activity></application></manifest>",
            encoding="utf-8",
        )
        for _ in range(2):
            platforms.patch_android(manifest)
        activity = ET.parse(manifest).getroot().find("application/activity")
        metas = [m for m in activity.findall("meta-data")
                 if m.get(f"{A}name") == "flutter_deeplinking_enabled"]
        self.assertEqual([m.get(f"{A}value") for m in metas], ["false"])
        schemes = [d.get(f"{A}scheme") for d in activity.iter("data")]
        self.assertEqual(schemes, ["u30air"])

    def test_ios_disables_flutter_deep_linking_and_keeps_scheme(self):
        plist = self.root / "Info.plist"
        plist.write_bytes(plistlib.dumps({}))
        data = plistlib.loads(platforms.patch_ios_plist_data(plist))
        self.assertIs(data["FlutterDeepLinkingEnabled"], False)
        self.assertEqual(data["CFBundleURLTypes"][0]["CFBundleURLSchemes"], ["u30air"])


if __name__ == "__main__":
    unittest.main()
