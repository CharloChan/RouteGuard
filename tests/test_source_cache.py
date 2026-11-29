import copy,json,os,unittest
from unittest.mock import patch
import configuration as c
import test_source_dependencies as fixtures

class SourceCacheTests(unittest.TestCase):
    def setUp(self):
        self.fixture=fixtures.SourceDependencyTests();self.fixture.setUp();self.addCleanup(self.fixture.doCleanups)
        self.f=self.fixture;self.cache=c.SourceValidationCache()
    def test_unchanged_bytes_are_hashed_but_yaml_is_not_reparsed(self):
        with patch('configuration.validate_protection_sources',wraps=c.validate_protection_sources) as parse:
            initial=self.cache.check(self.f.m)
            for _ in range(20):self.assertEqual(self.cache.check(self.f.m),initial)
            parse.assert_called_once()
    def test_equal_size_and_mtime_cannot_hide_selected_node_change(self):
        self.f.select(external=True);self.cache.check(self.f.m);info=self.f.provider.stat()
        self.f.provider.write_bytes(self.f.provider.read_bytes().replace(b'private',b'changed'))
        os.utime(self.f.provider,ns=(info.st_atime_ns,info.st_mtime_ns))
        self.assertEqual(self.f.provider.stat().st_size,info.st_size)
        with self.assertRaisesRegex(ValueError,'所选'):self.cache.check(self.f.m)
    def test_unrelated_cache_update_parses_once_without_rebaselining(self):
        self.cache.check(self.f.m);before=copy.deepcopy(self.f.m)
        self.f.external[0]['password']='updated';self.f.write()
        with patch('configuration.validate_protection_sources',wraps=c.validate_protection_sources) as parse:
            self.cache.check(self.f.m);self.cache.check(self.f.m);parse.assert_called_once()
        self.assertEqual(self.f.m,before)
    def test_preferred_file_appearing_cannot_shadow_verified_runtime_file(self):
        self.f.select(external=True);runtime=(self.f.root/'runtime').resolve();runtime.mkdir()
        (runtime/'hk.yaml').write_bytes(self.f.provider.read_bytes());self.f.provider.unlink()
        with patch('configuration.provider_runtime',return_value=runtime):
            self.cache.check(self.f.m)
            self.f.external[0]['password']='changed';self.f.write()
            with self.assertRaisesRegex(ValueError,'所选'):self.cache.check(self.f.m)
    def test_symlink_retarget_outside_provider_root_invalidates_proof(self):
        self.f.select(external=True);self.cache.check(self.f.m)
        target=self.f.root.parent/(self.f.root.name+'-outside.yaml')
        target.write_bytes(self.f.provider.read_bytes());self.addCleanup(lambda:target.unlink(missing_ok=True))
        self.f.provider.unlink();self.f.provider.symlink_to(target)
        with self.assertRaisesRegex(ValueError,'所选'):self.cache.check(self.f.m)
    def test_mutation_during_validation_cannot_be_cached(self):
        original=c.validate_protection_sources
        def change(m):
            result=original(m);self.f.provider.write_text(self.f.provider.read_text()+'\n');return result
        with patch('configuration.validate_protection_sources',side_effect=change),self.assertRaisesRegex(ValueError,'校验期间'):self.cache.check(self.f.m)
        self.assertIsNone(self.cache.report)
    def test_manifest_change_and_deleted_selected_cache_cannot_reuse_proof(self):
        self.cache.check(self.f.m);self.f.m['frontNodeID']='not-present'
        with self.assertRaisesRegex(ValueError,'所选'):self.cache.check(self.f.m)
        self.f.select(external=True);self.cache.check(self.f.m);self.f.provider.unlink()
        with self.assertRaisesRegex(ValueError,'所选'):self.cache.check(self.f.m)
    def test_returned_report_cannot_mutate_cached_proof(self):
        first=self.cache.check(self.f.m);first['selectedNodesMatch']=False
        self.assertTrue(self.cache.check(self.f.m)['selectedNodesMatch'])

if __name__=='__main__':unittest.main()
