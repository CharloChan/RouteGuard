import concurrent.futures,json,tempfile,unittest
from pathlib import Path
from unittest.mock import Mock,patch
from guard_service import Guard
from guardlib import connections,close_protected_connections
from connectivity import Connectivity,probe,check
from support import make_resident

class RestorationTests(unittest.TestCase):
    def test_release_precedes_config_bootstrap_and_probe_is_not_started_inside(self):
        order=[];g=make_resident(self);g.state={};g.emit=Mock();g.fw=Mock();g.connectivity=Connectivity()
        g.restore_chain=Mock(side_effect=lambda:order.append('restore'));g.verify_ordinary_connectivity=Mock()
        with patch('guard_service.transition'),patch('guard_service.write_lease'):
            g.release_and_restore(lambda:order.append('release'))
        self.assertEqual(order,['release','restore']);self.assertTrue(g.state['networkReleased']);self.assertFalse(g.state['networkRestored'])
        g.verify_ordinary_connectivity.assert_not_called()
    def test_config_failure_reblocks_and_keeps_failure_visible(self):
        order=[];g=make_resident(self);g.state={};g.emit=Mock();g.fw=Mock();g.fw.load.side_effect=lambda _:order.append('reblock')
        g.restore_chain=Mock(side_effect=RuntimeError('bad config'))
        with tempfile.TemporaryDirectory() as d,patch('guard_service.BASE',Path(d)),patch('guard_service.transition'),patch('guard_service.write_lease'):
            with self.assertRaisesRegex(RuntimeError,'bad config'):g.release_and_restore(lambda:order.append('release'))
            self.assertTrue((Path(d)/'armed').exists())
        self.assertEqual(order,['release','reblock']);self.assertEqual(g.state['phase'],'ERROR');self.assertFalse(g.state['networkReleased'])
        g.restore_chain.assert_called_once()
    def test_release_failure_never_applies_configuration(self):
        g=make_resident(self);g.state={};g.emit=Mock();g.fw=Mock();g.restore_chain=Mock()
        with tempfile.TemporaryDirectory() as d,patch('guard_service.BASE',Path(d)),patch('guard_service.transition'),patch('guard_service.write_lease'):
            with self.assertRaises(RuntimeError):g.release_and_restore(Mock(side_effect=RuntimeError('gate changed')))
        g.restore_chain.assert_not_called();g.fw.load.assert_called_once()
    def test_automatic_restore_refuses_early_or_missing_deadline(self):
        from resident import Resident
        from lifecycle import Cooldown
        for deadline in (None,200):
            g=make_resident(self);g.startup_browser_verified=False;g.browser_release=None;g.m={};g.state={'phase':'COOLDOWN'};g.cooldown=Cooldown(deadline);g.gatecheck=Mock();g.release_and_restore=Mock()
            with patch('resident.continuous',return_value=199),patch('resident.protected_processes',return_value={}):
                with self.assertRaisesRegex(RuntimeError,'恢复等待'):g.restore_ordinary()
            g.release_and_restore.assert_not_called()
    def test_null_connections_means_no_connections(self):
        with patch('guardlib.api',return_value={'connections':None}):
            self.assertEqual(connections({}),[]);self.assertEqual(close_protected_connections({}),[])
    def test_malformed_connections_are_not_treated_as_empty(self):
        for value in ({},{'connections':{}},{'connections':[None]}):
            with patch('guardlib.api',return_value=value),self.assertRaises(RuntimeError):connections({})
    def test_restoration_is_idempotent_and_shared_by_resident(self):
        from resident import Resident
        self.assertIs(Resident.restore_chain,Guard.restore_chain)
        with tempfile.TemporaryDirectory() as directory:
            p=Path(directory)/'original.yaml';p.write_text('mode: rule\n')
            g=make_resident(self);g.m={'originalConfig':str(p)};g.overlay=True;g.close_chain=Mock();g.emit=Mock()
            with patch('guard_service.api',return_value={'rules':[]}) as api,patch('guard_service.cmd'):
                g.restore_chain();g.restore_chain()
            self.assertEqual(sum(c.args[1]=='/configs?force=true' for c in api.call_args_list),1)
            self.assertFalse(g.overlay);g.close_chain.assert_called()
    def test_failed_restore_remains_owned(self):
        with tempfile.TemporaryDirectory() as directory:
            p=Path(directory)/'original.yaml';p.write_text('mode: rule\n')
            g=make_resident(self);g.m={'originalConfig':str(p)};g.overlay=True;g.close_chain=Mock();g.emit=Mock()
            with patch('guard_service.api',return_value={'rules':[{'proxy':'GUARD_FIXED_V4'}]}),self.assertRaises(RuntimeError):g.restore_chain()
            self.assertTrue(g.overlay);g.close_chain.assert_not_called()
    def test_post_restore_cleanup_error_does_not_trigger_a_second_reload(self):
        with tempfile.TemporaryDirectory() as directory:
            p=Path(directory)/'original.yaml';p.write_text('mode: rule\n')
            g=make_resident(self);g.m={'originalConfig':str(p)};g.overlay=True;g.close_chain=Mock(side_effect=[RuntimeError('cleanup failed'),None]);g.emit=Mock()
            with patch('guard_service.api',return_value={'rules':[]}) as api,patch('guard_service.cmd'):
                with self.assertRaises(RuntimeError):g.restore_chain()
                g.restore_chain()
            self.assertEqual(sum(c.args[1]=='/configs?force=true' for c in api.call_args_list),1)
    def test_failed_probe_is_not_retried(self):
        response=Mock(returncode=35,stdout='\n__METRICS__'+json.dumps({'time_connect':.002,'time_appconnect':0}),stderr='private')
        with patch('connectivity.cmd',return_value=response) as cmd:r=probe('https://api.ipify.org?format=json')
        cmd.assert_called_once();self.assertFalse(r['ok']);self.assertEqual(r['stage'],'tls');self.assertNotIn('private',str(r))
    def test_response_timeout_not_mislabelled_as_dns(self):
        response=Mock(returncode=28,stdout='\n__METRICS__'+json.dumps({'time_connect':.002,'time_appconnect':4.9}),stderr='')
        with patch('connectivity.cmd',return_value=response):r=probe('https://api.ipify.org?format=json')
        self.assertEqual(r['stage'],'response')
    def test_invalid_success_body_is_failure(self):
        for body in ('{}','{"ip":"127.0.0.1"}','{"ip":"not-an-ip"}','<html>error</html>'):
            with patch('connectivity.cmd',return_value=Mock(returncode=0,stdout=body,stderr='')):
                self.assertFalse(probe('https://api.ipify.org?format=json')['ok'])
    def test_partial_connectivity_does_not_report_full_success(self):
        with patch('connectivity.probe',side_effect=[{'ok':False,'code':28},{'ok':True,'code':0}]) as one:r=check()
        self.assertEqual(r['status'],'partial');self.assertEqual(one.call_count,2)
    def test_old_result_cannot_publish_after_rearming(self):
        monitor=Connectivity();future=concurrent.futures.Future();future.set_running_or_notify_cancel()
        pool=Mock();pool.submit.return_value=future;monitor.start(pool);monitor.invalidate();future.set_result({'status':'passed','samples':[]})
        self.assertFalse(monitor.poll());self.assertEqual(monitor.value['status'],'unknown')
    def test_repeated_polls_do_not_retry_or_erase_failure(self):
        monitor=Connectivity();future=concurrent.futures.Future();future.set_result({'status':'failed','samples':[{'code':35}]})
        pool=Mock();pool.submit.return_value=future;monitor.start(pool);self.assertTrue(monitor.poll())
        for _ in range(20):self.assertFalse(monitor.poll())
        pool.submit.assert_called_once();self.assertEqual(monitor.value['status'],'failed');self.assertEqual(len(monitor.history),1)

if __name__=='__main__':unittest.main()
