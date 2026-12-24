import unittest,errno,json,tempfile
from pathlib import Path
from unittest.mock import Mock,patch
from lifecycle import Cooldown
from launch_gate import LaunchGate, LaunchGateInventoryDrift
from resident import Resident
from guardlib import BLOCK
from support import make_resident

class LifecycleTests(unittest.TestCase):
    def test_no_countdown_until_both_conditions_hold(self):
        c=Cooldown()
        for locked,empty in [(False,True),(True,False),(False,False)]:
            c.start(10,locked,empty);self.assertIsNone(c.deadline);self.assertFalse(c.may_restore(500,locked,empty))
    def test_exact_15_seconds_including_sleep(self):
        c=Cooldown();c.start(10,True,True);c.start(15,True,True)
        self.assertEqual(c.deadline,25);self.assertFalse(c.may_restore(24.99,True,True));self.assertTrue(c.may_restore(25,True,True))
    def test_lost_gate_or_respawn_cancels_timer(self):
        for locked,empty in [(False,True),(True,False)]:
            c=Cooldown();c.start(0,True,True);self.assertFalse(c.may_restore(16,locked,empty));self.assertIsNone(c.deadline)
            c.start(200,True,True);self.assertFalse(c.may_restore(214.99,True,True))
    def test_denial_evidence_must_match_pid_hash_and_path(self):
        text='[date] I santad: action=EXEC|decision=DENY|reason=BINARY|sha256=abc|pid=10|path=/private/var/run/example'
        self.assertTrue(LaunchGate.matching_denial(text,10,'/var/run/example','abc'))
        self.assertIsNone(LaunchGate.matching_denial(text,11,'/var/run/example','abc'))
        self.assertIsNone(LaunchGate.matching_denial(text,10,'/var/run/example','def'))
        self.assertIsNone(LaunchGate.matching_denial(text,10,'/var/run/another','abc'))
        self.assertIsNone(LaunchGate.matching_denial(text.replace('decision=DENY','decision=ALLOW'),10,'/var/run/example','abc'))
        self.assertIsNone(LaunchGate.matching_denial('action=EXEC|decision=ALLOW|args='+text,10,'/var/run/example','abc'))
    def test_process_relative_monotonic_zero_does_not_skip_first_proof(self):
        g=LaunchGate({});g.available=Mock();g.check_foreign=Mock();g.owned=lambda:[{'rule_type':'BINARY','identifier':'abc','policy':'SILENT_BLOCKLIST'}];g.exported=g.owned;g.denial_test=Mock()
        with patch('launch_gate.time.monotonic',return_value=.01):g.verify(False)
        g.denial_test.assert_called_once()
    def test_actual_mihomo_rule_format_and_disabled_rule(self):
        from leak_checks import priority_rules_ok
        m={'apps':[{'path':'/Applications/Business App.app','name':'Business App'}]}
        rules=[{'type':'AND','payload':r'((ProcessPathRegex,^/Applications/Business App\.app/Contents/.*) && (Network,udp))','proxy':'REJECT'}, {'type':'ProcessPathRegex','payload':r'^/Applications/Business App\.app/Contents/.*','proxy':'GUARD_FIXED_V4'}]
        self.assertTrue(priority_rules_ok(rules,m))
        rules[0]['extra']={'disabled':True};self.assertFalse(priority_rules_ok(rules,m))
        rules[0]['extra']={};rules[1]['proxy']='DIRECT';self.assertFalse(priority_rules_ok(rules,m))
    def test_confirmed_denied_launch_keeps_existing_deadline(self):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.cooldown=Cooldown(190);g.fw=Mock();g.gate=Mock();g.gatecheck=Mock();g.emit=Mock();g.trip=Mock()
        g.gate.confirm_denied_processes.return_value={10:{'decision':'DENY'}}
        with patch('resident.AUTH_EXEC_SETTLE_SECONDS',0.0),patch('resident.protected_processes',return_value={10:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'}),patch('resident.stop_protected_apps',return_value={'stableZero':True}),patch('resident.transition'):
            self.assertTrue(g.handle_locked_launch())
        self.assertEqual(g.cooldown.deadline,190);g.trip.assert_not_called();g.gatecheck.assert_called_once_with(True)
    def test_unconfirmed_launch_cannot_keep_ordinary_network(self):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.fw=Mock();g.gate=Mock();g.gate.confirm_denied_processes.return_value=None;g.trip=Mock();g.restore_ordinary=Mock()
        with patch('resident.AUTH_EXEC_SETTLE_SECONDS',0.0),patch('resident.protected_processes',return_value={10:'chrome'}),patch('resident.stop_protected_apps',return_value={'stableZero':True}),patch('resident.transition'):
            g.handle_locked_launch(ordinary=True)
        g.trip.assert_called_once();g.restore_ordinary.assert_not_called()
    def test_handle_locked_launch_lets_santa_finish_auth_exec_after_pf_block(self):
        order=[]
        g=make_resident(self);g.m={};g.fw=Mock();g.gate=Mock();g.gatecheck=Mock();g.emit=Mock();g.trip=Mock()
        g.fw.load.side_effect=lambda x:order.append('block')
        g.gate.confirm_denied_processes.return_value={10:{'decision':'DENY'}}
        # First poll sees in-flight AUTH_EXEC pid, second poll sees it killed by Santa before stop_protected_apps runs.
        polls=[{10:'/Users/u/codex'}, {}]
        def fake_procs(_):
            res = polls.pop(0) if polls else {}
            order.append('poll:' + str(bool(res)))
            return res
        with patch('resident.protected_processes',side_effect=fake_procs), \
                patch('resident.stop_protected_apps',side_effect=lambda m:(order.append('stop') or {'stableZero':True})), \
                patch('resident.transition'):
            self.assertTrue(g.handle_locked_launch())
        self.assertEqual(order, ['poll:True', 'block', 'poll:False', 'stop'])
        g.trip.assert_not_called()
    def pending_probe_guard(self,started,submitted=None):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.state={'phase':'GUARDED'};g.proof_job=None;g.last_proof=100;g.warm_job=None;g.last_warm=100;g.last_security=100;g.last_inventory=100;g.last_probe=99;g.last_leak=100;g.leak_job=None
        job=Mock();job.done.return_value=False;g.ip_job=(job,{'submitted':submitted} if started is None else {'submitted':started,'started':started});g.check_structure=Mock();g.gate=Mock();g.pool=Mock()
        return g,job
    def test_stalled_probe_fails_closed_without_blocking_structure_checks(self):
        from resident import EXIT_PROBE_HUNG_AFTER
        g,job=self.pending_probe_guard(100-EXIT_PROBE_HUNG_AFTER-1)
        with tempfile.TemporaryDirectory() as d,patch('resident.RUN',Path(d)),patch('resident.continuous',return_value=100):
            with self.assertRaisesRegex(RuntimeError,'未返回'):g.tick()
        g.check_structure.assert_called_once();job.result.assert_not_called()
    def test_short_queue_wait_is_not_counted_but_a_stuck_worker_fails(self):
        from resident import EXIT_PROBE_HUNG_AFTER
        for waited,stuck in ((EXIT_PROBE_HUNG_AFTER-1,False),(EXIT_PROBE_HUNG_AFTER+1,True)):
            with self.subTest(waited=waited):
                g,job=self.pending_probe_guard(None,submitted=10_000-waited);g.gateway=Mock();g.gateway.resolve.needs_refresh.return_value=False
                with tempfile.TemporaryDirectory() as d,patch('resident.RUN',Path(d)),patch('resident.continuous',return_value=10_000),patch('resident.write_lease'):
                    if stuck:
                        with self.assertRaisesRegex(RuntimeError,'被未返回的上一轮占用'):g.tick()
                    else:g.tick()
                job.result.assert_not_called()
    def test_core_failure_is_seen_while_probe_is_still_pending(self):
        g,job=self.pending_probe_guard(99);g.check_structure.side_effect=RuntimeError('core failed')
        with tempfile.TemporaryDirectory() as d,patch('resident.RUN',Path(d)),patch('resident.continuous',return_value=100):
            with self.assertRaisesRegex(RuntimeError,'core failed'):g.tick()
        job.result.assert_not_called()
    def test_foreign_rules_refused(self):
        g=LaunchGate({});g.owned=lambda:[];g.exported=lambda:[{'rule_type':'TEAMID','identifier':'external'}]
        with self.assertRaises(RuntimeError):g.check_foreign()
    def test_block_precedes_gate_and_kill(self):
        order=[]
        with tempfile.TemporaryDirectory() as d,patch('resident.BASE',Path(d)),patch('resident.transition'),patch('resident.stop_protected_apps',side_effect=lambda m:(order.append('kill') or {'stableZero':True})):
            g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.state={};g.cooldown=Cooldown();g.frozen={};g.emit=Mock();g.fw=Mock();g.gate=Mock()
            g.fw.load.side_effect=lambda x:order.append('block');g.gate.block.side_effect=lambda:order.append('gate')
            g.trip('test');self.assertEqual(order,['block','gate','kill']);self.assertEqual(g.state['phase'],'COOLDOWN')
    def test_gate_failure_never_starts_countdown(self):
        with tempfile.TemporaryDirectory() as d,patch('resident.BASE',Path(d)),patch('resident.transition'),patch('resident.stop_protected_apps',return_value={'stableZero':True}):
            g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.state={};g.cooldown=Cooldown();g.emit=Mock();g.fw=Mock();g.gate=Mock();g.gate.block.side_effect=RuntimeError('ES down')
            g.trip('fault');self.assertIsNone(g.cooldown.deadline);self.assertEqual(g.state['phase'],'BLOCKED')
    def test_restore_never_releases_if_gate_missing(self):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.gatecheck=Mock(side_effect=RuntimeError('lost gate'));g.restore_chain=Mock()
        with self.assertRaises(RuntimeError):g.restore_ordinary()
        g.restore_chain.assert_not_called()
    def test_error_does_not_refresh_independent_lease(self):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.state={'phase':'ERROR'}
        with tempfile.TemporaryDirectory() as d,patch('resident.BASE',Path(d)),patch('resident.write_lease') as lease:g.tick();lease.assert_not_called()
    def test_error_keeps_block_and_drops_fence_marker_only_when_verified(self):
        with tempfile.TemporaryDirectory() as d:
            base=Path(d);(base/'armed').touch();marker=base/'fence-active'
            for healthy in (False,True):
                with self.subTest(healthy=healthy):
                    marker.touch()
                    g=make_resident(self);g.state={'phase':'ERROR'};g.last_structure=0.0;g.config_job=None
                    g.fw=Mock();g.fw.fence_marker=marker;g.fw.healthy.return_value=healthy
                    with patch('resident.BASE',base),patch('resident.write_lease') as lease,patch('resident.continuous',return_value=100.0):g.tick()
                    lease.assert_not_called()
                    if healthy:g.fw.load.assert_not_called();self.assertFalse(marker.exists())
                    else:g.fw.load.assert_called_once_with(BLOCK);self.assertTrue(marker.exists())
    def test_manual_pause_has_no_kill_or_cooldown(self):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.gate=Mock();g.thaw=Mock();g.cooldown=Cooldown(300);g.state={'phase':'GUARDED'}
        with tempfile.TemporaryDirectory() as d,patch('resident.BASE',Path(d)),patch('resident.RUN',Path(d)),patch('guard_service.Guard.pause') as base,patch('resident.stop_protected_apps') as kill:
            g.pause();kill.assert_not_called();base.assert_called_once();g.thaw.assert_called_once();self.assertIsNone(g.cooldown.deadline)
    def test_trip_recovers_from_inventory_drift_and_starts_cooldown(self):
        with tempfile.TemporaryDirectory() as d,patch('resident.BASE',Path(d)),patch('resident.transition'),patch('resident.stop_protected_apps',return_value={'stableZero':True}):
            g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.config_job=None;g.inventory_job=None;g.config_generation=0;g.state={};g.cooldown=Cooldown();g.frozen={};g.emit=Mock();g.fw=Mock();g.gate=Mock()
            g.gate.block.side_effect=LaunchGateInventoryDrift('Application effective execution decision is not BLOCK: changed')
            g.trip('update-drift')
            g.gate.prepare.assert_called_once()
            self.assertTrue(g.state['strictLaunchGateAvailable'])
            self.assertEqual(g.state['phase'], 'COOLDOWN')
            self.assertIsNotNone(g.cooldown.deadline)
            g.emit.assert_any_call('APP_UPDATED_ON_STOP_REPREPARED')
    def test_blocked_phase_never_enters_cooldown_without_deadline(self):
        g=make_resident(self);g.m={'apps':[]};g.state={'phase':'BLOCKED','strictLaunchGateAvailable':True};g.cooldown=Cooldown(None);g.last_security=0.0;g.config_job=None;g.fw=Mock();g.fw.healthy.return_value=True;g.gate=Mock();g.gate.confirm_denied_processes.return_value={123:{'decision':'DENY'}};g.gatecheck=Mock();g.emit=Mock()
        with patch('resident.AUTH_EXEC_SETTLE_SECONDS',0.0),patch('resident.protected_processes',return_value={123:'/Applications/X.app'}),patch('resident.stop_protected_apps',return_value={'stableZero':False}),patch('resident.continuous',return_value=100.0),patch('resident.write_lease'),patch('resident.transition'):
            g.tick()
        self.assertEqual(g.state['phase'],'BLOCKED')
        self.assertIsNone(g.cooldown.deadline)
    def test_align_saved_configuration_preserves_gate_heartbeat(self):
        g=make_resident(self)
        g.bundle={'manifest':{'apps':[],'originalConfig':'/tmp/a.yaml','originalHash':'h'},'overlay':{'rules':[]}}
        g.m=g.bundle['manifest']
        g.source_validation_cache=Mock()
        g.emit=Mock()
        with patch('resident.refresh_bundle',return_value=['apps']),patch('resident.atomic'),patch('resident.write_lease') as wl:
            g.align_saved_configuration()
            self.assertIs(g.gate.heartbeat, wl)
    def test_leak_probe_failure_populates_health_failed_checks(self):
        g=make_resident(self);g.health.begin()
        g._record_leak_probe_failure(RuntimeError('uid-dropped leak probe failed'))
        self.assertEqual(g.health.rows['tcp-leak']['status'],'failed')
        self.assertEqual(g.health.rows['dns-leak']['status'],'failed')
        self.assertEqual(g.health.rows['ipv6-leak']['status'],'failed')
        self.assertEqual(g.health.rows['dns-tcp-leak']['status'],'failed')
        self.assertIn('uid-dropped leak probe failed',g.health.rows['tcp-leak']['detail'])
    def test_arm_reprepares_if_app_updates_during_stop(self):
        with tempfile.TemporaryDirectory() as d:
            base=Path(d); (base/'manifest.json').write_text('{}'); (base/'sleep-ready').touch()
            g=make_resident(self)
            g.bundle={'sidecar':{}}
            g.m={'apps':[{'path':'/Applications/ChatGPT.app','name':'ChatGPT'}],'interface':'en0','tun':'utun4','expectedIP':'1.1.1.1'}
            g.state={'phase':'PAUSED'}; g.emit=Mock(); g.fw=Mock(); g.gate=Mock(); g.gate.inventory_drifted.return_value=True
            g.align_saved_configuration=Mock(); g.baseline_unchanged=Mock(); g.follow_current_interface=Mock()
            g._prepare_runtime_credentials=Mock(); g.start_sidecar_and_overlay=Mock(); g.check_structure=Mock()
            g._wait_inventory_settle=Mock(); g.verified_exit_samples=Mock(return_value=[{'service':'a','ip':'1.1.1.1','code':0}])
            g._run_leak_probes=Mock(); g._run_chrome_self_check=Mock(); g.check_power_interlock=Mock()
            with patch('resident.BASE',base),patch('resident.RUN',base),patch('resident.physical_network',return_value={'interface':'en0'}), \
                    patch('resident.api',return_value={'tun':{'enable':True,'device':'utun4'}}), \
                    patch('resident.fence_rules',return_value='f'),patch('resident.stop_protected_apps',return_value={'stableZero':True}), \
                    patch('resident.close_protected_connections',return_value=[]), \
                    patch('resident.close_unrouted_service_connections',return_value=[]), \
                    patch('resident.transition'),patch('resident.write_lease'):
                g._arm()
            self.assertEqual(g.gate.prepare.call_count, 2)
            g._wait_inventory_settle.assert_called_once()
            g.emit.assert_any_call('APP_UPDATED_ON_STOP_REPREPARED')
            self.assertEqual(g.health.rows['integrity']['status'], 'passed')
    def test_pause_interrupts_in_flight_arm_and_cleans_up_without_tripping(self):
        with tempfile.TemporaryDirectory() as d:
            base=Path(d); (base/'manifest.json').write_text('{}'); (base/'sleep-ready').touch()
            g=make_resident(self)
            g.bundle={'sidecar':{}}
            g.m={'apps':[{'path':'/Applications/ChatGPT.app','name':'ChatGPT'}],'interface':'en0','tun':'utun4','expectedIP':'1.1.1.1'}
            g.state={'phase':'PAUSED'}; g.emit=Mock(); g.fw=Mock(); g.gate=Mock(); g.gate.inventory_drifted.return_value=False
            g.align_saved_configuration=Mock(); g.baseline_unchanged=Mock(); g.follow_current_interface=Mock()
            g._prepare_runtime_credentials=Mock(); g.start_sidecar_and_overlay=Mock(); g.check_structure=Mock()
            g.check_power_interlock=Mock(); g.trip=Mock(); g.pause=Mock()
            def trigger_pause_mid_arm(*a, **k):
                g._pause_requested.set()
                return {'stableZero': True}
            with patch('resident.BASE',base),patch('resident.RUN',base),patch('resident.physical_network',return_value={'interface':'en0'}), \
                    patch('resident.api',return_value={'tun':{'enable':True,'device':'utun4'}}), \
                    patch('resident.stop_protected_apps',side_effect=trigger_pause_mid_arm), \
                    patch('resident.write_lease'):
                g._arm()
            g.trip.assert_not_called()
            g.pause.assert_called_once()
            g.emit.assert_any_call('ARM_CANCELLED_BY_PAUSE')
    def test_resident_pause_keeps_apps_locked_if_pf_restore_fails(self):
        g=make_resident(self); g.m={}; g.gate=Mock(); g.thaw=Mock(); g.cooldown=Cooldown(300); g.state={'phase':'GUARDED'}
        with tempfile.TemporaryDirectory() as d,patch('resident.BASE',Path(d)),patch('resident.RUN',Path(d)), \
                patch('guard_service.Guard.pause',side_effect=RuntimeError('core refused restore')):
            with self.assertRaisesRegex(RuntimeError, 'core refused restore'):
                g.pause()
        g.gate.release.assert_not_called()
        g.thaw.assert_not_called()
    def test_check_start_readiness_blocks_when_tailscale_hijacks_system_dns(self):
        with tempfile.TemporaryDirectory() as d:
            cfg = Path(d) / 'clash.yaml'
            cfg.write_text('proxies: []\nrules: []\n')
            import hashlib
            g = make_resident(self)
            g.m = {'originalConfig': str(cfg), 'originalHash': hashlib.sha256(cfg.read_bytes()).hexdigest(), 'tun': 'utun1024', 'apps': []}
            g.state = {'phase': 'PAUSED'}
            g.learner = None
            g.baseline_unchanged = Mock()
            with patch('resident.system_dns_no_third_party_vpn', side_effect=ValueError('系统 DNS 正被 Tailscale 接管（100.100.100.100）')):
                g.check_start_readiness()
            self.assertIn('Tailscale', g.state['startBlocked'])
if __name__=='__main__':unittest.main()
