"""Automatic service-domain discovery and delegate-flow enforcement (all simulated)."""
import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import configuration as c
import delegates
import test_configuration as fixtures
from domain_learning import RETENTION_SECONDS, DomainLearner
from protected_apps import priority_rule_lines, service_domains
from support import make_resident

APP = '/Applications/X.app'
M = {'user': 'u', 'home': '/Users/u', 'apps': [{'path': APP, 'name': 'X', 'matchPrefix': APP + '/Contents/'}]}
WEBKIT = '/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking'


def conn(host, path='', port='5000', chains=('DIRECT',)):
    return {'metadata': {'host': host, 'processPath': path, 'sourceIP': '198.18.0.1', 'sourcePort': port}, 'chains': list(chains)}


class DelegateTests(unittest.TestCase):
    def test_only_system_components_responsible_to_a_protected_app_are_delegates(self):
        procs = {10: APP + '/Contents/MacOS/X', 20: WEBKIT, 30: WEBKIT, 40: '/usr/bin/git', 50: '/Applications/Other.app/Contents/MacOS/O'}
        responsible = {20: 10, 30: 50, 40: 10}
        with patch('delegates.responsible_pid', side_effect=lambda pid: responsible.get(pid, pid)):
            self.assertEqual(delegates.delegate_processes(M, procs), {20: APP})

    def test_no_running_protected_app_means_no_lookups(self):
        with patch('delegates.responsible_pid') as lookup:
            self.assertEqual(delegates.delegate_processes(M, {20: WEBKIT}), {})
        lookup.assert_not_called()

    def test_missing_system_attribution_fails_loudly(self):
        with patch('delegates._responsible', None), self.assertRaisesRegex(RuntimeError, '责任进程'):
            delegates.responsible_pid(1)

    def test_lsof_sockets_map_to_owner(self):
        out = 'p20\nf73\nn198.18.0.1:59096->198.18.0.32:443\nf74\nn*:5353\np21\nf3\nn[fe80::1]:123\n'
        with patch('delegates.cmd', return_value=Mock(stdout=out)):
            owners = delegates.socket_owners({20: APP, 21: '/Applications/Y.app'})
        self.assertEqual(owners[('198.18.0.1', '59096')], APP)
        self.assertEqual(owners[('*', '5353')], APP)
        self.assertEqual(owners[('fe80::1', '123')], '/Applications/Y.app')

    def test_lsof_timeout_retries_once_with_longer_budget(self):
        import subprocess
        out = 'p20\nf73\nn198.18.0.1:59096->198.18.0.32:443\n'
        calls = []

        def fake_cmd(args, timeout=5, check=False):
            calls.append(timeout)
            if len(calls) == 1:
                raise subprocess.TimeoutExpired(args, timeout)
            return Mock(stdout=out)

        with patch('delegates.cmd', side_effect=fake_cmd):
            owners = delegates.socket_owners({20: APP})
        self.assertEqual(calls, [3, 5])
        self.assertLess(sum(calls), 12)
        self.assertEqual(owners[('198.18.0.1', '59096')], APP)


