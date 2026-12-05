import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import configuration
import protected_apps
import redact
from guard_service import Guard
from health import Health
from resident import Resident
from support import make_resident


class Generate204DiagnosticTests(unittest.TestCase):
    def test_204_diagnostic_runs_only_when_both_exit_probes_fail(self):
        from guard_service import probe_exit
        gateway = Mock()
        gateway.trace.snapshot.return_value = {'requests': [], 'active': 0, 'peakActive': 1, 'rejected': 0}

        # Success path: probe_connectivity_204 is NEVER called
        ok_out = Mock(returncode=0, stdout='{"ip":"24.249.30.21"}\n__GUARD_METRICS__{}', stderr='')
        with patch('guard_service.cmd', return_value=ok_out), patch('guard_service.probe_connectivity_204') as mock_204:
            res = probe_exit(gateway, 50002, None)
        self.assertEqual(len(res), 2)
        mock_204.assert_not_called()

        # Both failed path: probe_connectivity_204 runs once and annotates samples
        fail_out = Mock(returncode=28, stdout='\n__GUARD_METRICS__{}', stderr='timed out')
        with patch('guard_service.cmd', return_value=fail_out), patch(
            'guard_service.probe_connectivity_204', return_value=True
        ) as mock_204:
            res = probe_exit(gateway, 50002, None)
        mock_204.assert_called_once_with(50002, None)
        self.assertTrue(all(r.get('connectivity204') is True for r in res))

    def test_health_samples_distinguishes_blocked_detection_domain_from_dead_node(self):
        h = Health()
        h.begin()
        h.samples(
            [
                {'service': 'https://api.ipify.org?format=json', 'ip': None, 'code': 28, 'connectivity204': True},
                {'service': 'https://www.cloudflare.com/cdn-cgi/trace', 'ip': None, 'code': 28, 'connectivity204': True},
            ],
            '24.249.30.21',
        )
        self.assertEqual(h.rows['exit']['status'], 'failed')
        self.assertIn('204 连通', h.rows['exit']['detail'])
        self.assertTrue(any(ev['label'] == '204 旁路诊断' for ev in h.rows['exit']['evidence']))

        h2 = Health()
        h2.begin()
        h2.samples(
            [
                {'service': 'https://api.ipify.org?format=json', 'ip': None, 'code': 28, 'connectivity204': False},
                {'service': 'https://www.cloudflare.com/cdn-cgi/trace', 'ip': None, 'code': 28, 'connectivity204': False},
            ],
            '24.249.30.21',
        )
        self.assertEqual(h2.rows['exit']['status'], 'failed')
        self.assertIn('204 诊断均失败', h2.rows['exit']['detail'])


class DiagnosticsRedactionTests(unittest.TestCase):
    def test_redact_text_and_data_removes_secrets_tokens_emails_ansi_and_usernames(self):
        raw = {
            'status': {
                'phase': 'GUARDED',
                'expectedIP': '24.249.30.21',
                'learnedDomains': {'/Users/alice/Applications/Custom.app': ['auth.example.com']},
            },
            'password': 'super-secret-value',
            'nested': [
                '\x1b[31mError at /Users/alice/.local/bin/codex\x1b[0m',
                'Authorization: Bearer abc123XYZ._-token',
                'token=sk-proj1234567890abcdef email=alice@example.com',
                '-----BEGIN PRIVATE KEY-----\nMIIEvQIBADAN\n-----END PRIVATE KEY-----',
            ],
            'count': 24,
        }
        cleaned = redact.redact_data(raw)
        self.assertEqual(cleaned['password'], '[redacted]')
        self.assertEqual(cleaned['count'], 24)
        self.assertEqual(cleaned['status']['phase'], 'GUARDED')
        self.assertIn('~/Applications/Custom.app', cleaned['status']['learnedDomains'])
        self.assertNotIn('/Users/alice/Applications/Custom.app', cleaned['status']['learnedDomains'])
        joined = json.dumps(cleaned, ensure_ascii=False)
        for forbidden in ('super-secret-value', '/Users/alice', 'abc123XYZ', 'sk-proj1234567890', 'alice@example.com', 'MIIEvQIBADAN', '\x1b['):
            self.assertNotIn(forbidden, joined)
        self.assertIn('~/.local/bin/codex', joined)


