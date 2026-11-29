import unittest
from unittest.mock import patch
from health import Health,CheckFailure
from support import make_resident

class HealthTests(unittest.TestCase):
    def fresh(self):
        h=Health();h.begin();return h
    def test_failure_preserves_original_reason_and_check_id(self):
        h=self.fresh()
        with self.assertRaises(CheckFailure) as e:h.run('tun',lambda:(_ for _ in ()).throw(RuntimeError('TUN missing')))
        self.assertEqual(e.exception.check,'tun');self.assertEqual(str(e.exception),'TUN missing')
        h.trip(e.exception);self.assertEqual(h.fault['failedChecks'],['tun'])
    def test_pause_and_fault_do_not_present_old_green_results(self):
        h=self.fresh();h.record('core')
        self.assertEqual(next(x for x in h.export('PAUSED') if x['id']=='core')['status'],'inactive')
        self.assertEqual(next(x for x in h.export('COOLDOWN') if x['id']=='core')['status'],'previous')
    def test_stale_and_never_checked_are_not_success(self):
        h=self.fresh()
        with patch('health.time.time',return_value=100):h.record('core')
        rows={x['id']:x for x in h.export('GUARDED',130)}
        self.assertEqual(rows['core']['status'],'stale');self.assertEqual(rows['tun']['status'],'pending')
        self.assertEqual(rows['webrtc']['status'],'pending');self.assertNotIn('remote-dns',rows)
    def test_dns_leak_is_separate_from_dns_resolution(self):
        h=self.fresh();h.record('dns','failed','resolution failed')
        h.leaks({'physicalTCPBlocked':True,'physicalDNSBlocked':False,'physicalIPv6Blocked':True})
        self.assertEqual(h.rows['dns']['detail'],'resolution failed');self.assertEqual(h.rows['dns-leak']['status'],'failed')
    def test_exit_timeout_does_not_claim_a_specific_hop_failed(self):
        h=self.fresh();h.samples([{'code':28,'ip':None,'service':'test'}],'1.1.1.1')
        self.assertEqual(h.rows['exit']['status'],'failed');self.assertIn('尚不能定位',h.rows['exit']['detail'])
        self.assertNotIn('chain',h.rows)
    def test_exit_change_not_confused_with_timeout(self):
        h=self.fresh();h.samples([{'code':0,'ip':'8.8.8.8'}],'1.1.1.1')
        self.assertEqual(h.rows['exit']['detail'],'实测出口与预期不符')
    def test_fault_snapshot_survives_future_checks(self):
        h=self.fresh();h.record('tun','failed','missing');h.trip('fault')
        h.record('tun');self.assertEqual(h.rows['tun']['status'],'failed')
        h.begin();h.record('tun');self.assertEqual(h.fault['failedChecks'],['tun'])
        self.assertEqual(next(x for x in h.fault['checks'] if x['id']=='tun')['status'],'failed')
    def test_evidence_does_not_export_probe_stderr(self):
        h=self.fresh();h.samples([{'code':1,'error':'secret','ip':None}],'1.1.1.1')
        self.assertNotIn('secret',str(h.export('GUARDED')))
    def test_structure_records_exact_failure_and_stops_later_checks(self):
        from guard_service import Guard
        from unittest.mock import Mock
        import tempfile
        from pathlib import Path
        g=make_resident(self);g.health=self.fresh();g.m={};g.fw=Mock();g.fw.healthy.return_value=True;g.core=Mock();g.core.poll.return_value=1
        with tempfile.TemporaryDirectory() as folder,patch('guard_service.RUN',Path(folder)),patch('guard_service.transition'),patch('guard_service.fence_rules',return_value='rules'),patch('guard_service.api') as api:
            with self.assertRaises(CheckFailure) as result:Guard.check_structure(g)
        self.assertEqual(result.exception.check,'core');self.assertEqual(g.health.rows['firewall']['status'],'passed');api.assert_not_called()
    def test_exit_needs_one_confirmation_and_no_contradiction(self):
        h=self.fresh()
        h.samples([{'code':0,'ip':'1.1.1.1'},{'code':0,'ip':'1.1.1.1'}],'1.1.1.1');self.assertEqual(h.rows['exit']['status'],'passed')
        h.samples([{'code':0,'ip':'1.1.1.1'},{'code':28,'ip':None}],'1.1.1.1');self.assertEqual(h.rows['exit']['status'],'passed')
        self.assertIn('部分检测服务暂无回应',h.rows['exit']['detail'])
        h.samples([{'code':28,'ip':None},{'code':28,'ip':None}],'1.1.1.1');self.assertEqual(h.rows['exit']['status'],'failed')
        h.samples([{'code':0,'ip':'1.1.1.1'},{'code':0,'ip':'9.9.9.9'}],'1.1.1.1');self.assertEqual(h.rows['exit']['status'],'failed')
        self.assertIn('不符',h.rows['exit']['detail'])
if __name__=='__main__':unittest.main()
