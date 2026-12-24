"""A slow tool is looked at again before it trips protection, a direct-egress probe that only
did not finish is run once more, a failed DNS lookup
follows the exit probe rule instead of tripping on its own,
and a fault records only the check that failed this time, in one readable line."""
import json
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

from health import CheckFailure, Health, describe
from launch_gate import FILEINFO_BATCH, LaunchGate, LaunchGateInventoryDrift
import leak_checks
import test_probing
from support import make_resident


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

    def test_verify_blocked_caches_fileinfo_tolerates_dir_mtime_and_detects_binary_drift(self):
        import protected_apps
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / 'Demo.app' / 'Contents' / 'MacOS'
            app_dir.mkdir(parents=True)
            bin_path = app_dir / 'Demo'
            bin_path.write_bytes(b'binary-v1')
            digest = protected_apps.sha256_file(bin_path)
            manifest = {'apps': [{'kind': 'app', 'path': str(Path(tmp) / 'Demo.app'), 'executable': str(bin_path)}]}
            items = [{'path': str(bin_path), 'signingID': '', 'sha256': digest, 'scopedSigningID': False}]

            g = LaunchGate(manifest)
            g.catalog = Path(tmp) / 'protected-executables.json'
            g.catalog.write_text(json.dumps(items))
            g.available = Mock()
            g.check_foreign = Mock()
            g.owned = lambda: [{'rule_type': 'BINARY', 'identifier': digest, 'policy': 'SILENT_BLOCKLIST'}]
            g.exported = g.owned
            g.denial_test = Mock()
            g._inventory_stat = protected_apps.inventory_stat_signature(manifest, items)
            g.effective_rules = Mock(return_value=[{'Rule': 'Blocked (Binary)'}])

            # First verify(True) runs effective_rules and caches stat signature
            g.verify(True, proof=False)
            self.assertEqual(g.effective_rules.call_count, 1)

            # Second verify(True) within interval with unchanged stat skips effective_rules
            g.verify(True, proof=False)
            self.assertEqual(g.effective_rules.call_count, 1)

            # force_fileinfo=True always re-queries effective_rules
            g.verify(True, proof=False, force_fileinfo=True)
            self.assertEqual(g.effective_rules.call_count, 2)

            # Harmless directory mtime bump with identical inventory refreshes stat without tripping
            (app_dir / 'unrelated.tmp').write_text('x')
            with patch('launch_gate.inventory', return_value=items):
                g.verify(True, proof=False)

            # Modifying the binary itself raises LaunchGateInventoryDrift with diagnostic detail
            bin_path.write_bytes(b'binary-v2-longer')
            with patch('launch_gate.inventory', return_value=[{**items[0], 'sha256': 'newdigest'}]):
                with self.assertRaises(LaunchGateInventoryDrift) as ctx:
                    g.verify(True, proof=False)
            self.assertIn('Application effective execution decision is not BLOCK', str(ctx.exception))
            self.assertIn('发生变化', str(ctx.exception))

            # Non-BLOCK effective rule on unchanged file reports the exact rule detail
            bin_path.write_bytes(b'binary-v1')
            g._inventory_stat = protected_apps.inventory_stat_signature(manifest, items)
            g.effective_rules = Mock(return_value=[{'Rule': 'Allowed (SigningID)'}])
            with self.assertRaises(RuntimeError) as ctx2:
                g.verify(True, proof=False, force_fileinfo=True)
            self.assertIn('Allowed (SigningID)', str(ctx2.exception))

    def test_wake_recheck_drops_both_probe_and_business_doh_connections(self):
        fixture = test_probing.ResidentProbeTierTests('test_tiered_tick_skips_structure_check_between_intervals_and_wakes_on_network_event')
        self.addCleanup(fixture.doCleanups)
        r = fixture._resident()
        order = Mock()
        r.gateway.resolve.close = order.probe_close
        r.business_gateway = Mock()
        r.business_gateway.resolve.close = order.biz_close
        r.verified_exit_samples = order.probe
        order.probe.side_effect = StopIteration
        r.emit = Mock(); r.gatecheck = Mock(); r.baseline_unchanged = Mock(); r.check_structure = Mock()
        r.fw.maintenance = 'same'
        with tempfile.TemporaryDirectory() as tmp, patch('resident.RUN', Path(tmp)), patch('resident.write_lease'), \
                patch('resident.physical_network', return_value='same'), patch('resident.close_protected_connections'), \
                patch('resident.transition'), patch('resident.fence_rules'), self.assertRaises(StopIteration):
            r._recheck_hold()
        self.assertEqual([c[0] for c in order.mock_calls], ['probe_close', 'biz_close', 'probe'])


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


