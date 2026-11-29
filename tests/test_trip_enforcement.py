import os
import stat
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import configuration
import guardlib
import protected_apps
from guard_service import Guard
from lifecycle import Cooldown
from resident import Resident
from support import make_resident


class CompanionDaemonProtectionTests(unittest.TestCase):
    def test_discovers_same_team_companion_daemon_in_user_data_root_and_ignores_unrelated_dirs(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            # Simulated CLI binary in ~/.local/bin
            main_bin = home / '.local/bin/myagent'
            main_bin.parent.mkdir(parents=True)
            main_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            main_bin.chmod(0o755)

            # Detached self-updating daemon in ~/.myagent/packages/daemon/releases/0.172.0-arm64/bin/myagent
            daemon_bin = home / '.myagent/packages/daemon/releases/0.172.0-arm64/bin/myagent'
            daemon_bin.parent.mkdir(parents=True)
            daemon_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            daemon_bin.chmod(0o755)

            # Unrelated third-party copy in ~/OtherProject/vendor/myagent (must NOT be swept in)
            unrelated_bin = home / 'OtherProject/vendor/myagent'
            unrelated_bin.parent.mkdir(parents=True)
            unrelated_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            unrelated_bin.chmod(0o755)

            fake_codesign = Mock(stderr='Identifier=myagent\nTeamIdentifier=TEAM123456\n', stdout='', returncode=0)
            m = {'user': 'tester', 'home': str(home)}
            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps.cmd', return_value=fake_codesign
            ):
                info = protected_apps.inspect_cli(str(main_bin), m)
            expected_prefix = str(home / '.myagent/packages/daemon/releases') + '/'
            self.assertEqual(info.get('extraPrefixes'), [expected_prefix])

            manifest = {**m, 'apps': [info]}
            # Companion daemon is matched in matches(), regexes(), and survives version bumps (0.172 -> 0.173)
            next_ver = str(home / '.myagent/packages/daemon/releases/0.173.0-arm64/bin/myagent')
            self.assertTrue(protected_apps.matches(next_ver, manifest))
            self.assertFalse(protected_apps.matches(str(unrelated_bin), manifest))
            pats = protected_apps.regexes(manifest)
            self.assertTrue(any('releases/' in p for p in pats))

    def test_runtime_audit_catches_uncovered_companion_daemon_and_kills_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            daemon_bin = home / '.myagent/packages/daemon/releases/0.9.0/bin/myagent'
            daemon_bin.parent.mkdir(parents=True)
            daemon_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            daemon_bin.chmod(0o755)

            # Saved config does NOT yet have extraPrefixes (simulating companion downloaded after config commit)
            manifest = {
                'user': 'tester',
                'home': str(home),
                'apps': [
                    {
                        'kind': 'cli',
                        'path': str(home / '.local/bin/myagent'),
                        'name': 'myagent',
                        'bundleID': 'myagent',
                        'teamID': 'TEAM123456',
                        'executable': str(home / '.local/bin/myagent'),
                        'matchPrefix': '',
                    }
                ],
            }

            with patch('protected_apps._cached_codesign_identity', return_value=('TEAM123456', 'myagent')):
                self.assertTrue(protected_apps.unmatched_companion_process(str(daemon_bin), manifest))
                self.assertFalse(
                    protected_apps.unmatched_companion_process(str(home / 'OtherApp/bin/myagent'), manifest)
                )
                # protected_processes() catches it for arm/trip kill
                with patch('guardlib.processes', return_value={4321: str(daemon_bin), 9999: '/usr/bin/sleep'}):
                    found = guardlib.protected_processes(manifest)
                self.assertEqual(found, {4321: str(daemon_bin)})

    def test_real_codex_inspect_discovers_app_server_daemon_if_present(self):
        codex_path = Path.home() / '.local/bin/codex'
        daemon_dir = Path.home() / '.codex/packages/app-server-daemon/releases'
        if not codex_path.exists() or not daemon_dir.is_dir():
            self.skipTest('codex or app-server-daemon not installed on this host')
        m = {'user': Path.home().name, 'home': str(Path.home())}
        info = protected_apps.inspect_cli(str(codex_path), m)
        self.assertIn(str(daemon_dir) + '/', info.get('extraPrefixes', []))


