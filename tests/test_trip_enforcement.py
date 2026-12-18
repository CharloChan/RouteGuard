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


class DescendantKillAndCompanionPrefixTests(unittest.TestCase):
    def test_protected_descendants_finds_ppid_tree_and_responsible_daemons_while_excluding_system_and_infra(self):
        procs = {
            100: '/Applications/Agent.app/Contents/MacOS/Agent',
            101: '/opt/homebrew/bin/node',  # direct MCP child
            102: '/usr/local/bin/uvx',  # grandchild of MCP child
            103: '/Users/tester/.local/bin/worker',  # double-forked ppid=1, responsible=100
            104: '/System/Library/Frameworks/WebKit.framework/XPCServices/Networking',  # /System/ excluded
            105: '/Applications/Clash Party.app/Contents/MacOS/Clash Party',  # Mihomo-family proxy excluded
            106: '/Users/tester/Applications/线路保护.app/Contents/MacOS/RouteGuard',  # RouteGuard GUI excluded
            107: '/Applications/Clash Verge.app/Contents/MacOS/clash-verge',  # Clash excluded
            108: '/usr/local/bin/root-helper',  # uid=0 excluded
            109: '/Applications/Safari.app/Contents/MacOS/Safari',  # unrelated app
        }
        meta = {
            100: (1, 501),
            101: (100, 501),
            102: (101, 501),
            103: (1, 501),
            104: (100, 501),
            105: (100, 501),
            106: (100, 501),
            107: (100, 501),
            108: (100, 0),
            109: (1, 501),
        }
        resp_map = {103: 100, 109: 109}
        with patch('guardlib._responsible_pid', side_effect=lambda p: resp_map.get(p, -1)):
            found = guardlib.protected_descendants({100}, procs=procs, m={'uid': 501}, meta=meta)
        self.assertEqual(found, {101: procs[101], 102: procs[102], 103: procs[103]})

    def test_stop_protected_apps_tracks_orphaned_descendant_past_parent_exit_until_sigkill(self):
        import signal

        manifest = {
            'uid': 501,
            'apps': [{'path': '/Applications/Agent.app', 'executable': '/Applications/Agent.app/Contents/MacOS/Agent'}],
        }
        live = {
            200: '/Applications/Agent.app/Contents/MacOS/Agent',
            201: '/opt/homebrew/bin/node',
            999: '/Applications/WeChat.app/Contents/MacOS/WeChat',
        }
        meta = {200: (1, 501), 201: (200, 501), 999: (1, 501)}
        signals_sent = []
        clock = [100.0]

        def fake_continuous():
            return clock[0]

        def fake_sleep(dt):
            clock[0] += 0.5

        def fake_kill(pid, sig):
            signals_sent.append((pid, sig))
            if pid == 200 and sig == signal.SIGTERM:
                # Parent exits on SIGTERM; child 201 ignores SIGTERM and gets reparented to PID 1.
                live.pop(200, None)
                meta[201] = (1, 501)
            elif pid == 201 and sig == signal.SIGKILL:
                live.pop(201, None)

        with patch('guardlib.processes', side_effect=lambda: dict(live)), patch(
            'guardlib._process_tree_meta', side_effect=lambda: dict(meta)
        ), patch('guardlib._responsible_pid', return_value=-1), patch(
            'guardlib._process_ttys', return_value=set()
        ), patch('guardlib.continuous', side_effect=fake_continuous), patch(
            'guardlib.time.sleep', side_effect=fake_sleep
        ), patch('guardlib.os.kill', side_effect=fake_kill):
            res = guardlib.stop_protected_apps(manifest)

        self.assertTrue(res['stableZero'])
        self.assertEqual(res['remaining'], [])
        self.assertEqual(res['signalled'], [200, 201])
        self.assertEqual(res['descendantsSignalled'], [201])
        # Parent received SIGTERM first, orphan received SIGTERM then SIGKILL after grace window; WeChat untouched.
        self.assertIn((200, signal.SIGTERM), signals_sent)
        self.assertIn((201, signal.SIGTERM), signals_sent)
        self.assertIn((201, signal.SIGKILL), signals_sent)
        self.assertFalse(any(pid == 999 for pid, _ in signals_sent))

    def test_stop_protected_apps_defers_helpers_while_main_app_quits_gracefully(self):
        import signal

        manifest = {
            'uid': 501,
            'apps': [
                {'path': '/Applications/Claude.app', 'executable': '/Applications/Claude.app/Contents/MacOS/Claude'},
                {'path': '/Applications/Other.app', 'executable': '/Applications/Other.app/Contents/MacOS/Other'},
            ],
        }
        live = {
            300: '/Applications/Claude.app/Contents/MacOS/Claude',
            301: '/Applications/Claude.app/Contents/Frameworks/Claude Helper (GPU).app/Contents/MacOS/Claude Helper (GPU)',
            401: '/Applications/Other.app/Contents/Frameworks/Other Helper.app/Contents/MacOS/Other Helper',
        }
        signals_sent = []
        clock = [100.0]

        def fake_continuous():
            return clock[0]

        def fake_sleep(dt):
            clock[0] += 0.2
            # Simulate Claude finishing onQuitCleanup after ~0.2s and cleanly closing its GPU Helper.
            if clock[0] >= 100.2 and (300, signal.SIGTERM) in signals_sent:
                live.pop(300, None)
                live.pop(301, None)

        def fake_kill(pid, sig):
            signals_sent.append((pid, sig))
            if pid == 401 and sig == signal.SIGTERM:
                live.pop(401, None)

        with patch('guardlib.processes', side_effect=lambda: dict(live)), patch(
            'guardlib.protected_descendants', return_value={}
        ), patch('guardlib._process_ttys', return_value=set()), patch(
            'guardlib.continuous', side_effect=fake_continuous
        ), patch('guardlib.time.sleep', side_effect=fake_sleep), patch(
            'guardlib.os.kill', side_effect=fake_kill
        ):
            res = guardlib.stop_protected_apps(manifest)

        self.assertTrue(res['stableZero'])
        self.assertIn((300, signal.SIGTERM), signals_sent)
        self.assertIn((401, signal.SIGTERM), signals_sent)
        # GPU Helper must NOT be killed prematurely while Claude main is shutting down cleanly.
        self.assertFalse(any(pid == 301 for pid, _ in signals_sent))

    def test_stop_protected_apps_force_kills_hung_main_and_helpers_after_grace(self):
        import signal

        manifest = {
            'uid': 501,
            'apps': [
                {'path': '/Applications/Claude.app', 'executable': '/Applications/Claude.app/Contents/MacOS/Claude'},
            ],
        }
        live = {
            310: '/Applications/Claude.app/Contents/MacOS/Claude',
            311: '/Applications/Claude.app/Contents/Frameworks/Claude Helper (GPU).app/Contents/MacOS/Claude Helper (GPU)',
        }
        events = []
        clock = [100.0]

        def fake_continuous():
            return clock[0]

        def fake_sleep(dt):
            clock[0] += 0.3

        def fake_kill(pid, sig):
            events.append((round(clock[0] - 100.0, 2), pid, sig))
            if sig == signal.SIGKILL:
                live.pop(pid, None)

        with patch('guardlib.processes', side_effect=lambda: dict(live)), patch(
            'guardlib.protected_descendants', return_value={}
        ), patch('guardlib._process_ttys', return_value=set()), patch(
            'guardlib.continuous', side_effect=fake_continuous
        ), patch('guardlib.time.sleep', side_effect=fake_sleep), patch(
            'guardlib.os.kill', side_effect=fake_kill
        ):
            res = guardlib.stop_protected_apps(manifest)

        self.assertTrue(res['stableZero'])
        self.assertEqual(res['remaining'], [])
        # Main receives SIGTERM at t=0; GPU helper is NEVER hit with SIGTERM while main is alive.
        # At force_kill_at (>=2.6s), main is SIGKILL'd FIRST, and GPU helper is SIGKILL'd strictly after main exits!
        self.assertIn((0.0, 310, signal.SIGTERM), events)
        self.assertFalse(any(pid == 311 and sig == signal.SIGTERM for _, pid, sig in events))
        main_kill = next(t for t, pid, sig in events if pid == 310 and sig == signal.SIGKILL)
        helper_kill = next(t for t, pid, sig in events if pid == 311 and sig == signal.SIGKILL)
        self.assertGreaterEqual(main_kill, 2.6)
        self.assertGreater(helper_kill, main_kill)

    def test_discovers_same_team_private_node_runtime_and_generalizes_versioned_companion_prefixes(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            # 1. Private vendor-signed `node` inside Codex runtime-generations (must be discovered, BINARY-only)
            codex_node = home / 'Library/Application Support/Codex/artifact-sessions/runtime-generations/generation-NgPjG1/runtime/bin/node'
            codex_node.parent.mkdir(parents=True)
            codex_node.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            codex_node.chmod(0o755)

            # 2. Versioned Claude embedded app inside Library/Application Support/Claude/claude-code/<ver>/<hash>/claude.app
            claude_bin = home / 'Library/Application Support/Claude/claude-code/2.1.334/0a42002829ef/claude.app/Contents/MacOS/claude'
            claude_bin.parent.mkdir(parents=True)
            claude_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            claude_bin.chmod(0o755)

            # 3. Third-party unsigned `node` inside Codex data root (must NOT be swept in)
            foreign_node = home / 'Library/Application Support/Codex/other/node'
            foreign_node.parent.mkdir(parents=True)
            foreign_node.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            foreign_node.chmod(0o755)

            def fake_ident(path):
                p = str(path)
                if 'generation-NgPjG1' in p:
                    return ('2DC432GLL2', 'node')
                if 'claude-code' in p:
                    return ('Q6L2SF6YDW', 'com.anthropic.claude-code')
                return ('OTHERTEAM1', 'node')

            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps._cached_codesign_identity', side_effect=fake_ident
            ):
                codex_bins, codex_prefs = protected_apps._discover_companion_binaries(
                    'ChatGPT', 'com.openai.codex', '2DC432GLL2', '/Applications/ChatGPT.app/Contents/MacOS/ChatGPT', home
                )
                claude_bins, claude_prefs = protected_apps._discover_companion_binaries(
                    'Claude', 'com.anthropic.claudefordesktop', 'Q6L2SF6YDW', '/Applications/Claude.app/Contents/MacOS/Claude', home
                )

            self.assertEqual([b['path'] for b in codex_bins], [codex_node])
            self.assertEqual(
                codex_prefs,
                [str(home / 'Library/Application Support/Codex/artifact-sessions/runtime-generations') + '/'],
            )
            self.assertEqual([b['path'] for b in claude_bins], [claude_bin])
            self.assertEqual(claude_prefs, [str(home / 'Library/Application Support/Claude/claude-code') + '/'])

            # Inventory marks private vendor `node` with scopedSigningID=False (SHA-256 BINARY lock only).
            inv_items = []
            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps._cached_codesign_identity', side_effect=fake_ident
            ), patch('protected_apps.cmd', return_value=Mock(stdout='', stderr='', returncode=0)):
                protected_apps._append_companion_inventory(
                    {
                        'name': 'ChatGPT',
                        'bundleID': 'com.openai.codex',
                        'teamID': '2DC432GLL2',
                        'executable': '/Applications/ChatGPT.app/Contents/MacOS/ChatGPT',
                        'path': '/Applications/ChatGPT.app',
                        'kind': 'app',
                    },
                    {'home': str(home)},
                    inv_items,
                    set(),
                )
            self.assertEqual(len(inv_items), 1)
            self.assertFalse(inv_items[0]['scopedSigningID'])
            self.assertEqual(inv_items[0]['signingID'], '2DC432GLL2:node')

            # unmatched_companion_process catches same-TeamID private node, rejects foreign-TeamID node.
            m = {
                'home': str(home),
                'apps': [{'name': 'ChatGPT', 'bundleID': 'com.openai.codex', 'teamID': '2DC432GLL2', 'path': '/Applications/ChatGPT.app'}],
            }
            with patch('protected_apps._cached_codesign_identity', side_effect=fake_ident):
                self.assertTrue(protected_apps.unmatched_companion_process(str(codex_node), m))
                self.assertFalse(protected_apps.unmatched_companion_process(str(foreign_node), m))

    def test_cli_match_prefix_generalizes_hash_versions_without_touching_frameworks(self):
        t3_ag = Path('/Users/u/.t3/tools/antigravity-acp/darwin-arm64/versions/cb909cb8f3d72d2681b7f024fb7d95b58ef7fdffbca8f762bb839685b3f17ad5/antigravity')
        self.assertEqual(
            protected_apps._cli_match_prefix(t3_ag),
            '/Users/u/.t3/tools/antigravity-acp/darwin-arm64/versions/',
        )
        claude_ver = Path('/Users/u/.local/share/claude/versions/2.1.332')
        self.assertEqual(
            protected_apps._cli_match_prefix(claude_ver),
            '/Users/u/.local/share/claude/versions/',
        )
        fw_bin = Path('/Applications/Foo.app/Contents/Frameworks/Bar.framework/Versions/A/Bar')
        self.assertEqual(protected_apps._cli_match_prefix(fw_bin), '')

    def test_self_signed_app_supported_with_binary_hash_only_while_routeguard_and_broken_sigs_rejected(self):
        import plistlib

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            apps_dir = root / 'Applications'
            apps_dir.mkdir(parents=True)

            def make_app(name, bid, exec_name='MainBin', macho=True):
                bundle = apps_dir / f'{name}.app'
                (bundle / 'Contents/MacOS').mkdir(parents=True)
                (bundle / 'Contents/Info.plist').write_bytes(
                    plistlib.dumps({'CFBundleIdentifier': bid, 'CFBundleExecutable': exec_name, 'CFBundleName': name})
                )
                main = bundle / 'Contents/MacOS' / exec_name
                main.write_bytes((b'\xcf\xfa\xed\xfe' + b'\x00' * 32) if macho else b'#!/bin/sh\necho hi\n')
                main.chmod(0o755)
                return bundle, main

            t3_bundle, t3_main = make_app('SelfSigned', 'com.example.selfsigned', 'SelfSigned')
            helper = t3_bundle / 'Contents/Resources/rg'
            helper.parent.mkdir(parents=True)
            helper.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x01' * 32)
            helper.chmod(0o755)

            rg_bundle, _ = make_app('RouteGuard', 'local.routeguard.app', 'RouteGuard')
            script_bundle, _ = make_app('ScriptApp', 'com.example.script', 'run.sh', macho=False)

            m = {'user': 'tester', 'home': str(root)}
            orig_path = protected_apps.Path

            # Allow temp root/Applications by pointing /Users/tester/Applications to root/Applications
            def fake_cmd(args, **kwargs):
                if args[:3] == ['/usr/bin/codesign', '-dv', '--verbose=4']:
                    target = args[3]
                    if target.endswith('/rg'):
                        return Mock(stderr='Identifier=rg\nTeamIdentifier=UPSTREAM99\nFormat=Mach-O thin\n', stdout='', returncode=0)
                    return Mock(stderr='Identifier=com.example.selfsigned\nTeamIdentifier=not set\nSignature=adhoc\n', stdout='', returncode=0)
                if args[:3] == ['/usr/bin/codesign', '--verify', '--ignore-resources']:
                    return Mock(stderr='', stdout='', returncode=0)
                if args[:3] == ['/usr/bin/codesign', '-d', '--entitlements']:
                    return Mock(stderr='', stdout='', returncode=0)
                return Mock(stderr='', stdout='', returncode=0)

            # Put apps under root/tester/Applications to match Path('/Users') / m['user'] / 'Applications'.
            user_apps = root / 'tester/Applications'
            user_apps.parent.mkdir(parents=True)
            apps_dir.rename(user_apps)
            t3_bundle = user_apps / 'SelfSigned.app'
            rg_bundle = user_apps / 'RouteGuard.app'
            script_bundle = user_apps / 'ScriptApp.app'

            with patch('protected_apps._is_macho_executable', side_effect=lambda p: p.read_bytes().startswith(b'\xcf\xfa\xed\xfe')), patch(
                'protected_apps.cmd', side_effect=fake_cmd
            ), patch('protected_apps.Path', side_effect=lambda *a: root if a == ('/Users',) else orig_path(*a)):
                # 1. Self-signed app is eligible with teamID='' and pure SHA-256 inventory (scopedSigningID=False).
                info = protected_apps.inspect_app(str(t3_bundle), m)
                self.assertEqual(info['teamID'], '')
                self.assertEqual(info['bundleID'], 'com.example.selfsigned')
                items = protected_apps.inventory({**m, 'apps': [info]})
                self.assertEqual(len(items), 2)
                self.assertTrue(all(x['signingID'] == '' and x['scopedSigningID'] is False and len(x['sha256']) == 64 for x in items))

                # 2. RouteGuard itself (local.routeguard.app) is strictly forbidden even though self-signed.
                with self.assertRaisesRegex(ValueError, '系统、代理和保护组件不能加入退出名单'):
                    protected_apps.inspect_app(str(rg_bundle), m)

                # 3. Non-Mach-O shell wrapper .app is rejected.
                with self.assertRaisesRegex(ValueError, '仅支持原生 Mach-O 独立应用'):
                    protected_apps.inspect_app(str(script_bundle), m)

            # 4. Self-signed app with tampered/broken signature fails codesign --verify and is rejected.
            def broken_verify(args, **kwargs):
                if args[:3] == ['/usr/bin/codesign', '--verify', '--ignore-resources']:
                    return Mock(stderr='invalid signature', stdout='', returncode=1)
                return fake_cmd(args, **kwargs)

            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps.cmd', side_effect=broken_verify
            ), patch('protected_apps.Path', side_effect=lambda *a: root if a == ('/Users',) else orig_path(*a)):
                with self.assertRaisesRegex(ValueError, '签名校验失败'):
                    protected_apps.inspect_app(str(t3_bundle), m)

    def test_companion_discovery_skips_aside_staging_and_generalizes_atomic_swap_slots(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            data_root = home / 'Library/Application Support/Claude'
            active_bin = data_root / 'claude-code-fixed/a/claude.app/Contents/MacOS/claude'
            aside_bin = data_root / 'claude-code-fixed/a/aside/claude.app/Contents/MacOS/claude'
            for path in (active_bin, aside_bin):
                path.parent.mkdir(parents=True)
                path.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
                path.chmod(0o755)

            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps._cached_codesign_identity', return_value=('Q6L2SF6YDW', 'com.anthropic.claude-code')
            ):
                bins, prefs = protected_apps._discover_companion_binaries(
                    'Claude', 'com.anthropic.claudefordesktop', 'Q6L2SF6YDW', '/Applications/Claude.app/Contents/MacOS/Claude', home
                )

            self.assertEqual([b['path'] for b in bins], [active_bin])
            self.assertEqual(prefs, [str(data_root / 'claude-code-fixed') + '/'])
            # Generalized prefix covers atomic flip from slot `a` to slot `b`
            slot_b = str(data_root / 'claude-code-fixed/b/claude.app/Contents/MacOS/claude')
            manifest = {'apps': [{'kind': 'app', 'path': '/Applications/Claude.app', 'extraPrefixes': prefs}]}
            self.assertTrue(protected_apps.matches(slot_b, manifest))

    def test_append_companion_inventory_skips_vanished_staging_but_raises_on_real_codesign_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            vanishing = home / 'Library/Application Support/Claude/claude-code/2.1.335/claude.app/Contents/MacOS/claude'
            tampered = home / 'Library/Application Support/Claude/claude-code/2.1.336/claude.app/Contents/MacOS/claude'
            for path in (vanishing, tampered):
                path.parent.mkdir(parents=True)
                path.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
                path.chmod(0o755)

            app_info = {
                'name': 'Claude',
                'bundleID': 'com.anthropic.claudefordesktop',
                'teamID': 'Q6L2SF6YDW',
                'executable': '/Applications/Claude.app/Contents/MacOS/Claude',
                'path': '/Applications/Claude.app',
                'kind': 'app',
            }

            # 1. File vanishes right before codesign completes -> skipped cleanly
            def vanish_mid_verify(args, **kwargs):
                target = Path(args[-1])
                if target == vanishing:
                    target.unlink(missing_ok=True)
                    raise RuntimeError('codesign failed: No such file or directory')
                return Mock(stdout='', stderr='', returncode=0)

            out = []
            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps._cached_codesign_identity', return_value=('Q6L2SF6YDW', 'com.anthropic.claude-code')
            ), patch('protected_apps.cmd', side_effect=vanish_mid_verify):
                protected_apps._append_companion_inventory(app_info, {'home': str(home)}, out, set())
            self.assertEqual([x['path'] for x in out], [str(tampered)])
            self.assertTrue(out[0]['companion'])
            self.assertTrue(out[0]['scopedSigningID'])

            # 2. Existing tampered binary fails codesign -> MUST still raise
            def real_codesign_error(args, **kwargs):
                raise RuntimeError('codesign failed: invalid signature')

            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps._cached_codesign_identity', return_value=('Q6L2SF6YDW', 'com.anthropic.claude-code')
            ), patch('protected_apps.cmd', side_effect=real_codesign_error):
                with self.assertRaisesRegex(RuntimeError, 'invalid signature'):
                    protected_apps._append_companion_inventory(app_info, {'home': str(home)}, [], set())

    def test_inventory_keeps_primary_cli_non_companion_regardless_of_app_order(self):
        import plistlib

        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            app_bundle = home / 'Applications/Claude.app'
            app_exec = app_bundle / 'Contents/MacOS/Claude'
            app_exec.parent.mkdir(parents=True)
            (app_bundle / 'Contents/Info.plist').write_bytes(
                plistlib.dumps({'CFBundleIdentifier': 'com.anthropic.claudefordesktop', 'CFBundleExecutable': 'Claude'})
            )
            app_exec.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x01' * 32)
            app_exec.chmod(0o755)

            cli_dir = home / '.local/share/claude/versions'
            cli_dir.mkdir(parents=True)
            cli_current = cli_dir / '2.1.332'
            cli_old = cli_dir / '2.1.331'
            cli_current.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x02' * 32)
            cli_old.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x03' * 32)
            cli_current.chmod(0o755)
            cli_old.chmod(0o755)

            app_saved = {
                'kind': 'app',
                'name': 'Claude',
                'path': str(app_bundle),
                'bundleID': 'com.anthropic.claudefordesktop',
                'teamID': 'Q6L2SF6YDW',
                'executable': str(app_exec),
            }
            cli_saved = {
                'kind': 'cli',
                'name': 'claude',
                'path': str(home / '.local/bin/claude'),
                'bundleID': 'com.anthropic.claude-code',
                'teamID': 'Q6L2SF6YDW',
                'executable': str(cli_current),
            }
            manifest = {'home': str(home), 'apps': [app_saved, cli_saved]}

            def fake_inspect(path, m):
                return app_saved if path == str(app_bundle) else cli_saved

            def fake_cmd(args, **kwargs):
                if args[:3] == ['/usr/bin/codesign', '-dv', '--verbose=4']:
                    return Mock(stderr='TeamIdentifier=Q6L2SF6YDW\nIdentifier=com.anthropic.claudefordesktop\n', stdout='', returncode=0)
                return Mock(stderr='', stdout='', returncode=0)

            with patch('protected_apps.inspect_app', side_effect=fake_inspect), patch(
                'protected_apps._is_macho_executable', return_value=True
            ), patch(
                'protected_apps._cached_codesign_identity', return_value=('Q6L2SF6YDW', 'com.anthropic.claude-code')
            ), patch('protected_apps.cmd', side_effect=fake_cmd):
                items = {x['path']: x for x in protected_apps.inventory(manifest)}

            # Primary CLI executable must NOT be downgraded to companion even when Claude.app comes first.
            self.assertFalse(items[str(app_exec)].get('companion', False))
            self.assertFalse(items[str(cli_current)].get('companion', False))
            self.assertTrue(items[str(cli_old)].get('companion', False))

    def test_companion_discovery_skips_noindex_and_chromium_cache_dirs(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            data_root = home / 'Library/Application Support/Claude'
            # Executable inside Cache.noindex and GraphiteDawnCache must be ignored without descending.
            cached_exec = data_root / 'Cache.noindex/f_00001'
            dawn_exec = data_root / 'GraphiteDawnCache/data_0'
            real_exec = data_root / 'claude-code-fixed/a/claude.app/Contents/MacOS/claude'
            for path in (cached_exec, dawn_exec, real_exec):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
                path.chmod(0o755)

            with patch('protected_apps._is_macho_executable', return_value=True), patch(
                'protected_apps._cached_codesign_identity', return_value=('Q6L2SF6YDW', 'com.anthropic.claude-code')
            ):
                bins, prefs = protected_apps._discover_companion_binaries(
                    'Claude',
                    'com.anthropic.claudefordesktop',
                    'Q6L2SF6YDW',
                    '/Applications/Claude.app/Contents/MacOS/Claude',
                    home,
                    '/Applications/Claude.app/Contents/',
                )
            self.assertEqual([str(b['path']) for b in bins], [str(real_exec)])
            self.assertEqual(prefs, [str(data_root / 'claude-code-fixed') + '/'])


if __name__ == '__main__':
    unittest.main()
