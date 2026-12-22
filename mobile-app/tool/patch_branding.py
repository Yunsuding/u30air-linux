#!/usr/bin/env python3
"""Apply U30Air branding to generated scaffolds, without editing the source assets."""
from __future__ import annotations

import argparse
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zlib

try:
    from PIL import Image
except ImportError:
    Image = None

SIPS = "/usr/bin/sips"
ANDROID = "{http://schemas.android.com/apk/res/android}"
ET.register_namespace("android", ANDROID[1:-1])
NAME = "U30Air"
BACKGROUND = "#0B1220"


def required(path: Path) -> bytes:
    if not path.is_file():
        raise RuntimeError(f"Missing required file: {path}")
    return path.read_bytes()


def version(root: Path) -> tuple[str, int]:
    text = required(root / "pubspec.yaml").decode("utf-8")
    fields = re.findall(r"^version[ \t]*:(.*)$", text, re.M)
    match = len(fields) == 1 and re.fullmatch(
        r"\s*([0-9]+)\.([0-9]+)\.([0-9]+)\+([0-9]+)(?:\s+#.*)?\s*", fields[0]
    )
    if not match:
        raise RuntimeError("Expected one version: X.Y.Z+N in pubspec.yaml")
    major, minor, patch, build = map(int, match.groups())
    return ".".join(match.groups()[:3]), major * 1000000 + minor * 10000 + patch * 100 + build


def check_png(data: bytes, size: tuple[int, int], alpha: bool, label: Path) -> None:
    # sips-only hosts still need to reject alpha, including RGB with a tRNS chunk.
    if (not data.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR") or len(data) < 33
            or struct.unpack_from(">II", data, 16) != size
            or data[25] != (6 if alpha else 2)):
        raise RuntimeError(f"Expected {size} {'RGBA' if alpha else 'RGB without alpha'} PNG: {label}")
    pos = 8
    pixels = False
    while pos + 12 <= len(data):
        length, kind = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + length
        if end + 4 > len(data) or zlib.crc32(data[pos+4:end]) != struct.unpack_from(">I", data, end)[0]:
            break
        if kind == b"tRNS":
            raise RuntimeError(f"Unexpected PNG transparency: {label}")
        if kind == b"IDAT":
            pixels = True
        if kind == b"IEND" and pixels and length == 0:
            return
        pos = end + 4
    raise RuntimeError(f"Invalid PNG: {label}")


class Icon:
    def __init__(self, path: Path, *, alpha: bool = False):
        data = required(path)
        check_png(data, (1024, 1024), alpha, path)
        self.path = path
        self.alpha = alpha
        self.cache = {}
        if Image is None:
            if alpha:
                raise RuntimeError("Android RGBA foreground validation requires Pillow")
            if not shutil.which(SIPS):
                raise RuntimeError("PNG resizing requires Pillow or macOS /usr/bin/sips")
            return
        with Image.open(io.BytesIO(data)) as src:
            self.image = src.convert("RGBA" if alpha else "RGB")
        if alpha and any(self.image.getpixel((x, y))[3] != 0
                         for x in (0, 1023) for y in (0, 1023)):
            raise RuntimeError(f"Foreground must have four transparent corners: {path}")

    def resize(self, width: int, height: int) -> bytes:
        size = width, height
        if size not in self.cache:
            if Image is not None:
                out = io.BytesIO()
                self.image.resize(size, getattr(Image, "Resampling", Image).LANCZOS).save(out, "PNG")
                data = out.getvalue()
            else:
                with tempfile.TemporaryDirectory() as temp:
                    dst = Path(temp) / "icon.png"
                    subprocess.run([SIPS, "-z", str(height), str(width), "--setProperty",
                                    "format", "png", str(self.path), "--out", str(dst)],
                                   check=True, stdout=subprocess.DEVNULL)
                    data = required(dst)
            check_png(data, size, self.alpha, self.path)
            self.cache[size] = data
        return self.cache[size]


def android(root: Path, icon: Icon, writes: dict) -> None:
    main = root / "android/app/src/main"
    res = main / "res"
    if not res.is_dir():
        raise RuntimeError(f"Missing Android resources: {res}")
    manifest = main / "AndroidManifest.xml"
    tree = ET.fromstring(required(manifest), parser=ET.XMLParser(
        target=ET.TreeBuilder(insert_comments=True)))
    app = tree.find("application")
    if app is None:
        raise RuntimeError(f"Missing <application> in {manifest}")
    app.set(ANDROID + "label", NAME)
    app.set(ANDROID + "icon", "@mipmap/ic_launcher")
    app.set(ANDROID + "roundIcon", "@mipmap/ic_launcher_round")
    writes[manifest] = ET.tostring(tree, encoding="utf-8", xml_declaration=True)

    foreground = Icon(root / "assets/branding/u30air_icon_foreground_1024.png", alpha=True)
    writes[res / "values/ic_launcher_background.xml"] = (
        f'<resources>\n    <color name="ic_launcher_background">{BACKGROUND}</color>\n</resources>\n'
    ).encode()
    adaptive = b"""<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_launcher_background" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
</adaptive-icon>
"""
    for name in ("ic_launcher", "ic_launcher_round"):
        writes[res / f"mipmap-anydpi-v26/{name}.xml"] = adaptive
    for density, legacy, layer in (
        ("mdpi", 48, 108), ("hdpi", 72, 162), ("xhdpi", 96, 216),
        ("xxhdpi", 144, 324), ("xxxhdpi", 192, 432),
    ):
        folder = res / f"mipmap-{density}"
        writes[folder / "ic_launcher_foreground.png"] = foreground.resize(layer, layer)
        writes[folder / "ic_launcher.png"] = writes[folder / "ic_launcher_round.png"] = (
            icon.resize(legacy, legacy)
        )


