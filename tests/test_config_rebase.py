"""Before a start (paused, at the start, upgrade review) the saved configuration follows
the current Clash config while the selected nodes are unchanged. While protecting, the main config
of this start stays pinned and any change is a fault. Per-start credentials never reach the file."""
import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import configuration as c
from health import Health
from resident import Resident
from support import make_resident

APP = {'path': '/Applications/Business.app', 'name': 'Business', 'kind': 'app', 'bundleID': 'b', 'teamID': 'T',
       'executable': '/Applications/Business.app/Contents/MacOS/Business'}


def node(name):
    return {'name': name, 'type': 'ss', 'server': '1.1.1.1', 'port': 443, 'cipher': 'aes-128-gcm', 'password': 'private'}


class RebaseFixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'clash-verge.yaml'
        self.config = {'proxies': [node('Front'), node('Exit')], 'proxy-groups': [], 'rules': ['MATCH,Exit']}
        self.write()
        m = {'originalConfig': str(self.path), 'uid': 501, 'sidecarPort': 50001, 'gatewayPort': 50002, 'apps': []}
        source = c.read_source(m)
        byname = {n['name']: n for n in source['nodes']}
        self.bundle = c.build_bundle(m, source, byname['Front'], byname['Exit'], [APP], '1.1.1.1', '8.8.8.8',
                                     {'tun': {'enable': True, 'device': 'utun9'}}, 'en0')
        self.bundle['manifest']['expectedIP'] = '24.249.30.21'
        self.patches = [patch('configuration.inspect_app', return_value=APP), patch('configuration.inventory', return_value=[])]
        for p in self.patches:
            p.start()
            self.addCleanup(p.stop)

    def write(self):
        self.path.write_text(json.dumps(self.config))


class RefreshBundleTests(RebaseFixture):
    def test_saved_bundle_that_is_current_changes_nothing(self):
        self.assertEqual(c.refresh_bundle(self.bundle), [])

    def test_changed_rules_and_groups_are_followed_with_the_same_nodes(self):
        before = copy.deepcopy(self.bundle['manifest'])
        self.config['rules'].insert(0, 'DOMAIN-SUFFIX,example.cn,DIRECT')
        self.config['proxy-groups'].append({'name': 'New', 'type': 'select', 'proxies': ['Exit']})
        self.write()
        self.assertEqual(c.refresh_bundle(self.bundle), ['baseline'])
        m, overlay = self.bundle['manifest'], self.bundle['overlay']
        top = c.priority_rule_lines(m)
        self.assertEqual(overlay['rules'], top + self.config['rules'])
        self.assertIn('New', [g['name'] for g in overlay['proxy-groups']])
        self.assertEqual(m['originalHash'], c.read_yaml(self.path)[1])
        self.assertEqual(m['sourceHashes'][str(self.path)], m['originalHash'])
        for key in ('expectedIP', 'frontNodeID', 'landingNodeID', 'frontIP', 'landingIP', 'expectedChain'):
            self.assertEqual(m[key], before[key])
        self.assertEqual(c.refresh_bundle(self.bundle), [])

    def test_changed_selected_node_still_needs_a_new_check(self):
        self.config['proxies'][1]['password'] = 'rotated'
        self.write()
        before = copy.deepcopy(self.bundle)
        with self.assertRaisesRegex(ValueError, '所选'):
            c.refresh_bundle(self.bundle)
        self.assertEqual(self.bundle, before)

    def test_removed_selected_node_still_needs_a_new_check(self):
        self.config['proxies'] = [node('Front')]
        self.write()
        with self.assertRaisesRegex(ValueError, '所选'):
            c.refresh_bundle(self.bundle)


class ArmPersistenceTests(RebaseFixture):
    class Stop(Exception):
        pass

    def test_rebased_bundle_is_saved_without_this_starts_credentials(self):
        self.config['rules'].insert(0, 'DOMAIN-SUFFIX,example.cn,DIRECT')
        self.write()
        r = make_resident(self)
        r.bundle = self.bundle
        r.m = self.bundle['manifest']
        r.state = {'phase': 'PAUSED'}
        r.config_job = None
        r.config_generation = 0
        r.health = Health()
        r.gate = Mock()
        r.emit = Mock()
        r.tick_failure = Mock()
        r.baseline_unchanged = Mock()
        r.follow_current_interface = Mock()
        saved = []
        with patch('resident.atomic', side_effect=lambda path, value: saved.append(copy.deepcopy(value))), \
                patch('resident.LaunchGate'), patch('resident.validate_daily_apps'), \
                patch('resident.ProcessWatch', side_effect=self.Stop), self.assertRaises(self.Stop):
            r._arm()
        self.assertEqual(len(saved), 1)
        self.assertIn('DOMAIN-SUFFIX,example.cn,DIRECT', saved[0]['overlay']['rules'])
        self.assertNotIn('authentication', saved[0]['sidecar'])
        fixed = next(p for p in saved[0]['overlay']['proxies'] if p['name'] == 'GUARD_FIXED_V4')
        self.assertNotIn('password', fixed)
        live = next(p for p in r.bundle['overlay']['proxies'] if p['name'] == 'GUARD_FIXED_V4')
        self.assertEqual(live['password'], r.core_auth.split(':', 1)[1])
        r.emit.assert_any_call('CONFIGURATION_REBASED', rules=len(r.bundle['overlay']['rules']))