LEAK_M = {'interface': 'en0', 'uid': 502, 'gid': 20}
ALL_BLOCKED = json.dumps([False, False, False, False, False])


def probe_run(stdout, returncode=0):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr='')


def probe_timeout():
    return subprocess.TimeoutExpired(['/usr/bin/python3', '-I', '-c', '...'], 6)


class LeakProbeRerunTests(unittest.TestCase):
    def run_probes(self, *outcomes):
        run = Mock(side_effect=list(outcomes))
        with patch('leak_checks._dns_probe_targets', return_value=['1.1.1.1']), \
             patch('leak_checks.os.geteuid', return_value=0), \
             patch('leak_checks.subprocess.run', run):
            return leak_checks.probes(LEAK_M), run

    def test_timeout_then_clean_run_passes_and_is_recorded(self):
        result, run = self.run_probes(probe_timeout(), probe_run(ALL_BLOCKED))
        self.assertTrue(result['ok'])
        self.assertEqual(run.call_count, 2)
        self.assertEqual(result['reverified'], 'python3 在 6 秒内没有完成')

    def test_exit_without_results_then_clean_run_passes(self):
        result, _ = self.run_probes(probe_run('', returncode=1), probe_run(ALL_BLOCKED))
        self.assertTrue(result['ok'])
        self.assertIn('uid-dropped leak probe failed', result['reverified'])

    def test_two_unfinished_runs_fail(self):
        for outcomes in ((probe_timeout(), probe_timeout()), (probe_timeout(), probe_run('', returncode=1))):
            with self.assertRaisesRegex(RuntimeError, '已复核一次'):
                self.run_probes(*outcomes)

    def test_a_direct_path_that_answers_fails_without_rerun(self):
        result, run = self.run_probes(probe_run(json.dumps([False, True, False, False, False])))
        self.assertFalse(result['ok'])
        self.assertFalse(result['physicalDNSBlocked'])
        self.assertEqual(run.call_count, 1)

    def test_clean_first_run_is_not_marked_reverified(self):
        result, _ = self.run_probes(probe_run(ALL_BLOCKED))
        self.assertIsNone(result['reverified'])

    def test_rerun_is_reported_as_an_event(self):
        r = make_resident(self)
        r.emit = Mock()
        r.state['leaks'] = {'reverified': 'python3 在 6 秒内没有完成'}
        r.observed_leaks()
        r.emit.assert_called_once_with('LEAK_PROBE_REVERIFIED', error='python3 在 6 秒内没有完成')


