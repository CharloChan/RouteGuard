import hashlib
import json
import os
import pwd
import stat
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import configuration
import guard_service
import guardlib
import install_fresh
import launch_gate
import resident
import upgrade_resident

CLASH_YAML = ('mixed-port: 7897\nproxies:\n'
              '  - {name: Front, type: ss, server: 1.2.3.4, port: 443, cipher: aes-128-gcm, password: x}\n'
              '  - {name: Exit, type: socks5, server: 5.6.7.8, port: 1080}\n'
              'rules:\n  - MATCH,DIRECT\n')
# Field names of a manifest installed by the original installer that do not depend on a route.
INSTALLED_BASE_FIELDS = {'uid', 'gid', 'user', 'controller', 'originalConfig', 'originalHash', 'interface', 'tun',
                         'gatewayPort', 'sidecarPort', 'apps'}


class FreshMac:
    def __init__(self, root):
        self.root = Path(root)
        self.home = self.root / 'home'
        self.config = self.home / install_fresh.CLASH_CONFIG
        self.config.parent.mkdir(parents=True)
        self.config.write_text(CLASH_YAML)
        self.user = pwd.struct_passwd(('tester', '*', 501, 20, 'Tester', str(self.home), '/bin/zsh'))
        self.tun = {'enable': True, 'device': 'utun1024'}
        self.ports = iter([50001, 50001, 50002])

    def manifest(self, interface='en0'):
        return install_fresh.initial_manifest(self.user, Path('/var/run/clash-verge-service/users/501/verge-mihomo.sock'),
                                              interface, read_configs=lambda m, path: {'tun': self.tun},
                                              pick_port=lambda: next(self.ports))


class InitialManifestTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.mac = FreshMac(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_detects_user_clash_and_interface(self):
        m = self.mac.manifest('en7')
        self.assertEqual(set(m), INSTALLED_BASE_FIELDS | {'home'})
        self.assertEqual((m['uid'], m['gid'], m['user'], m['home']), (501, 20, 'tester', str(self.mac.home)))
        self.assertEqual((m['interface'], m['tun'], m['apps']), ('en7', 'utun1024', []))
        self.assertEqual(m['originalConfig'], str(self.mac.config))
        self.assertEqual(m['originalHash'], hashlib.sha256(CLASH_YAML.encode()).hexdigest())
        self.assertEqual((m['sidecarPort'], m['gatewayPort']), (50001, 50002))

    def test_refuses_what_the_backend_could_not_use(self):
        cases = {
            'TUN 模式未开启': lambda: setattr(self.mac, 'tun', {'enable': False, 'device': 'utun1024'}),
            '未找到 Clash Verge 原配置': lambda: self.mac.config.unlink(),
        }
        for message, breaks in cases.items():
            with self.subTest(message=message), tempfile.TemporaryDirectory() as folder:
                self.mac = FreshMac(folder)
                breaks()
                with self.assertRaisesRegex(RuntimeError, message):
                    self.mac.manifest()
        for interface in ('', 'utun1024', 'en0\npass all'):
            with self.subTest(interface=interface), tempfile.TemporaryDirectory() as folder:
                with self.assertRaisesRegex(RuntimeError, '物理网卡'):
                    FreshMac(folder).manifest(interface)

    def test_lays_down_private_files_and_never_overwrites(self):
        base = Path(self.tmp.name) / 'LocalRouteGuardLab'
        core = Path(self.tmp.name) / 'verge-mihomo'
        core.write_bytes(b'core')
        core.chmod(0o755)
        m = self.mac.manifest()
        install_fresh.lay_down(base, m, install_fresh.checked_core(core, owner=os.getuid()))
        self.assertEqual(stat.S_IMODE(base.stat().st_mode), 0o700)
        self.assertEqual(((base / 'mihomo').read_bytes(), stat.S_IMODE((base / 'mihomo').stat().st_mode)), (b'core', 0o700))
        self.assertEqual(json.loads((base / 'manifest.json').read_text()), m)
        self.assertEqual(stat.S_IMODE((base / 'manifest.json').stat().st_mode), 0o600)
        with self.assertRaisesRegex(RuntimeError, '已安装过'):
            install_fresh.lay_down(base, {'changed': True}, core)
        self.assertEqual(json.loads((base / 'manifest.json').read_text()), m)

    def test_untrusted_core_is_refused(self):
        core = Path(self.tmp.name) / 'verge-mihomo'
        core.write_bytes(b'core')
        core.chmod(0o775)
        with self.assertRaisesRegex(RuntimeError, '不可信'):
            install_fresh.checked_core(core, owner=os.getuid())
        link = Path(self.tmp.name) / 'link'
        core.chmod(0o755)
        link.symlink_to(core)
        with self.assertRaisesRegex(RuntimeError, '不可信'):
            install_fresh.checked_core(link, owner=os.getuid())


class FreshBackendTests(unittest.TestCase):
    """The backend started from a fresh install: paused, no route, configurable, refuses to start."""

    def test_unconfigured_backend_runs_and_can_be_configured(self):
        with tempfile.TemporaryDirectory() as folder:
            mac = FreshMac(folder)
            base = Path(folder) / 'base'
            base.mkdir()
            (base / 'run').mkdir()
            m = mac.manifest()
            (base / 'manifest.json').write_text(json.dumps(m))
            patches = [patch.object(mod, name, value) for mod in (guardlib, guard_service, resident, launch_gate, configuration)
                       for name, value in (('BASE', base), ('RUN', base / 'run')) if hasattr(mod, name)]
            for p in patches:
                p.start()
            try:
                r = resident.Resident()
                try:
                    status = r.status()
                    self.assertEqual((status['phase'], status['expectedIP'], status['chain'], status['protectedApps'], status['frontEndpoint']),
                                     ('PAUSED', None, None, [], None))
                    for _ in range(3):
                        r.tick()
                    catalog = r.configuration_action('configuration-catalog', {'action': 'configuration-catalog'})['catalog']
                    self.assertEqual({n['name'] for n in catalog['nodes']}, {'Front', 'Exit'})
                    self.assertTrue(upgrade_resident.review_paused_sources(m)['valid'])
                    with self.assertRaisesRegex(RuntimeError, '请先添加并保存受保护应用'):
                        r.arm()
                finally:
                    r.pool.shutdown()
                    r.exit_pool.shutdown()
            finally:
                for p in patches:
                    p.stop()


if __name__ == '__main__':
    unittest.main()
