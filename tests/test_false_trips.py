"""A slow tool is looked at again before it trips protection, a failed DNS lookup
follows the exit probe rule instead of tripping on its own,
and a fault records only the check that failed this time, in one readable line."""
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

from health import CheckFailure, Health, describe
from launch_gate import FILEINFO_BATCH, LaunchGate
import test_probing


class DescribeTests(unittest.TestCase):
    def test_timeout_names_the_tool_not_every_argument(self):
        paths = ['/Applications/ChatGPT.app/Contents/MacOS/helper %d' % i for i in range(40)]
        text = describe(subprocess.TimeoutExpired(['/Applications/Santa.app/Contents/MacOS/santactl', 'fileinfo', *paths], 8))
        self.assertEqual(text, 'santactl 在 8 秒内没有完成')

    def test_other_errors_keep_their_message(self):
        self.assertEqual(describe(RuntimeError('TUN missing')), 'TUN missing')


class FaultAttributionTests(unittest.TestCase):
    def test_failure_after_a_fault_is_not_blamed_on_the_earlier_check(self):
        h = Health(); h.begin()
        h.record('exit', 'failed', 'both services silent')
        h.trip(CheckFailure('exit', 'both services silent'))
        # Recovery then fails on the launch gate while checks are stopped.
        h.trip(CheckFailure('launch', 'santactl 在 8 秒内没有完成'))
        self.assertEqual(h.fault['failedChecks'], ['launch'])
        rows = {r['id']: r for r in h.fault['checks']}
        self.assertEqual(rows['exit']['status'], 'previous')
        self.assertEqual(rows['launch']['detail'], 'santactl 在 8 秒内没有完成')

    def test_fault_reason_is_one_line_for_a_raw_timeout(self):
        h = Health(); h.begin()
        h.trip(subprocess.TimeoutExpired(['/usr/bin/pmset', '-g', 'log'], 5))
        self.assertEqual(h.fault['reason'], 'pmset 在 5 秒内没有完成')

    def test_check_run_wraps_a_timeout_readably(self):
        h = Health(); h.begin()
        def slow():
            raise subprocess.TimeoutExpired(['/Applications/Santa.app/Contents/MacOS/santactl', 'fileinfo', 'a', 'b'], 8)
        with self.assertRaises(CheckFailure) as caught:
            h.run('launch', slow)
        self.assertEqual(str(caught.exception), 'santactl 在 8 秒内没有完成')


class EffectiveRulesTests(unittest.TestCase):
    def gate(self, replies):
        g = LaunchGate.__new__(LaunchGate)
        calls = []
        def cli(*args):
            calls.append(args[4:])
            reply = replies.pop(0)
            if isinstance(reply, Exception):
                raise reply
            return reply
        g.cli = cli
        return g, calls

    def test_paths_are_asked_in_small_batches(self):
        paths = ['/p%d' % i for i in range(FILEINFO_BATCH * 2 + 1)]
        replies = ['[%s]' % ','.join(['{"Rule":"Blocked"}'] * n) for n in (FILEINFO_BATCH, FILEINFO_BATCH, 1)]
        g, calls = self.gate(replies)
        self.assertEqual(len(g.effective_rules(paths)), len(paths))
        self.assertEqual([len(c) for c in calls], [FILEINFO_BATCH, FILEINFO_BATCH, 1])

    def test_a_batch_that_timed_out_is_asked_once_more(self):
        timeout = subprocess.TimeoutExpired(['santactl'], 8)
        g, calls = self.gate([timeout, '[{"Rule":"Blocked"}]'])
        self.assertEqual(g.effective_rules(['/p']), [{'Rule': 'Blocked'}])
        self.assertEqual(len(calls), 2)

    def test_a_second_timeout_fails(self):
        timeout = subprocess.TimeoutExpired(['santactl'], 8)
        g, _ = self.gate([timeout, timeout])
        with self.assertRaises(subprocess.TimeoutExpired):
            g.effective_rules(['/p'])