class StrictWhileProtectingTests(RebaseFixture):
    def test_rule_change_with_the_same_nodes_is_still_a_fault_while_protecting(self):
        r = make_resident(self)
        r.m = self.bundle['manifest']
        r.state = {}
        r.baseline_unchanged()
        self.config['rules'].insert(0, 'DOMAIN-SUFFIX,example.cn,DIRECT')
        self.write()
        with self.assertRaisesRegex(ValueError, '主配置或规则已变化'):
            r.baseline_unchanged()


class PausedReadinessTests(RebaseFixture):
    def paused(self):
        r = make_resident(self)
        r.bundle = self.bundle
        r.m = self.bundle['manifest']
        r.state = {'phase': 'PAUSED'}
        r.emit = Mock()
        return r

    def check(self, r):
        saved = []
        with patch('resident.atomic', side_effect=lambda path, value: saved.append(copy.deepcopy(value))), patch('resident.LaunchGate'), patch('resident.system_dns_no_third_party_vpn'):
            r.check_start_readiness()
        return saved

    def test_rule_change_is_aligned_ahead_of_the_start(self):
        r = self.paused()
        self.config['rules'].insert(0, 'DOMAIN-SUFFIX,example.cn,DIRECT')
        self.write()
        saved = self.check(r)
        self.assertIsNone(r.state['startBlocked'])
        self.assertEqual(len(saved), 1)
        self.assertEqual(r.m['originalHash'], c.read_yaml(self.path)[1])
        self.assertIn('DOMAIN-SUFFIX,example.cn,DIRECT', r.bundle['overlay']['rules'])
        r.emit.assert_any_call('CONFIGURATION_REBASED', rules=len(r.bundle['overlay']['rules']))
        self.assertEqual(self.check(r), [])

    def test_changed_node_is_reported_before_the_start(self):
        r = self.paused()
        self.config['proxies'][0]['password'] = 'rotated'
        self.write()
        self.assertEqual(self.check(r), [])
        self.assertIn('所选前置或落地节点已变化', r.state['startBlocked'])
        self.config['proxies'][0]['password'] = 'private'
        self.write()
        self.check(r)
        self.assertIsNone(r.state['startBlocked'])

    def test_paused_tick_checks_readiness_every_few_seconds(self):
        r = self.paused()
        r.check_start_readiness = Mock()
        r.config_job = None
        for now in (0.0, 1.0, 4.9, 5.0, 6.0):
            with patch('resident.continuous', return_value=now):
                r.tick()
        self.assertEqual(r.check_start_readiness.call_count, 2)


class UpgradeReviewTests(RebaseFixture):
    def test_rule_change_passes_and_node_change_asks_for_a_new_check(self):
        sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'scripts'))
        import upgrade_resident
        m = self.bundle['manifest']
        self.config['rules'].insert(0, 'DOMAIN-SUFFIX,example.cn,DIRECT')
        self.write()
        self.assertTrue(upgrade_resident.review_paused_sources(m)['valid'])
        self.config['proxies'][1]['password'] = 'rotated'
        self.write()
        self.assertFalse(upgrade_resident.review_paused_sources(m)['valid'])


class ArmOrderTests(RebaseFixture):
    def test_changed_node_fails_the_start_on_the_configuration_check(self):
        self.config['proxies'][1]['password'] = 'rotated'
        self.write()
        r = make_resident(self)
        r.bundle = self.bundle
        r.m = self.bundle['manifest']
        r.state = {'phase': 'PAUSED'}
        r.config_job = None
        r.config_generation = 0
        r.health = Health()
        r.gate = Mock()
        r.emit = Mock()
        with patch('resident.atomic') as write, self.assertRaisesRegex(Exception, '所选前置或落地节点已变化'):
            r._arm()
        write.assert_not_called()
        self.assertEqual(r.health.rows['configuration']['status'], 'failed')


if __name__ == '__main__':
    unittest.main()
