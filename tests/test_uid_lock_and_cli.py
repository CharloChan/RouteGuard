#!/usr/bin/env python3
"""Tests for UID physical lock, preserved Clash DNS/rules, kqueue core watch, and native CLI protection."""
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'daemon'))

import configuration
import guardlib
import network_watch
import protected_apps
from support import make_resident


class UidLockAndDnsPreservationTests(unittest.TestCase):
    def test_uid_fence_and_block_preserve_uid0_and_block_non_root(self):
        m = {'frontIP': '1.1.1.1', 'frontPort': 443, 'interface': 'en0', 'tun': 'utun4', 'frontTransport': 'udp'}
        rules = guardlib.fence_rules(m)
        self.assertIn('on en0 inet proto tcp from (en0) to any user 0 flags any keep state', rules)
        self.assertIn('on en0 inet proto { udp, icmp } from (en0) to any user 0 keep state', rules)
        self.assertIn('pass quick on utun4 inet all no state label "GUARD_TUN"', rules)
        self.assertIn('block drop quick on ! lo0 all label "GUARD_BLOCK"', rules)
        self.assertNotIn('inet6', rules)

        self.assertIn('user 0', guardlib.BLOCK)
        self.assertIn('GUARD_UID0_OUT', guardlib.BLOCK)
        self.assertIn('GUARD_BLOCK', guardlib.BLOCK)
        self.assertNotIn('GUARD_TUN', guardlib.BLOCK)

    def test_build_bundle_preserves_original_dns_and_rules_with_fake_ip(self):
        orig = {
            'proxies': [],
            'rules': [
                'PROCESS-PATH-REGEX,^/Applications/UURemote\\.app/Contents/.+$,DIRECT',
                'DOMAIN-SUFFIX,uuyc.163.com,DIRECT',
                'MATCH,线路测试',
            ],
            'dns': {
                'enable': True,
                'enhanced-mode': 'redir-host',
                'ipv6': True,
                'nameserver': ['https://dns.alidns.com/dns-query', 'https://doh.pub/dns-query'],
                'proxy-server-nameserver': ['https://doh.pub/dns-query'],
            },
        }
        source = {'original': orig, 'hashes': {'/tmp/orig.yaml': 'abc'}}
        m = {'originalConfig': '/tmp/orig.yaml', 'sidecarPort': 17891, 'gatewayPort': 17892}
        front = {'id': 'f', 'name': 'DMIT', 'private': {'type': 'hysteria2', 'server': '1.2.3.4', 'port': 443, 'password': 'pw', 'sni': 'example.com'}}
        landing = {'id': 'l', 'name': 'Cox02', 'private': {'type': 'socks5', 'server': '5.6.7.8', 'port': 1080}}
        apps = [
            {'kind': 'app', 'path': '/Applications/Claude.app', 'name': 'Claude'},
            {
                'kind': 'cli',
                'path': '/Users/alice/.local/bin/claude',
                'name': 'claude',
                'executable': '/Users/alice/.local/share/claude/versions/2.1.330',
                'matchPrefix': '/Users/alice/.local/share/claude/versions/',
            },
        ]
        bundle = configuration.build_bundle(
            m, source, front, landing, apps, '1.2.3.4', '5.6.7.8', {'tun': {'enable': True, 'device': 'utun4'}}, 'en0'
        )
        dns = bundle['overlay']['dns']
        self.assertEqual(dns['nameserver'], ['https://dns.alidns.com/dns-query', 'https://doh.pub/dns-query'])
        self.assertEqual(dns['enhanced-mode'], 'fake-ip')
        self.assertFalse(dns['ipv6'])
        self.assertTrue(dns['enable'])
        # Top rules protect both desktop app and CLI version prefix; original 3 rules preserved in order after them.
        rules = bundle['overlay']['rules']
        self.assertIn('GUARD_FIXED_V4', rules[1])
        self.assertIn('/Users/alice/\\.local/share/claude/versions/.*', rules[3])
        self.assertEqual(rules[-3:], orig['rules'])


