"""Declared lease budgets: long steps keep SleepFence's lease fresh only within their bound."""
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import MagicMock, Mock, patch

import guard_service
import resident
from guard_service import LeaseBudget, write_lease
from resident import Resident
from support import make_resident


class LeaseBudgetTests(unittest.TestCase):
    def test_lease_is_refreshed_only_until_the_declared_bound(self):
        writes = []
        budget = LeaseBudget(lambda: writes.append(time.monotonic()), interval=0.03)
        with budget.within(0.5):
            start = time.monotonic()
            time.sleep(0.95)
        late = [t for t in writes if t - start > 0.65]
        self.assertGreater(len(writes), 3)
        self.assertEqual(late, [])

    def test_leaving_the_step_stops_coverage(self):
        writes = []
        budget = LeaseBudget(lambda: writes.append(1), interval=0.02)
        with budget.within(10):
            time.sleep(0.15)
        count = len(writes)
        time.sleep(0.20)
        self.assertGreater(count, 0)
        self.assertEqual(len(writes), count)

    def test_long_steps_declare_their_budgets(self):
        cases = (
            ('arm', '_arm', (), resident.ARM_LEASE_BUDGET),
            ('recheck_hold', '_recheck_hold', (), resident.RECHECK_LEASE_BUDGET),
            ('_handle_transient_probe_timeout', '_verify_transient', ([],), resident.VERIFY_LEASE_BUDGET),
        )
        for outer, inner, args, seconds in cases:
            with self.subTest(step=outer):
                r = make_resident(self)
                r.lease_budget = Mock()
                r.lease_budget.within.return_value = MagicMock()
                setattr(r, inner, Mock(return_value='done'))
                self.assertEqual(getattr(r, outer)(*args), 'done')
                r.lease_budget.within.assert_called_once_with(seconds)

    def test_budgets_stay_below_a_minute_scale_bound(self):
        # Coverage is bounded: a hung daemon is still caught within a few minutes at most.
        for value in (resident.VERIFY_LEASE_BUDGET, resident.RECHECK_LEASE_BUDGET, resident.ARM_LEASE_BUDGET):
            self.assertLessEqual(value, 180)

    def test_write_lease_updates_fixed_width_file_in_place_without_inode_churn(self):
        with tempfile.TemporaryDirectory() as d:
            run = Path(d)
            lease = run / 'lease'
            # Simulate legacy longer variable-length lease file before upgrade.
            lease.write_text('123456.789123456789123456789')
            with patch.object(guard_service, 'RUN', run), patch.object(guard_service, 'continuous', return_value=12345.678):
                write_lease()
            st1 = lease.stat()
            text1 = lease.read_text()
            self.assertEqual(len(text1), guard_service._LEASE_WIDTH)
            self.assertEqual(text1, text1.strip())
            self.assertAlmostEqual(float(text1), 12345.678, places=3)
            self.assertEqual(st1.st_mode & 0o777, 0o600)

            with patch.object(guard_service, 'RUN', run), patch.object(guard_service, 'continuous', return_value=98765.432):
                write_lease()
            st2 = lease.stat()
            text2 = lease.read_text()
            self.assertEqual(st1.st_ino, st2.st_ino)
            self.assertEqual(len(text2), guard_service._LEASE_WIDTH)
            self.assertAlmostEqual(float(text2), 98765.432, places=3)
            self.assertFalse((run / 'lease.tmp').exists())

    def test_check_structure_renews_lease_across_subchecks_when_guarded(self):
        import copy, subprocess
        from health import Health
        from protected_apps import regexes

        r = make_resident(self)
        r.m = {'tun': 'utun9', 'interface': 'en0', 'apps': [{'path': '/Applications/WeChat.app'}]}
        r.bundle = {}
        r.state = {'phase': 'GUARDED'}
        r.health = Health()
        r.health.begin()
        r.fw = Mock()
        r.core = Mock()
        r.core.poll.return_value = None
        r.power_watch = Mock()
        r.baseline_unchanged = Mock()
        r.check_power_interlock = Mock()
        r.last_network_check = 100.0
        cfg = {'tun': {'enable': True, 'device': 'utun9'}, 'mode': 'rule', 'ipv6': False}
        rules = []
        for p in regexes(r.m):
            rules.extend([
                {'type': 'AND', 'payload': f'((ProcessPathRegex,{p}) && (Network,udp))', 'proxy': 'REJECT'},
                {'type': 'ProcessPathRegex', 'payload': p, 'proxy': 'GUARD_FIXED_V4'},
            ])
        def fake_api(m, path, **kw):
            if path == '/configs': return copy.deepcopy(cfg)
            if path == '/rules': return {'rules': copy.deepcopy(rules)}
            if path == '/proxies': return {'proxies': {'GUARD_EXIT': {'dialer-proxy': 'GUARD_FRONT'}}}
            raise AssertionError(path)

        with patch('resident.write_lease') as wl, \
             patch('guard_service.transition'), \
             patch('guard_service.fence_rules', return_value='rules'), \
             patch('guard_service.api', side_effect=fake_api), \
             patch('guard_service.connections', return_value=[]), \
             patch('guard_service.cmd', return_value=Mock(returncode=0, stdout='interface: utun9\n')), \
             patch('delegates.delegate_sockets', return_value={}) as ds, \
             patch('resident.system_proxy_off_lan'), \
             patch('resident.continuous', return_value=100.0):
            r.check_structure()
            # Entry + after firewall + after tun + after app-route + after chain >= 5 renewals.
            self.assertGreaterEqual(wl.call_count, 5)
            self.assertEqual(ds.call_args.kwargs.get('heartbeat'), r._touch_lease)

    def test_delegates_lsof_timeout_calls_heartbeat_before_retry(self):
        import subprocess
        import delegates

        hb = Mock()
        with patch('delegates.cmd', side_effect=[
            subprocess.TimeoutExpired(['/usr/sbin/lsof'], 3),
            Mock(stdout='p42\nn127.0.0.1:54321->1.1.1.1:443\n'),
        ]) as run_cmd:
            out = delegates.socket_owners({42: '/Applications/X.app'}, heartbeat=hb)
        self.assertEqual(run_cmd.call_count, 2)
        hb.assert_called_once()
        self.assertEqual(out, {('127.0.0.1', '54321'): '/Applications/X.app'})

    def test_cmd_reports_rc_on_empty_stderr_and_launch_gate_retries_transient_readonly_failure(self):
        import guardlib
        from launch_gate import LaunchGate

        with patch('guardlib.subprocess.run', return_value=Mock(returncode=1, stdout='', stderr='')):
            with self.assertRaisesRegex(RuntimeError, r'santactl failed: rc=1'):
                guardlib.cmd(['/Applications/Santa.app/Contents/MacOS/santactl', 'status'])

        gate = LaunchGate({'apps': []})
        with patch('launch_gate.cmd', side_effect=[RuntimeError('santactl failed: rc=1'), Mock(returncode=0, stdout='{"daemon":{"mode":"Monitor"}}')]), \
             patch('launch_gate.time.sleep') as slp:
            out = gate.cli('status', '--json', retry_nonzero=True)
        self.assertIn('Monitor', out)
        slp.assert_called_once()

        with patch('launch_gate.cmd', side_effect=[RuntimeError('santactl failed: rc=1'), RuntimeError('santactl failed: rc=1')]), \
             patch('launch_gate.time.sleep'):
            with self.assertRaisesRegex(RuntimeError, r'rc=1'):
                gate.cli('status', '--json', retry_nonzero=True)


if __name__ == '__main__':
    unittest.main()
