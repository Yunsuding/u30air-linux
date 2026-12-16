#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Run offline syntax, inline JS, runtime manifest SHA256, and hygiene checks
without requiring a connected U30 Air device or network access.
"""

import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
os.environ.setdefault("PYTHONUTF8", "1")
os.environ.setdefault("PYTHONIOENCODING", "utf-8")


class InlineScriptExtractor(HTMLParser):
    def __init__(self):
        super().__init__()
        self.inside = False
        self.parts = []
        self.inline_events = []

    def handle_starttag(self, tag, attrs):
        attr_map = dict(attrs)
        if tag == "script":
            self.inside = not attr_map.get("src")
        for k, _ in attrs:
            if k and k.lower().startswith("on"):
                self.inline_events.append(f"<{tag} {k}=...>")

    def handle_endtag(self, tag):
        if tag == "script":
            self.inside = False

    def handle_data(self, data):
        if self.inside:
            self.parts.append(data)


_INLINE_HTML_EVENT_RE = re.compile(
    r"<[a-zA-Z][^>`]*\bon(?:click|dblclick|change|input|keydown|keyup|keypress|submit|focus|blur|dragover|dragleave|drop)\s*=",
    re.I,
)


def verify_python_syntax():
    py_targets = [
        *ROOT.glob("*.py"),
        *ROOT.glob("scripts/*.py"),
        *ROOT.glob("standalone/*.py"),
        ROOT / "u30air-webui" / "server.py",
        *(ROOT / "u30air-webui" / "modules").glob("*.py"),
        ROOT / "u30air-webui" / "bin" / "mu300-mihomo",
        ROOT / "standalone" / "device-runtime" / "opt-mu300" / "bin" / "mu300-euicc",
        ROOT / "standalone" / "device-runtime" / "opt-mu300" / "bin" / "mu300-vowifi",
        *(ROOT / "standalone" / "device-runtime" / "opt-mu300" / "lib" / "vowifi").glob("*.py"),
    ]
    checked = 0
    for path in py_targets:
        if path.exists():
            compile(path.read_bytes(), str(path), "exec")
            checked += 1
    print(f"[OK] Python syntax verified ({checked} files).")


def verify_webui_inline_js():
    app_js = ROOT / "u30air-webui" / "web" / "app.js"
    jsqr_js = ROOT / "u30air-webui" / "web" / "jsqr.min.js"
    app_css = ROOT / "u30air-webui" / "web" / "app.css"
    if not (app_css.exists() and app_css.stat().st_size > 10000):
        raise RuntimeError("Missing or empty precompiled app.css")
    if not (jsqr_js.exists() and jsqr_js.stat().st_size > 50000):
        raise RuntimeError("Missing offline jsqr.min.js")
    subprocess.run(["node", "--check", str(app_js)], check=True)
    subprocess.run(["node", "--check", str(jsqr_js)], check=True)
    js_files_to_scan = [app_js]
    for mod_js in sorted((ROOT / "u30air-webui" / "web" / "modules").glob("*.js")):
        subprocess.run(["node", "--input-type=module", "--check"], input=mod_js.read_bytes(), check=True)
        js_files_to_scan.append(mod_js)
    for jf in js_files_to_scan:
        m_ev = _INLINE_HTML_EVENT_RE.search(jf.read_text(encoding="utf-8"))
        if m_ev:
            raise RuntimeError(f"CSP violation: inline HTML event handler in {jf.relative_to(ROOT)}: {m_ev.group(0)}")
    index_html = ROOT / "u30air-webui" / "web" / "index.html"
    html_text = index_html.read_text(encoding="utf-8")
    exp_css = hashlib.sha256(app_css.read_bytes().replace(b"\r\n", b"\n")).hexdigest()[:8]
    exp_js = hashlib.sha256(app_js.read_bytes().replace(b"\r\n", b"\n")).hexdigest()[:8]
    if f"/app.css?v={exp_css}" not in html_text:
        raise RuntimeError(f"index.html ?v= hash mismatch for app.css (expected {exp_css})")
    if f"/app.js?v={exp_js}" not in html_text:
        raise RuntimeError(f"index.html ?v= hash mismatch for app.js (expected {exp_js})")
    app_js_text = app_js.read_text(encoding="utf-8")
    m_ver = re.search(r"const\s+MODULE_VERSIONS\s*=\s*(\{[^}]*\});", app_js_text)
    if not m_ver:
        raise RuntimeError("u30air-webui/web/app.js is missing MODULE_VERSIONS")
    exp_mods = {
        mp.name: hashlib.sha256(mp.read_bytes().replace(b"\r\n", b"\n")).hexdigest()[:8]
        for mp in sorted((ROOT / "u30air-webui" / "web" / "modules").glob("*.js"))
    }
    if json.loads(m_ver.group(1)) != exp_mods:
        raise RuntimeError(
            "u30air-webui/web/app.js MODULE_VERSIONS out of sync with web/modules; run python scripts/build_css.py"
        )
    p_ver = re.search(r"const\s+PANEL_VERSIONS\s*=\s*(\{[^}]*\});", app_js_text)
    if not p_ver:
        raise RuntimeError("u30air-webui/web/app.js is missing PANEL_VERSIONS")
    exp_panels = {
        pp.name: hashlib.sha256(pp.read_bytes().replace(b"\r\n", b"\n")).hexdigest()[:8]
        for pp in sorted((ROOT / "u30air-webui" / "web" / "panels").glob("*.html"))
    }
    if not exp_panels or json.loads(p_ver.group(1)) != exp_panels:
        raise RuntimeError(
            "u30air-webui/web/app.js PANEL_VERSIONS out of sync with web/panels; run python scripts/build_css.py"
        )
    lazy_tabs = re.findall(r'data-panel-lazy="([a-z0-9_]+)"', html_text)
    if set(f"{t}.html" for t in lazy_tabs) != set(exp_panels.keys()):
        raise RuntimeError(f"index.html data-panel-lazy mismatch: {lazy_tabs} vs {sorted(exp_panels)}")
    html_files = [index_html, *sorted((ROOT / "u30air-webui" / "web" / "panels").glob("*.html"))]
    all_dom_ids = []
    for hf in html_files:
        htxt = hf.read_text(encoding="utf-8")
        parser = InlineScriptExtractor()
        parser.feed(htxt)
        if parser.parts:
            raise RuntimeError(f"CSP violation: inline <script> block found in {hf.relative_to(ROOT)}")
        if parser.inline_events:
            raise RuntimeError(f"CSP violation: inline event attributes in {hf.relative_to(ROOT)}: {parser.inline_events[:5]}")
        all_dom_ids.extend(re.findall(r'\bid="([^"]+)"', htxt))
    seen_ids = set()
    dup_ids = sorted({x for x in all_dom_ids if x in seen_ids or seen_ids.add(x)})
    if dup_ids:
        raise RuntimeError(f"Duplicate DOM IDs across index.html and web/panels/*.html: {dup_ids}")
    print("[OK] WebUI modular JavaScript & precompiled CSS verified.")


def verify_runtime_manifest():
    rt_dir = ROOT / "standalone" / "device-runtime"
    manifest_path = rt_dir / "manifest.json"
    if not (ROOT / "standalone").exists():
        # The source mirror is checked before the standalone tree is assembled.
        return
    if not manifest_path.is_file():
        raise SystemExit("[FAIL] Missing standalone/device-runtime/manifest.json")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    assert len(manifest["entries"]) == manifest["entry_count"]
    recorded = {row["repo_path"] for row in manifest["entries"] if row["type"] == "file"}
    actual = {p.relative_to(rt_dir).as_posix() for p in rt_dir.rglob("*")
              if p.is_file() and p != manifest_path and p.suffix != ".pyc" and "__pycache__" not in p.parts}
    assert actual == recorded, f"Untracked or missing runtime files: {actual ^ recorded}"
    file_count = 0
    for entry in manifest.get("entries", []):
        if entry.get("type") != "file":
            continue
        fp = rt_dir / entry["repo_path"]
        if not fp.exists():
            raise SystemExit(f"[FAIL] Missing runtime file: {entry['repo_path']}")
        raw = fp.read_bytes()
        sha = hashlib.sha256(raw).hexdigest()
        if len(raw) != entry["size"] or sha != entry["sha256"]:
            raise SystemExit(
                f"[FAIL] Runtime SHA256/size mismatch on {entry['repo_path']} (CRLF corruption?)"
            )
        file_count += 1
    print(f"[OK] Standalone device-runtime manifest verified ({file_count} files byte-exact).")


def verify_bundle_manifest():
    bm = ROOT / "standalone" / "bundle-manifest.json"
    if not bm.exists():
        return
    data = json.loads(bm.read_text(encoding="utf-8"))
    bundles = data.get("bundles", [])
    assert len(bundles) >= 9, "Expected at least 9 offline bundles in bundle-manifest.json"
    for b in bundles:
        assert len(b["sha256"]) == 64 and b["size_bytes"] > 0 and b["url"].startswith("https://")
    print(f"[OK] Offline bundle manifest schema verified ({len(bundles)} bundles).")


def main():
    verify_python_syntax()
    verify_webui_inline_js()
    verify_runtime_manifest()
    verify_bundle_manifest()
    if (ROOT / "tests").exists():
        subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "tests", "-p", "test_*.py"], cwd=ROOT, check=True)
    print("All offline checks passed.")


if __name__ == "__main__":
    main()
