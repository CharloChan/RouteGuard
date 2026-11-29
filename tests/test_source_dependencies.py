import copy,json,tempfile,unittest
from pathlib import Path
from unittest.mock import Mock,patch
import configuration as c
from ipv4_gateway import Gateway
from support import make_resident

class SourceDependencyTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup);self.root=Path(self.temp.name)
        self.path=self.root/'config.json';self.provider=self.root/'hk.yaml'
        def node(name):return {'name':name,'type':'ss','server':'1.1.1.1','port':443,'cipher':'aes-128-gcm','password':'private'}
        self.nodes=[node('Front'),node('Exit')];self.external=[node('Other')]
        self.config={'proxies':self.nodes,'proxy-providers':{'HK':{'path':'hk.yaml'}},'rules':['MATCH,Exit']}
        self.write();self.m={'originalConfig':str(self.path),'uid':501};self.select()
    def write(self):
        self.path.write_text(json.dumps(self.config));self.provider.write_text(json.dumps({'proxies':self.external}))
    def select(self,external=False):
        source=c.read_source(self.m);byname={n['name']:n for n in source['nodes']}
        self.m.update(originalHash=source['hashes'][str(self.path)],sourceHashes=source['hashes'],frontNodeID=byname['Front']['id'],landingNodeID=byname['Other' if external else 'Exit']['id'])
    def test_unselected_cache_change_does_not_mutate_saved_baseline(self):
        before=copy.deepcopy(self.m);self.external[0]['password']='rotated';self.write()
        report=c.validate_protection_sources(self.m)
        self.assertEqual(report['unrelatedCacheChanges'],['hk.yaml']);self.assertEqual(self.m,before)
        self.provider.unlink();self.assertTrue(c.validate_protection_sources(self.m)['selectedNodesMatch'])
    def test_main_rules_node_or_format_change_still_refused(self):
        for mutate in (lambda:self.config['rules'].append('DOMAIN,example.com,DIRECT'),lambda:self.nodes[0].update(password='changed')):
            with self.subTest(mutate=mutate):
                original=self.path.read_bytes();mutate();self.write()
                with self.assertRaisesRegex(ValueError,'主配置'):c.validate_protection_sources(self.m)
                self.path.write_bytes(original)
        self.path.write_bytes(self.path.read_bytes()+b'\n')
        with self.assertRaisesRegex(ValueError,'主配置'):c.validate_protection_sources(self.m)
    def test_selected_external_node_change_removal_duplicate_or_missing_cache_refused(self):
        self.select(external=True);baseline=copy.deepcopy(self.external)
        variants=[[{**baseline[0],'server':'8.8.8.8'}],[],baseline+baseline]
        for variant in variants:
            self.external=variant;self.write()
            with self.assertRaisesRegex(ValueError,'所选'):c.validate_protection_sources(self.m)
        self.provider.unlink()
        with self.assertRaisesRegex(ValueError,'所选'):c.validate_protection_sources(self.m)
    def test_other_node_in_selected_provider_may_update_without_selected_change(self):
        self.select(external=True);self.external.append({**self.external[0],'name':'New','port':444});self.write()
        self.assertTrue(c.validate_protection_sources(self.m)['selectedNodesMatch'])
    def test_reordered_cache_and_format_do_not_change_selected_identity(self):
        self.select(external=True);self.provider.write_text(json.dumps({'proxies':self.external},indent=2))
        self.assertTrue(c.validate_protection_sources(self.m)['selectedNodesMatch'])
    def test_main_change_during_read_is_refused(self):
        source=c.read_source(self.m);source['hashes'][str(self.path)]='changed'
        with patch('configuration.read_source',return_value=source),self.assertRaisesRegex(ValueError,'读取期间'):c.validate_protection_sources(self.m)
    def test_without_selected_nodes_is_refused_explicitly(self):
        self.m.pop('frontNodeID')
        with self.assertRaisesRegex(ValueError,'尚未设定线路'):c.validate_protection_sources(self.m)
        with self.assertRaisesRegex(ValueError,'尚未设定线路'):c.selected_nodes_unchanged(self.m)
    def test_candidate_calls_real_probe_with_bound_gateway_and_trace(self):
        response=Mock(returncode=0,stdout='{"ip":"24.249.30.21"}\n__GUARD_METRICS__{"time_total":0.1}',stderr='')
        resolve=Mock(return_value='1.1.1.1')
        with Gateway(0,1,resolver=resolve,trace_probes=True) as gateway,patch('guard_service.cmd',return_value=response) as curl:
            samples=c.candidate_samples({},gateway)
        self.assertEqual(curl.call_count,2);self.assertEqual(resolve.call_count,2)
        self.assertEqual([s['ip'] for s in samples],['24.249.30.21']*2)
        self.assertTrue(all('gatewayTrace' in s for s in samples))
    def test_installed_guard_entry_uses_scoped_validation_without_rebaselining(self):
        from guard_service import Guard
        g=make_resident(self);g.m=copy.deepcopy(self.m);g.state={}
        self.external[0]['password']='rotated';self.write();before=copy.deepcopy(g.m)
        g.baseline_unchanged()
        self.assertTrue(g.state['sourceValidation']['selectedNodesMatch']);self.assertEqual(g.m,before)
        self.path.write_bytes(self.path.read_bytes()+b'\n')
        with self.assertRaisesRegex(ValueError,'主配置'):g.baseline_unchanged()

if __name__=='__main__':unittest.main()
