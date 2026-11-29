"""Regression tests for Phase 3 daily product features:
- Named route presets (save, overwrite by name, max limit, delete, no secrets)
- Optional idle auto-exit (HIDIdleTime + awake-time baseline excluding sleep)
- Manual immediate recheck while GUARDED
- Sanitized diagnostic bundle export (strips candidate tokens & secrets)
"""
import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import network_watch
import resident
from health import CheckFailure, Health
from support import make_resident


class Phase3FeatureTests(unittest.TestCase):
    def _resident(self, phase='PAUSED'):
        r = make_resident(self)
        r.m = {
            'interface': 'en0',
            'tun': 'utun4',
            'expectedIP': '24.249.30.21',
            'expectedChain': ['DMIT', 'Cox02'],
            'frontNodeID': 'front-1',
            'landingNodeID': 'land-1',
            'frontIP': '1.1.1.1',
            'landingIP': '2.2.2.2',
            'frontPort': 443,
            'sidecarPort': 17890,
            'gatewayPort': 17891,
            'uid': 501,
            'gid': 20,
            'apps': [{'path': '/Applications/WeChat.app', 'name': 'WeChat', 'executable': '/Applications/WeChat.app/Contents/MacOS/WeChat'}],
        }
        r.state = {'phase': phase, 'strictLaunchGateAvailable': True}
        r.fw = Mock()
        r.fw.maintenance = {'interface': 'en0', 'server': '192.168.1.1', 'network': '192.168.1.0/24'}
        r.gate = Mock()
        r.health = Health()
        r.health.begin()
        r.connectivity = Mock()
        r.connectivity.poll.return_value = False
        r.connectivity.value = {'status': 'unknown', 'samples': []}
        r.connectivity.history = []
        r.cooldown = Mock()
        r.cooldown.deadline = None
        r.cooldown.remaining.return_value = None
        r.frozen = {}
        r._transient_frozen = False
        r.business_gateway = Mock()
        r.gateway = Mock()
        r.gateway.resolve.needs_refresh.return_value = False
        r.network_watcher = network_watch.NetworkWatcher('en0')
        r.startup_browser_verified = True
        r.browser_last_evidence = {'checkedAt': 100.0}
        r.browser_generation = 'gen1'
        r.core_auth = 'guard:TOP_SECRET_AUTH'
        r.idle_exit_minutes = 0
        r.presets = []
        r.fault_history = [{'at': 10.0, 'reason': 'prior fault', 'failedChecks': ['tun'], 'checks': []}]
        r.events = [{'at': 11.0, 'event': 'SERVICE_STARTED'}]
        r._status_lock = threading.Lock()
        r._cached_status = None
        r.config_job = None
        r.candidate = {'token': 'CANDIDATE_SECRET_TOKEN', 'expiresAt': 9999999999, 'bundle': {'manifest': r.m}, 'samples': []}
        r.config_error = None
        r.config_generation = 0
        r.last_structure = 1000.0
        r.last_network_check = 1000.0
        r.last_lease = 1000.0
        r.last_status_refresh = 1000.0
        r.last_security = 1000.0
        r.last_wake_check = 1000.0
        r.last_inventory = 1000.0
        r.last_leak = 1000.0
        r.last_proof = 1000.0
        r.last_warm = 1000.0
        r.last_probe = 1000.0
        r.last_idle_check = 1000.0
        r.idle_baseline_continuous = 1000.0
        r.idle_reader = lambda: 0.0
        r.inventory_job = None
        r.leak_job = None
        r.proof_job = None
        r.ip_job = None
        r.warm_job = None
        r.pool = Mock()
        r.emit = Mock()
        r.check_structure = Mock()
        return r

    def test_presets_save_overwrite_delete_and_no_secrets(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident('PAUSED')
            with patch('resident.BASE', base):
                r.action({'action': 'preset-save', 'name': '主力美西'})
                self.assertEqual(len(r.presets), 1)
                self.assertEqual(r.presets[0]['name'], '主力美西')
                self.assertEqual(r.presets[0]['expectedIP'], '24.249.30.21')

                # Overwriting same name updates without duplicating
                r.m['expectedIP'] = '24.120.102.57'
                r.action({'action': 'preset-save', 'name': '主力美西'})
                self.assertEqual(len(r.presets), 1)
                self.assertEqual(r.presets[0]['expectedIP'], '24.120.102.57')

                raw = (base / 'presets.json').read_text()
                self.assertNotIn('TOP_SECRET_AUTH', raw)

                pid = r.presets[0]['id']
                r.action({'action': 'preset-delete', 'id': pid})
                self.assertEqual(r.presets, [])

                with self.assertRaises(ValueError):
                    r.action({'action': 'preset-save', 'name': '   '})

    def test_idle_exit_requires_both_hid_idle_and_awake_elapsed_and_running_apps(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident('GUARDED')
            with patch('resident.BASE', base), patch('resident.RUN', base):
                r.action({'action': 'set-idle-exit', 'minutes': 20})
                self.assertEqual(r._load_idle_exit_minutes(), 20)

                # Isolate the idle-exit check from periodic background jobs
                r.poll_exit_probe = Mock()
                for attr in ('last_structure', 'last_security', 'last_inventory', 'last_leak', 'last_proof', 'last_warm', 'last_status_refresh', 'last_lease'):
                    setattr(r, attr, 4000.0)

                # Right after wake: HID reports 3000s, but awake_elapsed is only 30s -> must NOT trip!
                r.idle_baseline_continuous = 2000.0
                r.last_idle_check = 2000.0
                r.idle_reader = lambda: 3000.0
                with patch('resident.continuous', return_value=2030.0), patch('resident.protected_processes', return_value={123: '/Applications/WeChat.app/Contents/MacOS/WeChat'}), patch('resident.write_lease'):
                    r.tick()

                # Both awake_elapsed (1250s) and HID (1250s) exceed 1200s, and app is running -> MUST trip!
                r.last_idle_check = 3200.0
                r.idle_reader = lambda: 1250.0
                with patch('resident.continuous', return_value=3250.0), patch('resident.protected_processes', return_value={123: '/Applications/WeChat.app/Contents/MacOS/WeChat'}), patch('resident.write_lease'):
                    with self.assertRaisesRegex(RuntimeError, '超过 20 分钟无操作'):
                        r.tick()

                # Invalid minutes rejected
                with self.assertRaises(ValueError):
                    r.action({'action': 'set-idle-exit', 'minutes': 7})

    def test_manual_recheck_runs_fresh_checks_only_while_guarded(self):
        r = self._resident('PAUSED')
        with self.assertRaisesRegex(RuntimeError, '仅保护中'):
            r.action('recheck')

        r.state['phase'] = 'GUARDED'
        r.probe = Mock(return_value=[{'service': 'ipify', 'ip': '24.249.30.21', 'code': 0}, {'service': 'cf', 'ip': '24.249.30.21', 'code': 0}])
        with patch('resident.probes', return_value={'ok': True, 'physicalTCPBlocked': True, 'physicalDNSBlocked': True, 'physicalIPv6Blocked': True}):
            r.action('recheck')
        r.check_structure.assert_called_once_with(force=True)
        r.emit.assert_any_call('MANUAL_RECHECK_PASSED')

    def test_sanitized_diagnostics_export_contains_no_tokens_or_secrets(self):
        r = self._resident('PAUSED')
        with patch('resident.cmd', return_value=Mock(stdout='block drop quick\n')):
            report = r.action('export-diagnostics')
        blob = json.dumps(report)
        self.assertEqual(report['backendRevision'], resident.BACKEND_REVISION)
        self.assertEqual(len(report['faults']), 1)
        self.assertNotIn('CANDIDATE_SECRET_TOKEN', blob)
        self.assertNotIn('TOP_SECRET_AUTH', blob)

    def test_cooldown_seconds_configurable_and_validated(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident('PAUSED')
            r.cooldown = resident.Cooldown()
            with patch('resident.BASE', base), patch('resident.RUN', base):
                st = r.action({'action': 'set-cooldown-seconds', 'seconds': 10})
                self.assertEqual(st['cooldownSeconds'], 10)
                self.assertEqual(r._load_cooldown_seconds(), 10)
                r.cooldown.deadline = None
                r.cooldown.start(100.0, True, True)
                self.assertEqual(r.cooldown.deadline, 110.0)
                for bad in (0, 3, 25, 60, True, '10'):
                    with self.assertRaises(ValueError):
                        r.action({'action': 'set-cooldown-seconds', 'seconds': bad})


if __name__ == '__main__':
    unittest.main()