class TtyResetTests(unittest.TestCase):
    def test_process_ttys_extracts_only_interactive_pty_devices(self):
        with patch('guardlib.cmd', return_value=Mock(stdout='ttys003\n??\nttys012\nconsole\n')):
            ttys = guardlib._process_ttys([101, 102, 103, 104])
        self.assertEqual(ttys, {'/dev/ttys003', '/dev/ttys012'})

    def test_reset_ttys_writes_ansi_cleanup_only_to_char_devices(self):
        written = []
        fake_stat = Mock(st_mode=stat.S_IFCHR | 0o620)
        with patch('guardlib.os.lstat', return_value=fake_stat), patch(
            'guardlib.os.open', return_value=42
        ) as mock_open, patch('guardlib.os.write', side_effect=lambda fd, b: written.append((fd, b)) or len(b)), patch(
            'guardlib.os.close'
        ) as mock_close:
            guardlib._reset_ttys({'/dev/ttys004', '/tmp/not-a-tty'})
        mock_open.assert_called_once_with('/dev/ttys004', os.O_WRONLY | os.O_NOCTTY | os.O_NONBLOCK)
        mock_close.assert_called_once_with(42)
        self.assertEqual(written[0][1], guardlib.TUI_RESET_SEQUENCE)
        self.assertIn(b'\x1b[?1003l', written[0][1])
        self.assertIn(b'\x1b[?1006l', written[0][1])


class FaultTripEnforcementTests(unittest.TestCase):
    def _resident(self):
        r = make_resident(self)
        r.m = {'interface': 'en0', 'apps': [{'path': '/Applications/ChatGPT.app', 'executable': '/Applications/ChatGPT.app/Contents/MacOS/ChatGPT'}]}
        r.state = {'phase': 'GUARDED', 'strictLaunchGateAvailable': True}
        r.fw = Mock()
        r.gate = Mock()
        r.cooldown = Cooldown()
        r.business_gateway = Mock()
        r.network_watcher = Mock()
        r.core_watcher = Mock()
        r.connectivity = Mock()
        r.frozen = {}
        r.emit = Mock()
        return r

    def test_trip_enforces_exact_fail_closed_order_including_connection_drain(self):
        r = self._resident()
        order = []
        r.business_gateway.close_tunnels.side_effect = lambda: order.append('close_tunnels')
        r.fw.load.side_effect = lambda rules: order.append('pf_block')
        r.gate.block.side_effect = lambda: order.append('santa_lock')

        def fake_stop(m):
            order.append('kill_apps')
            return {'signalled': [1234], 'remaining': [], 'stableZero': True}

        def fake_close_conns(m):
            order.append('close_clash_conns')
            return ['conn-1']

        with tempfile.TemporaryDirectory() as tmp, patch('resident.BASE', Path(tmp)), patch(
            'resident.transition'
        ), patch('resident.stop_protected_apps', side_effect=fake_stop), patch(
            'resident.close_protected_connections', side_effect=fake_close_conns
        ):
            r.trip('IP_CHANGED')

        self.assertEqual(order, ['close_tunnels', 'pf_block', 'santa_lock', 'kill_apps', 'close_clash_conns'])
        self.assertEqual(r.state['phase'], 'COOLDOWN')
        self.assertEqual(r.state['faultClosedConnections'], 1)
        self.assertIsNotNone(r.cooldown.deadline)

    def test_trip_reports_connections_it_could_not_close(self):
        r = self._resident()
        with tempfile.TemporaryDirectory() as tmp, patch('resident.BASE', Path(tmp)), patch(
            'resident.transition'
        ), patch('resident.stop_protected_apps', return_value={'signalled': [], 'remaining': [], 'stableZero': True}), patch(
            'resident.close_protected_connections', side_effect=RuntimeError('controller unreachable')
        ):
            r.trip('IP_CHANGED')

        self.assertEqual(r.state['phase'], 'COOLDOWN')
        self.assertIsNone(r.state['faultClosedConnections'])
        self.assertEqual(r.state['faultCloseError'], 'controller unreachable')
        self.assertEqual(r.emit.call_args_list[-1].kwargs['closeError'], 'controller unreachable')

    def test_trip_still_locks_santa_and_kills_apps_even_if_pf_block_fails(self):
        r = self._resident()
        r.fw.load.side_effect = RuntimeError('pfctl failed')
        with tempfile.TemporaryDirectory() as tmp, patch('resident.BASE', Path(tmp)), patch(
            'resident.transition'
        ), patch(
            'resident.stop_protected_apps',
            return_value={'signalled': [5678], 'remaining': [], 'stableZero': True},
        ) as mock_stop, patch('resident.close_protected_connections', return_value=[]):
            with self.assertRaisesRegex(RuntimeError, 'pfctl failed'):
                r.trip('TUN_DOWN')

        r.business_gateway.close_tunnels.assert_called_once()
        r.gate.block.assert_called_once()
        mock_stop.assert_called_once()
        self.assertEqual(r.state['phase'], 'ERROR')
        self.assertIsNone(r.cooldown.deadline)