class NativeCliProtectionTests(unittest.TestCase):
    def test_matches_and_regexes_cover_desktop_app_and_cli(self):
        m = {
            'apps': [
                {'kind': 'app', 'path': '/Applications/Claude.app', 'name': 'Claude'},
                {
                    'kind': 'cli',
                    'path': '/Users/alice/.local/bin/claude',
                    'name': 'claude',
                    'executable': '/Users/alice/.local/share/claude/versions/2.1.330',
                    'matchPrefix': '/Users/alice/.local/share/claude/versions/',
                },
                {
                    'kind': 'cli',
                    'path': '/opt/homebrew/bin/codex',
                    'name': 'codex',
                    'executable': '/opt/homebrew/Cellar/codex/0.1.0/bin/codex',
                    'matchPrefix': '',
                },
            ]
        }
        self.assertTrue(protected_apps.matches('/Applications/Claude.app/Contents/MacOS/Claude', m))
        self.assertTrue(protected_apps.matches('/Users/alice/.local/share/claude/versions/2.1.330', m))
        self.assertTrue(protected_apps.matches('/Users/alice/.local/share/claude/versions/2.1.331', m))
        self.assertTrue(protected_apps.matches('/opt/homebrew/Cellar/codex/0.1.0/bin/codex', m))
        self.assertFalse(protected_apps.matches('/Applications/UURemote.app/Contents/MacOS/UURemote', m))
        self.assertFalse(protected_apps.matches('/usr/bin/curl', m))

        regs = protected_apps.regexes(m)
        self.assertEqual(len(regs), 3)
        self.assertTrue(regs[1].endswith('versions/.*'))
        self.assertTrue(regs[2].endswith('bin/codex$'))

    def test_rejects_shared_interpreters_system_bins_and_scripts(self):
        m = {'user': 'alice'}
        for bad in ('/usr/bin/python3', '/bin/zsh', '/usr/bin/curl', '/System/Applications/Utilities/Terminal.app'):
            with self.assertRaises(ValueError):
                protected_apps.inspect_app(bad, m)
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / 'mycli'
            script.write_text('#!/usr/bin/env node\nconsole.log(1)\n')
            script.chmod(0o755)
            with self.assertRaises(ValueError):
                protected_apps.inspect_cli(str(script), m)

    def test_inspect_real_claude_cli_if_present(self):
        claude = Path.home() / '.local/bin/claude'
        if not claude.exists():
            self.skipTest('claude CLI not installed on this host')
        info = protected_apps.inspect_app(str(claude), {'user': os.environ.get('USER', 'alice')})
        self.assertEqual(info['kind'], 'cli')
        self.assertEqual(info['name'], 'claude')
        self.assertEqual(info['teamID'], 'Q6L2SF6YDW')
        self.assertEqual(info['bundleID'], 'com.anthropic.claude-code')
        prefixes = [info.get('matchPrefix', ''), *info.get('extraPrefixes', [])]
        self.assertTrue(any(p.endswith('/versions/') for p in prefixes), prefixes)

    def test_inspect_real_codex_npm_shim_unwraps_to_native_macho(self):
        codex = Path.home() / '.local/bin/codex'
        if not codex.exists():
            self.skipTest('codex CLI not installed on this host')
        info = protected_apps.inspect_app(str(codex), {'user': os.environ.get('USER', 'alice')})
        self.assertEqual(info['kind'], 'cli')
        self.assertEqual(info['name'], 'codex')
        self.assertEqual(info['teamID'], '2DC432GLL2')
        self.assertTrue(info['executable'].endswith('/bin/codex'))
        self.assertTrue(protected_apps._is_macho_executable(Path(info['executable'])))

    def test_streaming_sha256_and_launch_gate_stat_fast_path(self):
        import hashlib
        import json
        import launch_gate

        with tempfile.TemporaryDirectory() as tmp:
            bin_path = Path(tmp) / 'demo_cli'
            payload = b'A' * (2 * 1024 * 1024 + 123)
            bin_path.write_bytes(payload)
            expected = hashlib.sha256(payload).hexdigest()
            self.assertEqual(protected_apps.sha256_file(bin_path), expected)

            manifest = {'apps': [{'kind': 'cli', 'path': str(bin_path), 'executable': str(bin_path)}]}
            items = [{'path': str(bin_path), 'signingID': '', 'sha256': expected, 'scopedSigningID': False}]
            gate = launch_gate.LaunchGate(manifest)
            gate.catalog = Path(tmp) / 'protected-executables.json'
            gate.catalog.write_text(json.dumps(items))
            gate._inventory_stat = protected_apps.inventory_stat_signature(manifest, items)
            gate._last_full_inventory = time.monotonic()

            # Unchanged file must hit stat fast-path without calling full inventory()
            with patch('launch_gate.inventory', side_effect=AssertionError('should use stat fast-path')):
                gate.unchanged()

            # Modifying file invalidates stat signature and triggers full inventory verification
            bin_path.write_bytes(b'B' * 32)
            with patch('launch_gate.inventory', return_value=[{**items[0], 'sha256': 'changed'}]) as inv_mock:
                with self.assertRaises(RuntimeError):
                    gate.unchanged()
                inv_mock.assert_called_once()

    def test_denial_test_follows_santa_log_rotation(self):
        import launch_gate
        from unittest.mock import MagicMock

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            canary = tmp_path / 'GuardExecCanary'
            canary.write_bytes(b'canary-bytes')
            digest = protected_apps.sha256_file(canary)
            santa_log = tmp_path / 'santa.log'
            santa_log.write_text('[2026-11-24T03:29:50.000Z] I santad: action=EXEC|decision=ALLOW\n')

            fake_proc = MagicMock(pid=62399, returncode=-9)
            fake_proc.communicate.return_value = (b'', b'')

            def fake_popen(*args, **kwargs):
                # Simulate newsyslog rotating santa.log right as santad writes the DENY event to the new inode.
                santa_log.rename(tmp_path / 'santa.log.0')
                santa_log.write_text(
                    f'[2026-11-24T03:29:54.449Z] I santad: action=EXEC|decision=DENY|reason=BINARY|sha256={digest}|pid=62399|path={canary.resolve()}|args=x\n'
                )
                return fake_proc

            gate = launch_gate.LaunchGate({'uid': os.getuid(), 'gid': os.getgid()})
            with patch('launch_gate.subprocess.Popen', side_effect=fake_popen):
                self.assertTrue(gate.denial_test(path=canary, log_path=santa_log))
                self.assertEqual(gate.lastEvidence['pid'], 62399)

    def test_wake_ready_uses_native_iokit_marker_and_fullwake_check(self):
        import health
        import resident

        # Verify health TTLs strictly exceed resident polling intervals (no false stale flicker).
        ttls = {k: ttl for k, _, ttl in health.SPECS}
        self.assertNotIn('remote-dns', ttls)
        self.assertGreater(ttls['tcp-leak'], resident.LEAK_PROBE_INTERVAL * 2)
        self.assertGreater(ttls['exit'], resident.EXIT_PROBE_INTERVAL * 2)
        self.assertGreater(ttls['launch'], resident.SECURITY_CHECK_INTERVAL * 2)
        self.assertGreater(ttls['firewall'], resident.STRUCTURE_CHECK_INTERVAL * 2)

        with tempfile.TemporaryDirectory() as tmp:
            run_dir = Path(tmp)
            r = make_resident(self)
            r.sleep_since = 1000.0
            r.m = {'interface': 'en0'}
            with patch('resident.RUN', run_dir):
                # No wake-at marker yet -> returns False without spawning any subprocess
                with patch('resident.cmd', side_effect=AssertionError('should not spawn while asleep')):
                    self.assertFalse(r.wake_ready())

                # Stale wake-at from before sleep_since -> False
                (run_dir / 'wake-at').write_text('999.0\n')
                with patch('resident.cmd', side_effect=AssertionError('stale marker should not spawn')):
                    self.assertFalse(r.wake_ready())

                # Fresh wake-at, but DarkWake (IOPMUserIsActive = No) -> False
                (run_dir / 'wake-at').write_text('1005.0\n')
                dark = subprocess.CompletedProcess([], 0, '      "IOPMUserIsActive" = No\n', '')
                with patch('resident.cmd', return_value=dark):
                    self.assertFalse(r.wake_ready())

                # Fresh wake-at + FullWake (IOPMUserIsActive = Yes), waiting for Wi-Fi -> False
                full = subprocess.CompletedProcess([], 0, '      "IOPMUserIsActive" = Yes\n', '')
                with patch('resident.cmd', return_value=full), patch(
                    'resident.physical_network', side_effect=guardlib.NetworkNotReady('wifi associating')
                ):
                    self.assertFalse(r.wake_ready())

                # Fresh wake-at + FullWake + physical network ready -> True!
                with patch('resident.cmd', return_value=full), patch(
                    'resident.physical_network', return_value={'interface': 'en0'}
                ):
                    self.assertTrue(r.wake_ready())

    def test_canonical_path_fixes_apfs_casing_and_bundle_id_leaf_data_roots(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            real_dir = root / 'Application Support' / 'Claude' / 'vm'
            real_dir.mkdir(parents=True)
            real_file = real_dir / 'DaemonBin'
            real_file.write_bytes(b'ok')
            wrong_case = root / 'Application Support' / 'claude' / 'vm' / 'daemonbin'
            if wrong_case.exists():
                canon = protected_apps._canonical_path(wrong_case)
                self.assertEqual(canon, real_file)

            home = root / 'home'
            (home / '.codex').mkdir(parents=True)
            roots = protected_apps._target_data_roots('ChatGPT', 'com.openai.codex', home)
            self.assertIn(home / '.codex', roots)


class CoreProcessWatcherTests(unittest.TestCase):
    def test_kqueue_watcher_detects_process_exit_immediately(self):
        proc = subprocess.Popen(['/bin/sleep', '5'])
        watcher = network_watch.CoreProcessWatcher()
        try:
            self.assertTrue(watcher.start(pid=proc.pid))
            self.assertFalse(watcher.consume_exit())
            proc.terminate()
            proc.wait(timeout=2)
            self.assertTrue(watcher.exited.wait(timeout=2))
            self.assertTrue(watcher.consume_exit())
            self.assertFalse(watcher.consume_exit())
        finally:
            watcher.stop()
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2)


if __name__ == '__main__':
    unittest.main()