class KeepAwakeToggleTests(unittest.TestCase):
    def test_keep_awake_spawns_caffeinate_only_while_guarded_and_releases_on_stop(self):
        r = make_resident(self)
        r.state = {'phase': 'PAUSED'}
        r.keep_awake = False
        r._keep_awake_proc = None
        fake_proc = Mock()
        fake_proc.poll.return_value = None

        with tempfile.TemporaryDirectory() as tmp, patch('resident.BASE', Path(tmp)), patch(
            'resident.subprocess.Popen', return_value=fake_proc
        ) as mock_popen:
            r._save_keep_awake(True)
            self.assertTrue(r.keep_awake)
            self.assertTrue(r._load_keep_awake())
            # Still PAUSED -> caffeinate must NOT start
            mock_popen.assert_not_called()

            # Enter GUARDED -> caffeinate starts with -i -w <pid>
            r.state['phase'] = 'GUARDED'
            r._sync_keep_awake()
            mock_popen.assert_called_once()
            args = mock_popen.call_args[0][0]
            self.assertEqual(args[:3], ['/usr/bin/caffeinate', '-i', '-w'])

            # Trip/Pause force_off -> caffeinate terminates cleanly
            r._sync_keep_awake(force_off=True)
            fake_proc.terminate.assert_called_once()
            self.assertIsNone(r._keep_awake_proc)


class MultiClientProviderDiscoveryTests(unittest.TestCase):
    def test_read_source_discovers_provider_cache_in_alternative_mihomo_client_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            cfg_dir = home / 'cfg'
            cfg_dir.mkdir()
            cfg_file = cfg_dir / 'config.yaml'
            cfg_file.write_text(
                'proxies: []\n'
                'proxy-providers:\n'
                '  sub1:\n'
                '    path: providers/sub1.yaml\n'
                'rules:\n'
                '  - MATCH,DIRECT\n'
            )
            party_dir = home / 'Library/Application Support/mihomo-party/providers'
            party_dir.mkdir(parents=True)
            (party_dir / 'sub1.yaml').write_text(
                'proxies:\n'
                '  - name: US-Node\n'
                '    type: ss\n'
                '    server: 1.1.1.1\n'
                '    port: 443\n'
                '    cipher: aes-128-gcm\n'
                '    password: secret\n'
            )
            m = {'uid': 501, 'user': 'tester', 'home': str(home), 'originalConfig': str(cfg_file)}
            with patch('configuration.provider_runtime', return_value=home / 'nonexistent-verge'):
                src = configuration.read_source(m)
            self.assertEqual([n['name'] for n in src['nodes']], ['US-Node'])


class WrappedBundleSupportTests(unittest.TestCase):
    def test_resolve_wrapped_ios_bundle_and_friendly_missing_plist_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            # Incomplete .app gives friendly Chinese message (no raw [Errno 2])
            broken = root / 'Broken.app'
            broken.mkdir()
            with self.assertRaisesRegex(ValueError, '缺少 Info.plist'):
                protected_apps._resolve_app_layout(broken)

            # Valid Apple Silicon iOS WrappedBundle
            ios_app = root / 'SampleIOS.app'
            inner = ios_app / 'Wrapper' / 'SampleIOS.app'
            inner.mkdir(parents=True)
            (inner / 'Info.plist').write_bytes(b'placeholder')
            (ios_app / 'WrappedBundle').symlink_to('Wrapper/SampleIOS.app')
            layout = protected_apps._resolve_app_layout(ios_app)
            self.assertTrue(layout['wrapped'])
            self.assertEqual(layout['info_plist'], inner / 'Info.plist')
            self.assertEqual(layout['match_prefix'], str(ios_app) + '/Wrapper/')

            # Escaping symlink in WrappedBundle is strictly rejected
            escape_app = root / 'Escape.app'
            (escape_app / 'Wrapper').mkdir(parents=True)
            outside = root / 'Outside.app'
            outside.mkdir()
            (outside / 'Info.plist').write_bytes(b'x')
            (escape_app / 'WrappedBundle').symlink_to(outside)
            with self.assertRaisesRegex(ValueError, '缺少 Info.plist'):
                protected_apps._resolve_app_layout(escape_app)

    def test_wrapped_bundle_matches_and_regexes_use_wrapper_prefix(self):
        m = {
            'apps': [
                {
                    'kind': 'app',
                    'path': '/Applications/SampleIOS.app',
                    'matchPrefix': '/Applications/SampleIOS.app/Wrapper/',
                    'executable': '/Applications/SampleIOS.app/Wrapper/SampleIOS.app/SampleIOS',
                }
            ]
        }
        self.assertTrue(protected_apps.matches('/Applications/SampleIOS.app/Wrapper/SampleIOS.app/SampleIOS', m))
        self.assertFalse(protected_apps.matches('/Applications/SampleIOS.app/Contents/MacOS/Other', m))
        self.assertEqual(protected_apps.regexes(m), [r'^/Applications/SampleIOS\.app/Wrapper/.*'])


if __name__ == '__main__':
    unittest.main()