class ParallelDNSProbeTests(unittest.TestCase):
    def test_dns_targets_wait_out_their_timeouts_together(self):
        def silent(interface, server):
            time.sleep(0.3)
            return False
        with patch('leak_checks._udp53_single', side_effect=silent):
            started = time.monotonic()
            self.assertFalse(leak_checks.dns_probe('en0', ['192.168.0.1', '192.168.31.1', '1.1.1.1']))
        self.assertLess(time.monotonic() - started, 0.6)

    def test_any_answering_target_is_a_leak(self):
        with patch('leak_checks._udp53_single', side_effect=lambda i, s: s == '1.1.1.1'):
            self.assertTrue(leak_checks.dns_probe('en0', ['192.168.0.1', '1.1.1.1']))

    def test_uid_script_probes_dns_targets_in_parallel(self):
        compile(leak_checks._UID_PROBE_SCRIPT, '<uid-probe>', 'exec')
        self.assertIn('pool.map(dns_one,dns_targets)', leak_checks._UID_PROBE_SCRIPT)
        self.assertNotIn('/usr/bin/curl', leak_checks._UID_PROBE_SCRIPT)

    def test_launch_gate_cli_retries_once_on_timeout(self):
        from launch_gate import LaunchGate

        gate = LaunchGate({})
        ok = subprocess.CompletedProcess(['santactl', 'status'], 0, '{"daemon":{"mode":"Monitor"}}', '')
        with patch('launch_gate.cmd', side_effect=[subprocess.TimeoutExpired(['santactl'], 10), ok]) as mocked:
            out = gate.cli('status', '--json')
        self.assertIn('Monitor', out)
        self.assertEqual(mocked.call_count, 2)

        with patch('launch_gate.cmd', side_effect=subprocess.TimeoutExpired(['santactl'], 10)), \
                self.assertRaises(subprocess.TimeoutExpired):
            gate.cli('status', '--json')

    def test_fileinfo_batches_isolates_large_binaries_by_byte_budget(self):
        from launch_gate import FILEINFO_TIMEOUT, LaunchGate

        sizes = {
            '/s1': 2 * 1024 * 1024,
            '/s2': 2 * 1024 * 1024,
            '/claude-a': 366 * 1024 * 1024,
            '/claude-b': 303 * 1024 * 1024,
            '/s3': 2 * 1024 * 1024,
        }
        with patch('launch_gate.os.path.getsize', side_effect=lambda p: sizes[p]):
            batches = LaunchGate._fileinfo_batches(list(sizes.keys()))
        self.assertEqual(batches, [['/s1', '/s2'], ['/claude-a'], ['/claude-b'], ['/s3']])

        gate = LaunchGate({})
        ok = subprocess.CompletedProcess(['santactl'], 0, '[]', '')
        with patch('launch_gate.cmd', return_value=ok) as mocked:
            gate.cli('fileinfo', '--json', '--key', 'Rule', '/claude-a')
            self.assertEqual(mocked.call_args.kwargs['timeout'], FILEINFO_TIMEOUT)
            gate.cli('status', '--json')
            self.assertEqual(mocked.call_args.kwargs['timeout'], 10)

    def test_codesign_verify_retries_once_on_timeout_but_rejects_bad_signature_immediately(self):
        import protected_apps

        ok = subprocess.CompletedProcess(['codesign'], 0, '', '')
        with patch('protected_apps.cmd', side_effect=[subprocess.TimeoutExpired(['codesign'], 30), ok]) as mocked:
            protected_apps._codesign_verify('/tmp/big-cli')
        self.assertEqual(mocked.call_count, 2)
        self.assertEqual(mocked.call_args.kwargs['timeout'], protected_apps.CODESIGN_VERIFY_TIMEOUT)

        with patch('protected_apps.cmd', side_effect=RuntimeError('code object is not signed at all')) as mocked:
            with self.assertRaisesRegex(RuntimeError, 'not signed'):
                protected_apps._codesign_verify('/tmp/tampered')
        self.assertEqual(mocked.call_count, 1)


