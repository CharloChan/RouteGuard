import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import guardlib
import launch_gate
import preflight
import proxy_clients
from redact import redact_data
from support import make_resident


SAMPLE_YAML = (
    'mixed-port: 7897\n'
    'external-controller: 127.0.0.1:9090\n'
    'secret: super-secret-key\n'
    'proxies:\n'
    '  - {name: FrontB, type: ss, server: 1.2.3.4, port: 443, cipher: aes-128-gcm, password: p}\n'
    '  - {name: ExitB, type: socks5, server: 5.6.7.8, port: 1080}\n'
    'rules:\n'
    '  - MATCH,DIRECT\n'
)


class SilentSantaBlocklistTests(unittest.TestCase):
    def test_prepare_writes_silent_blocklist_and_upgrades_legacy_blocklist_rules(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp) / 'base'
            run = Path(tmp) / 'run'
            base.mkdir()
            run.mkdir()
            canary = run / 'GuardExecCanary'
            canary.write_bytes(b'canary-bytes')

            fake_items = [
                {
                    'path': '/Applications/Demo.app/Contents/MacOS/Demo',
                    'signingID': 'TEAM123456:com.example.demo',
                    'sha256': 'a' * 64,
                    'scopedSigningID': True,
                },
                {
                    'path': '/Applications/Self.app/Contents/MacOS/Self',
                    'signingID': '',
                    'sha256': 'b' * 64,
                    'scopedSigningID': False,
                },
            ]
            # Seed a legacy noisy BLOCKLIST entry in owned-santa-rules.json
            (base / 'owned-santa-rules.json').write_text(
                json.dumps([{'rule_type': 'BINARY', 'identifier': 'c' * 64, 'policy': 'BLOCKLIST'}])
            )

            with patch.object(launch_gate, 'BASE', base), patch.object(launch_gate, 'RUN', run), patch(
                'launch_gate.inventory', return_value=fake_items
            ), patch('launch_gate.inventory_stat_signature', return_value=('ok',)):
                gate = launch_gate.LaunchGate({'apps': []})
                gate.available = Mock()
                gate.check_foreign = Mock()
                gate.block = Mock()
                gate.prepare()
                owned = gate.owned()

            self.assertTrue(len(owned) >= 4)
            self.assertTrue(all(r['policy'] == 'SILENT_BLOCKLIST' for r in owned))
            self.assertIn(('SIGNINGID', 'TEAM123456:com.example.demo'), {(r['rule_type'], r['identifier']) for r in owned})
            self.assertIn(('BINARY', 'c' * 64), {(r['rule_type'], r['identifier']) for r in owned})


class LoopbackControllerAndRedactionTests(unittest.TestCase):
    def test_loopback_controller_parser_allows_only_local_loopback_and_rejects_remote(self):
        self.assertIsNone(guardlib._parse_loopback_controller('/tmp/mihomo.sock'))
        self.assertEqual(guardlib._parse_loopback_controller('127.0.0.1:9090'), ('127.0.0.1', 9090))
        self.assertEqual(guardlib._parse_loopback_controller('http://localhost:9091'), ('127.0.0.1', 9091))
        for bad in ('192.168.1.5:9090', '8.8.8.8:9090', 'https://127.0.0.1:9090', '127.0.0.1:99999', 'example.com:9090'):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                guardlib._parse_loopback_controller(bad)

    def test_api_sends_bearer_secret_for_loopback_http_controller(self):
        fake_resp = Mock(status=200)
        fake_resp.read.return_value = b'{"tun":{"enable":true,"device":"utun9"}}'
        fake_conn = Mock()
        fake_conn.getresponse.return_value = fake_resp
        with patch('guardlib.http.client.HTTPConnection', return_value=fake_conn) as mock_http:
            res = guardlib.api(
                {'controller': '127.0.0.1:9090', 'controllerSecret': 'tok123', 'uid': 501},
                '/configs',
            )
        mock_http.assert_called_once_with('127.0.0.1', 9090, timeout=2)
        headers = fake_conn.request.call_args[0][3]
        self.assertEqual(headers.get('Authorization'), 'Bearer tok123')
        self.assertEqual(res['tun']['device'], 'utun9')
        fake_conn.close.assert_called_once()

    def test_redact_strips_controller_secret(self):
        cleaned = redact_data({'controller': '127.0.0.1:9090', 'controllerSecret': 'very-secret'})
        self.assertEqual(cleaned['controllerSecret'], '[redacted]')


