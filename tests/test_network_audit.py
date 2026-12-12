"""Offline regressions for Wi-Fi RPCs, client routing and subscription transactions."""
import concurrent.futures
import importlib.util
import io
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
WEBUI = ROOT / "u30air-webui"
RUNTIME = ROOT / "standalone" / "device-runtime"
SPEC = importlib.util.spec_from_file_location("network_audit", WEBUI / "server.py")
SERVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SERVER)
SUB = b"proxies:\n  - {name: node, type: vless, server: example.invalid, port: 443}\n"
MAC = "02:00:00:00:00:11"
IP = "192.168.78.20"


class NetworkTests(unittest.TestCase):
    def patch(self, obj, key, *args, **kwargs):
        patcher = mock.patch.object(obj, key, *args, **kwargs)
        self.addCleanup(patcher.stop)
        return patcher.start()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for key, name in (
            ("VPN_BASE_DIR", "vpn"), ("MIHOMO_LOCK_PATH", "panel.lock"),
            ("VPN_CONF_PATH", "vpn.conf"), ("CLIENT_POLICIES_FILE", "clients.json"),
            ("DHCP_HOSTS_FILE", "hosts"), ("LAN_LEASES_FILE", "leases"),
            ("LAN_START_FILE", "lan-start"), ("LOG_POLICY_FILE", "log.json"),
            ("HOTSPOT_CONF_PATH", "hotspot.conf"),
        ):
            self.patch(SERVER, key, str(self.root / name))
        self.vpn = self.root / "vpn"
        self.vpn.mkdir()
        self.merged = self.vpn / "profiles/mihomo/config.yaml"
        self.patch(SERVER, "get_connected_stations", return_value=[])
        self.patch(SERVER, "get_lan_subnet", return_value=("192.168.78.", "192.168.78.1"))
        self.patch(SERVER, "get_tailscale_status", return_value={})
        self.patch(SERVER, "load_vpn_overlay", return_value={})
        self.live = self.patch(SERVER, "get_mac_to_live_ips", return_value={})
        self.restart = self.patch(SERVER, "_restart_mihomo", side_effect=AssertionError)
        self.run = self.patch(SERVER.subprocess, "run", return_value=mock.Mock(returncode=0))
        self.get = self.patch(SERVER.urllib.request, "urlopen", side_effect=lambda *a, **kw: io.BytesIO(SUB))
        self.patch(SERVER, "_fetch_url_direct_uplink", side_effect=AssertionError)

    def add(self, name="中文", **options):
        req = dict(name=name, url="https://fixture.invalid/feed")
        req.update(options)
        return SERVER.add_vpn_subscription(req)

    def test_vpn_page_never_fetches_software_until_requested(self):
        self.patch(SERVER, "MIHOMO_UPSTREAM_CACHE", {"data": None, "time": 0})
        self.patch(SERVER, "get_mihomo_local_info", return_value={"version": "1.0"})
        remote = self.patch(SERVER, "_fetch_github_json", side_effect=OSError("offline"))
        view = SERVER.handle_mihomo_updater_api("vpn.mihomo_check", {"force": False})
        self.assertTrue(view["local_only"])
        self.assertEqual(view["local"]["version"], "1.0")
        remote.assert_not_called()
        self.assertFalse(SERVER.handle_mihomo_updater_api("vpn.mihomo_check", {"force": True})["ok"])
        remote.assert_called_once()

    def test_wifi_rejected_config_leaves_country_untouched(self):
        path = self.root / "hotspot.conf"
        path.write_bytes(b"COUNTRY=JP\n")
        native = self.patch(SERVER, "run_mu300_api", return_value={"ok": 0, "detail": "password"})
        nfc = self.patch(SERVER, "trigger_nfc_wifi_sync_async")
        result = SERVER._forward_mu300_api_call("wifi.set", {"country": "cn", "password": "bad"})
        self.assertFalse(result["ok"])
        native.assert_called_once_with("wifi.set", {"country": "CN", "password": "bad"})
        nfc.assert_not_called()
        self.assertEqual(path.read_bytes(), b"COUNTRY=JP\n")

    def test_conflicting_policies_and_precise_removal(self):
        first = dict(ip=IP, group="DIRECT")
        second = dict(ip=IP, mac=MAC, group="office")
        self.assertTrue(SERVER.bind_client_policy(first)["ok"])
        self.assertFalse(SERVER.bind_client_policy(second)["ok"])
        self.assertTrue(SERVER.unbind_client_policy(first)["ok"])
        self.assertTrue(SERVER.bind_client_policy(second)["ok"])
        self.assertFalse(SERVER.bind_client_policy(first)["ok"])
        self.assertFalse(SERVER.unbind_client_policy(first)["ok"])
        # A pre-existing conflicting file can be repaired without removing the MAC binding.
        path = self.root / "clients.json"
        path.write_text(json.dumps({"clients": [first, second]}), encoding="utf-8")
        result = SERVER.unbind_client_policy({"policy_id": "ip:" + IP})
        self.assertEqual(result["removed"], 1)
        client = result["policies"]["clients"][0]
        self.assertEqual(client["mac"], MAC)
        old_id = client["policy_id"]
        edited = SERVER.bind_client_policy(dict(second, policy_id=old_id, ip="192.168.78.21"))
        self.assertEqual(edited["policies"]["clients"][0]["policy_id"], old_id)
        self.assertIn(MAC + ",192.168.78.21", (self.root / "hosts").read_text())

    def test_ip_only_owner_excludes_leased_mac(self):
        self.live.return_value = {MAC: [IP, "2001:db8::5"]}
        clients = [{"ip": IP, "group": "DIRECT"}, {"mac": MAC, "group": "office"}]
        rules = list(SERVER._client_rule_targets({"clients": clients}))
        self.assertEqual([ips for _, ips in rules], [[IP], ["2001:db8::5"]])

    def test_policy_save_dhcp_reload_and_vpn_failures_restore_state(self):
        self.assertTrue(self.add()["ok"])
        base = dict(mac=MAC, ip=IP, group="DIRECT")
        self.assertTrue(SERVER.bind_client_policy(base)["ok"])
        leases = self.root / "leases"
        leases.write_text(f"0 {MAC} {IP} host *\n")
        old = {path: path.read_bytes() for path in (self.root / "hosts", self.root / "clients.json", leases, self.merged)}
        for failure, patcher in (
            ("策略保存", mock.patch.object(SERVER, "_write_text_safe", side_effect=OSError("read only"))),
            ("DHCP 同步", mock.patch.object(SERVER, "_atomic_write_text", side_effect=OSError("disk full"))),
            ("DHCP 同步", mock.patch.object(SERVER, "_reload_dhcp", side_effect=[OSError("failed"), None])),
            ("VPN 分流", mock.patch.object(SERVER, "build_merged_vpn_config", return_value={"ok": 0, "error": "failed"})),
        ):
            with self.subTest(failure=failure), patcher:
                result = SERVER.bind_client_policy(dict(base, ip="192.168.78.21"))
                self.assertFalse(result["ok"])
                self.assertEqual(result["stage"], failure)
                for path, data in old.items():
                    self.assertEqual(path.read_bytes(), data)
        self.assertTrue(SERVER.bind_client_policy(base)["ok"])

    def test_non_mihomo_read_and_auto_refresh_do_not_switch_profile(self):
        active = self.vpn / "active"
        active.write_text("office")
        config = self.vpn / "profiles/office/config.json"
        config.parent.mkdir(parents=True)
        config.write_bytes(b"{}")
        sub = self.vpn / "subscriptions/test"
        sub.mkdir(parents=True)
        (sub / "url").write_bytes(b"https://fixture.invalid/test")
        for _ in range(2):
            self.assertFalse(SERVER.get_vpn_nodes("office")["ok"])
            self.assertTrue(SERVER.get_vpn_nodes("mihomo")["merge_pending"])
            self.assertFalse(self.merged.exists())
        self.patch(SERVER, "MIHOMO_RUNTIME_YAML", str(self.root / "runtime.yaml"))
        self.assertEqual(SERVER.run_subscription_timer(), 0)
        self.assertTrue(self.merged.exists())
        self.assertEqual(active.read_text(), "office")
        with mock.patch.object(SERVER, "_vpn_enabled", return_value=True):
            self.assertTrue(SERVER.refresh_vpn_subscription("test", force=True)["ok"])
        self.assertEqual(active.read_text(), "office")
        self.restart.assert_not_called()

    def test_due_checks_are_locked_per_item_and_retry(self):
        now = 1750000000
        for name, interval in (("manual", 0), ("short", 6), ("daily", 24)):
            sub = self.vpn / "subscriptions" / name
            sub.mkdir(parents=True)
            (sub / "url").write_text(f"https://fixture.invalid/{name}")
            (sub / "meta").write_text(f"INTERVAL={interval}\n")
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            checks = list(pool.map(SERVER.maybe_auto_refresh_subscriptions, [now, now]))
        self.assertEqual(len([r for r in checks if r is not None]), 1)
        self.assertEqual(self.get.call_count, 2)
        self.assertIsNone(SERVER.maybe_auto_refresh_subscriptions(now + 6 * 3600 - 1))
        due = now + 6 * 3600
        self.get.side_effect = lambda *a, **kw: io.BytesIO(b"invalid")
        self.assertEqual(SERVER.maybe_auto_refresh_subscriptions(due)["failed_ids"], ["short"])
        self.assertIsNone(SERVER.maybe_auto_refresh_subscriptions(due + 899))
        self.get.side_effect = lambda *a, **kw: io.BytesIO(SUB)
        result = SERVER.maybe_auto_refresh_subscriptions(due + 900)
        self.assertEqual(result["unchanged_ids"], ["short"])
        self.assertTrue(result["merged"]["skipped"])
        self.assertEqual(SERVER.maybe_auto_refresh_subscriptions(now + 86400)["unchanged_ids"], ["daily", "short"])
        self.assertEqual(len(SERVER.refresh_vpn_subscription("all")["results"]), 3)

    def test_subscription_identity_rollback_and_group_rename(self):
        created = self.add("中文A", group="old")
        key = created["id"]
        self.assertFalse(self.add("中文A")["ok"])
        self.assertNotEqual(self.add("另一家A")["id"], key)
        directory = self.vpn / "subscriptions" / key
        paths = (directory / "url", directory / "meta", self.vpn / "profiles" / key / "config.yaml", self.merged)
        before = {path: path.read_bytes() for path in paths}
        req = dict(id=key, edit=True, group="new-group", url="https://other.invalid/feed")
        with mock.patch.object(SERVER, "_download_subscription", side_effect=ValueError("invalid")):
            self.assertFalse(self.add(**req)["ok"])
        with mock.patch.object(SERVER, "build_merged_vpn_config", return_value={"ok": 0, "error": "failure"}):
            self.assertFalse(self.add(**req)["ok"])
        for path, data in before.items():
            self.assertEqual(path.read_bytes(), data, path.name)
        with mock.patch.object(SERVER, "build_merged_vpn_config", wraps=SERVER.build_merged_vpn_config) as build:
            self.assertTrue(self.add(**req)["ok"])
            self.assertIn("new-group", self.merged.read_text(encoding="utf-8"))
            self.assertTrue(self.add(**req)["refresh"]["merged"]["skipped"])
            self.assertEqual(build.call_count, 1)
        self.assertEqual(list(self.root.rglob("*.bak.*")), [])

    def test_controller_rejection_and_failed_restart(self):
        self.assertTrue(self.add(group="test")["ok"])
        self.restart.side_effect = RuntimeError("restart failed")
        for code in (403, 500, None, 204):
            with self.subTest(code=code), mock.patch.object(
                    SERVER, "mihomo_controller_request",
                    side_effect=[(code, {}), (200, {"proxies": {"test": {"now": "node"}}})]):
                result = SERVER.select_vpn_node("mihomo", "test", "DIRECT")
                self.assertFalse(result["ok"])
                self.assertTrue(result["saved"])
                self.assertFalse(result["applied"])
                self.assertEqual(result["actual"], "node")
        self.assertEqual(self.restart.call_count, 2)

    def test_log_policy_error_and_regeneration(self):
        handler = mock.Mock()
        with mock.patch.object(SERVER, "save_log_policy", side_effect=OSError("read only")), \
             mock.patch.object(SERVER, "apply_journald_policy") as apply:
            SERVER._post_logs_policy(handler, {"mihomo_log_level": "silent"})
            self.assertFalse(handler.send_json.call_args.args[0]["ok"])
            apply.assert_not_called()
        (self.root / "log.json").write_text(json.dumps({"mihomo_log_level": "silent"}))
        self.assertTrue(self.add()["ok"])
        self.assertIn(b"log-level: silent", self.merged.read_bytes())