class CompanionRotationTests(unittest.TestCase):
    def _setup_gate(self, tmp_dir):
        root = Path(tmp_dir).resolve()
        app_exec = root / 'Applications/Claude.app/Contents/MacOS/Claude'
        app_exec.parent.mkdir(parents=True)
        app_exec.write_bytes(b'primary-claude')

        comp_prefix = str(root / 'Library/Application Support/Claude/claude-code') + '/'
        old_comp = root / 'Library/Application Support/Claude/claude-code/2.1.334/claude.app/Contents/MacOS/claude'
        new_comp = root / 'Library/Application Support/Claude/claude-code/2.1.335/claude.app/Contents/MacOS/claude'
        old_comp.parent.mkdir(parents=True)
        old_comp.write_bytes(b'comp-2.1.334')
        new_comp.parent.mkdir(parents=True)
        new_comp.write_bytes(b'comp-2.1.335')

        manifest = {
            'apps': [
                {
                    'kind': 'app',
                    'name': 'Claude',
                    'path': str(root / 'Applications/Claude.app'),
                    'executable': str(app_exec),
                    'extraPrefixes': [comp_prefix],
                }
            ]
        }
        primary = {
            'path': str(app_exec),
            'signingID': 'Q6L2SF6YDW:com.anthropic.claudefordesktop',
            'sha256': 'a' * 64,
            'scopedSigningID': True,
        }
        comp_old_item = {
            'path': str(old_comp),
            'signingID': 'Q6L2SF6YDW:com.anthropic.claude-code',
            'sha256': 'b' * 64,
            'scopedSigningID': True,
            'companion': True,
        }
        comp_new_item = {
            'path': str(new_comp),
            'signingID': 'Q6L2SF6YDW:com.anthropic.claude-code',
            'sha256': 'c' * 64,
            'scopedSigningID': True,
            'companion': True,
        }
        gate = LaunchGate(manifest)
        gate.catalog = root / 'protected-executables.json'
        gate.journal = root / 'owned-santa-rules.json'
        gate.catalog.write_text(json.dumps([primary, comp_old_item]))
        gate.journal.write_text(json.dumps([
            {'rule_type': 'BINARY', 'identifier': '0' * 64, 'policy': 'SILENT_BLOCKLIST'},
            {'rule_type': 'SIGNINGID', 'identifier': 'Q6L2SF6YDW:com.anthropic.claudefordesktop', 'policy': 'SILENT_BLOCKLIST'},
            {'rule_type': 'SIGNINGID', 'identifier': 'Q6L2SF6YDW:com.anthropic.claude-code', 'policy': 'SILENT_BLOCKLIST'},
        ]))
        return root, gate, primary, comp_old_item, comp_new_item

    def test_safe_signed_companion_rotation_updates_catalog_without_tripping(self):
        with tempfile.TemporaryDirectory() as tmp:
            _, gate, primary, _, comp_new = self._setup_gate(tmp)
            rotated = [primary, comp_new]
            with patch('launch_gate.inventory', return_value=rotated):
                gate.unchanged(force=True)
            self.assertEqual(json.loads(gate.catalog.read_text()), rotated)
            self.assertIsNotNone(gate._inventory_stat)

    def test_unsafe_companion_and_primary_changes_still_trip_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, gate, primary, comp_old, comp_new = self._setup_gate(tmp)
            original_catalog = json.loads(gate.catalog.read_text())

            cases = [
                ('primary hash changed', [{**primary, 'sha256': 'f' * 64}, comp_old]),
                ('companion scopedSigningID False (hash-only private runtime)', [primary, {**comp_new, 'scopedSigningID': False}]),
                ('companion has new unknown signingID', [primary, {**comp_new, 'signingID': 'Q6L2SF6YDW:com.anthropic.new-helper'}]),
                ('companion outside active Clash extraPrefixes', [primary, {**comp_new, 'path': str(root / 'Other/claude')}]),
            ]
            for label, mutated in cases:
                with self.subTest(label=label):
                    gate.catalog.write_text(json.dumps(original_catalog))
                    with patch('launch_gate.inventory', return_value=mutated):
                        with self.assertRaisesRegex(RuntimeError, 'Application updated'):
                            gate.unchanged(force=True)
                    self.assertEqual(json.loads(gate.catalog.read_text()), original_catalog)

            # Removing a hash-only companion (scopedSigningID=False) must also still trip
            hash_only_old = {**comp_old, 'scopedSigningID': False}
            gate.catalog.write_text(json.dumps([primary, hash_only_old]))
            with patch('launch_gate.inventory', return_value=[primary, comp_new]):
                with self.assertRaisesRegex(RuntimeError, 'Application updated'):
                    gate.unchanged(force=True)


