"""State-machine remediation: one failure entry, explicit phase x event outcomes, holds.

Everything here is simulated with mocks and temporary directories; nothing touches PF,
Santa, Clash or the network.
"""
import json
import sys
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import guardlib as g
import resident
from guardlib import BLOCK, EnvironmentChange, PowerInterruption
from health import CheckFailure, Health
from lifecycle import Cooldown
from resident import TRANSITIONS, Resident
from support import make_resident

BOOT = '11111111-1111-1111-1111-111111111111'
FENCE_PHASES = ('CHECKING', 'BROWSER_CHECKING', 'GUARDED', 'WAKE_CHECKING', 'WAKE_BROWSER_CHECKING')


def bare(test, phase):
    r = make_resident(test)
    r.state = {'phase': phase}
    r.emit = Mock()
    r.trip = Mock()
    r.hold = Mock()
    return r


class TransitionTableTests(unittest.TestCase):
    def test_every_phase_the_code_can_enter_has_all_three_outcomes(self):
        sources = ''.join(Path(m.__file__).read_text() for m in (resident, sys.modules[resident.Guard.__module__]))
        entered = set(re.findall(r"phase\s*=\s*'([A-Z_]+)'", sources))
        entered |= set(re.findall(r"\['phase'\]\s*=\s*'([A-Z_]+)'", sources))
        self.assertTrue(entered)
        self.assertEqual(entered - set(TRANSITIONS), set())
        for phase, outcomes in TRANSITIONS.items():
            with self.subTest(phase=phase):
                self.assertEqual(set(outcomes), {'sleep', 'network', 'failure'})
                self.assertTrue(set(outcomes.values()) <= {'hold', 'trip', 'keep'})

    def test_fence_phases_hold_on_environment_and_trip_on_faults(self):
        for phase in FENCE_PHASES:
            self.assertEqual(TRANSITIONS[phase], {'sleep': 'hold', 'network': 'hold', 'failure': 'trip'})

    def test_dispatch_matches_table_for_every_phase_and_event(self):
        events = {
            'sleep': PowerInterruption('sleep'),
            'network': EnvironmentChange('wifi changed'),
            'failure': RuntimeError('core exited'),
        }
        for phase, outcomes in TRANSITIONS.items():
            for kind, error in events.items():
                with self.subTest(phase=phase, kind=kind):
                    r = bare(self, phase)
                    r.tick_failure(error)
                    expected = outcomes[kind]
                    self.assertEqual(r.hold.called, expected == 'hold')
                    self.assertEqual(r.trip.called, expected == 'trip')
                    if expected == 'hold':
                        r.hold.assert_called_once_with(kind)

    def test_lease_expiry_marker_is_a_fault_not_a_sleep(self):
        r = bare(self, 'GUARDED')
        error = PowerInterruption('monitor-lease-expired')
        r.tick_failure(error)
        r.trip.assert_called_once_with(error)
        r.hold.assert_not_called()

    def test_failed_hold_escalates_to_trip(self):
        r = bare(self, 'GUARDED')
        r.hold.side_effect = RuntimeError('PF refused')
        r.tick_failure(EnvironmentChange('wifi changed'))
        r.trip.assert_called_once()


class ManualRecheckTests(unittest.TestCase):
    def guarded(self):
        r = make_resident(self)
        r.state = {'phase': 'GUARDED'}
        r.m = {'expectedIP': '1.1.1.1'}
        r.emit = Mock()
        r.trip = Mock()
        r.check_structure = Mock()
        r.observed_samples = Mock()
        r.health = None
        return r

    def test_wrong_exit_ip_from_manual_recheck_trips(self):
        r = self.guarded()
        r.probe = Mock(return_value=[{'ip': '9.9.9.9'}, {'ip': '9.9.9.9'}])
        with self.assertRaises(CheckFailure):
            r.action('recheck')
        r.trip.assert_called_once()

    def test_network_change_during_manual_recheck_holds(self):
        r = self.guarded()
        r.hold = Mock()
        r.check_structure.side_effect = EnvironmentChange('wifi changed')
        with self.assertRaises(EnvironmentChange):
            r.action('recheck')
        r.hold.assert_called_once_with('network')
        r.trip.assert_not_called()