class DeploymentContractTests(unittest.TestCase):
    @unittest.skipUnless((RUNTIME / "systemd").is_dir(), "standalone runtime not assembled")
    def test_timer_has_initial_trigger_and_no_unconditional_merge(self):
        systemd = RUNTIME / "systemd"
        timer = (systemd / "mu300-vpn-subscriptions.timer.d/interval.conf").read_text()
        service = (systemd / "mu300-vpn-subscriptions.service.d/u30air-merge.conf").read_text()
        self.assertIn("OnBootSec=10min", timer.split("OnUnitActiveSec=\n")[-1])
        self.assertIn("server.run_subscription_timer()", service)
        self.assertNotIn("ExecStartPost=", service)

    @unittest.skipUnless(shutil.which("sh") and RUNTIME.is_dir(), "requires POSIX shell and runtime")
    def test_failed_uplink_restores_only_a_previously_connected_station(self):
        script = (RUNTIME / "opt-mu300/bin/wifi-client").read_text(encoding="utf-8")
        branch = script.split("case ${1:-status} in", 1)[1].split("    deconfig|bound|renew)", 1)[0]
        stubs = r"""
ACTIVE=./active
touch "$ACTIVE"
read_password() { pw=; }
lock() { :; }
shown() { printf '%s\n' "$1"; }
unescape() { cat; }
say() { :; }
conf_get() { case "$1" in ENABLE) echo 1;; SSID) echo previous;; esac; }
wpa_cli() {
    if [ -e attempts ]; then echo wpa_state=DISCONNECTED
    else printf 'ssid=previous\nwpa_state=%s\n' "$BEFORE"; fi
}
connect() { echo "$1" >> attempts; [ "$1" = previous ] || exit 7; }
case "$1" in
"""
        for state, expected in (("COMPLETED", ["next", "previous"]), ("DISCONNECTED", ["next"])):
            with tempfile.TemporaryDirectory() as temp:
                cmd = f"BEFORE={state}\n" + stubs + branch + "\nesac"
                result = subprocess.run(["sh", "-c", cmd, "fake-client", "connect", "next"],
                                        capture_output=True, text=True, timeout=5, cwd=temp)
                self.assertEqual(result.returncode, 7, result.stderr)
                self.assertEqual((Path(temp) / "attempts").read_text().splitlines(), expected)

    @unittest.skipUnless(shutil.which("node"), "requires Node.js")
    def test_real_frontend_payloads_with_mock_dom(self):
        script = r"""
const vm = require('vm'), fs = require('fs'), assert = require('assert');
const elements = {}, calls = [], messages = [];
for (const id of ['btn-wifi-toggle','wifi-scan-results','manual-join-ssid','manual-join-psk','sub-add-name',
                  'sub-add-group','sub-add-int','sub-add-url','sub-edit-cancel']) {
  elements[id] = {value:'', dataset:{}, classList:{add(){},remove(){}},focus(){}};
}
let up=true, fail=false;
const c = vm.createContext({
  window:{registerActions(){}}, document:{getElementById:id=>elements[id]}, _lastActionElement:null,
  prompt:()=>'', confirm:()=>true, setTimeout:f=>f(), invokeAction(){}, escapeHtml:s=>s, dataArgs:()=>'',
  showToast:(s,ok)=>messages.push([s,ok]),
  apiCall:async (method,req)=>{
    calls.push([method,req]);
    if(method==='wifi.get')return {ok:1,enabled:up};
    if(method==='wifi.power'){ if(fail)return {ok:0};up=req.state==='on';return {ok:1};}
    if(method==='wificlient.scan')return {ok:1,text:' -41 dBm  WPA2    example network\n'};
    if(method==='wificlient.join')return {ok:1,job:'wifi-join'};
    if(method==='job.status')return {ok:1,job:{kind:'wifi-join',state:'done',rc:fail?1:0}};
    return {ok:0,error:'rejected'};
  }
});
const app = fs.readFileSync('app.js','utf8');
vm.runInContext(app.slice(app.indexOf('const _busyLocks'),app.indexOf('const _managedPolls')),c);
for(const name of ['lan_wifi','vpn'])vm.runInContext(fs.readFileSync('modules/'+name+'.js','utf8'),c);
c.fetchWifiClients=()=>{};
(async()=>{
  await c.loadWifiTab();
  await Promise.all([c.toggleWifiPower(), c.toggleWifiPower()]);
  assert.equal(up,false);
  await c.toggleWifiPower(); assert.equal(up,true);
  fail=true; await c.toggleWifiPower(); assert.equal(up,true);assert.equal(messages.at(-1)[1],false);
  await c.scanWifiNetworks();assert(elements['wifi-scan-results'].innerHTML.includes('example network'));
  await c.promptJoinWifi('open'); assert.equal(messages.at(-1)[1],false);
  fail=false; elements['manual-join-ssid'].value='private';elements['manual-join-psk'].value='test-only';
  await c.submitManualJoinWifi();
  elements['sub-add-name'].value='sub';elements['sub-add-url'].value='https://fixture.invalid';
  elements['sub-add-int'].value='0';await c.addSubscription();
  c.editSubscription('subid','sub','renamed','6');await c.addSubscription();
  await c.removeVpnProfile('test'); assert.equal(messages.at(-1)[1],false);
  console.log(JSON.stringify(calls));
})().catch(e=>{console.error(e);process.exit(1)});
"""
        result = subprocess.run(["node", "-e", script], cwd=WEBUI / "web", capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = json.loads(result.stdout)
        self.assertEqual([v["state"] for k, v in calls if k == "wifi.power"], ["off", "on", "off"])
        joins = [v for k, v in calls if k == "wificlient.join"]
        self.assertEqual(joins, [{"ssid": "open", "open": True}, {"ssid": "private", "password": "test-only"}])
        for payload in joins:
            proc = mock.Mock(returncode=0)
            proc.communicate.return_value = ('{"ok":1,"job":"wifi-join"}', "")
            with mock.patch.object(SERVER.os.path, "exists", return_value=True), \
                 mock.patch.object(SERVER.subprocess, "Popen", return_value=proc):
                SERVER.run_mu300_api("wificlient.join", payload)
            self.assertEqual(json.loads(proc.communicate.call_args.kwargs["input"]), payload)
        subscriptions = [v for k, v in calls if k == "vpn.sub_add"]
        self.assertEqual(subscriptions[0]["interval"], 0)
        self.assertEqual(subscriptions[1]["id"], "subid")
