import copy
import inspect
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import configuration
import resident
from guardlib import NetworkNotReady, fence_rules
from resident import Resident
from support import make_resident

BUNDLE = {'manifest': {'interface': 'en0', 'frontIP': '1.1.1.1', 'frontPort': 443, 'tun': 'utun1024'},
          'sidecar': {'interface-name': 'en0', 'mixed-port': 50001}}


def resident_with(test, bundle):
    r = make_resident(test)
    r.bundle = bundle
    r.m = bundle['manifest'] if bundle else {'interface': 'en0'}
    r.state = {'phase': 'SLEEP_HOLD', 'holdKind': 'network', 'reason': '物理网络变化，网络就绪后自动复检'}
    r.emit = Mock()
    return r


class FollowInterfaceTests(unittest.TestCase):
    def test_saved_configuration_moves_to_the_new_interface(self):
        bundle = copy.deepcopy(BUNDLE)
        self.assertTrue(configuration.follow_interface(bundle, 'en7'))
        self.assertEqual((bundle['manifest']['interface'], bundle['sidecar']['interface-name']), ('en7', 'en7'))
        self.assertFalse(configuration.follow_interface(bundle, 'en7'))
        for bad in ('utun1024', '', 'en0; pass all', None):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                configuration.follow_interface(bundle, bad)

    def test_start_follows_and_saves_the_current_interface(self):
        with tempfile.TemporaryDirectory() as folder:
            r = resident_with(self, copy.deepcopy(BUNDLE))
            with patch.object(resident, 'BASE', Path(folder)), patch.object(resident, 'active_physical_interface', return_value='en7'):
                r.follow_current_interface()
            saved = json.loads((Path(folder) / 'configuration.json').read_text())
            self.assertEqual((saved['manifest']['interface'], saved['sidecar']['interface-name'], r.m['interface']), ('en7', 'en7', 'en7'))
            r.emit.assert_called_once_with('INTERFACE_FOLLOWED', previous='en0', interface='en7')
            # The fence is built for the new interface and still blocks every other one.
            rules = fence_rules(r.m)
            self.assertIn('pass out quick on en7 ', rules)
            self.assertNotIn('en0', rules)
            self.assertTrue(rules.rstrip().endswith('block drop quick on ! lo0 all label "GUARD_BLOCK"'))

    def test_start_keeps_the_saved_interface_without_a_physical_one(self):
        for current in ('', 'utun1024', 'en0'):
            with self.subTest(current=current), tempfile.TemporaryDirectory() as folder:
                r = resident_with(self, copy.deepcopy(BUNDLE))
                with patch.object(resident, 'BASE', Path(folder)), patch.object(resident, 'active_physical_interface', return_value=current):
                    r.follow_current_interface()
                self.assertEqual(r.m['interface'], 'en0')
                self.assertFalse((Path(folder) / 'configuration.json').exists())
                r.emit.assert_not_called()

    def test_follow_runs_before_the_network_check_on_start(self):
        source = inspect.getsource(Resident._arm)
        self.assertLess(source.index('self.follow_current_interface()'), source.index("self.checked('network'"))

    def test_waiting_on_a_departed_interface_says_what_to_do_once(self):
        r = resident_with(self, copy.deepcopy(BUNDLE))
        with patch.object(resident, 'physical_network', side_effect=NetworkNotReady('物理接口默认路由尚未就绪')), \
                patch.object(resident, 'active_physical_interface', return_value='en7'):
            self.assertFalse(r.hold_ready())
            self.assertFalse(r.hold_ready())
        self.assertEqual(r.state['reason'], '网卡已从 en0 变为 en7，请暂停后重新启用')
        self.assertEqual(r.state['phase'], 'SLEEP_HOLD')
        self.assertEqual(r.m['interface'], 'en0')
        r.emit.assert_called_once_with('INTERFACE_MOVED', saved='en0', current='en7')

    def test_same_interface_not_ready_keeps_waiting_quietly(self):
        for current in ('en0', '', 'utun1024'):
            with self.subTest(current=current):
                r = resident_with(self, copy.deepcopy(BUNDLE))
                with patch.object(resident, 'physical_network', side_effect=NetworkNotReady('x')), \
                        patch.object(resident, 'active_physical_interface', return_value=current):
                    self.assertFalse(r.hold_ready())
                self.assertEqual(r.state['reason'], '物理网络变化，网络就绪后自动复检')
                r.emit.assert_not_called()


if __name__ == '__main__':
    unittest.main()