class OrdinaryLockedTests(unittest.TestCase):
    def test_stale_sleep_marker_is_ignored_while_ordinary_locked(self):
        with tempfile.TemporaryDirectory() as d:
            run = Path(d)
            (run / 'sleep-trip').write_text('sleep\n')
            r = make_resident(self)
            r.state = {'phase': 'ORDINARY_LOCKED'}
            r.config_job = None
            r.proof_job = None
            r.last_proof = 0.0
            r.last_security = 0.0
            r.last_lease = 0.0
            r.handle_locked_launch = Mock(return_value=False)
            r.gatecheck = Mock()
            r.pool = Mock()
            with patch('resident.RUN', run), patch('resident.write_lease'), patch('resident.continuous', return_value=5.0):
                r.tick()
            r.handle_locked_launch.assert_called_once_with(ordinary=True)

    def test_denied_launch_while_ordinary_locked_releases_network_again(self):
        r = make_resident(self)
        r.state = {'phase': 'ORDINARY_LOCKED'}
        r.m = {'interface': 'en0'}
        r.cooldown = Cooldown(15)
        r.fw = Mock()
        r.gate = Mock()
        r.gate.confirm_denied_processes.return_value = {10: {'decision': 'DENY'}}
        r.gatecheck = Mock()
        r.emit = Mock()
        r.trip = Mock()
        r.recovery_network_ready = Mock(return_value=True)
        r.restoration_ready = Mock(return_value=True)
        r.release_and_restore = Mock()
        r.verify_ordinary_connectivity = Mock()
        with patch('resident.protected_processes', side_effect=[{10: '/Applications/A.app/Contents/MacOS/A'}, {}, {}]), patch(
            'resident.stop_protected_apps', return_value={'stableZero': True}
        ), patch('resident.transition'), patch('resident.continuous', return_value=100.0):
            self.assertTrue(r.handle_locked_launch(ordinary=True))
        r.fw.load.assert_called_once_with(BLOCK)
        r.release_and_restore.assert_called_once()
        self.assertEqual(r.state['phase'], 'ORDINARY_LOCKED')
        self.assertTrue(r.state['networkReleased'])
        r.trip.assert_not_called()

    def test_ordinary_locked_throttles_idle_scans_when_strict_gate_verified(self):
        with tempfile.TemporaryDirectory() as d:
            run = Path(d)
            r = make_resident(self)
            r.state = {'phase': 'ORDINARY_LOCKED', 'strictLaunchGateAvailable': True}
            r.config_job = None
            r.proof_job = None
            r.last_proof = 100.0
            r.last_security = 100.0
            r.last_locked_scan = 0.0
            r.last_lease = 100.0
            r.last_status_refresh = 100.0
            r.handle_locked_launch = Mock(return_value=False)
            r.gatecheck = Mock()
            r.pool = Mock()

            # t=100.25: first tick runs scan, does NOT run gatecheck or proof yet.
            with patch('resident.RUN', run), patch('resident.write_lease'), patch('resident.continuous', return_value=100.25):
                r.tick()
            self.assertEqual(r.handle_locked_launch.call_count, 1)
            r.gatecheck.assert_not_called()
            r.pool.submit.assert_not_called()

            # t=100.50: within 1.0s process scan throttle -> skips redundant process scan.
            with patch('resident.RUN', run), patch('resident.write_lease'), patch('resident.continuous', return_value=100.50):
                r.tick()
            self.assertEqual(r.handle_locked_launch.call_count, 1)

            # t=106.0: past 1.0s scan interval (runs scan), still inside 15s security & 30s proof intervals.
            with patch('resident.RUN', run), patch('resident.write_lease'), patch('resident.continuous', return_value=106.0):
                r.tick()
            self.assertEqual(r.handle_locked_launch.call_count, 2)
            r.gatecheck.assert_not_called()
            r.pool.submit.assert_not_called()

            # t=116.0: past 15s security interval -> runs gatecheck; still under 30s proof interval.
            with patch('resident.RUN', run), patch('resident.write_lease'), patch('resident.continuous', return_value=116.0):
                r.tick()
            self.assertEqual(r.gatecheck.call_count, 1)
            r.pool.submit.assert_not_called()

            # t=131.0: past 30s proof interval -> submits denial_test proof job; ORDINARY_LOCKED never writes lease.
            with patch('resident.RUN', run), patch('resident.write_lease') as wl, patch('resident.continuous', return_value=131.0):
                r.tick()
            self.assertEqual(r.pool.submit.call_count, 1)
            wl.assert_not_called()


