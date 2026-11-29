import copy,os,subprocess,unittest
from contextlib import ExitStack
from unittest.mock import Mock,patch
from guardlib import ProcessWatch,process_path
from resident import Resident
from health import Health,CheckFailure
from protected_apps import regexes
from support import make_resident

class ProcessWatchTests(unittest.TestCase):
    def test_checks_kernel_path_every_time_without_full_rescan(self):
        w=ProcessWatch('/helper')
        with patch('guardlib.processes',return_value={42:'/helper'}) as scan,patch('guardlib.process_path',return_value='/helper') as path:
            for _ in range(20):w.check()
        scan.assert_called_once();self.assertEqual(path.call_count,20)
    def test_exit_or_pid_reuse_fails_without_rebinding(self):
        for changed in (None,'/other'):
            w=ProcessWatch('/helper')
            with patch('guardlib.processes',return_value={42:'/helper'}) as scan,patch('guardlib.process_path',side_effect=['/helper',changed]):
                w.check()
                with self.assertRaisesRegex(RuntimeError,'changed'):w.check()
                scan.assert_called_once()
    def test_missing_or_duplicate_helper_is_rejected(self):
        for entries in ({},{1:'/helper',2:'/helper'}):
            with patch('guardlib.processes',return_value=entries),self.assertRaises(RuntimeError):ProcessWatch('/helper').check()
    def test_actual_child_exit_is_observed(self):
        p=subprocess.Popen(['/bin/sleep','20'])
        try:
            self.assertEqual(process_path(p.pid),'/bin/sleep')
            p.terminate();p.wait(timeout=3);self.assertIsNone(process_path(p.pid))
        finally:
            if p.poll() is None:p.kill();p.wait()

class StructureSnapshotTests(unittest.TestCase):
    def setUp(self):
        self.stack=ExitStack();self.addCleanup(self.stack.close)
        g=self.g=make_resident(self);g.m={'tun':'utun9','apps':[{'path':'/Applications/WeChat.app'}]};g.bundle={};g.state={}
        g.health=Health();g.health.begin();g.fw=Mock();g.core=Mock();g.core.poll.return_value=None
        g.power_watch=Mock();g.baseline_unchanged=Mock();g.check_power_interlock=Mock();g.startup_browser_verified=True;g.last_network_check=100
        self.cfg={'tun':{'enable':True,'device':'utun9'},'mode':'rule','ipv6':False};self.rules=[]
        for path in regexes(g.m):self.rules.extend([{'type':'AND','payload':f'((ProcessPathRegex,{path}) && (Network,udp))','proxy':'REJECT'},{'type':'ProcessPathRegex','payload':path,'proxy':'GUARD_FIXED_V4'}])
        def api(m,path,**kw):
            if path=='/configs':return copy.deepcopy(self.cfg)
            if path=='/rules':return {'rules':copy.deepcopy(self.rules)}
            if path=='/proxies':return {'proxies':{'GUARD_EXIT':{'dialer-proxy':'GUARD_FRONT'}}}
            raise AssertionError(path)
        self.api=self.stack.enter_context(patch('guard_service.api',side_effect=api))
        for name,kw in [('guard_service.transition',{}),('guard_service.fence_rules',{'return_value':'rules'}),('guard_service.connections',{'return_value':[]}),('resident.continuous',{'return_value':100}),('guard_service.cmd',{'return_value':Mock(returncode=0,stdout='interface: utun9\n')})]:self.stack.enter_context(patch(name,**kw))
        self.stack.enter_context(patch('resident.api',side_effect=AssertionError('duplicate API read')))
    def test_one_fresh_read_per_endpoint_per_round(self):
        for _ in range(2):self.g.check_structure()
        paths=[c.args[1] for c in self.api.call_args_list]
        self.assertEqual(paths.count('/configs'),2);self.assertEqual(paths.count('/rules'),2)
        self.assertEqual(self.g.health.rows['udp']['status'],'passed')
    def test_changed_mode_ipv6_or_tun_fails_next_round(self):
        for key,value,check in [('mode','global','configuration'),('ipv6',True,'ipv6-policy'),('tun',{'enable':False},'tun')]:
            with self.subTest(key=key):
                old=copy.deepcopy(self.cfg);self.g.health.begin();self.g.check_structure();self.cfg[key]=value
                with self.assertRaises(CheckFailure) as e:self.g.check_structure()
                self.assertEqual(e.exception.check,check);self.cfg=old
    def test_changed_udp_rule_fails_next_round(self):
        self.g.check_structure();self.rules[0]['proxy']='DIRECT'
        with self.assertRaises(CheckFailure):self.g.check_structure()
    def test_failed_api_never_reuses_previous_snapshot(self):
        self.g.check_structure();self.api.reset_mock();self.api.side_effect=OSError('first API failure')
        with self.assertRaisesRegex(CheckFailure,'first API failure'):self.g.check_structure()
        self.api.assert_called_once()

if __name__=='__main__':unittest.main()