class DNSFollowsExitRuleTests(unittest.TestCase):
    """DNS has no rule of its own: a failed lookup is a probe that got no IP."""
    DNS_STALLED = [{'service': s, 'ip': None, 'code': 97,
                    'gatewayTrace': {'requests': [{'stage': 'dns'}], 'active': 0, 'peakActive': 1, 'rejected': 0}}
                   for s in ('ipify', 'aws')]
    OK = [{'service': 'ipify', 'ip': '24.249.30.21', 'code': 0}, {'service': 'aws', 'ip': '24.249.30.21', 'code': 0}]
    WRONG = [{'service': 'ipify', 'ip': '9.9.9.9', 'code': 0}, {'service': 'aws', 'ip': None, 'code': 28}]

    def resident(self):
        fixture = test_probing.ResidentProbeTierTests('test_tiered_tick_skips_structure_check_between_intervals_and_wakes_on_network_event')
        # The borrowed fixture's cleanups (temporary BASE / RUN) run with this test's.
        self.addCleanup(fixture.doCleanups)
        return fixture._resident()

    def probing(self, *rounds):
        r = self.resident()
        r.emit = Mock()
        # The lookup itself fails, as it did on 11-28; only the gateway's own attempt shows in the samples.
        r.gateway.resolve.side_effect = OSError('protected DNS failed')
        base = patch('guard_service.Guard.probe', side_effect=list(rounds))
        return r, base

    def test_probe_does_not_resolve_on_its_own(self):
        r, base = self.probing(self.OK)
        with base, patch('resident.write_lease'):
            self.assertEqual(r.probe(), self.OK)
        r.gateway.resolve.assert_not_called()

    def test_dns_stall_on_first_round_gets_the_one_reprobe(self):
        for step in ('启用检查', '唤醒复检'):
            r, base = self.probing(self.DNS_STALLED, self.OK)
            with base, patch('resident.write_lease'):
                self.assertEqual(r.verified_exit_samples(step), self.OK)
            r.emit.assert_any_call('EXIT_PROBE_TIMEOUT_REVERIFY', step=step,
                                   samples=[{'service': s, 'code': 97, 'ip': None} for s in ('ipify', 'aws')])

    def test_dns_stall_twice_fails_as_exit_and_names_the_dns_stage(self):
        r, base = self.probing(self.DNS_STALLED, self.DNS_STALLED)
        with base, patch('resident.write_lease'), self.assertRaisesRegex(CheckFailure, '复核后出口仍超时') as caught:
            r.verified_exit_samples('唤醒复检')
        self.assertEqual(caught.exception.check, 'exit')
        self.assertEqual(r.health.rows['dns']['status'], 'failed')

    def test_wrong_ip_still_fails_at_once(self):
        r, base = self.probing(self.WRONG, self.OK)
        with base, patch('resident.write_lease'), self.assertRaisesRegex(CheckFailure, '与预期基准不符'):
            r.verified_exit_samples('启用检查')

    def test_steady_state_dns_stall_freezes_and_verifies_instead_of_tripping(self):
        r, base = self.probing(self.OK)
        r.freeze = Mock(); r.thaw = Mock(); r.check_structure = Mock(); r.check_power_interlock = Mock()
        with base, patch('resident.write_lease'), patch('resident.transition'), patch('resident.continuous', return_value=50.0):
            r._verify_transient(self.DNS_STALLED)
        r.freeze.assert_called_once(); r.thaw.assert_called_once()
        r.emit.assert_any_call('TRANSIENT_PROBE_RECOVERED', samples=self.OK)

    def tick_with_failed_refresh(self, r):
        job = Mock(); job.done.return_value = True; job.result.side_effect = RuntimeError('DoH timed out')
        r.warm_job = job
        with tempfile.TemporaryDirectory() as tmp, patch('resident.RUN', Path(tmp)), patch('resident.BASE', Path(tmp)), \
                patch('resident.continuous', return_value=100.5), patch('resident.write_lease'):
            r.tick()

    def test_failed_refreshes_are_recorded_and_never_trip(self):
        r = self.resident()
        for _ in range(3):
            self.tick_with_failed_refresh(r)
        r.emit.assert_any_call('DNS_REFRESH_FAILED', error='DoH timed out')
        self.assertIsNone(r.warm_job)
        self.assertNotIn(call(r.warm_probe_dns, True), r.pool.submit.call_args_list)

    def test_wake_recheck_drops_the_kept_alive_doh_connection_before_probing(self):
        r = self.resident()
        order = Mock()
        r.gateway.resolve.close = order.close
        r.verified_exit_samples = order.probe
        order.probe.side_effect = StopIteration
        r.emit = Mock(); r.gatecheck = Mock(); r.baseline_unchanged = Mock(); r.check_structure = Mock()
        r.fw.maintenance = 'same'
        with tempfile.TemporaryDirectory() as tmp, patch('resident.RUN', Path(tmp)), patch('resident.write_lease'), \
                patch('resident.physical_network', return_value='same'), patch('resident.close_protected_connections'), \
                patch('resident.transition'), patch('resident.fence_rules'), self.assertRaises(StopIteration):
            r._recheck_hold()
        self.assertEqual([c[0] for c in order.mock_calls], ['close', 'probe'])


if __name__ == '__main__':
    unittest.main()
