"""Memoised path matching stays correct; builds pick the stable signing identity when present."""
import unittest
from unittest.mock import Mock, patch

import protected_apps as pa

APP = '/Applications/X.app'
M = {'user': 'u', 'home': '/Users/u', 'apps': [{'path': APP, 'name': 'X', 'bundleID': 'com.x', 'teamID': 'TEAM123456', 'matchPrefix': APP + '/Contents/'}]}


class MatcherTests(unittest.TestCase):
    def setUp(self):
        pa._MATCHERS.clear()

    def test_results_match_and_are_memoised(self):
        with patch('protected_apps.matches', wraps=pa.matches) as spy:
            self.assertEqual(pa.owning_app(APP + '/Contents/MacOS/X', M), APP)
            self.assertIsNone(pa.owning_app('/usr/bin/git', M))
            calls = spy.call_count
            self.assertEqual(pa.owning_app(APP + '/Contents/MacOS/X', M), APP)
            self.assertIsNone(pa.owning_app('/usr/bin/git', M))
            self.assertEqual(spy.call_count, calls)

    def test_paths_in_data_roots_are_rechecked_every_time(self):
        helper = '/Users/u/Library/Application Support/X/helper'
        with patch('protected_apps._cached_codesign_identity', side_effect=[('TEAM123456', 'com.x.helper'), ('OTHERTEAM1', 'evil')]):
            self.assertEqual(pa.owning_app(helper, M), APP)
            self.assertIsNone(pa.owning_app(helper, M))  # binary replaced: signature no longer matches

    def test_new_app_list_gets_a_new_matcher(self):
        self.assertIsNone(pa.owning_app('/Applications/Y.app/Contents/MacOS/Y', M))
        m2 = {**M, 'apps': M['apps'] + [{'path': '/Applications/Y.app', 'name': 'Y', 'matchPrefix': '/Applications/Y.app/Contents/'}]}
        self.assertEqual(pa.owning_app('/Applications/Y.app/Contents/MacOS/Y', m2), '/Applications/Y.app')

    def test_legacy_manifest_without_apps_protects_chrome(self):
        self.assertEqual(pa.owning_app(pa.CHROME + 'MacOS/Google Chrome', {}), pa.CHROME)
        self.assertIsNone(pa.owning_app('/usr/bin/git', {}))


class SigningIdentityTests(unittest.TestCase):
    def test_stable_identity_used_when_present_else_adhoc(self):
        import build

        present = '  1) 3A2455E9 "RouteGuard Local Signing" (CSSMERR_TP_NOT_TRUSTED)\n     0 valid identities found\n'
        with patch('build.subprocess.run', return_value=Mock(stdout=present)):
            self.assertEqual(build.default_sign_identity(), 'RouteGuard Local Signing')
        with patch('build.subprocess.run', return_value=Mock(stdout='     0 valid identities found\n')):
            self.assertEqual(build.default_sign_identity(), '-')

    def test_installer_never_resigns_ad_hoc(self):
        from pathlib import Path

        script = (Path(__file__).resolve().parent.parent / 'scripts' / 'install.command').read_text()
        self.assertNotIn("'--sign', '-'", script)
        self.assertIn("'--verify', '--deep', '--strict'", script)


if __name__ == '__main__':
    unittest.main()
