import copy,unittest
from unittest.mock import Mock,patch
from guardlib import physical_network,NetworkNotReady,current_dhcp,BLOCK
from resident import Resident
from lifecycle import Cooldown
from support import make_resident

POLICY={'interface':'en0','server':'172.20.10.1','network':'172.20.10.0/28'}
NWI='''Network information
IPv4 network interface information
     en0 : flags      : 0x5 (IPv4,DNS)
           address    : 172.20.10.12
           reach      : 0x00000002 (Reachable)
IPv6 network interface information
No IPv6 states found
'''
ROUTE='    gateway: 172.20.10.1\n  interface: en0\n'

class PhysicalNetworkTests(unittest.TestCase):
    def test_ready_lease_dns_and_scoped_route_without_network_requests(self):
        with patch('guardlib.current_dhcp',return_value=POLICY),patch('guardlib.cmd',side_effect=[Mock(stdout=NWI),Mock(stdout=ROUTE,returncode=0)]) as cmd:
            self.assertEqual(physical_network('en0'),POLICY)
        self.assertEqual([x.args[0][0] for x in cmd.call_args_list],['/usr/sbin/scutil','/sbin/route'])
    def test_no_lease_or_empty_dhcp_field_is_not_ready(self):
        with patch('guardlib.current_dhcp',side_effect=RuntimeError('missing address')),self.assertRaises(NetworkNotReady):physical_network('en0')
        with patch('guardlib.cmd',return_value=Mock(stdout='')),self.assertRaises(NetworkNotReady):current_dhcp('en0')
    def test_ip_without_dns_or_reachable_interface_is_not_ready(self):
        for text in (NWI.replace('(IPv4,DNS)','(IPv4)'),NWI.replace('(Reachable)','(Not Reachable)'),NWI.replace('en0','en1'),NWI.replace('172.20.10.12','192.168.0.10')):
            with self.subTest(text=text),patch('guardlib.current_dhcp',return_value=POLICY),patch('guardlib.cmd',return_value=Mock(stdout=text)),self.assertRaises(NetworkNotReady):physical_network('en0')
    def test_wrong_or_missing_physical_route_is_not_ready(self):
        for route,code in [(ROUTE,1),(ROUTE.replace('en0','utun1024'),0),(ROUTE.replace('172.20.10.1','192.168.0.1'),0),('',0)]:
            with self.subTest(route=route),patch('guardlib.current_dhcp',return_value=POLICY),patch('guardlib.cmd',side_effect=[Mock(stdout=NWI),Mock(stdout=route,returncode=code)]),self.assertRaises(NetworkNotReady):physical_network('en0')
    def resident(self):
        g=make_resident(self);g.state={'phase':'COOLDOWN'};g.m={'interface':'en0'};g.cooldown=Cooldown(90)
        g.gatecheck=Mock();g.emit=Mock();g.fw=Mock();g.fw.maintenance=POLICY;g.release_and_restore=Mock();g.verify_ordinary_connectivity=Mock();g.restoration_ready=Mock(return_value=True)
        return g
    def test_no_release_or_probe_before_network_ready_and_deadline_never_resets(self):
        g=self.resident()
        with patch('resident.protected_processes',return_value={}),patch('resident.continuous',return_value=100),patch('resident.write_lease'),patch('resident.physical_network',side_effect=[NetworkNotReady('address pending'),NetworkNotReady('DNS pending'),POLICY]):
            g.restore_ordinary();g.restore_ordinary()
            self.assertEqual(g.state['phase'],'WAITING_FOR_NETWORK');self.assertEqual(g.cooldown.deadline,90)
            g.restoration_ready.assert_not_called();g.release_and_restore.assert_not_called();g.verify_ordinary_connectivity.assert_not_called()
            g.restore_ordinary()
        g.release_and_restore.assert_called_once();g.verify_ordinary_connectivity.assert_called_once()
        self.assertEqual(g.state['phase'],'ORDINARY_LOCKED')
    def test_new_lease_updates_shared_policy_under_block_before_restore(self):
        g=self.resident();old={'interface':'en0','server':'192.168.0.1','network':'192.168.0.0/24'};g.fw.maintenance=old;order=[]
        def prepare(iface):order.append('policy');g.fw.maintenance=POLICY
        g.fw.prepare_network.side_effect=prepare;g.fw.load.side_effect=lambda rules:order.append('block' if rules==BLOCK else 'unexpected')
        g.release_and_restore.side_effect=lambda release:order.append('restore')
        with patch('resident.transition'),patch('resident.protected_processes',return_value={}),patch('resident.continuous',return_value=100),patch('resident.physical_network',return_value=POLICY):g.restore_ordinary()
        self.assertEqual(order,['policy','block','restore']);self.assertEqual(g.fw.maintenance,POLICY)
    def test_already_restored_denied_launch_does_not_reload_or_probe(self):
        g=self.resident();g.state['phase']='ORDINARY_LOCKED';g.recovery_network_ready=Mock()
        with patch('resident.protected_processes',return_value={}):g.restore_ordinary()
        g.recovery_network_ready.assert_not_called();g.release_and_restore.assert_not_called();g.verify_ordinary_connectivity.assert_not_called()
    def test_network_change_is_an_environment_change_checked_before_tun(self):
        from health import Health
        from guardlib import EnvironmentChange
        g=self.resident();g.health=Health();g.health.begin();g.state={'phase':'GUARDED'}
        changed={**POLICY,'server':'172.20.10.2'}
        for value in ({'return_value':changed},{'side_effect':NetworkNotReady('wifi down')}):
            with self.subTest(value=value),patch('resident.Guard.check_structure') as base,patch('resident.continuous',return_value=100),patch('resident.physical_network',**value):
                with self.assertRaises(EnvironmentChange):g.check_structure(force=True)
                base.assert_not_called()
                self.assertEqual(g.health.rows['network']['status'],'pending')

if __name__=='__main__':unittest.main()
