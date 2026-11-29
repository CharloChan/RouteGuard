import os
import stat
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import chrome_probe
import configuration
import guardlib
import ipv4_gateway
import leak_checks
import protected_apps
from resident import Resident
from support import make_resident


class NetworkGeneralizationTests(unittest.TestCase):
    def test_static_ip_without_dhcp_server_is_supported_and_healthy(self):
        with patch(
            'guardlib.cmd',
            side_effect=[
                Mock(stdout='192.168.10.50\n'),
                Mock(stdout=''),  # ipconfig subnet_mask empty on manual static IP
                Mock(stdout='\tinet 192.168.10.50 netmask 0xffffff00 broadcast 192.168.10.255\n'),
                Mock(stdout=''),  # ipconfig server_identifier empty on manual static IP
            ],
        ):
            policy = guardlib.current_dhcp('en0')
        self.assertEqual(policy, {'interface': 'en0', 'server': None, 'network': '192.168.10.0/24'})
        self.assertEqual(guardlib.dhcp_rules(policy), '')

    def test_cgnat_hotspot_subnet_dhcp_rules_are_accepted(self):
        policy = {'interface': 'en0', 'server': '100.64.1.1', 'network': '100.64.1.0/24'}
        rules = guardlib.dhcp_rules(policy)
        self.assertIn('port 68 to 100.64.1.1 port 67', rules)
        self.assertIn('100.64.0.0/10', rules)

    def test_active_physical_interface_prefers_nwi_over_tun_default_route(self):
        nwi = """Network information
IPv4 network interface information
     en7 : flags      : 0x5 (IPv4,DNS)
           address    : 192.168.1.25
           reach      : 0x00000002 (Reachable)
IPv6 network interface information
No IPv6 states found
"""
        with patch('guardlib.cmd', return_value=Mock(stdout=nwi)) as mock_cmd:
            self.assertEqual(guardlib.active_physical_interface(), 'en7')
        self.assertEqual(mock_cmd.call_count, 1)