class HighLoadLeaseAndAsyncGateTests(unittest.TestCase):
    def _resident(self):
        fixture = test_probing.ResidentProbeTierTests('test_tiered_tick_skips_structure_check_between_intervals_and_wakes_on_network_event')
        self.addCleanup(fixture.doCleanups)
        return fixture._resident()

    def test_tick_refreshes_lease_with_fresh_clock_after_slow_structure_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident()
            r.last_lease = 100.0
            r.last_structure = 90.0  # force check_structure on this tick
            clock = [101.0]  # start < 1.5s after last_lease (would have been skipped with stale `now`)

            def slow_structure():
                clock[0] = 105.5  # simulate 4.5s under heavy swap load

            r.check_structure = Mock(side_effect=slow_structure)
            with patch('resident.RUN', base), patch('resident.BASE', base), \
                    patch('resident.continuous', side_effect=lambda: clock[0]), \
                    patch('resident.write_lease') as lease:
                r.tick()
            r.check_structure.assert_called_once()
            lease.assert_called_once()
            self.assertEqual(r.last_lease, 105.5)

    def test_guarded_periodic_gatecheck_runs_async_and_enforces_timeout_and_errors(self):
        import concurrent.futures
        import resident

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident()
            r.last_learn = 100.0
            r.last_security = 0.0
            fut = concurrent.futures.Future()
            r.pool.submit = Mock(return_value=fut)
            with patch('resident.RUN', base), patch('resident.BASE', base), \
                    patch('resident.continuous', return_value=100.0), patch('resident.write_lease'):
                r.tick()
            # Submitted asynchronously without blocking tick()
            r.pool.submit.assert_called_once_with(r.gate.verify, False, False)
            self.assertIsNotNone(r.security_job)
            self.assertEqual(r.last_security, 0.0)

            # Still pending within timeout: does not re-submit or fail
            r.pool.submit.reset_mock()
            r.last_learn = 110.0
            r.last_structure = 110.0
            r.last_proof = 110.0
            r.last_inventory = 110.0
            r.last_leak = 110.0
            r.last_probe = 110.0
            with patch('resident.RUN', base), patch('resident.BASE', base), \
                    patch('resident.continuous', return_value=110.0), patch('resident.write_lease'):
                r.tick()
            r.pool.submit.assert_not_called()

            # Past SECURITY_CHECK_TIMEOUT while still pending: trips fail-closed as 'launch'
            with patch('resident.RUN', base), patch('resident.BASE', base), \
                    patch('resident.continuous', return_value=100.0 + resident.SECURITY_CHECK_TIMEOUT + 1.0), \
                    patch('resident.write_lease'):
                with self.assertRaises(CheckFailure) as timeout_err:
                    r.tick()
            self.assertEqual(timeout_err.exception.check, 'launch')
            self.assertIn('超时', str(timeout_err.exception))

            # Completed ok: clears job and updates last_security
            fut.set_result(True)
            with patch('resident.RUN', base), patch('resident.BASE', base), \
                    patch('resident.continuous', return_value=105.0), patch('resident.write_lease'):
                r.tick()
            self.assertIsNone(r.security_job)
            self.assertEqual(r.last_security, 105.0)
            self.assertEqual(r.health.rows['launch']['status'], 'passed')

            # Completed with exception: raises CheckFailure('launch', ...)
            bad_fut = concurrent.futures.Future()
            bad_fut.set_exception(RuntimeError('external Santa rules present'))
            r.security_job = (bad_fut, 105.0)
            with patch('resident.RUN', base), patch('resident.BASE', base), \
                    patch('resident.continuous', return_value=106.0), patch('resident.write_lease'):
                with self.assertRaises(CheckFailure) as err:
                    r.tick()
            self.assertEqual(err.exception.check, 'launch')
            self.assertIn('external Santa rules present', str(err.exception))

    def test_verify_exports_santa_rules_only_once_and_still_rejects_foreign(self):
        g = LaunchGate({'apps': []})
        owned_rules = [{'rule_type': 'BINARY', 'identifier': 'abc', 'policy': 'SILENT_BLOCKLIST'}]
        g.available = Mock()
        g.owned = lambda: owned_rules
        g.exported = Mock(return_value=list(owned_rules))
        g.denial_test = Mock()

        g.verify(False, proof=False)
        self.assertEqual(g.exported.call_count, 1)

        # Foreign rule is still rejected on the single exported snapshot
        g.exported = Mock(return_value=owned_rules + [{'rule_type': 'BINARY', 'identifier': 'foreign', 'policy': 'ALLOWLIST'}])
        with self.assertRaisesRegex(RuntimeError, 'external Santa rules present'):
            g.verify(False, proof=False)
        self.assertEqual(g.exported.call_count, 1)

    def test_transient_freeze_verify_recovers_on_second_attempt_and_preserves_failure_evidence(self):
        timeout_round = [
            {'service': 'https://api.ipify.org?format=json', 'ip': None, 'code': 28, 'connectivity204': False},
            {'service': 'https://checkip.amazonaws.com/', 'ip': None, 'code': 28, 'connectivity204': False},
        ]
        ok_round = [
            {'service': 'https://api.ipify.org?format=json', 'ip': '24.249.30.21', 'code': 0},
            {'service': 'https://checkip.amazonaws.com/', 'ip': '24.249.30.21', 'code': 0},
        ]
        wrong_round = [
            {'service': 'https://api.ipify.org?format=json', 'ip': '9.9.9.9', 'code': 0},
            {'service': 'https://checkip.amazonaws.com/', 'ip': '24.249.30.21', 'code': 0},
        ]

        # 1. Pure timeout on attempt 1, recovers on attempt 2 while frozen -> thaws cleanly
        r = self._resident()
        r.probe = Mock(side_effect=[timeout_round, ok_round])
        r.check_power_interlock = Mock()
        with patch('resident.transition'), patch('resident.continuous', return_value=200.0), \
                patch('resident.time.sleep') as sleeper:
            r._verify_transient(timeout_round)
        self.assertEqual(r.probe.call_count, 2)
        sleeper.assert_called_once()
        r.freeze.assert_called_once()
        r.thaw.assert_called_once()
        r.emit.assert_any_call('TRANSIENT_PROBE_RECOVERED', samples=ok_round)

        # 2. Wrong IP on attempt 1 -> trips immediately without sleeping or running attempt 2
        r2 = self._resident()
        r2.probe = Mock(side_effect=[wrong_round, ok_round])
        r2.check_power_interlock = Mock()
        with patch('resident.transition'), patch('resident.time.sleep') as sleeper:
            with self.assertRaisesRegex(CheckFailure, '与预期基准不符'):
                r2._verify_transient(timeout_round)
        self.assertEqual(r2.probe.call_count, 1)
        sleeper.assert_not_called()
        r2.thaw.assert_not_called()

        # 3. Both attempts fail -> trips AND Health.trip() preserves diagnostic evidence (not wiped to [])
        r3 = self._resident()
        r3.probe = Mock(side_effect=[timeout_round, timeout_round])
        r3.check_power_interlock = Mock()
        with patch('resident.transition'), patch('resident.time.sleep'):
            with self.assertRaises(CheckFailure) as exc:
                r3._verify_transient(timeout_round)
        self.assertEqual(r3.probe.call_count, 2)
        r3.health.trip(exc.exception)
        exit_row = next(row for row in r3.health.fault['checks'] if row['id'] == 'exit')
        self.assertEqual(exit_row['status'], 'failed')
        self.assertIn('冻结复核后', exit_row['detail'])
        labels = [e['label'] for e in exit_row['evidence']]
        self.assertIn('预期出口', labels)
        self.assertIn('204 旁路诊断', labels)

    def test_wake_recheck_restarts_sidecar_before_fence_and_backs_off_between_retries(self):
        import resident

        r = self._resident()
        order = Mock()
        r.core = Mock()
        r.gateway.resolve.close = order.probe_close
        r.business_gateway = Mock()
        r.business_gateway.resolve.close = order.biz_close
        r.restart_sidecar = order.restart_sidecar
        r.fw.load = order.fw_load
        r.check_structure = order.check_structure
        timeout_round = [
            {'service': 'https://api.ipify.org?format=json', 'ip': None, 'code': 28},
            {'service': 'https://checkip.amazonaws.com/', 'ip': None, 'code': 28},
        ]
        ok_round = [
            {'service': 'https://api.ipify.org?format=json', 'ip': '24.249.30.21', 'code': 0},
            {'service': 'https://checkip.amazonaws.com/', 'ip': '24.249.30.21', 'code': 0},
        ]
        r.probe = Mock(side_effect=[timeout_round, ok_round])
        r.gatecheck = Mock()
        r.baseline_unchanged = Mock()
        r._run_leak_probes = Mock()
        r._enter_guarded = Mock()
        r.browser_evidence_valid = True
        r.fw.maintenance = 'same'
        sleeps = []
        with tempfile.TemporaryDirectory() as tmp, patch('resident.RUN', Path(tmp)), patch('resident.write_lease'), \
                patch('resident.physical_network', return_value='same'), patch('resident.close_protected_connections'), \
                patch('resident.transition'), patch('resident.fence_rules', return_value='FENCE'), \
                patch.object(r, '_sleep_interruptible', side_effect=lambda s: sleeps.append(s)):
            r._recheck_hold()
        call_names = [c[0] for c in order.mock_calls]
        self.assertLess(call_names.index('restart_sidecar'), call_names.index('fw_load'))
        self.assertLess(call_names.index('biz_close'), call_names.index('restart_sidecar'))
        self.assertEqual(r.probe.call_count, 2)
        self.assertEqual(sleeps, [resident.WAKE_EXIT_RETRY_DELAY])

    def test_steady_probe_alternates_single_source_and_fails_over_on_timeout(self):
        import guard_service
        from guardlib import EXIT_PROBES

        g = make_resident(self)
        g.gateway = Mock()
        g.m = {'gatewayPort': 50002, 'expectedIP': '24.249.30.21'}
        g.core_auth = None
        seen_probes = []

        def fake_probe_exit(gw, port, auth, probes=None, check_204=True, timeout_seconds=8):
            seen_probes.append(tuple(probes) if probes is not None else EXIT_PROBES)
            url, _ = (probes or EXIT_PROBES)[0]
            # Round 1: primary ipify OK; Round 2: primary aws OK; Round 3: primary ipify times out -> failover aws OK
            if len(seen_probes) == 3:
                return [{'service': url, 'ip': None, 'code': 28}]
            return [{'service': url, 'ip': '24.249.30.21', 'code': 0}]

        with patch('guard_service.probe_exit', side_effect=fake_probe_exit), \
                patch('guard_service.probe_connectivity_204') as p204:
            r1 = guard_service.Guard.probe(g, steady=True)
            r2 = guard_service.Guard.probe(g, steady=True)
            r3 = guard_service.Guard.probe(g, steady=True)
        self.assertEqual(len(r1), 1)
        self.assertEqual(len(r2), 1)
        self.assertEqual(seen_probes[0], (EXIT_PROBES[0],))
        self.assertEqual(seen_probes[1], (EXIT_PROBES[1],))
        # Round 3 primary timed out -> automatically cross-checked backup without 204 probe or freeze
        self.assertEqual(len(r3), 2)
        self.assertEqual(seen_probes[2], (EXIT_PROBES[0],))
        self.assertEqual(seen_probes[3], (EXIT_PROBES[1],))
        self.assertEqual(r3[1]['ip'], '24.249.30.21')
        p204.assert_not_called()

    def test_hysteria2_301_auth_error_hint_appended_on_exit_failure(self):
        import guard_service

        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'core.log'
            log.write_text('level=warning msg="hysteria2 authentication failed, status code: 301"\n')
            hint = guard_service.sidecar_auth_error_hint({'frontTransport': 'udp'}, log_path=log)
            self.assertIn('301', hint)
            self.assertEqual(guard_service.sidecar_auth_error_hint({'frontTransport': 'tcp'}, log_path=log), '')


if __name__ == '__main__':
    unittest.main()
