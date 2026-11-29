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


if __name__ == '__main__':
    unittest.main()