class HoldRecheckTests(unittest.TestCase):
    POLICY = {'interface': 'en0', 'server': '192.168.0.1', 'network': '192.168.0.0/24'}

    def holding(self, browser_valid=True):
        r = make_resident(self)
        r.state = {'phase': 'SLEEP_HOLD', 'holdKind': 'sleep'}
        r.m = {'interface': 'en0', 'expectedIP': '1.1.1.1'}
        r.health = Health()
        r.health.begin()
        r.health.record('browser', detail='activation evidence')
        r.fw = Mock()
        r.fw.maintenance = dict(self.POLICY)
        r.gate = Mock()
        r.emit = Mock()
        r.gatecheck = Mock()
        r.baseline_unchanged = Mock()
        r.check_structure = Mock()
        r.probe = Mock(return_value=[{'ip': '1.1.1.1'}, {'ip': '1.1.1.1'}])
        r.observed_samples = Mock()
        r.observed_leaks = Mock()
        r._run_chrome_self_check = Mock()
        r._enter_guarded = Mock()
        r.gateway = Mock()
        r.browser_evidence_valid = browser_valid
        return r

    def run_recheck(self, r, policy):
        with tempfile.TemporaryDirectory() as d, patch('resident.RUN', Path(d)), patch('resident.transition'), patch(
            'resident.write_lease'
        ), patch('resident.close_protected_connections'), patch('resident.physical_network', return_value=policy), patch(
            'resident.probes', return_value={'ok': True}
        ), patch('resident.fence_rules', return_value='fence'):
            r.recheck_hold()

    def test_same_network_skips_chrome_and_keeps_activation_evidence(self):
        r = self.holding()
        self.run_recheck(r, dict(self.POLICY))
        r._run_chrome_self_check.assert_not_called()
        r._enter_guarded.assert_called_once_with(wake=True)
        r.fw.prepare_network.assert_not_called()
        self.assertEqual(r.health.rows['browser']['detail'], 'activation evidence')

    def test_changed_network_refreshes_dhcp_rules_and_reruns_chrome(self):
        r = self.holding()
        self.run_recheck(r, {**self.POLICY, 'server': '172.20.10.1', 'network': '172.20.10.0/28'})
        r.fw.prepare_network.assert_called_once_with('en0')
        self.assertEqual(r.fw.load.call_args_list[0].args[0], BLOCK)
        r._run_chrome_self_check.assert_called_once_with(wake=True)
        r._enter_guarded.assert_not_called()

    def test_hold_during_activation_never_skips_the_first_chrome_check(self):
        r = self.holding(browser_valid=False)
        self.run_recheck(r, dict(self.POLICY))
        r._run_chrome_self_check.assert_called_once_with(wake=True)

    def test_network_dropping_again_during_recheck_holds_instead_of_tripping(self):
        r = self.holding()
        r.state['phase'] = 'WAKE_CHECKING'
        with tempfile.TemporaryDirectory() as d, patch('resident.RUN', Path(d)), patch('resident.transition'), patch(
            'resident.write_lease'
        ), patch('resident.physical_network', side_effect=g.NetworkNotReady('wifi lost')):
            with self.assertRaises(EnvironmentChange) as error:
                r.recheck_hold()
        r.trip = Mock()
        r.hold = Mock()
        r.tick_failure(error.exception)
        r.hold.assert_called_once_with('network')
        r.trip.assert_not_called()

    def test_network_hold_waits_only_for_physical_readiness(self):
        r = make_resident(self)
        r.state = {'phase': 'SLEEP_HOLD', 'holdKind': 'network'}
        r.m = {'interface': 'en0'}
        r.wake_ready = Mock(return_value=False)
        with patch('resident.physical_network', side_effect=g.NetworkNotReady('no lease')):
            self.assertFalse(r.hold_ready())
        with patch('resident.physical_network', return_value=self.POLICY):
            self.assertTrue(r.hold_ready())
        r.wake_ready.assert_not_called()


