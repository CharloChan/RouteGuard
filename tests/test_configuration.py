import copy,json,tempfile,time,unittest,concurrent.futures
from pathlib import Path
from unittest.mock import Mock,patch
import configuration as c
from protected_apps import matches,regexes
from resident import Resident
from leak_checks import priority_rules_ok
from support import make_resident

class ConfigurationTests(unittest.TestCase):
    def test_yaml_rejects_aliases_duplicates_and_object_constructors(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)/'config'
            for data in ['a: &a [1]\nb: *a','a: 1\na: 2','a: !!python/object/apply:os.system [echo BAD]']:
                p.write_text(data)
                with self.assertRaises(ValueError):c.read_yaml(p)
    def source(self):return {'original':{'rules':['MATCH,DIRECT'],'proxies':[],'dns':{}},'hashes':{'/config':'sha'}}
    def manifest(self):return {'originalConfig':'/config','sidecarPort':50001,'gatewayPort':50002,'apps':[]}
    def node(self,name):return {'id':name,'name':name,'private':{'type':'ss','server':'1.1.1.1','port':443,'cipher':'aes-128-gcm','password':'secret','dialer-proxy':'OLD','interface-name':'OTHER'}}
    def bundle(self):return c.build_bundle(self.manifest(),self.source(),self.node('Front'),self.node('Exit'),[{'path':'/Applications/A+B.app','name':'A+B'},{'path':'/Applications/Second.app','name':'Second'}],'1.1.1.1','8.8.8.8',{'tun':{'enable':True,'device':'utun1024'}},'en0')
    def test_selected_apps_have_exact_escaped_routing_and_udp_denial(self):
        b=self.bundle();m=b['manifest'];rules=b['overlay']['rules']
        self.assertEqual(len(rules),5);self.assertEqual(rules[-1],'MATCH,DIRECT')
        self.assertIn(r'A\+B\.app',rules[0]);self.assertEqual(b['overlay']['mode'],'rule')
        observed=[]
        for path in regexes(m):observed += [{'type':'AND','payload':f'((ProcessPathRegex,{path}) && (Network,udp))','proxy':'REJECT'},{'type':'ProcessPathRegex','payload':path,'proxy':'GUARD_FIXED_V4'}]
        self.assertTrue(priority_rules_ok(observed,m));observed[3]['proxy']='DIRECT';self.assertFalse(priority_rules_ok(observed,m))
        self.assertTrue(matches('/Applications/A+B.app/Contents/MacOS/App',m));self.assertFalse(matches('/Applications/A+B.app.evil/Contents/App',m))
    def test_chain_replaces_old_dialer_and_discards_untrusted_options(self):
        b=self.bundle();front,exitnode=b['sidecar']['proxies']
        self.assertNotIn('dialer-proxy',front);self.assertNotIn('interface-name',front)
        self.assertEqual(exitnode['dialer-proxy'],'GUARD_FRONT');self.assertEqual(exitnode['server'],'8.8.8.8')
        self.assertEqual(b['sidecar']['rules'],['MATCH,GUARD_EXIT'])
        self.assertNotIn('secret',json.dumps({k:v for k,v in b['manifest'].items()}))
    def test_same_node_and_nonphysical_interface_rejected(self):
        for node,iface in [('Front','en0'),('Exit','utun4')]:
            with self.assertRaises(ValueError):c.build_bundle(self.manifest(),self.source(),self.node('Front'),self.node(node),[{'path':'/Applications/A.app'}],'1.1.1.1','8.8.8.8',{'tun':{'enable':True,'device':'utun1'}},iface)
    def fake(self):
        g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.state={'phase':'PAUSED'};g.config_generation=1;g.config_job=None;g.config_error=None;g.candidate=None;g.emit=Mock();g.status=Mock(return_value={'phase':'PAUSED'});g.m={};g.gate=Mock();g.gate.owned.return_value=[]
        return g
    def test_configuration_writes_refused_in_every_active_state(self):
        for phase in ['GUARDED','COOLDOWN','ORDINARY_LOCKED','SLEEP_HOLD','CHECKING','ERROR']:
            g=self.fake();g.state['phase']=phase
            for name in ['configuration-probe','configuration-commit','configuration-cancel']:
                with self.assertRaises(RuntimeError):g.configuration_action(name,{'action':name})
    def candidate(self):return {'token':'token','expiresAt':time.time()+60,'inventory':[], 'bundle':{'manifest':{'apps':[{'bundleID':'com.example.Business','path':'/Applications/Business.app'}],'expectedIP':'1.1.1.1','sourceHashes':{},'appInventoryDigest':c.digest([])}}}
    def test_commit_requires_matching_token_ip_fresh_sources_and_inventory(self):
        for patchfield,value in [('token','wrong'),('expectedIP','8.8.8.8')]:
            g=self.fake();g.candidate=self.candidate();obj={'action':'configuration-commit','token':'token','expectedIP':'1.1.1.1'};obj[patchfield]=value
            with patch('resident.atomic') as write:
                with self.assertRaises(ValueError):g.configuration_action('configuration-commit',obj)
                write.assert_not_called()
        g=self.fake();g.candidate=self.candidate()
        with patch('configuration.validate_protection_sources',side_effect=ValueError('source changed')),patch('resident.atomic') as write:
            with self.assertRaises(ValueError):g.configuration_action('configuration-commit',{'action':'configuration-commit','token':'token','expectedIP':'1.1.1.1'})
            write.assert_not_called()
    def test_expired_candidate_never_commits(self):
        g=self.fake();g.candidate=self.candidate();g.candidate['expiresAt']=time.time()-1
        with self.assertRaises(ValueError):g.configuration_action('configuration-commit',{'action':'configuration-commit','token':'token','expectedIP':'1.1.1.1'})
    def test_cancelled_background_result_cannot_replace_config(self):
        g=self.fake();job=concurrent.futures.Future();job.set_result(self.candidate());g.config_job=(job,0)
        g.poll_configuration();self.assertIsNone(g.candidate);g.emit.assert_not_called()
    def test_commit_is_atomic_and_does_not_arm(self):
        g=self.fake();g.candidate=self.candidate();g.arm=Mock()
        with patch('configuration.validate_protection_sources',return_value={}),patch('protected_apps.inventory',return_value=[]),patch('resident.atomic') as write,patch('resident.LaunchGate'):
            g.configuration_action('configuration-commit',{'action':'configuration-commit','token':'token','expectedIP':'1.1.1.1'})
            self.assertEqual(write.call_count,1);self.assertEqual(write.call_args[0][0].name,'configuration.json')
        g.arm.assert_not_called();self.assertEqual(g.state['phase'],'PAUSED');self.assertIsNone(g.candidate)
    def test_overlay_enables_store_fake_ip_and_preserves_profile_settings(self):
        m={'gatewayPort':50002,'apps':[]}
        for original,expected_profile in [
            ({'proxies':[],'rules':['MATCH,DIRECT']},{'store-fake-ip':True}),
            ({'proxies':[],'rules':['MATCH,DIRECT'],'profile':None},{'store-fake-ip':True}),
            ({'proxies':[],'rules':['MATCH,DIRECT'],'profile':{'store-selected':True}},{'store-selected':True,'store-fake-ip':True}),
        ]:
            overlay=c.overlay_from(original,m)
            self.assertEqual(overlay['profile'],expected_profile)
            self.assertEqual(overlay['dns']['enhanced-mode'],'fake-ip')
            self.assertIs(overlay['dns']['ipv6'],False)
    def test_network_watcher_closes_pipes_and_reaps_child_on_stop_and_start_failure(self):
        import subprocess
        from network_watch import NetworkWatcher
        # Failed start: closes stdin/stdout, kills, and waits to avoid zombie/FD leaks.
        bad_proc=Mock()
        bad_proc.stdin.write.side_effect=OSError('broken pipe')
        watcher=NetworkWatcher('en0')
        with patch('network_watch.subprocess.Popen',return_value=bad_proc):
            self.assertFalse(watcher.start())
        bad_proc.stdin.close.assert_called_once()
        bad_proc.stdout.close.assert_called_once()
        bad_proc.kill.assert_called_once()
        bad_proc.wait.assert_called_once_with(timeout=1.5)
        # Stop fallback when terminate times out: kills, reaps with wait(), and closes stdout.
        hung_proc=Mock()
        hung_proc.stdout.closed=False
        hung_proc.wait.side_effect=[subprocess.TimeoutExpired('scutil',1.5),0]
        watcher._proc=hung_proc
        watcher.stop()
        hung_proc.stdin.close.assert_called_once()
        hung_proc.terminate.assert_called_once()
        hung_proc.kill.assert_called_once()
        self.assertEqual(hung_proc.wait.call_count,2)
        hung_proc.stdout.close.assert_called_once()
if __name__=='__main__':unittest.main()