class LearnerTests(unittest.TestCase):
    def learner(self, d):
        return DomainLearner(Path(d) / 'learned.json')

    def test_exclusive_hosts_apply_and_shared_hosts_never_do(self):
        with tempfile.TemporaryDirectory() as d:
            l = self.learner(d)
            sockets = {
                ('198.18.0.1', '7'): APP,
                ('198.18.0.1', '8'): APP,
                ('198.18.0.1', '9'): APP,
                ('198.18.0.1', '10'): APP,
            }
            l.observe([
                conn('chatgpt.com', APP + '/Contents/MacOS/X'),     # app own process: already routed by path, never learned
                conn('auth.openai.com', WEBKIT, port='7'),          # delegate flow, attributed by socket
                conn('www.google.com', WEBKIT, port='8'),           # shared with Chrome
                conn('www.google.com', '/Applications/Chrome.app/Contents/MacOS/Chrome'),
                conn('google.com', WEBKIT, port='9'),               # would cover www.google.com: shared
                conn('198.18.0.40', WEBKIT, port='10'),             # not a hostname
            ], M, sockets)
            self.assertEqual(set(l.exclusive(APP)), {'auth.openai.com'})
            self.assertEqual(DomainLearner(Path(d) / 'learned.json').exclusive(APP), l.exclusive(APP))

    def test_v1_to_v2_migration_purges_polluted_app_domains_and_keeps_shared(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'learned.json'
            now = time.time()
            p.write_text(json.dumps({
                'apps': {APP: {'pass.jd.com': now, 'auth.openai.com': now}},
                'shared': {'www.google.com': now},
            }))
            l = DomainLearner(p)
            self.assertEqual(l.exclusive(APP), [])
            self.assertIn('www.google.com', l.shared)
            saved = json.loads(p.read_text())
            self.assertEqual(saved['version'], 2)
            self.assertEqual(saved['apps'], {})

    def test_remove_and_clear_dismiss_learned_domains(self):
        with tempfile.TemporaryDirectory() as d:
            l = self.learner(d)
            l.record(APP, 'auth.openai.com')
            l.record(APP, 'login.example.com')
            self.assertEqual(set(l.exclusive(APP)), {'auth.openai.com', 'login.example.com'})
            self.assertTrue(l.remove(APP, 'auth.openai.com'))
            self.assertEqual(l.exclusive(APP), ['login.example.com'])
            # Dismissed host is not re-learned on subsequent observation
            l.record(APP, 'auth.openai.com')
            self.assertEqual(l.exclusive(APP), ['login.example.com'])
            # Clear removes remaining entries for app
            l.clear(APP)
            self.assertEqual(l.exclusive(APP), [])

    def test_cached_classification_follows_new_observations(self):
        with tempfile.TemporaryDirectory() as d:
            l = self.learner(d)
            l.record(APP, 'api.example.com')
            self.assertEqual(l.exclusive(APP), ['api.example.com'])
            l.record(None, 'cdn.api.example.com')  # a rule on api.example.com would now capture it
            self.assertEqual(l.exclusive(APP), [])

    def test_concurrent_saves_do_not_collide(self):
        import threading
        with tempfile.TemporaryDirectory() as d:
            l = self.learner(d)
            for i in range(200):
                l.record(APP, f'h{i}.example.com')
            errors = []
            def saver():
                for _ in range(100):
                    try:
                        l.save()
                    except Exception as error:  # collected for the assertion below
                        errors.append(error)
            threads = [threading.Thread(target=saver) for _ in range(2)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(errors, [])

    def test_old_observations_expire(self):
        with tempfile.TemporaryDirectory() as d:
            l = self.learner(d)
            now = time.time()
            l.record(APP, 'old.example.com', now - RETENTION_SECONDS - 1)
            l.observe([conn('new.example.com', WEBKIT, port='5000')], M, {('198.18.0.1', '5000'): APP}, now)
            self.assertEqual(l.exclusive(APP), ['new.example.com'])

    def test_damaged_file_is_reported_not_hidden(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'learned.json').write_text('{broken')
            l = self.learner(d)
            self.assertIn('无法读取', l.load_error)
            self.assertEqual(l.exclusive(APP), [])


class RuleSourceTests(unittest.TestCase):
    def test_declared_and_learned_domains_both_become_rules(self):
        m = {'apps': [{**M['apps'][0], 'declaredDomains': ['chatgpt.com'], 'learnedDomains': ['chatgpt.com', 'auth.openai.com']}]}
        self.assertEqual(service_domains(m), ['chatgpt.com', 'auth.openai.com'])
        self.assertIn('DOMAIN-SUFFIX,auth.openai.com,GUARD_FIXED_V4', priority_rule_lines(m))

    def test_activation_refresh_applies_learned_and_declared_domains(self):
        f = fixtures.ConfigurationTests()
        app = {**M['apps'][0], 'kind': 'app', 'bundleID': 'b', 'teamID': 'T', 'executable': APP + '/Contents/MacOS/X'}
        bundle = c.build_bundle(f.manifest(), f.source(), f.node('Front'), f.node('Exit'), [app], '1.1.1.1', '8.8.8.8', {'tun': {'enable': True, 'device': 'utun9'}}, 'en0')
        bundle['manifest'].update(originalConfig='/c.yaml', originalHash='h')
        fresh = {**app, 'declaredDomains': ['chatgpt.com']}
        with patch('configuration.inspect_app', return_value=fresh), patch('configuration.read_yaml', return_value=(f.source()['original'], 'h')), patch(
            'configuration.inventory', return_value=[]
        ):
            self.assertTrue(c.refresh_bundle(bundle, {APP: ['auth.openai.com']}))
            self.assertFalse(c.refresh_bundle(bundle, {APP: ['auth.openai.com']}))
        saved = bundle['manifest']['apps'][0]
        self.assertEqual((saved['declaredDomains'], saved['learnedDomains']), (['chatgpt.com'], ['auth.openai.com']))
        self.assertEqual(bundle['overlay']['rules'][: len(priority_rule_lines(bundle['manifest']))], priority_rule_lines(bundle['manifest']))

    def test_domain_only_refresh_skips_expensive_binary_inventory(self):
        f = fixtures.ConfigurationTests()
        app = {**M['apps'][0], 'kind': 'app', 'bundleID': 'b', 'teamID': 'T', 'executable': APP + '/Contents/MacOS/X'}
        bundle = c.build_bundle(f.manifest(), f.source(), f.node('Front'), f.node('Exit'), [app], '1.1.1.1', '8.8.8.8', {'tun': {'enable': True, 'device': 'utun9'}}, 'en0')
        bundle['manifest'].update(originalConfig='/c.yaml', originalHash='h')
        with patch('configuration.inspect_app', return_value=app), patch('configuration.read_yaml', return_value=(f.source()['original'], 'h')), patch(
            'configuration.inventory', side_effect=AssertionError('domain-only refresh must not re-hash binaries')
        ):
            self.assertTrue(c.refresh_bundle(bundle, {APP: ['auth.openai.com']}))
        self.assertEqual(bundle['manifest']['apps'][0]['learnedDomains'], ['auth.openai.com'])


class DelegateEnforcementTests(unittest.TestCase):
    def guard(self, conns, sockets):
        from guard_service import Guard

        g = make_resident(self)
        g.m = {**M, 'tun': 'utun9', 'expectedIP': '1.1.1.1'}
        g.fw = Mock()
        g.core = Mock()
        g.core.poll.return_value = None
        g.power_watch = Mock()
        g.baseline_unchanged = Mock()
        g.observed_delegate_host = Mock()
        from protected_apps import priority_rule_api

        rules = [{'type': t, 'payload': p, 'proxy': x} for t, p, x in priority_rule_api(g.m)]
        api = lambda m, path, *a, **k: {'/rules': {'rules': rules}, '/configs': {'tun': {'enable': True, 'device': 'utun9'}}, '/proxies': {'proxies': {'GUARD_EXIT': {'dialer-proxy': 'GUARD_FRONT'}}}}[path]
        self.patches = [
            patch('guard_service.api', side_effect=api), patch('guard_service.connections', return_value=conns),
            patch('guard_service.transition'), patch('guard_service.fence_rules', return_value='f'),
            patch('guard_service.cmd', return_value=Mock(returncode=0, stdout='interface: utun9 \n')),
            patch('delegates.delegate_sockets', return_value=sockets),
        ]
        return g

    def run_check(self, g):
        for p in self.patches:
            p.start()
        try:
            from guard_service import Guard

            return Guard.check_structure(g)
        finally:
            for p in self.patches:
                p.stop()

    def test_delegate_flow_off_fixed_path_trips_and_is_learned(self):
        g = self.guard([conn('auth.openai.com', WEBKIT, port='7')], {('198.18.0.1', '7'): APP})
        with self.assertRaisesRegex(RuntimeError, 'com.apple.WebKit.Networking 连接 auth.openai.com 未走固定链路'):
            self.run_check(g)
        g.observed_delegate_host.assert_called_once_with(APP, 'auth.openai.com')

    def test_delegate_flow_on_fixed_path_passes(self):
        g = self.guard([conn('auth.openai.com', WEBKIT, port='7', chains=('GUARD_FIXED_V4', 'GUARD_EXIT'))], {('198.18.0.1', '7'): APP})
        self.run_check(g)
        g.observed_delegate_host.assert_not_called()

    def test_other_apps_using_the_same_system_component_are_untouched(self):
        g = self.guard([conn('www.apple.com', WEBKIT, port='9')], {('198.18.0.1', '7'): APP})
        self.run_check(g)


class LearningScheduleTests(unittest.TestCase):
    def resident(self, phase):
        from resident import Resident

        r = make_resident(self)
        r.state = {'phase': phase}
        r.m = M
        r.learner = Mock()
        r.learn_job = None
        r.last_learn = 0.0
        r.pool = Mock()
        return r

    def test_learning_runs_while_paused_or_guarded_only(self):
        for phase, expected in (('PAUSED', True), ('GUARDED', True), ('BLOCKED', False), ('ORDINARY_LOCKED', False)):
            with self.subTest(phase=phase):
                r = self.resident(phase)
                with patch('resident.continuous', return_value=100.0):
                    r.poll_domain_learning()
                self.assertEqual(r.pool.submit.called, expected)

    def test_learning_failure_is_reported_and_cleared(self):
        r = self.resident('PAUSED')
        job = Mock()
        job.done.return_value = True
        job.exception.return_value = OSError('controller unavailable')
        r.learn_job = job
        with patch('resident.continuous', return_value=1.0):
            r.poll_domain_learning()
        self.assertIn('controller unavailable', r.state['learningError'])
        job.exception.return_value = None
        r.learn_job = job
        with patch('resident.continuous', return_value=2.0):
            r.poll_domain_learning()
        self.assertNotIn('learningError', r.state)

    def test_domain_remove_and_clear_ipc_require_paused(self):
        r = make_resident(self)
        r.m = M
        r.state = {'phase': 'PAUSED'}
        r.learner.record(APP, 'auth.openai.com')
        r.learner.record(APP, 'login.example.com')
        r.align_saved_configuration = Mock()
        r.emit = Mock()
        r.action({'action': 'domain-remove', 'app': APP, 'host': 'auth.openai.com'})
        self.assertEqual(r.learner.exclusive(APP), ['login.example.com'])
        r.align_saved_configuration.assert_called_once()
        r.action({'action': 'domain-clear', 'app': APP})
        self.assertEqual(r.learner.exclusive(APP), [])
        r.state['phase'] = 'GUARDED'
        with self.assertRaisesRegex(RuntimeError, '暂停'):
            r.action({'action': 'domain-clear', 'app': APP})



class DeploymentListTests(unittest.TestCase):
    def test_every_daemon_module_is_deployed(self):
        import build

        daemon = Path(__file__).resolve().parent.parent / 'daemon'
        # preflight.py runs as the user from the source tree or the app bundle, never in the root daemon.
        self.assertEqual({p.name for p in daemon.glob('*.py')} - {'preflight.py'}, set(build.PRODUCTION_MODULES))
        self.assertNotIn('preflight.py', build.PRODUCTION_MODULES)


if __name__ == '__main__':
    unittest.main()