class FenceMarkerTests(unittest.TestCase):
    def firewall(self, base):
        fw = g.Firewall()
        fw.preflight = Mock()
        fw.healthy = Mock(return_value=True)
        return fw

    def command(self, seen, marker):
        def run(args, *a, **k):
            if args[:3] == [g.PF, '-a', g.ANCHOR] and args[3:] == ['-f', '-']:
                seen.append(marker.exists())
            if args == [g.PF, '-s', 'info']:
                return Mock(stdout='Status: Enabled', stderr='')
            return Mock(stdout='', stderr='')
        return run

    def test_marker_published_before_fence_and_removed_after_verified_block(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            with patch('guardlib.BASE', base), patch('guardlib.boot_session', return_value=BOOT):
                fw = self.firewall(base)
                fw.state.write_text(json.dumps({'token': '1', 'bootSession': BOOT}))
                seen = []
                with patch('guardlib.cmd', side_effect=self.command(seen, fw.fence_marker)):
                    fw.load('pass quick on utun9 inet all no state label "GUARD_TUN"\n')
                    self.assertTrue(fw.fence_marker.exists())
                    self.assertTrue(all(seen))
                    fw.load(BLOCK)
                self.assertFalse(fw.fence_marker.exists())

    def test_unverified_block_keeps_marker_for_sleepfence(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            with patch('guardlib.BASE', base), patch('guardlib.boot_session', return_value=BOOT):
                fw = self.firewall(base)
                fw.state.write_text(json.dumps({'token': '1', 'bootSession': BOOT}))
                fw.fence_marker.touch()
                fw.healthy.return_value = False
                with patch('guardlib.cmd', side_effect=self.command([], fw.fence_marker)):
                    with self.assertRaises(RuntimeError):
                        fw.load(BLOCK)
                self.assertTrue(fw.fence_marker.exists())

    def test_release_removes_marker(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            with patch('guardlib.BASE', base), patch('guardlib.boot_session', return_value=BOOT):
                fw = self.firewall(base)
                fw.state.write_text(json.dumps({'token': '1', 'bootSession': BOOT}))
                fw.fence_marker.touch()
                with patch('guardlib.cmd', return_value=Mock(stdout='', stderr='')):
                    fw.release()
                self.assertFalse(fw.fence_marker.exists())

    def test_sleepfence_only_acts_on_the_fence_marker(self):
        source = (Path(__file__).resolve().parent.parent / 'helpers' / 'SleepFence.swift').read_text()
        self.assertNotIn('base + "/armed"', source)
        self.assertEqual(source.count('base + "/fence-active"'), 3)



class ExitVerificationTests(unittest.TestCase):
    OK = [{'service': 'ipify', 'ip': '1.1.1.1', 'code': 0}, {'service': 'cf', 'ip': '1.1.1.1', 'code': 0}]
    PARTIAL = [{'service': 'ipify', 'ip': '1.1.1.1', 'code': 0}, {'service': 'aws', 'ip': None, 'code': 28}]
    TIMEOUT = [{'service': 'ipify', 'ip': None, 'code': 28}, {'service': 'aws', 'ip': None, 'code': 28}]
    WRONG = [{'service': 'ipify', 'ip': '9.9.9.9', 'code': 0}, {'service': 'cf', 'ip': None, 'code': 28}]

    def resident(self, *rounds):
        r = make_resident(self)
        r.state = {'phase': 'CHECKING'}
        r.m = {'expectedIP': '1.1.1.1'}
        r.emit = Mock()
        r.observed_samples = Mock()
        r.probe = Mock(side_effect=list(rounds))
        return r

    def test_passing_probe_is_not_repeated(self):
        r = self.resident(self.OK)
        self.assertEqual(r.verified_exit_samples('启用检查'), self.OK)
        self.assertEqual(r.probe.call_count, 1)

    def test_one_service_confirming_is_enough(self):
        r = self.resident(self.PARTIAL)
        self.assertEqual(r.verified_exit_samples('启用检查'), self.PARTIAL)
        self.assertEqual(r.probe.call_count, 1)

    def test_single_timeout_gets_one_reprobe(self):
        r = self.resident(self.TIMEOUT, self.OK)
        self.assertEqual(r.verified_exit_samples('启用检查'), self.OK)
        self.assertEqual(r.probe.call_count, 2)
        self.assertEqual(r.emit.call_args.args[0], 'EXIT_PROBE_TIMEOUT_REVERIFY')

    def test_wrong_ip_fails_without_retry(self):
        r = self.resident(self.WRONG, self.OK)
        with self.assertRaisesRegex(CheckFailure, '与预期基准不符'):
            r.verified_exit_samples('启用检查')
        self.assertEqual(r.probe.call_count, 1)

    def test_timeout_twice_fails(self):
        r = self.resident(self.TIMEOUT, self.TIMEOUT, self.OK)
        with self.assertRaisesRegex(CheckFailure, '复核后出口仍超时'):
            r.verified_exit_samples('唤醒复检')
        self.assertEqual(r.probe.call_count, 2)


if __name__ == '__main__':
    unittest.main()


class GuardedSinceTests(unittest.TestCase):
    def test_entering_guarded_records_when_protection_started(self):
        r = bare(self, 'BROWSER_CHECKING')
        r.check_structure = Mock()
        r.check_power_interlock = Mock()
        r.gate = Mock()
        r.network_watcher = Mock()
        r.core_watcher = Mock()
        r._sync_keep_awake = Mock()
        r.m = {'interface': 'en0'}
        with patch('resident.transition'), patch('resident.time.time', return_value=1234.5):
            r._enter_guarded(False)
        self.assertEqual(r.state['phase'], 'GUARDED')
        self.assertEqual(r.state['guardedSince'], 1234.5)