class CompanionRefreshOnArmTests(unittest.TestCase):
    def test_refresh_bundle_updates_overlay_without_touching_route_or_exit_ip(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            orig_cfg = home / 'clash.yaml'
            orig_cfg.write_text('rules:\n  - DOMAIN,example.com,DIRECT\n  - MATCH,PROXY\n')
            _, orig_sha = configuration.read_yaml(orig_cfg)

            main_bin = home / '.local/bin/myagent'
            main_bin.parent.mkdir(parents=True)
            main_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            main_bin.chmod(0o755)

            # New companion daemon downloaded after initial config save
            daemon_bin = home / '.myagent/packages/daemon/releases/0.172.0/bin/myagent'
            daemon_bin.parent.mkdir(parents=True)
            daemon_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            daemon_bin.chmod(0o755)

            bundle = {
                'manifest': {
                    'user': 'tester',
                    'home': str(home),
                    'originalConfig': str(orig_cfg),
                    'originalHash': orig_sha,
                    'gatewayPort': 17891,
                    'expectedIP': '24.249.30.21',
                    'frontIP': '1.2.3.4',
                    'landingIP': '5.6.7.8',
                    'apps': [
                        {
                            'kind': 'cli',
                            'path': str(main_bin),
                            'name': 'myagent',
                            'bundleID': 'myagent',
                            'teamID': 'TEAM123456',
                            'executable': str(main_bin),
                            'matchPrefix': '',
                        }
                    ],
                },
                'sidecar': {'proxies': []},
                'overlay': {'rules': ['MATCH,PROXY']},
            }

            fake_codesign = Mock(stderr='Identifier=myagent\nTeamIdentifier=TEAM123456\n', stdout='', returncode=0)
            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps.cmd', return_value=fake_codesign
            ):
                changed = configuration.refresh_bundle(bundle)
                self.assertTrue(changed)
                # Second call is a clean no-op
                self.assertFalse(configuration.refresh_bundle(bundle))

            expected_prefix = str(home / '.myagent/packages/daemon/releases') + '/'
            self.assertEqual(bundle['manifest']['apps'][0]['extraPrefixes'], [expected_prefix])
            self.assertEqual(bundle['manifest']['expectedIP'], '24.249.30.21')
            self.assertEqual(bundle['manifest']['frontIP'], '1.2.3.4')
            self.assertEqual(bundle['manifest']['landingIP'], '5.6.7.8')
            rules = bundle['overlay']['rules']
            self.assertTrue(any('releases/' in r and r.endswith(',GUARD_FIXED_V4') for r in rules))
            self.assertTrue(any('releases/' in r and r.endswith(',REJECT') for r in rules))
            self.assertEqual(rules[-2:], ['DOMAIN,example.com,DIRECT', 'MATCH,PROXY'])

    def test_refresh_bundle_refuses_changed_team_or_unselected_nodes(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            orig_cfg = home / 'clash.yaml'
            orig_cfg.write_text('rules:\n  - MATCH,DIRECT\n')
            main_bin = home / '.local/bin/myagent'
            main_bin.parent.mkdir(parents=True)
            main_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            main_bin.chmod(0o755)
            bundle = {
                'manifest': {
                    'user': 'tester',
                    'home': str(home),
                    'originalConfig': str(orig_cfg),
                    'originalHash': 'deadbeef',
                    'expectedIP': '24.249.30.21',
                    'apps': [
                        {
                            'kind': 'cli',
                            'path': str(main_bin),
                            'name': 'myagent',
                            'bundleID': 'myagent',
                            'teamID': 'TEAM123456',
                            'executable': str(main_bin),
                            'matchPrefix': '',
                        }
                    ],
                },
                'overlay': {'rules': ['MATCH,DIRECT']},
            }
            bundle['manifest']['originalHash'] = configuration.read_yaml(orig_cfg)[1]
            fake_bad_team = Mock(stderr='Identifier=myagent\nTeamIdentifier=EVIL999999\n', stdout='', returncode=0)
            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps.cmd', return_value=fake_bad_team
            ):
                with self.assertRaisesRegex(ValueError, '签名身份已变化'):
                    configuration.refresh_bundle(bundle)

            bundle['manifest']['originalHash'] = 'deadbeef'
            fake_ok_team = Mock(stderr='Identifier=myagent\nTeamIdentifier=TEAM123456\n', stdout='', returncode=0)
            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps.cmd', return_value=fake_ok_team
            ):
                # A changed main config is followed only for selected nodes; without them it is refused.
                with self.assertRaisesRegex(ValueError, '尚未设定线路'):
                    configuration.refresh_bundle(bundle)


if __name__ == '__main__':
    unittest.main()
