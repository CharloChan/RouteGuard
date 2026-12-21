"""Offline RouteGuard checks. Run from the project with python3 -B tests/test_reality_options.py."""
import copy
import sys
import hashlib
import json
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

if __name__ == '__main__':
    root = Path(__file__).resolve().parents[1]
    sys.path[:0] = [str(root / 'daemon'), str(root / 'scripts')]
import configuration as config


class RealityOptionsTest(unittest.TestCase):
    flag = 'support-x25519mlkem768'

    def setUp(self):
        self.options = {'public-key': 'example', 'short-id': '0070'}
        self.node = {'name': 'example', 'type': 'vless', 'server': 'example.invalid',
                     'port': 443, 'tls': True, 'reality-opts': self.options}

    def clean(self, role='front'):
        return config.clean_node(self.node, 'TEST', '192.0.2.1', role=role)

    def test_boolean_round_trip(self):
        for value in (True, False):
            self.options[self.flag] = value
            for role in ('front', 'landing'):
                with self.subTest(value=value, role=role):
                    original = copy.deepcopy(self.node)
                    self.assertEqual(config.supported(self.node, role), '')
                    result = self.clean(role)['reality-opts']
                    self.assertEqual(result, self.options)
                    self.assertIs(result[self.flag], value)
                    self.assertIsNot(result, self.options)
                    self.assertEqual(self.node, original)

    def test_legacy_and_absent(self):
        self.assertEqual(self.clean()['reality-opts'], self.options)
        del self.node['reality-opts']
        self.assertNotIn('reality-opts', self.clean())

    def test_reject_in_both_picker_and_builder(self):
        bad = [dict(self.options, **{self.flag: value})
               for value in ('true', 'false', 0, 1, None, [], {})]
        bad += [dict(self.options, unexpected=True), 'bad', ['bad'],
                {'public-key': True}, {'public-key': 'a' * 256}, {'short-id': 1234}]
        for options in bad:
            with self.subTest(options=options):
                self.node['reality-opts'] = options
                reason = config.supported(self.node)
                self.assertIn('Reality', reason)
                with self.assertRaises(ValueError) as raised:
                    self.clean()
                self.assertEqual(str(raised.exception), reason)

    def test_release_includes_the_validated_reality_module(self):
        import build
        with tempfile.TemporaryDirectory() as directory:
            dist = Path(directory)
            canary = dist / 'GuardExecCanary'
            fence = dist / 'SleepFence'
            canary.write_bytes(b'example canary')
            fence.write_bytes(b'example sleep helper')
            build.write_manifest(dist, canary, fence)
            payload = build.write_backend_payload_archive(dist, dist / 'backend.tar')
            with tarfile.open(payload) as archive:
                module = archive.extractfile('daemon/configuration.py').read()
                manifest = json.load(archive.extractfile('dist/manifest.json'))
            self.assertEqual(module, Path(config.__file__).read_bytes())
            self.assertEqual(hashlib.sha256(module).hexdigest(), manifest['sha256']['configuration.py'])
            self.assertIn(self.flag.encode(), module)

    def test_yaml_catalog_and_double_hop_bundle(self):
        # A numeric-looking short ID must stay a string, and a YAML bool must stay a bool.
        fixture = """proxies:
  - name: front
    type: vless
    server: 192.0.2.1
    port: 443
    tls: true
    reality-opts:
      public-key: example
      short-id: "0070"
      support-x25519mlkem768: FLAG
  - name: exit
    type: ss
    server: 192.0.2.2
    port: 443
    cipher: aes-128-gcm
    password: example
rules: []
"""
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'fixture.yaml'
            manifest = {'originalConfig': str(path), 'sidecarPort': 17001, 'gatewayPort': 17002}
            for yaml_value, expected in (('true', True), ('false', False), ('"true"', None), ('1', None)):
                with self.subTest(yaml_value=yaml_value):
                    path.write_text(fixture.replace('FLAG', yaml_value), encoding='utf-8')
                    source = config.read_source(manifest)
                    with patch.object(config, 'app_catalog', return_value=[]), \
                         patch.object(config, 'diagnostic_browser_bundle_id', return_value='test.example'):
                        catalog = config.public_catalog(manifest)
                        self.assertIn(self.flag, config.daily_capabilities()['realityOptionKeys'])
                    self.assertEqual(source['revision'], catalog['revision'])
                    choice = catalog['nodes'][0]
                    self.assertNotIn('private', choice)
                    self.assertNotIn('reality-opts', choice)
                    self.assertEqual(choice['frontEligible'], expected is not None)
                    front, landing = source['nodes']
                    args = (manifest, source, front, landing, [], '192.0.2.1', '192.0.2.2',
                            {'tun': {'enable': True, 'device': 'utun1'}}, 'en0')
                    if expected is None:
                        self.assertIn('Reality', choice['reason'])
                        with self.assertRaisesRegex(ValueError, 'Reality'):
                            config.build_bundle(*args)
                        continue
                    bundle = config.build_bundle(*args)
                    start, end = bundle['sidecar']['proxies']
                    self.assertIs(start['reality-opts'][self.flag], expected)
                    self.assertEqual(start['reality-opts']['short-id'], '0070')
                    self.assertEqual(end['dialer-proxy'], start['name'])
                    self.assertEqual(bundle['manifest']['frontNodeID'], choice['id'])
                    self.assertEqual(bundle['manifest']['expectedChain'], ['front', 'exit'])
                    self.assertTrue(config.validate_protection_sources(bundle['manifest'])['selectedNodesMatch'])


if __name__ == '__main__':
    unittest.main()
