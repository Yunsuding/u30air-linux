"""Exercise the real traffic ledger in a fake root, without service or network commands."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
if ROOT.name == "open-source" and not (ROOT / "standalone").exists():
    ROOT = ROOT.parent
SCRIPT = ROOT / "standalone/device-runtime/opt-mu300/bin/mu300-traffic"
SHELL = os.environ.get("TEST_POSIX_SHELL") or shutil.which("sh")

# No real action functions, service loop, system PATH or inherited environment.
# The only external commands available are local file and text utilities.
MOCKS = r"""
log() { printf '%s\n' "$*" >> ./logs; }
data_off() { printf 'OFF\n' >> ./actions; : > "$R/run/mu300-mobile-data-down"; }
data_on() { printf 'ON\n' >> ./actions; }
openwrt() { return 1; }
live_device() { DEV=mock0; }
mv() {
    case $fault:$2 in
        publish_summary:"$SUMMARY"|publish_live:"$LIVE"|publish_disk:"$DISK") return 1 ;;
    esac
    command mv "$@"
}
cp() {
    [ "$fault" != copy_disk ] || return 1
    command cp "$@"
}
awk() {
    command awk "$@" || return 1
    case $fault in
        sample) return 1 ;;
        short) printf 'cut=1\nrestore=0\ncounted=500\n' > "$SUMFILE" ;;
    esac
}
"""


@unittest.skipUnless(os.name == "posix" and SHELL, "requires a native POSIX shell")
class TrafficSampleTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="traffic sample ")
        self.addCleanup(tmp.cleanup)
        self.root = root = Path(tmp.name)
        tools = root / "tools"
        tools.mkdir()
        for name in ("awk", "cp", "ln", "mkdir", "mv", "rm"):
            (tools / name).symlink_to(shutil.which(name))
        self.env = {
            "PATH": str(tools), "HOME": str(root), "TMPDIR": str(root), "LC_ALL": "C",
            "MU300_SYSROOT": str(root), "MU300_TRAFFIC_NOW": "1797033600", "MU300_TRAFFIC_TZOFF": "0",
            "MU300_TRAFFIC_RUN": str(root / "runtime"), "MU300_TRAFFIC_STORE": str(root / "store"),
        }
        self.live = root / "runtime/ledger"
        self.summary = root / "runtime/summary"
        self.disk = root / "store/ledger"
        self.down = root / "run/mu300-mobile-data-down"
        self.down.parent.mkdir()
        self.owner = root / "runtime/cut-owner"  # Data is off because of a limit, not the user.
        self.rx = root / "sys/class/net/mock0/statistics/rx_bytes"
        self.actions = root / "actions"
        for name, text in {
            "proc/uptime": "120.00 0.00", "proc/sys/kernel/random/boot_id": "abc",
            "sys/class/net/mock0/ifindex": "3", "sys/class/net/mock0/operstate": "up",
            "sys/class/net/mock0/statistics/rx_bytes": "110", "sys/class/net/mock0/statistics/tx_bytes": "20",
            "store/ledger": "mu300-traffic 1\nbase abc 3 mock0 10 20 60",
            "runtime/summary": "counted=900\ncut=1\nrestore=0",
        }.items():
            file = root / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text + "\n")
        self.live.write_bytes(self.disk.read_bytes())
        self.actions.touch()
        source = SCRIPT.read_text()
        pre, service = source.split("\nlog() {", 1)
        sample, loop = service.split("\ndata_on() {", 1)[1].split("\n}\n", 1)[1].split("\nrun() {", 1)
        # Keep the real save arm, without importing other command dispatch paths.
        save = loop.split("\n    save) ", 1)[1].split("\n    run) ", 1)[0]
        self.save_arm = 'case save in\n    save) ' + save + '\nesac\n'
        self.prefix = pre.split('export PATH="$PATH:/opt/mu300/bin:/usr/sbin:/sbin"\n', 1)[1] + MOCKS + sample
        for forbidden in ("export PATH=", "systemctl", "ifdown ", "ifup ", "/proc/$$/", "logger "):
            self.assertFalse(forbidden in self.prefix + self.save_arm, forbidden)

    def invoke(self, body="round", fault="", expected=0):
        settings = ("\nCLOCK=trust RESET_DAY=1 WARN=90 CAP=100 CUT=1 COUNT=total PLAN=\n"
                    "DAILY=0 DAILY_CUT=0 YEARLY=0 YEARLY_CUT=0 YEARLY_START=01-01 UNSAVED=7\n")
        program = self.prefix + settings + body + '\nrc=$?\nwait\necho "$UNSAVED"\nexit "$rc"\n'
        result = subprocess.run([SHELL, "-s"], input=program, text=True, capture_output=True,
                                cwd=self.root, env=dict(self.env, fault=fault), timeout=10)
        self.assertEqual(result.returncode, expected, result.stderr)
        self.assertFalse((self.root / "runtime/lock").exists())
        self.assertFalse((self.root / "store/ledger.new").exists())
        return result

    def snapshot(self):
        return [p.read_bytes() if p.exists() else None for p in (self.live, self.summary, self.disk)]

    def verify_failed_rounds(self):
        before = self.snapshot()
        for fault in ("sample", "short", "publish_summary", "publish_live"):
            with self.subTest(fault=fault):
                result = self.invoke(fault=fault, expected=1)
                self.assertEqual(result.stdout.strip(), "7")
                self.assertEqual(self.snapshot(), before)
                self.assertEqual(self.actions.read_text(), "")

    def test_failed_cut_is_recomputed_once(self):
        self.verify_failed_rounds()
        self.assertEqual(self.invoke().stdout.strip(), "107")
        self.assertIn("cut 2026-12-01 abc 0", self.live.read_text())
        self.down.touch()
        self.assertEqual(self.invoke().stdout.strip(), "7")
        self.assertEqual(self.actions.read_text(), "OFF\n")
        self.assertEqual((self.root / "logs").read_text().count("monthly cap is reached"), 1)

    def test_failed_restore_is_recomputed_once(self):
        self.live.write_text(self.live.read_text() + "cut 2026-11-01 abc 0\n")
        self.summary.write_text("counted=500\ncut=0\nrestore=1\n")
        self.rx.write_text("10\n")
        self.down.touch()
        self.owner.write_text("abc:0\n")
        self.verify_failed_rounds()
        self.invoke()
        self.invoke()
        self.assertNotIn("\ncut ", self.live.read_text())
        self.assertEqual(self.actions.read_text(), "ON\n")
        self.assertFalse(self.owner.exists())

    def test_data_the_user_turned_off_is_not_restored(self):
        # No record, another boot, the other SIM, or switched off by hand afterwards.
        ledger = self.live.read_text() + "cut 2026-11-01 abc 0\n"
        self.rx.write_text("10\n")
        self.down.touch()
        by_hand = self.root / "run/mu300/wan-user-down"
        by_hand.parent.mkdir()
        for owner in (None, "abd:0\n", "abc:1\n", "by hand"):
            with self.subTest(owner=owner):
                self.live.write_text(ledger)
                self.owner.unlink(missing_ok=True)
                if owner == "by hand":
                    by_hand.touch()
                    owner = "abc:0\n"
                if owner:
                    self.owner.write_text(owner)
                self.invoke()
                self.assertEqual(self.actions.read_text(), "")

    def test_explicit_save_propagates_failures_including_first_sample(self):
        for cold in (False, True):
            if cold:
                self.live.unlink()
                self.summary.unlink()
            before = self.snapshot()
            for fault in ("sample", "publish_summary", "publish_live", "copy_disk", "publish_disk"):
                with self.subTest(cold=cold, fault=fault):
                    result = self.invoke(self.save_arm, fault, 1)
                    self.assertIn("failed", result.stderr)
                    self.assertEqual(self.snapshot(), before)
                    self.assertEqual(self.actions.read_text(), "")
        self.invoke(self.save_arm)
        self.assertEqual(self.live.read_bytes(), self.disk.read_bytes())
        self.assertEqual(self.actions.read_text(), "OFF\n")

    def test_invalid_counter_and_uptime_skip_actions(self):
        before = self.snapshot()
        self.rx.write_text("invalid\n")
        self.invoke(expected=1)
        self.rx.write_text("110\n")
        (self.root / "proc/uptime").unlink()
        self.invoke(expected=1)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.actions.read_text(), "")

    def test_absent_interface_when_quota_holds_data_down_can_still_restore(self):
        self.live.write_text(self.live.read_text() + "cut 2026-11-01 abc 0\n")
        (self.root / "sys/class/net/mock0").rename(self.root / "absent")
        before = self.snapshot()
        self.invoke(expected=1)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(self.actions.read_text(), "")
        self.down.touch()
        self.owner.write_text("abc:0\n")
        self.invoke()
        self.assertEqual(self.actions.read_text(), "ON\n")

    def test_manual_override_and_overlapping_caps(self):
        self.invoke("DAILY=50 DAILY_CUT=1 YEARLY=100 YEARLY_CUT=1; round")
        self.down.touch()
        self.invoke("CAP=0 YEARLY=100 YEARLY_CUT=1; round")
        self.assertEqual(self.actions.read_text(), "OFF\n")
        self.down.unlink()
        self.invoke("CAP=0 YEARLY=100 YEARLY_CUT=1; round")
        self.assertIn("ycut 2026-01-01 abc 1", self.live.read_text())
        self.assertEqual(self.actions.read_text(), "OFF\n")

    def test_checkpoint_does_not_clear_unsaved_bytes_on_failure(self):
        self.invoke()
        previous = self.disk.read_bytes()
        self.assertEqual(self.invoke("checkpoint", "publish_disk", 1).stdout.strip(), "7")
        self.assertEqual(self.disk.read_bytes(), previous)
        self.assertEqual(self.invoke("checkpoint").stdout.strip(), "0")
        self.assertEqual(self.disk.read_bytes(), self.live.read_bytes())


if __name__ == "__main__":
    unittest.main()
