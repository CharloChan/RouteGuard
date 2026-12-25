"""Protection acts on the selected targets only: LAN stays usable for everyone, while the
protected scope (processes + service domains) is forced onto the fixed path.

PF text is only parsed (`pfctl -n`, never loaded); nothing touches the live system.
"""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import configuration as c
import guardlib as g
import test_configuration as fixtures
from leak_checks import priority_rules_ok
from protected_apps import (
    matches_service_domain,
    priority_rule_api,
    priority_rule_lines,
)
from support import make_resident

M = {'frontIP': '1.1.1.1', 'frontPort': 443, 'interface': 'en0', 'tun': 'utun1024'}
LAN = {'interface': 'en0', 'server': '192.168.0.1', 'network': '192.168.0.0/24'}


class LanRuleTests(unittest.TestCase):
    def test_lan_rules_sit_between_root_passes_and_the_final_block(self):
        lines = g.fence_rules(M, LAN).splitlines()
        labels = [line.rsplit('label ', 1)[1] for line in lines]
        self.assertEqual(labels, ['"GUARD_UID0_OUT"', '"GUARD_UID0_OUT"', '"GUARD_LAN_DNS"', '"GUARD_LAN"', '"GUARD_LAN"', '"GUARD_P2P"', '"GUARD_TUN"', '"GUARD_BLOCK"'])
        self.assertTrue(lines[2].startswith('block drop quick on en0') and 'port { 53, 853 }' in lines[2])
        self.assertNotIn('inet6', g.fence_rules(M, LAN))

    def test_without_lan_policy_the_fence_is_unchanged(self):
        self.assertNotIn('GUARD_LAN', g.fence_rules(M))

    def test_lan_policy_must_be_private_and_for_the_fenced_interface(self):
        for policy in ({**LAN, 'network': '8.8.8.0/24', 'server': '8.8.8.1'}, {**LAN, 'interface': 'en1'}, {**LAN, 'network': '192.168.0.0/31'}):
            with self.subTest(policy=policy), self.assertRaises(ValueError):
                g.fence_rules(M, policy)

    @unittest.skipUnless(shutil.which('pfctl') or Path('/sbin/pfctl').exists(), 'pfctl not available')
    def test_rules_parse_with_pfctl_without_loading(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'fence.pf'
            path.write_text(g.dhcp_rules(LAN) + g.fence_rules(M, LAN))
            result = subprocess.run(['/sbin/pfctl', '-n', '-f', str(path)], capture_output=True, text=True)
            self.assertNotIn('syntax error', result.stderr)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_mesh_lan_rules_allow_only_cgnat_peer_ipv4_and_block_dns_and_physical_egress(self):
        self.assertNotIn('GUARD_MESH', g.fence_rules(M, LAN))
        rules = g.fence_rules(M, LAN, allow_mesh_lan=True)
        lines = rules.splitlines()
        labels = [line.rsplit('label ', 1)[1] for line in lines]
        self.assertEqual(
            labels,
            ['"GUARD_UID0_OUT"', '"GUARD_UID0_OUT"', '"GUARD_LAN_DNS"', '"GUARD_LAN"', '"GUARD_LAN"', '"GUARD_P2P"', '"GUARD_TUN"', '"GUARD_MESH_DNS"', '"GUARD_MESH"', '"GUARD_MESH"', '"GUARD_BLOCK"'],
        )
        nets = '{ 100.64.0.0/10, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }'
        mesh_dns = lines[7]
        self.assertIn(f'block drop quick on ! en0 inet proto {{ tcp, udp }} to {nets} port {{ 53, 853 }}', mesh_dns)
        self.assertIn(f'pass out quick on ! en0 inet from {nets} to {nets} keep state', lines[8])
        self.assertIn(f'pass in quick on ! en0 inet from {nets} to {nets} keep state', lines[9])
        self.assertNotIn('inet6', rules)
        self.assertNotIn('GUARD_MESH', g.BLOCK)

    @unittest.skipUnless(shutil.which('pfctl') or Path('/sbin/pfctl').exists(), 'pfctl not available')
    def test_mesh_lan_rules_parse_with_pfctl_without_loading(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'fence-mesh.pf'
            path.write_text(g.dhcp_rules(LAN) + g.fence_rules(M, LAN, allow_mesh_lan=True))
            result = subprocess.run(['/sbin/pfctl', '-n', '-f', str(path)], capture_output=True, text=True)
            self.assertNotIn('syntax error', result.stderr)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_set_allow_mesh_lan_persists_and_reloads_pf_when_guarded(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            r = make_resident(self)
            r.m = dict(M)
            r.fw = Mock(maintenance=dict(LAN))
            r.check_power_interlock = Mock()
            r.emit = Mock()
            with patch('resident.BASE', base), patch('resident.transition'), patch('resident.write_lease') as wl:
                r.state['phase'] = 'PAUSED'
                st = r.action({'action': 'set-allow-mesh-lan', 'enabled': True})
                self.assertTrue(st['allowMeshLan'])
                r.fw.load.assert_not_called()
                self.assertTrue(r._load_allow_mesh_lan())

                r.state['phase'] = 'GUARDED'
                st2 = r.action({'action': 'set-allow-mesh-lan', 'enabled': False})
                self.assertFalse(st2['allowMeshLan'])
                r.fw.load.assert_called_once()
                self.assertNotIn('GUARD_MESH', r.fw.load.call_args.args[0])
                wl.assert_called_once()

                r.fw.load.reset_mock()
                st3 = r.action({'action': 'set-allow-mesh-lan', 'enabled': True})
                self.assertTrue(st3['allowMeshLan'])
                r.fw.load.assert_called_once()
                self.assertIn('GUARD_MESH_DNS', r.fw.load.call_args.args[0])
                self.assertIn('GUARD_MESH', r.fw.load.call_args.args[0])


class SystemProxyTests(unittest.TestCase):
    def scutil(self, text):
        return patch('guardlib.cmd', return_value=Mock(stdout=text))

    def test_disabled_or_loopback_proxies_pass(self):
        for text in (
            '<dictionary> {\n  HTTPEnable : 0\n  ProxyAutoConfigEnable : 0\n  SOCKSEnable : 0\n}',
            '<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n  HTTPPort : 7897\n  SOCKSEnable : 1\n  SOCKSProxy : localhost\n}',
            '<dictionary> {\n  ProxyAutoConfigEnable : 1\n  ProxyAutoConfigURLString : http://127.0.0.1:33331/commands/pac\n}',
        ):
            with self.subTest(text=text), self.scutil(text):
                g.system_proxy_off_lan()

    def test_lan_proxy_or_pac_fails(self):
        for text in (
            '<dictionary> {\n  HTTPSEnable : 1\n  HTTPSProxy : 192.168.0.2\n}',
            '<dictionary> {\n  SOCKSEnable : 1\n  SOCKSProxy : router.lan\n}',
            '<dictionary> {\n  ProxyAutoConfigEnable : 1\n  ProxyAutoConfigURLString : http://192.168.0.2/p.pac\n}',
            # A later per-interface entry must not mask the global LAN proxy.
            '<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 192.168.0.2\n  __SCOPED__ : <dictionary> {\n    en0 : <dictionary> {\n      HTTPEnable : 0\n      HTTPProxy : 127.0.0.1\n    }\n  }\n}',
        ):
            with self.subTest(text=text), self.scutil(text), self.assertRaises(RuntimeError):
                g.system_proxy_off_lan()


class ServiceDomainTests(unittest.TestCase):
    APP = {'path': '/Applications/X.app', 'name': 'X', 'matchPrefix': '/Applications/X.app/Contents/'}

    def manifest(self, domains):
        return {'apps': [{**self.APP, 'learnedDomains': domains}]}

    def test_rules_follow_process_rules_and_match_mihomo_api_format(self):
        m = self.manifest(['example.com'])
        lines = priority_rule_lines(m)
        self.assertEqual(lines[-2:], ['AND,((DOMAIN-SUFFIX,example.com),(NETWORK,UDP)),REJECT', 'DOMAIN-SUFFIX,example.com,GUARD_FIXED_V4'])
        # Format observed from a real Mihomo /rules response for exactly these config lines.
        self.assertEqual(priority_rule_api(m)[-2:], [('AND', '((DomainSuffix,example.com) && (Network,udp))', 'REJECT'), ('DomainSuffix', 'example.com', 'GUARD_FIXED_V4')])

    def test_priority_check_requires_domain_rules(self):
        m = self.manifest(['example.com'])
        api = [{'type': t, 'payload': p, 'proxy': x} for t, p, x in priority_rule_api(m)]
        self.assertTrue(priority_rules_ok(api, m))
        self.assertFalse(priority_rules_ok(api[:-1], m))
        api[-1]['proxy'] = 'DIRECT'
        self.assertFalse(priority_rules_ok(api, m))

    def test_suffix_matching_is_label_aligned(self):
        m = self.manifest(['example.com'])
        for host, expected in (('example.com', True), ('auth.example.com', True), ('badexample.com', False), ('', False), ('EXAMPLE.com.', True)):
            with self.subTest(host=host):
                self.assertEqual(matches_service_domain(host, m), expected)

    def test_bundle_places_domain_rules_in_the_protected_block(self):
        f = fixtures.ConfigurationTests()
        app = {**self.APP, 'learnedDomains': ['example.com']}
        b = c.build_bundle(f.manifest(), f.source(), f.node('Front'), f.node('Exit'), [app], '1.1.1.1', '8.8.8.8', {'tun': {'enable': True, 'device': 'utun9'}}, 'en0')
        self.assertEqual(b['overlay']['rules'][:4], priority_rule_lines(b['manifest']))
        self.assertIn('DOMAIN-SUFFIX,example.com,GUARD_FIXED_V4', b['overlay']['rules'])

    def test_preexisting_service_connections_are_closed_after_rules_apply(self):
        m = self.manifest(['example.com'])
        rows = [
            {'id': 'a' * 36, 'metadata': {'host': 'www.example.com', 'processPath': '/Applications/Chrome.app/C'}, 'chains': ['Proxy-HK']},
            {'id': 'b' * 36, 'metadata': {'host': 'www.example.com', 'processPath': '/Applications/Chrome.app/C'}, 'chains': ['GUARD_FIXED_V4']},
            {'id': 'c' * 36, 'metadata': {'host': 'other.org', 'processPath': '/Applications/Chrome.app/C'}, 'chains': ['DIRECT']},
        ]
        deleted = []
        def api(manifest, path, method='GET', *a, **k):
            deleted.append(path)
            rows[:] = [r for r in rows if '/connections/' + r['id'] != path]
        with patch('guardlib.connections', side_effect=lambda manifest: list(rows)), patch('guardlib.api', side_effect=api), patch('guardlib.time.sleep'):
            self.assertEqual(g.close_unrouted_service_connections(m), ['a' * 36])
        self.assertEqual(deleted, ['/connections/' + 'a' * 36])

    def test_app_route_check_covers_domain_connections_from_any_process(self):
        from guard_service import Guard

        guard = make_resident(self)
        guard.m = {**self.manifest(['example.com']), 'expectedIP': '1.1.1.1'}
        conns = [{'metadata': {'processPath': '/System/Library/Frameworks/WebKit.framework/XPCServices/N', 'host': 'auth.example.com'}, 'chains': ['DIRECT']}]
        rules = [{'type': t, 'payload': p, 'proxy': x} for t, p, x in priority_rule_api(guard.m)]

        def api(m, path, *a, **k):
            return {'/rules': {'rules': rules}, '/configs': {'tun': {'enable': True, 'device': 'utun9'}}}[path]

        guard.fw = Mock()
        guard.core = Mock()
        guard.core.poll.return_value = None
        guard.power_watch = Mock()
        guard.baseline_unchanged = Mock()
        guard.check_power_interlock = Mock()
        with patch('guard_service.api', side_effect=api), patch('guard_service.connections', return_value=conns), patch(
            'guard_service.transition'
        ), patch('guard_service.fence_rules', return_value='fence'), patch('delegates.delegate_sockets', return_value={}), patch(
            'guard_service.cmd', return_value=Mock(returncode=0, stdout='interface: utun9 \n')
        ):
            m = guard.m
            m['tun'] = 'utun9'
            with self.assertRaisesRegex(RuntimeError, 'N → auth.example.com（线路 DIRECT）'):
                Guard.check_structure(guard)



class ExitProbeRuleTests(unittest.TestCase):
    def test_probe_services_are_on_independent_providers(self):
        hosts = g.EXIT_PROBE_HOSTS
        self.assertEqual(len(hosts), 2)
        self.assertFalse(any('cloudflare' in h for h in hosts))  # ipify is already Cloudflare-hosted

    def test_parse_json_ip_line_and_bare_address(self):
        self.assertEqual(g.parse_probe_ip('{"ip":"24.249.30.21"}'), '24.249.30.21')
        self.assertEqual(g.parse_probe_ip('fl=1\nip=24.249.30.21\nts=1'), '24.249.30.21')
        self.assertEqual(g.parse_probe_ip('24.249.30.21\n'), '24.249.30.21')
        for bad in ('', '<html>blocked</html>', '{"ip":"::1"}', 'not-an-ip'):
            self.assertIsNone(g.parse_probe_ip(bad))

    def test_verdict(self):
        ok, other, none = {'ip': '1.1.1.1'}, {'ip': '9.9.9.9'}, {'ip': None}
        self.assertEqual(g.exit_verdict([ok, ok], '1.1.1.1'), 'confirmed')
        self.assertEqual(g.exit_verdict([ok, none], '1.1.1.1'), 'confirmed')
        self.assertEqual(g.exit_verdict([none, none], '1.1.1.1'), 'unconfirmed')
        self.assertEqual(g.exit_verdict([ok, other], '1.1.1.1'), 'mismatch')
        self.assertEqual(g.exit_verdict([other, none], '1.1.1.1'), 'mismatch')


if __name__ == '__main__':
    unittest.main()