class CliAndAppGeneralizationTests(unittest.TestCase):
    def test_unwrap_shell_exec_wrapper_and_arch_named_binary(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            real_bin = root / 'libexec' / 'mytool-darwin-arm64'
            real_bin.parent.mkdir(parents=True)
            real_bin.write_bytes(b'\xcf\xfa\xed\xfe' + b'\x00' * 32)
            real_bin.chmod(0o755)

            sh_wrapper = root / 'bin' / 'mytool'
            sh_wrapper.parent.mkdir(parents=True)
            sh_wrapper.write_text(f'#!/bin/sh\nexec "{real_bin}" "$@"\n')
            sh_wrapper.chmod(0o755)

            with patch('protected_apps._is_macho_executable', side_effect=lambda p: p == real_bin.resolve()):
                self.assertEqual(protected_apps._unwrap_native_cli(sh_wrapper, 'mytool'), real_bin.resolve())

            js_wrapper = root / 'bin' / 'mytool.js'
            js_wrapper.write_text('#!/usr/bin/env node\nconsole.log("launcher");\n')
            js_wrapper.chmod(0o755)
            with patch('protected_apps._is_macho_executable', side_effect=lambda p: p == real_bin.resolve()):
                self.assertEqual(protected_apps._unwrap_native_cli(js_wrapper, 'mytool'), real_bin.resolve())

    def test_cli_match_prefix_supports_versions_and_homebrew_cellar(self):
        self.assertEqual(
            protected_apps._cli_match_prefix(Path('/Users/alice/.local/share/claude/versions/2.1.330')),
            '/Users/alice/.local/share/claude/versions/',
        )
        self.assertEqual(
            protected_apps._cli_match_prefix(Path('/opt/homebrew/Cellar/gh/2.65.0/bin/gh')),
            '/opt/homebrew/Cellar/gh/',
        )
        self.assertEqual(protected_apps._cli_match_prefix(Path('/opt/homebrew/bin/foo')), '')

    def test_iter_application_bundles_supports_depth_2_and_skips_nested_helpers(self):
        with tempfile.TemporaryDirectory() as tmp:
            apps = Path(tmp)
            (apps / 'Top.app' / 'Contents' / 'Helpers' / 'Inner.app').mkdir(parents=True)
            (apps / 'AI' / 'SubApp.app').mkdir(parents=True)
            (apps / 'AI' / 'Deep' / 'TooDeep.app').mkdir(parents=True)
            found = [p.name for p in protected_apps._iter_application_bundles(apps)]
            self.assertEqual(found, ['SubApp.app', 'Top.app'])


class WakeGeneralizationTests(unittest.TestCase):
    def test_headless_remote_wake_allowed_while_darkwake_blocked(self):
        r = make_resident(self)
        r.m = {'interface': 'en0'}
        r.sleep_since = 100.0
        with tempfile.TemporaryDirectory() as tmp:
            run_dir = Path(tmp)
            (run_dir / 'wake-at').write_text('105.0')
            with patch('resident.RUN', run_dir), patch('resident.physical_network', return_value={'interface': 'en0'}):
                # Interactive FullWake
                with patch('resident.cmd', return_value=Mock(stdout='"IOPMUserIsActive" = Yes\n')):
                    self.assertTrue(r.wake_ready())
                # Headless / Remote Network Wake
                remote_domain = (
                    '"IOPMUserIsActive" = No\n'
                    '"Wake Type" = "Network"\n'
                    '"IOPowerManagement" = {"CurrentPowerState"=4}\n'
                )
                with patch('resident.cmd', return_value=Mock(stdout=remote_domain)):
                    self.assertTrue(r.wake_ready())
                # Background DarkWake / Maintenance must stay held
                dark_domain = (
                    '"IOPMUserIsActive" = No\n'
                    '"Wake Type" = "Maintenance"\n'
                    '"IOPowerManagement" = {"CurrentPowerState"=4}\n'
                )
                with patch('resident.cmd', return_value=Mock(stdout=dark_domain)):
                    self.assertFalse(r.wake_ready())


class DoHAndDnsProbeGeneralizationTests(unittest.TestCase):
    def test_resolver_rotates_to_backup_doh_over_fixed_chain(self):
        resolver = ipv4_gateway.Resolver(12345)
        tried = []

        def fake_query(name, endpoint):
            tried.append(endpoint[0])
            if endpoint[0] == '1.1.1.1':
                raise OSError('primary DoH blocked')
            return {'Status': 0, 'Answer': [{'type': 1, 'TTL': 120, 'data': '93.184.216.34'}]}

        with patch.object(resolver, '_query_endpoint_locked', side_effect=fake_query):
            self.assertEqual(resolver('example.com'), '93.184.216.34')
        self.assertEqual(tried, ['1.1.1.1', '8.8.8.8'])
        self.assertEqual(resolver._endpoint_index, 1)

    def test_region_agnostic_dns_probe_targets_include_local_and_global(self):
        with patch('leak_checks.physical_dns_servers', return_value=['192.168.1.1', '10.0.0.1']):
            targets = leak_checks._dns_probe_targets('en0')
        self.assertEqual(targets, ['192.168.1.1', '10.0.0.1', '1.1.1.1'])

    def test_probes_coverage_uses_dynamic_uid(self):
        with patch('leak_checks._dns_probe_targets', return_value=['1.1.1.1']), patch(
            'leak_checks._run_probes_local', return_value=[False, False, False, False, False]
        ), patch('leak_checks.os.geteuid', return_value=502):
            result = leak_checks.probes({'interface': 'en0', 'uid': 502, 'gid': 20})
        self.assertTrue(result['ok'])
        self.assertIn('UID-502', result['coverage'])


class DiagnosticBrowserGeneralizationTests(unittest.TestCase):
    def test_auto_discovers_user_apps_or_alternative_chromium_browser(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            brave = home / 'Applications' / 'Brave Browser.app' / 'Contents' / 'MacOS' / 'Brave Browser'
            brave.parent.mkdir(parents=True)
            brave.write_text('#!/bin/sh\n')
            brave.chmod(0o755)
            orig_isfile = os.path.isfile

            def only_home(path):
                if str(path).startswith('/Applications/'):
                    return False
                return orig_isfile(path)

            with patch('chrome_probe.os.path.isfile', side_effect=only_home):
                found = chrome_probe.discover_diagnostic_browser(home=str(home))
                self.assertIsNotNone(found)
                self.assertEqual(found['bundleID'], 'com.brave.Browser')
                self.assertEqual(found['executable'], str(brave))
                caps = configuration.daily_capabilities({'home': str(home)})
                self.assertEqual(caps['diagnosticBrowserBundleID'], 'com.brave.Browser')

    def test_policy_snapshot_ignores_corrupted_plist(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            prefs = home / 'Library' / 'Preferences'
            prefs.mkdir(parents=True)
            (prefs / 'com.brave.Browser.plist').write_bytes(b'not-a-valid-plist')
            snap = leak_checks.policy_snapshot(str(home), domain='com.brave.Browser')
            self.assertEqual(snap, {})


if __name__ == '__main__':
    unittest.main()
