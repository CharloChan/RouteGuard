"""Recovery, event log and upgrade payload:
- recovery.py reads the saved configuration's manifest, or the install manifest before a route is saved
- events.jsonl log rotation bounds file growth with fixed backups
- the Resident rejects fault-injection IPC unless explicitly opted in
- upgrade_resident loads verified payloads from dist/manifest.json
"""
import hashlib
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import guard_service
import recovery
import resident
import upgrade_resident
from support import make_resident


class RecoveryAndUpgradeTests(unittest.TestCase):
    def test_recovery_prefers_the_saved_configuration_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / 'manifest.json').write_text(json.dumps({'originalConfig': '/install.yaml', 'uid': 501}))
            (base / 'configuration.json').write_text(
                json.dumps({'manifest': {'originalConfig': '/current.yaml', 'uid': 501, 'apps': [{'name': 'AppA'}]}})
            )
            loaded = recovery.load_manifest(base)
            self.assertEqual(loaded['originalConfig'], '/current.yaml')
            self.assertEqual(loaded['apps'][0]['name'], 'AppA')

    def test_recovery_reads_the_install_manifest_before_a_route_is_saved(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / 'manifest.json').write_text(json.dumps({'originalConfig': '/install.yaml', 'uid': 501}))
            loaded = recovery.load_manifest(base)
            self.assertEqual(loaded['originalConfig'], '/install.yaml')

    def test_event_log_rotation_bounds_size_and_keeps_fixed_backups(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'events.jsonl'
            for idx in range(5):
                log.write_text(f'batch-{idx}-' + ('x' * 64))
                rotated = guard_service.rotate_log(log, max_bytes=32, backups=2)
                self.assertTrue(rotated)
            self.assertFalse(log.exists())
            self.assertTrue((Path(tmp) / 'events.jsonl.1').exists())
            self.assertTrue((Path(tmp) / 'events.jsonl.2').exists())
            self.assertFalse((Path(tmp) / 'events.jsonl.3').exists())
            self.assertIn('batch-4', (Path(tmp) / 'events.jsonl.1').read_text())
            self.assertIn('batch-3', (Path(tmp) / 'events.jsonl.2').read_text())

    def test_event_log_rotation_skips_small_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'events.jsonl'
            log.write_text('tiny\n')
            self.assertFalse(guard_service.rotate_log(log, max_bytes=1024, backups=2))
            self.assertTrue(log.exists())

    def test_fault_injection_disabled_by_default_in_production_resident(self):
        r = make_resident(self)
        r.state = {'phase': 'GUARDED'}
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop('ROUTEGUARD_ENABLE_FAULT_INJECTION', None)
            for action in ('fault-fixed-core', 'fault-tun', 'fault-main-core'):
                with self.assertRaisesRegex(ValueError, 'disabled in production'):
                    r.action(action)

    def test_upgrade_loads_verified_payload_from_dist(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            daemon_dir = root / 'daemon'
            dist_dir = root / 'dist'
            daemon_dir.mkdir()
            dist_dir.mkdir()
            (daemon_dir / 'resident.py').write_bytes(b'print("ok")\n')
            (dist_dir / 'SleepFence').write_bytes(b'BIN_SLEEP')
            (dist_dir / 'GuardExecCanary').write_bytes(b'BIN_CANARY')
            manifest = {
                'version': 2,
                'backendRevision': 22,
                'sha256': {
                    'resident.py': hashlib.sha256(b'print("ok")\n').hexdigest(),
                    'SleepFence': hashlib.sha256(b'BIN_SLEEP').hexdigest(),
                    'GuardExecCanary': hashlib.sha256(b'BIN_CANARY').hexdigest(),
                },
            }
            manifest_path = dist_dir / 'manifest.json'
            manifest_path.write_text(json.dumps(manifest))
            loaded_manifest, payload = upgrade_resident.load_verified_payload(manifest_path, daemon_dir, dist_dir)
            self.assertEqual(loaded_manifest['backendRevision'], 22)
            self.assertEqual(set(payload.keys()), {'resident.py', 'SleepFence', 'GuardExecCanary'})

            # Tampering must be rejected
            (dist_dir / 'SleepFence').write_bytes(b'TAMPERED')
            with self.assertRaisesRegex(RuntimeError, 'reviewed payload changed'):
                upgrade_resident.load_verified_payload(manifest_path, daemon_dir, dist_dir)

    def test_emergency_recover_and_uninstall_support_bundled_tools_and_root_dir(self):
        repo = Path(__file__).resolve().parent.parent
        recover_sh = (repo / 'scripts' / 'emergency_recover.command').read_text()
        self.assertIn("sudo /bin/test -f '/Library/Application Support/LocalRouteGuard/recovery.py'", recover_sh)
        self.assertIn('$HERE/daemon/recovery.py', recover_sh)
        uninstall_py = (repo / 'scripts' / 'uninstall.py').read_text()
        self.assertIn("HERE / 'daemon'", uninstall_py)
        build_py = (repo / 'scripts' / 'build.py').read_text()
        self.assertIn("tools_daemon = tools_dir / 'daemon'", build_py)

    def test_start_sidecar_rotates_core_log_before_opening(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            core_log = base / 'core.log'
            core_log.write_text('old-log\n')
            g = make_resident(self)
            g.m = {'gatewayPort': 0, 'sidecarPort': 17891, 'originalConfig': str(base / 'orig.yaml')}
            g.core_auth = None
            g.close_chain = mock.Mock()
            g.start_business_gateway = mock.Mock()
            g.emit = mock.Mock()
            fake_proc = mock.Mock()
            fake_proc.poll.return_value = None
            with mock.patch('guard_service.BASE', base), mock.patch('guard_service.RUN', base), \
                    mock.patch('guard_service.rotate_log') as rot, \
                    mock.patch('guard_service.subprocess.Popen', return_value=fake_proc), \
                    mock.patch('guard_service.api', return_value={'version': '1.0'}), \
                    mock.patch('guard_service.os.chmod'), mock.patch('guard_service.write_lease'), \
                    mock.patch('guard_service.Gateway'), mock.patch('guard_service.threading.Thread'):
                (base / 'overlay.json').write_text('{}')
                g.bundle = None
                g.start_sidecar_and_overlay()
            rot.assert_called_once_with(core_log)


if __name__ == '__main__':
    unittest.main()