class UniversalMihomoProxyClientTests(unittest.TestCase):
    def test_discovers_clash_party_and_resolves_selection_without_exposing_secret(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            apps = root / 'Applications'
            home = root / 'home'
            (apps / 'Clash Party.app/Contents/Resources/sidecar').mkdir(parents=True)
            core = apps / 'Clash Party.app/Contents/Resources/sidecar/mihomo'
            core.write_bytes(b'mihomo')
            core.chmod(0o755)
            cfg = home / 'Library/Application Support/clash-party/work/config.yaml'
            cfg.parent.mkdir(parents=True)
            cfg.write_text(SAMPLE_YAML)

            m = {'uid': 501, 'user': 'tester', 'home': str(home), 'controller': '/tmp/clash-party.sock', 'originalConfig': str(cfg)}

            def fake_probe(ctrl, secret, uid):
                if ctrl == '127.0.0.1:9090' and secret == 'super-secret-key':
                    return {'tun': {'enable': True, 'device': 'utun77'}}
                raise ConnectionRefusedError()

            clients = proxy_clients.discover_clients(m, applications=apps, probe=fake_probe)
            party = next(c for c in clients if c['id'] == 'mihomo-party')
            self.assertTrue(party['installed'])
            self.assertTrue(party['ready'])
            self.assertEqual(party['tunDevice'], 'utun77')
            self.assertEqual(party['controller'], '127.0.0.1:9090')
            self.assertNotIn('_secret', party)

            resolved = proxy_clients.resolve_selection(m, {'clientID': 'mihomo-party'}, applications=apps, probe=fake_probe)
            self.assertEqual(resolved['proxyClient'], 'mihomo-party')
            self.assertEqual(resolved['controller'], '127.0.0.1:9090')
            self.assertEqual(resolved['controllerSecret'], 'super-secret-key')
            self.assertEqual(resolved['tun'], 'utun77')

            # Custom loopback selection also succeeds and validates TUN + YAML
            custom = proxy_clients.resolve_selection(
                m,
                {'clientID': 'custom', 'controller': '127.0.0.1:9090', 'originalConfig': str(cfg), 'secret': 'super-secret-key'},
                applications=apps,
                probe=fake_probe,
            )
            self.assertEqual(custom['proxyClient'], 'custom')
            self.assertEqual(custom['tun'], 'utun77')

            # Remote non-loopback custom controller is strictly refused
            with self.assertRaisesRegex(ValueError, '非本机'):
                proxy_clients.resolve_selection(
                    m,
                    {'clientID': 'custom', 'controller': '10.0.0.5:9090', 'originalConfig': str(cfg)},
                    applications=apps,
                    probe=fake_probe,
                )

    def test_resident_proxy_select_switches_in_paused_preserves_apps_and_refuses_in_guarded(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            cfg = base / 'party.yaml'
            cfg.write_text(SAMPLE_YAML)
            r = make_resident(self)
            r.state = {'phase': 'GUARDED'}
            r.config_job = None
            r.config_generation = 1
            r.candidate = None
            r.config_error = None
            r.emit = Mock()
            r.m = {
                'uid': 501,
                'user': 'tester',
                'home': str(base),
                'controller': '/var/run/clash-verge-service/users/501/verge-mihomo.sock',
                'originalConfig': str(base / 'old.yaml'),
                'tun': 'utun1024',
                'apps': [{'path': '/Applications/ChatGPT.app', 'name': 'ChatGPT'}],
                'frontNodeID': 'old-front',
                'landingNodeID': 'old-exit',
            }
            r.bundle = {'manifest': dict(r.m), 'overlay': {'rules': []}}
            (base / 'configuration.json').write_text('{}')

            # Refused while GUARDED
            with self.assertRaisesRegex(RuntimeError, '暂停保护'):
                r.action({'action': 'proxy-select', 'clientID': 'custom', 'controller': '127.0.0.1:9090', 'originalConfig': str(cfg)})

            # Allowed while PAUSED; preserves apps, drops incompatible old route nodes, hides secret from status()
            r.state['phase'] = 'PAUSED'
            resolved = {
                'proxyClient': 'mihomo-party',
                'controller': '127.0.0.1:9090',
                'controllerSecret': 'hidden-secret',
                'originalConfig': str(cfg),
                'originalHash': 'abc123',
                'tun': 'utun88',
                'proxyCorePath': '/Applications/Clash Party.app/Contents/Resources/sidecar/mihomo',
            }
            with patch('resident.BASE', base), patch('resident.resolve_selection', return_value=resolved), patch.object(
                r, 'align_saved_configuration', side_effect=ValueError('所选节点已不在当前配置')
            ):
                st = r.action({'action': 'proxy-select', 'clientID': 'mihomo-party'})

            self.assertEqual(r.m['proxyClient'], 'mihomo-party')
            self.assertEqual(r.m['tun'], 'utun88')
            self.assertEqual(r.m['apps'], [{'path': '/Applications/ChatGPT.app', 'name': 'ChatGPT'}])
            self.assertIsNone(r.bundle)
            self.assertFalse((base / 'configuration.json').exists())
            self.assertEqual(st['proxyClient']['id'], 'mihomo-party')
            self.assertTrue(st['proxyClient']['hasSecret'])
            self.assertNotIn('hidden-secret', json.dumps(st))

    def test_preflight_detects_fallback_clash_party_when_clash_verge_absent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            apps = root / 'Applications'
            (apps / 'Clash Party.app').mkdir(parents=True)

            def fake_unix_get(path, url):
                if str(path) == '/tmp/mihomo-party.sock':
                    return {'tun': {'enable': True, 'device': 'utun99'}}
                raise ConnectionRefusedError()

            with patch.multiple(
                preflight,
                CLASH_APP=apps / 'Clash Verge.app',
                APPLICATIONS=apps,
                HOME=root / 'home',
                _unix_get=fake_unix_get,
            ):
                item = preflight.check_clash()
            self.assertTrue(item['passed'])
            self.assertEqual(item['detail'], 'Clash Party 运行中')


if __name__ == '__main__':
    unittest.main()
