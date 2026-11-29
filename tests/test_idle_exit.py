"""Idle exit uses real input from the app's monitor (remote keep-alives do not count).
Fully simulated: no HID, no network, no PF."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from resident import INPUT_REPORT_FRESH, Resident
from support import make_resident


def guarded(test, now=10_000.0):
    r = make_resident(test)
    r.state = {'phase': 'GUARDED'}
    r.m = {}
    r.idle_exit_minutes = 20
    r.last_idle_check = 0.0
    r.idle_baseline_continuous = now - 3600
    r.input_report = None
    return r


class IdleSourceTests(unittest.TestCase):
    def test_fresh_monitor_report_wins_over_a_keepalive_reset_hid_counter(self):
        r = guarded(self)
        r.idle_reader = Mock(return_value=3.0)  # remote keep-alive keeps HID near zero
        r.input_report = {'at': 10_000.0 - 10, 'monitor': True, 'idle': 1500.0}
        self.assertEqual(r.idle_seconds(10_000.0), 1510.0)
        r.idle_reader.assert_not_called()

    def test_stale_or_missing_monitor_falls_back_to_hid(self):
        for report in (None, {'at': 10_000.0 - INPUT_REPORT_FRESH - 1, 'monitor': True, 'idle': 1500.0}, {'at': 10_000.0, 'monitor': False, 'idle': None}):
            with self.subTest(report=report):
                r = guarded(self)
                r.input_report = report
                r.idle_reader = Mock(return_value=42.0)
                self.assertEqual(r.idle_seconds(10_000.0), 42.0)

    def test_idle_exit_trips_on_real_inactivity_despite_hid_keepalive(self):
        r = guarded(self)
        r.idle_reader = Mock(return_value=2.0)
        r.input_report = {'at': 10_000.0, 'monitor': True, 'idle': 1201.0}
        with patch('resident.protected_processes', return_value={1: '/Applications/X.app/Contents/MacOS/X'}):
            self._tick_idle(r, raises=True)

    def test_real_remote_input_keeps_targets(self):
        r = guarded(self)
        r.idle_reader = Mock(return_value=5000.0)
        r.input_report = {'at': 10_000.0, 'monitor': True, 'idle': 4.0}
        with patch('resident.protected_processes', return_value={1: '/Applications/X.app/Contents/MacOS/X'}):
            self._tick_idle(r, raises=False)

    def _tick_idle(self, r, raises):
        # Exercise only the idle branch of the guarded tick.
        r.config_job = None
        r.proof_job = r.inventory_job = r.warm_job = r.leak_job = None
        r.last_proof = r.last_structure = r.last_security = r.last_inventory = r.last_warm = r.last_leak = r.last_lease = 10_000.0
        r.ip_job = None
        r.last_probe = 10_000.0
        r.gateway = Mock()
        r.gateway.resolve.needs_refresh.return_value = False
        r.network_watcher = None
        r.core_watcher = None
        with tempfile.TemporaryDirectory() as d, patch('resident.RUN', Path(d)), patch('resident.continuous', return_value=10_000.0), patch('resident.write_lease'):
            if raises:
                with self.assertRaisesRegex(RuntimeError, '无操作'):
                    r.tick()
            else:
                r.tick()

    def test_input_activity_validation(self):
        r = guarded(self)
        r.status = Mock(return_value={})
        with patch('resident.continuous', return_value=50.0):
            r.action({'action': 'input-activity', 'monitor': True, 'idleSeconds': 12.5})
        self.assertEqual(r.input_report, {'at': 50.0, 'monitor': True, 'idle': 12.5})
        r.action({'action': 'input-activity', 'monitor': False, 'idleSeconds': None})
        self.assertFalse(r.input_report['monitor'])
        for bad in ({'monitor': True, 'idleSeconds': -1}, {'monitor': True, 'idleSeconds': True}, {'monitor': 'yes', 'idleSeconds': 1}, {'monitor': True}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                r.action({'action': 'input-activity', **bad})


if __name__ == '__main__':
    unittest.main()
