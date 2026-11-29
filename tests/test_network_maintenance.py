import json,tempfile,unittest
from pathlib import Path
from unittest.mock import Mock,patch
from guardlib import Firewall,dhcp_rules,current_dhcp,BLOCK,PF

class NetworkMaintenanceTests(unittest.TestCase):
    policy={'interface':'en0','server':'172.20.10.1','network':'172.20.10.0/28'}
    def test_only_dhcp_ports_private_reply_bootstrap_and_known_server_egress(self):
        rules=dhcp_rules(self.policy)
        self.assertEqual(len(rules.splitlines()),3)
        for line in rules.splitlines():
            self.assertIn('on en0 inet proto udp',line);self.assertIn('no state',line)
            self.assertNotIn(' any',line);self.assertNotIn('inet6',line)
        self.assertIn('port 68 to 172.20.10.1 port 67',rules)
        inbound=rules.splitlines()[2]
        self.assertIn('pass in quick',inbound);self.assertIn('from { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } port 67',inbound)
        self.assertIn('port 68 no state',inbound)
        outgoing='\n'.join(rules.splitlines()[:2]);self.assertNotIn('172.16.0.0/12',outgoing)
        self.assertNotIn('port 53',rules);self.assertNotIn('proto tcp',rules)
    def test_rejects_interface_and_address_injection(self):
        for k,v in [('interface','en0\npass all'),('server','172.20.10.1\npass all'),('network','0.0.0.0/0')]:
            with self.subTest(k=k),self.assertRaises(ValueError):dhcp_rules({**self.policy,k:v})
    def test_rejects_public_offlink_and_broadcast_servers(self):
        for server,network in [('1.1.1.1','1.1.1.0/24'),('192.168.1.1','172.20.10.0/28'),('172.20.10.15','172.20.10.0/28'),('172.20.10.0','172.20.10.0/28')]:
            with self.subTest(server=server),self.assertRaises(ValueError):dhcp_rules({**self.policy,'server':server,'network':network})
    def test_reads_current_system_lease_without_changing_it(self):
        with patch('guardlib.cmd',side_effect=[Mock(stdout='172.20.10.12\n'),Mock(stdout='255.255.255.240\n'),Mock(stdout='172.20.10.1\n')]) as run:
            self.assertEqual(current_dhcp('en0'),self.policy)
        self.assertTrue(all(c.args[0][1] in ('getifaddr','getoption') for c in run.call_args_list))
    def test_parse_failure_does_not_publish_partial_policy(self):
        with tempfile.TemporaryDirectory() as d,patch('guardlib.BASE',Path(d)),patch('guardlib.current_dhcp',return_value=self.policy),patch('guardlib.cmd',side_effect=RuntimeError('PF rejected')):
            fw=Firewall()
            with self.assertRaises(RuntimeError):fw.prepare_network('en0')
            self.assertFalse((Path(d)/'block.pf').exists());self.assertIsNone(fw.maintenance)
    def test_sleep_helper_and_resident_share_exact_same_block_rules(self):
        with tempfile.TemporaryDirectory() as d,patch('guardlib.BASE',Path(d)),patch('guardlib.current_dhcp',return_value=self.policy),patch('guardlib.cmd'):
            fw=Firewall();fw.prepare_network('en0')
            self.assertEqual((Path(d)/'block.pf').read_text(),dhcp_rules(fw.maintenance)+BLOCK)
            self.assertEqual(Firewall().maintenance,self.policy)
            self.assertEqual((Path(d)/'block.pf').stat().st_mode&0o777,0o600)
    def test_daemon_block_installs_dhcp_before_final_deny(self):
        with tempfile.TemporaryDirectory() as d,patch('guardlib.BASE',Path(d)):
            boot='11111111-1111-1111-1111-111111111111'
            fw=Firewall();fw.maintenance=self.policy;fw.state.write_text(json.dumps({'token':'123','bootSession':boot}))
            fw.preflight=Mock();fw.healthy=Mock(return_value=True)
            with patch('guardlib.boot_session',return_value=boot),patch('guardlib.cmd',return_value=Mock(stdout='Status: Enabled\ncanonical rules')) as run:fw.load(BLOCK)
            install=next(c for c in run.call_args_list if c.args[0]==[PF,'-a','com.apple/000.local.routeguard.lab','-f','-'])
            self.assertEqual(install.args[1],dhcp_rules(self.policy)+BLOCK)
            self.assertEqual((Path(d)/'block.pf').read_text(),dhcp_rules(self.policy)+BLOCK)
            fw.healthy.assert_called_once_with(BLOCK)

if __name__=='__main__':unittest.main()