def ios(root: Path, icon: Icon, writes: dict) -> None:
    runner = root / "ios/Runner"
    plist = runner / "Info.plist"
    info = plistlib.loads(required(plist))
    info.update(CFBundleDisplayName=NAME, CFBundleName=NAME)
    writes[plist] = plistlib.dumps(info)
    folder = runner / "Assets.xcassets/AppIcon.appiconset"
    images = json.loads(required(folder / "Contents.json")).get("images")
    if not isinstance(images, list):
        raise RuntimeError("Missing AppIcon images array")
    sizes = {}
    for item in images:
        if not all(item.get(k) for k in ("filename", "size", "scale")):
            continue
        name = item["filename"]
        dims = re.fullmatch(r"(\d+(?:\.\d+)?)x(\d+(?:\.\d+)?)", item["size"])
        scale = re.fullmatch(r"(\d+(?:\.\d+)?)x", item["scale"])
        if not re.fullmatch(r"[^/\\:]+\.png", name, re.I) or not dims or not scale:
            raise RuntimeError(f"Invalid AppIcon entry: {name}")
        size = tuple(round(float(v) * float(scale[1])) for v in dims.groups())
        if min(size) < 1 or max(size) > 1024 or sizes.setdefault(name, size) != size:
            raise RuntimeError(f"Invalid or conflicting AppIcon dimensions: {name}")
    if not sizes:
        raise RuntimeError("No named icons with size and scale in Contents.json")
    for name, size in sizes.items():
        writes[folder / name] = icon.resize(*size)


def patch_versions(text: str, name: str, code: int) -> str:
    # Tokenize strings and comments first so examples and commented-out keys stay intact.
    tokens = re.finditer(
        r"""//[^\r\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\w+|[^\s]""",
        text,
    )
    parts = [m for m in tokens if not m[0].startswith(("//", "/*"))]
    replacements = []
    for key, value in (("versionName", name), ("versionCode", str(code))):
        matches = [parts[i + 2] for i, m in enumerate(parts[:-3])
                   if m[0] in (key, f'"{key}"', f"'{key}'") and parts[i + 1][0] == ":"
                   and parts[i + 3][0] in (",", "}")]
        if len(matches) != 1:
            raise RuntimeError(f"Expected exactly one {key} in app.json5")
        field = matches[0]
        if key == "versionName":
            quote = field[0][0]
            if quote not in ("'", '"'):
                raise RuntimeError("Expected string versionName")
            value = quote + value + quote
        elif not field[0].isdigit():
            raise RuntimeError("Expected numeric versionCode")
        replacements.append((field.start(), field.end(), value))
    for start, end, value in sorted(replacements, reverse=True):
        text = text[:start] + value + text[end:]
    return text


def ohos(root: Path, icon: Icon, release: tuple[str, int], writes: dict) -> None:
    scope = root / "AppScope"
    resources = root / "entry/src/main/resources"
    app = scope / "app.json5"
    writes[app] = patch_versions(required(app).decode("utf-8"), *release).encode()
    for path in (scope / "resources/base/media/app_icon.png", resources / "base/media/icon.png"):
        required(path)
        writes[path] = icon.resize(192, 192)

    def resource(folder: Path, kind: str, key: str, value: str) -> None:
        path = folder / f"element/{kind}.json"
        data = json.loads(required(path))
        entries = [item for item in data.get(kind, []) if item.get("name") == key]
        if len(entries) != 1:
            raise RuntimeError(f"Expected one {key} in {path}")
        entries[0]["value"] = value
        writes[path] = (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode()

    resource(scope / "resources/base", "string", "app_name", NAME)
    for locale in ("base", "en_US", "zh_CN"):
        resource(resources / locale, "string", "EntryAbility_label", NAME)
    resource(resources / "base", "color", "start_window_background", BACKGROUND)


def main(argv=None) -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--android", action="store_true")
    parser.add_argument("--ios", action="store_true")
    parser.add_argument("--ohos", action="store_true")
    parser.add_argument("--root", type=Path, default=Path("."))
    parser.add_argument("--ohos-root", type=Path)
    args = parser.parse_args(argv)
    if not (args.android or args.ios or args.ohos):
        parser.error("specify at least one of --android, --ios, --ohos")
    if args.ohos and args.ohos_root is None:
        parser.error("--ohos requires --ohos-root")

    try:
        release = version(args.root)
        icon = Icon(args.root / "assets/branding/u30air_icon_1024.png")
        writes = {}
        if args.android:
            android(args.root, icon, writes)
        if args.ios:
            ios(args.root, icon, writes)
        if args.ohos:
            ohos(args.ohos_root, icon, release, writes)
        # Stage every platform before the first replacement. Each rename stays on one volume.
        staged = {}
        try:
            for target, data in writes.items():
                if target.is_file() and target.read_bytes() == data:
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tmp:
                    staged[target] = Path(tmp.name)
                    tmp.write(data)
            for target, path in staged.items():
                os.replace(path, target)
        finally:
            for path in staged.values():
                path.unlink(missing_ok=True)
    except (OSError, ValueError, TypeError, AttributeError, ET.ParseError,
            plistlib.InvalidFileException, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"Cannot apply branding: {exc}") from exc


if __name__ == "__main__":
    main()
