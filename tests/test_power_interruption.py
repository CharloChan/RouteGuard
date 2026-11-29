"""Power-interruption tests for the Phase 2 unified Resident state machine."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import guard_service
import resident
from guardlib import PowerInterruption
from health import Health
from network_watch import NetworkWatcher
from support import make_resident


class PowerInterruptionTests(unittest.TestCase):
    def _fixture(self, phase='GUARDED'):
        g = make_resident(self)
        g.m = {
            'interface': 'en0',
            'tun': 'utun4',
            'expectedIP': '1.2.3.4',
            'expectedChain': ['Front', 'Exit'],
            'frontIP': '9.9.9.9',
            'frontPort': 443,
            'sidecarPort': 17890,
            'gatewayPort': 17891,
            'uid': 501,
            'gid': 20,
            'apps': [{'path': '/Applications/Business.app', 'name': 'Business', 'executable': '/Applications/Business.app/Contents/MacOS/Business'}],
        }
        g.state = {'phase': phase, 'strictLaunchGateAvailable': True}
        g.fw = Mock()
        g.fw.healthy.return_value = True
        g.gate = Mock()
        g.health = Health()
        g.health.begin()
        g.connectivity = Mock()
        g.cooldown = Mock()
        g.cooldown.deadline = None
        g.frozen = {}
        g._transient_frozen = False
        g.business_gateway = Mock()
        g.network_watcher = NetworkWatcher()
        g.startup_browser_verified = True
        g.fault_history = []
        g.events = []
        g._status_lock = resident.threading.Lock()
        g._cached_status = None
        g.emit = Mock()
        g.freeze = Mock()
        g.thaw = Mock()
        return g

    def test_sleep_power_interruption_freezes_without_killing_or_recording_fault(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / 'sleep-trip').write_text('sleep\n')
            g = self._fixture('GUARDED')
            with patch('resident.BASE', base), patch('resident.RUN', base), patch('guard_service.BASE', base), patch(
                'resident.stop_protected_apps'
            ) as killer:
                g.tick_failure(PowerInterruption('sleep'))
                self.assertEqual(g.state['phase'], 'SLEEP_HOLD')
                self.assertEqual(g.state['holdKind'], 'sleep')
                self.assertFalse(g.startup_browser_verified)
                self.assertIsNone(g.health.fault)
                g.freeze.assert_called_once()
                g.business_gateway.close_tunnels.assert_called_once()
                killer.assert_not_called()

    def test_sleep_during_chrome_self_check_blocks_allow_apps_with_real_file_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            g = self._fixture('CHECKING')
            g.core_auth = 'guard:secret'
            g.chrome_probe_runner = Mock(return_value={'checkedAt': 1.0, 'candidateCount': 0, 'dnsTypes': [1], 'nonce': 'n'})

            def inject_sleep(force=False):
                with guard_service.transition():
                    pass
                (base / 'sleep-trip').write_text('sleep\n')

            g.check_structure = Mock(side_effect=inject_sleep)
            with patch('resident.BASE', base), patch('resident.RUN', base), patch('guard_service.BASE', base), patch(
                'guard_service.RUN', base
            ):
                with self.assertRaises(PowerInterruption):
                    g._run_chrome_self_check(wake=False)
                g.gate.allow_apps.assert_not_called()
                self.assertFalse(g.business_permitted())


if __name__ == '__main__':
    unittest.main()
