import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

OPEN_SOURCE_ROOT = Path(__file__).resolve().parents[1]

SPEC_SERVER = importlib.util.spec_from_file_location(
    "mu300_oss_server_sub_test",
    OPEN_SOURCE_ROOT / "u30air-webui" / "server.py",
)
SERVER = importlib.util.module_from_spec(SPEC_SERVER)
SPEC_SERVER.loader.exec_module(SERVER)


SAMPLE_VLESS_YAML = (
    "proxies:\n"
    "  - name: Node-US-01\n"
    "    type: vless\n"
    "    server: us.example.invalid\n"
    "    port: 443\n"
    "    servername: www.example.org\n"
    "rules:\n"
    "  - GEOSITE,cn,DIRECT\n"
    "  - MATCH,PROXY\n"
)


def make_wildcard_yaml(
    prefix1="0011aabb-aaaaaa",
    expire_uid="bbbbbb-ccccc",
    domain_suffix="sv.example.invalid",
    port=443,
    password="fixture-pass-1",
    extra_node=False,
):
    lines = [
        "proxies:\n",
        "- name: Seattle-Socks\n",
        f"  password: {password}\n",
        f"  port: {port}\n",
        f"  server: {prefix1}-{expire_uid}.{domain_suffix}\n",
        "  tls: true\n",
        "  type: socks5\n",
        "  username: fixture-user-1\n",
        "- alpn:\n",
        "  - h3\n",
        "  congestion-controller: bbr\n",
        "  name: HK-Tuic-01\n",
        f"  password: {password}\n",
        "  port: 443\n",
        f"  server: {prefix1}-{expire_uid}.hk1.example.invalid\n",
        f"  sni: {prefix1}-{expire_uid}.hk1.example.invalid\n",
        "  type: tuic\n",
        "  uuid: 00000000-0000-0000-0000-000000000001\n",
    ]
    if extra_node:
        lines.extend(
            [
                "- name: JP-Http-01\n",
                f"  password: {password}\n",
                "  port: 5228\n",
                f"  server: {prefix1}-{expire_uid}.jp1.example.invalid\n",
                "  tls: true\n",
                "  type: http\n",
                "  username: fixture-user-1\n",
            ]
        )
    lines.extend(["rules:\n", "- MATCH,PROXY\n"])
    return "".join(lines)


