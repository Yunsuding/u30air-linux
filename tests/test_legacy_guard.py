"""Exercise legacy entry points with a fake SSH client and a temporary root."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
STANDALONE = (ROOT if (ROOT / 'standalone').is_dir() else ROOT.parent) / 'standalone'
GUARD = (STANDALONE / 'legacy-panel.sh').read_text(encoding='utf-8')


def public_deployer():
    spec = importlib.util.spec_from_file_location('public_deploy', ROOT / 'deploy.py')
    module = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {'paramiko': Mock()}):
        spec.loader.exec_module(module)
    module.RUNTIME_BASE = STANDALONE / 'device-runtime'
    return module


class DeploymentChecks(unittest.TestCase):
    def setUp(self):
        self.deploy = public_deployer()
        self.ssh = Mock()

    def run_deploy(self, runtime, sudo):
        pin = Mock()
        pin.connect_pinned.return_value = (self.ssh, 'fixture')
        with patch.object(os, 'environ', {}), patch.dict(sys.modules, {'ssh_pin': pin}), \
                patch.object(self.deploy, 'load_env', return_value={'SSH_PASSWORD': 'fixture'}), \
                patch.object(self.deploy, 'run_sudo', side_effect=sudo), contextlib.redirect_stdout(io.StringIO()):
            self.deploy.deploy(with_runtime=runtime)

    def test_go_detected_before_staging(self):
        def refuse(ssh, password, command):
            self.assertEqual(command, GUARD + '\nlegacy_panel_check')
            raise RuntimeError('Go panel')

        for runtime in (False, True):
            with self.subTest(runtime=runtime), self.assertRaisesRegex(RuntimeError, 'Go panel'):
                self.run_deploy(runtime, refuse)
        self.ssh.open_sftp.assert_not_called()

    def test_staged_install_includes_guard_and_rechecks_under_lock(self):
        stage = '/tmp/u30air-webui-deploy.Abc123'
        commands = []

        def capture(ssh, password, command, **kwargs):
            commands.append(command)
            return 'STAGE_DIR=' + stage if 'STAGE=$(mktemp' in command else ''

        for runtime in (False, True):
            commands.clear()
            with self.subTest(runtime=runtime), patch.object(self.deploy, 'upload_tree'), \
                    patch.object(self.deploy, 'upload_text_lf') as upload:
                self.run_deploy(runtime, capture)
                upload.assert_any_call(self.ssh.open_sftp.return_value, STANDALONE / 'legacy-panel.sh',
                                       stage + '/standalone/legacy-panel.sh')
                apply = next(cmd for cmd in commands if 'vowifi_install.py' in cmd)
                self.assertTrue(apply.startswith(GUARD + '\nlegacy_panel_lock\n'))
                self.assertIn('bash ' + stage + '/install.sh', apply)
                if os.name == 'posix':
                    subprocess.run(['bash', '-n'], input=apply, text=True, check=True)


@unittest.skipUnless(os.name == 'posix' and shutil.which('bash'), 'requires POSIX and Bash')
class ShellChecks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.panel = self.root / 'opt/mu300/bin/u30air-panel'
        self.panel.parent.mkdir(parents=True)
        self.unit = self.root / 'etc/systemd/system/u30air-webui.service'
        self.unit.parent.mkdir(parents=True)
        (self.root / 'run').mkdir()
        (self.root / 'standalone').mkdir()
        guard = GUARD.replace('cd / ||', 'cd "$FIXTURE" ||').replace('/run/u30air-', self.root.as_posix() + '/run/u30air-')
        (self.root / 'standalone/legacy-panel.sh').write_text(guard)
        for name in ('install.sh', 'uninstall.sh'):
            source = (ROOT / name).read_text(encoding='utf-8')
            self.assertNotIn('enable --now cockpit.socket', source)
            # Execute the preflight only. Never run the installer body or systemctl.
            prefix, split, _ = source.partition('\nlegacy_panel_lock\n')
            self.assertTrue(split)
            self.assertNotIn('\nsystemctl ', prefix)
            prefix = prefix.replace('"${EUID}"', '0')
            (self.root / name).write_text('flock() { return 0; }\n' + prefix + split + 'echo ready\n')

    def check_both(self, allowed):
        for name in ('install.sh', 'uninstall.sh'):
            result = subprocess.run(['bash', str(self.root / name)], cwd=self.root,
                                    env={'FIXTURE': str(self.root), 'PATH': os.defpath},
                                    capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode == 0, allowed, result.stderr)
            self.assertEqual('ready' in result.stdout, allowed)

    def test_binary_and_service_markers_are_independent(self):
        self.unit.write_text('[Service]\nExecStart=/usr/bin/python3 /opt/u30air-webui/server.py\n')
        self.panel.with_name('mu300-ims-go').touch()
        self.check_both(True)
        self.panel.touch(mode=0o600)
        self.check_both(False)
        self.panel.unlink()
        self.panel.symlink_to('absent')
        self.check_both(False)
        self.panel.unlink()
        self.unit.write_text('[Service]\nExecStart = /opt/mu300/bin/u30air-panel -listen :8080\n')
        self.check_both(False)
        self.unit.unlink()
        self.check_both(True)
        override = self.unit.with_name(self.unit.name + '.d') / 'go.conf'
        override.parent.mkdir()
        override.write_text('ExecStart=/opt/mu300/bin/u30air-panel\n')
        self.check_both(False)
        override.unlink()
        timer = self.unit.parent / 'mu300-vpn-subscriptions.service.d/u30air-merge.conf'
        timer.parent.mkdir()
        timer.write_text('ExecStart=/opt/mu300/bin/u30air-panel subscription-timer\n')
        self.check_both(False)

    def test_pending_transaction_blocks_direct_installs(self):
        (self.root / 'run/u30air-deploy.active').symlink_to('expired-backup')
        self.check_both(False)

    def test_staged_child_reuses_lock_and_rejects_another_owner(self):
        import fcntl

        guard = self.root / 'standalone/legacy-panel.sh'
        script = guard.read_text()
        if not Path('/proc/self/fd').is_dir():
            # macOS has no Linux procfs. Compare the descriptor with fstat.
            compare = ('import os,sys\ntry: same=os.path.samestat(os.fstat(9),os.stat(sys.argv[1]))'
                       '\nexcept OSError: same=False\nsys.exit(not same)')
            script = script.replace('[ ! "/proc/$$/fd/9" -ef ', '! ' + shlex.quote(sys.executable) +
                                    ' -c ' + shlex.quote(compare) + ' ').replace('.lock" ]; then', '.lock"; then')
        if not shutil.which('flock', path=os.defpath):
            script = ('flock() { ' + shlex.quote(sys.executable) +
                      ' -c "import fcntl; fcntl.flock(9,fcntl.LOCK_EX|fcntl.LOCK_NB)"; }\n' + script)
        guard.write_text(script)
        command = '. ./standalone/legacy-panel.sh\nlegacy_panel_lock'
        (self.root / 'child.sh').write_text(command + '\necho inherited\n')

        def run():
            return subprocess.run(['bash', '-ec', command + '\n( true ) 9>&- && bash ./child.sh'],
                                  cwd=self.root, env={'FIXTURE': str(self.root), 'PATH': os.defpath},
                                  capture_output=True, text=True, timeout=5)

        inherited = run()
        self.assertEqual(inherited.stdout.strip(), 'inherited', inherited.stderr)
        with (self.root / 'run/u30air-deploy.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            busy = run()
            self.assertNotEqual(busy.returncode, 0)
            self.assertIn('Another deployment', busy.stderr)