class _FakeResp(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()
        return False


class OpenSourceSubAutoRefreshTests(unittest.TestCase):
    def test_nested_alpn_parsing_and_protocol_extraction(self):
        raw_modern = (
            "proxies:\n"
            "- alpn:\n"
            "  - h3\n"
            "  congestion-controller: bbr\n"
            "  name: Silicon-Tuic\n"
            "  password: pass\n"
            "  port: 443\n"
            "  server: 0011aabb-aaaaaa-bbbbbb-ccccc.sj.example.invalid\n"
            "  sni: 0011aabb-aaaaaa-bbbbbb-ccccc.sj.example.invalid\n"
            "  type: tuic\n"
            "  uuid: 00000000-0000-0000-0000-000000000002\n"
            "- alpn:\n"
            "  - h3\n"
            "  name: HK-Hy2\n"
            "  password: pass\n"
            "  port: 443\n"
            "  server: 0011aabb-aaaaaa-bbbbbb-ccccc.hk3.example.invalid\n"
            "  type: hysteria2\n"
            "  udp: true\n"
            "- client-fingerprint: chrome\n"
            "  name: HK-Vless\n"
            "  network: tcp\n"
            "  port: 443\n"
            "  reality-opts:\n"
            "    public-key: pubkey-fixture\n"
            "  server: 0011aabb-aaaaaa-bbbbbb-ccccc.hk2.example.invalid\n"
            "  servername: download.example.org\n"
            "  tls: true\n"
            "  type: vless\n"
            "  udp: true\n"
            "  uuid: 00000000-0000-0000-0000-000000000003\n"
            "rules:\n"
            "- MATCH,PROXY\n"
        )
        norm_lines = SERVER._normalize_subscription_yaml(raw_modern)
        proxies, rules = SERVER._extract_mihomo_sub_data_lines(norm_lines)
        self.assertEqual([p["name"] for p in proxies], ["Silicon-Tuic", "HK-Hy2", "HK-Vless"])
        self.assertEqual(rules, ["MATCH,PROXY"])

        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "config.yaml"
            cfg.write_text("".join(p for item in proxies for p in item["lines"]).join(["proxies:\n", "\n"]), encoding="utf-8")
            full_yaml = "proxies:\n" + "".join(ln for item in proxies for ln in item["lines"]) + "proxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n    - Silicon-Tuic\n    - HK-Hy2\n    - HK-Vless\n"
            cfg.write_text(full_yaml, encoding="utf-8")
            parsed_proxies, parsed_groups, pmap = SERVER.parse_mihomo_proxies_and_groups(str(cfg))
            self.assertEqual(len(parsed_proxies), 3)
            self.assertEqual(pmap["Silicon-Tuic"]["type"], "tuic")
            self.assertEqual(pmap["HK-Hy2"]["type"], "hysteria2")
            self.assertEqual(pmap["HK-Hy2"]["udp"], "true")
            self.assertEqual(pmap["HK-Vless"]["type"], "vless")
            self.assertEqual(parsed_groups[0]["proxies"], ["Silicon-Tuic", "HK-Hy2", "HK-Vless"])

    def test_fingerprint_ignores_dynamic_prefix_and_detects_real_changes(self):
        base = "".join(SERVER._normalize_subscription_yaml(make_wildcard_yaml(prefix1="0011aabb-aaaaaa")))
        rotated = "".join(SERVER._normalize_subscription_yaml(make_wildcard_yaml(prefix1="ff22ccdd-zzzzzz")))
        self.assertEqual(
            SERVER._subscription_content_fingerprint(base),
            SERVER._subscription_content_fingerprint(rotated),
        )

        variants = [
            make_wildcard_yaml(expire_uid="cccccc-ccccc"),
            make_wildcard_yaml(domain_suffix="sv2.example.invalid"),
            make_wildcard_yaml(port=8443),
            make_wildcard_yaml(password="fixture-pass-2"),
            make_wildcard_yaml(extra_node=True),
            make_wildcard_yaml() + "- DOMAIN-SUFFIX,added.invalid,DIRECT\n",
        ]
        base_fp = SERVER._subscription_content_fingerprint(base)
        for v in variants:
            norm_v = "".join(SERVER._normalize_subscription_yaml(v))
            self.assertNotEqual(base_fp, SERVER._subscription_content_fingerprint(norm_v))

        vless_a = "".join(SERVER._normalize_subscription_yaml(SAMPLE_VLESS_YAML))
        vless_b = "".join(SERVER._normalize_subscription_yaml(SAMPLE_VLESS_YAML.replace("www.example.org", "cdn.example.org")))
        self.assertNotEqual(
            SERVER._subscription_content_fingerprint(vless_a),
            SERVER._subscription_content_fingerprint(vless_b),
        )

    def test_refresh_diff_behavior_and_invalid_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            vpn_root = Path(tmp) / "vpn"
            for sid, url in (
                ("sub1", "https://fixture.invalid/sub1"),
                ("sub2", "https://fixture.invalid/sub2"),
            ):
                sdir = vpn_root / "subscriptions" / sid
                sdir.mkdir(parents=True, exist_ok=True)
                (sdir / "url").write_text(url + "\n", encoding="utf-8")
                (sdir / "meta").write_text(f"NAME='{sid}'\nUPDATED='100'\nCOUNT='0'\n", encoding="utf-8")

            payloads = {
                "https://fixture.invalid/sub1": SAMPLE_VLESS_YAML,
                "https://fixture.invalid/sub2": make_wildcard_yaml(prefix1="0011aabb-aaaaaa"),
            }

            def fake_urlopen(req, context=None, timeout=10):
                u = req.full_url if hasattr(req, "full_url") else str(req)
                return _FakeResp(payloads[u].encode("utf-8"))

            with mock.patch.object(SERVER, "VPN_BASE_DIR", str(vpn_root)), \
                 mock.patch.object(SERVER, "SUB_AUTO_REFRESH_STATE_FILE", str(vpn_root / "sub-auto-refresh.json")), \
                 mock.patch.object(SERVER, "build_merged_vpn_config", wraps=SERVER.build_merged_vpn_config) as m_merge, \
                 mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                r1 = SERVER.refresh_vpn_subscription("all", only_if_changed=False, source="manual")
                self.assertEqual(r1["ok"], 1)
                self.assertTrue(r1["changed"])
                self.assertEqual(sorted(r1["changed_ids"]), ["sub1", "sub2"])
                self.assertEqual(m_merge.call_count, 1)

                cfg2 = vpn_root / "profiles" / "sub2" / "config.yaml"
                meta2 = vpn_root / "subscriptions" / "sub2" / "meta"
                mtime_before = cfg2.stat().st_mtime_ns
                meta_before = meta2.read_text(encoding="utf-8")

                # Dynamic prefix rotation -> unchanged, skips file write, meta update, and merge
                payloads["https://fixture.invalid/sub2"] = make_wildcard_yaml(prefix1="ff22ccdd-zzzzzz")
                r2 = SERVER.refresh_vpn_subscription("all", only_if_changed=True, source="manual")
                self.assertEqual(r2["ok"], 1)
                self.assertFalse(r2["changed"])
                self.assertEqual(sorted(r2["unchanged_ids"]), ["sub1", "sub2"])
                self.assertTrue(r2["merged"].get("skipped"))
                self.assertEqual(m_merge.call_count, 1)
                self.assertEqual(cfg2.stat().st_mtime_ns, mtime_before)
                self.assertEqual(meta2.read_text(encoding="utf-8"), meta_before)

                # Invalid HTML -> ok=0 and existing config.yaml untouched
                prev_sub1 = (vpn_root / "profiles" / "sub1" / "config.yaml").read_text(encoding="utf-8")
                payloads["https://fixture.invalid/sub1"] = "<html><body>502 Bad Gateway</body></html>"
                r3 = SERVER.refresh_vpn_subscription("sub1", only_if_changed=True, source="manual")
                self.assertEqual(r3["ok"], 0)
                self.assertEqual((vpn_root / "profiles" / "sub1" / "config.yaml").read_text(encoding="utf-8"), prev_sub1)

                # Real SNI change -> updates & triggers merge
                payloads["https://fixture.invalid/sub1"] = SAMPLE_VLESS_YAML.replace("www.example.org", "new-sni.example.org")
                r4 = SERVER.refresh_vpn_subscription("all", only_if_changed=True, source="manual")
                self.assertEqual(r4["ok"], 1)
                self.assertTrue(r4["changed"])
                self.assertEqual(r4["changed_ids"], ["sub1"])
                self.assertEqual(m_merge.call_count, 2)

    def test_format_vpn_protocol_meta_and_24h_schedule(self):
        live = {
            "node-vless": {"type": "Vless", "udp": True, "xudp": True},
            "node-hy2": {"type": "Hysteria2", "udp": True, "xudp": False},
            "node-tuic": {"type": "Tuic", "udp": True, "xudp": False},
            "node-socks": {"type": "Socks5", "udp": False, "xudp": False},
            "node-http": {"type": "Http", "udp": False, "xudp": False},
            "DIRECT": {"type": "Direct", "udp": True, "xudp": False},
            "GroupA": {"type": "Selector", "udp": False, "xudp": False, "now": "node-vless"},
        }
        self.assertEqual(SERVER._format_vpn_protocol_meta("vless", live_node=live["node-vless"])["type_label"], "vless / xudp")
        self.assertEqual(SERVER._format_vpn_protocol_meta("hysteria2", live_node=live["node-hy2"])["type_label"], "hy2 / udp")
        self.assertEqual(SERVER._format_vpn_protocol_meta("tuic", live_node=live["node-tuic"])["type_label"], "tuic / udp")
        self.assertEqual(SERVER._format_vpn_protocol_meta("socks5", live_node=live["node-socks"])["type_label"], "socks5")
        self.assertEqual(SERVER._format_vpn_protocol_meta("http", live_node=live["node-http"])["type_label"], "http")
        self.assertEqual(SERVER._format_vpn_protocol_meta("Direct", live_node=live["DIRECT"])["type_label"], "direct / udp")
        self.assertEqual(
            SERVER._format_vpn_protocol_meta("Selector", live_node=live["GroupA"], live_proxies=live)["type_label"],
            "select / xudp",
        )
        self.assertEqual(SERVER._format_vpn_protocol_meta("tuic", p_info={"type": "tuic"})["type_label"], "tuic / udp")
        self.assertEqual(SERVER._format_vpn_protocol_meta("http", p_info={"type": "http"})["type_label"], "http")

        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "sub-auto-refresh.json"
            state_path.write_text(
                json.dumps({"enabled": True, "interval_hours": 24, "last_check_ts": 1000000}),
                encoding="utf-8",
            )
            sub = Path(tmp) / "subscriptions" / "daily"
            sub.mkdir(parents=True)
            (sub / "url").write_text("https://fixture.invalid/daily", encoding="utf-8")
            with mock.patch.object(SERVER, "VPN_BASE_DIR", str(tmp)), \
                 mock.patch.object(SERVER, "_download_subscription", return_value=("proxies:\n  - {name: node, type: vless, server: example.invalid, port: 443}\n", 1)) as download, \
                 mock.patch.object(SERVER, "build_merged_vpn_config", return_value={"ok": 1}):
                self.assertIsNone(SERVER.maybe_auto_refresh_subscriptions(now_ts=1000000 + 23 * 3600))
                download.assert_not_called()
                self.assertTrue(SERVER.maybe_auto_refresh_subscriptions(now_ts=1000000 + 24 * 3600)["ok"])
                download.assert_called_once()

if __name__ == "__main__":
    unittest.main()
