import json,os,tempfile,unittest
from pathlib import Path
from unittest.mock import Mock,patch
import guardlib as g
from boot_runtime import prepare_runtime
from resident import Resident
from support import make_resident
BOOT='11111111-1111-1111-1111-111111111111'
OLD='22222222-2222-2222-2222-222222222222'
class BootTests(unittest.TestCase):
    def test_volatile_objects_recreated_without_other_daemon(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);base=root/'base';base.mkdir();(base/'GuardExecCanary').write_bytes(b'execution canary')
            run=root/'run';prepare_runtime(base,run,os.getuid())
            self.assertEqual((run/'GuardExecCanary').read_bytes(),b'execution canary')
            self.assertEqual(run.stat().st_mode&0o777,0o755)
            self.assertEqual((run/'GuardExecCanary').stat().st_mode&0o777,0o755)
            prepare_runtime(base,run,os.getuid())
    def test_untrusted_runtime_and_symlinks_refused(self):
        for kind in ('directory-link','writable-directory','canary-link','writable-canary'):
            with self.subTest(kind=kind),tempfile.TemporaryDirectory() as d:
                root=Path(d);base=root/'base';base.mkdir();(base/'GuardExecCanary').write_bytes(b'canary');run=root/'run'
                if kind=='directory-link':run.symlink_to(base)
                else:
                    run.mkdir()
                    if kind=='writable-directory':run.chmod(0o777)
                    elif kind=='canary-link':(run/'GuardExecCanary').symlink_to(base/'GuardExecCanary')
                    else:(run/'GuardExecCanary').write_bytes(b'bad');(run/'GuardExecCanary').chmod(0o777)
                with self.assertRaises(RuntimeError):prepare_runtime(base,run,os.getuid())
    def test_armed_boot_fence_precedes_canary_publication(self):
        with tempfile.TemporaryDirectory() as d,patch('boot_runtime.Firewall') as firewall:
            root=Path(d);(root/'armed').touch();(root/'GuardExecCanary').write_bytes(b'canary');run=root/'run'
            def fence(rules):self.assertEqual(rules,g.BLOCK);self.assertFalse((run/'GuardExecCanary').exists())
            firewall.return_value.load.side_effect=fence
            prepare_runtime(root,run,os.getuid());firewall.return_value.load.assert_called_once_with(g.BLOCK)
    def test_fence_failure_stops_startup(self):
        with tempfile.TemporaryDirectory() as d,patch('boot_runtime.Firewall') as firewall:
            root=Path(d);(root/'armed').touch();(root/'GuardExecCanary').write_bytes(b'canary')
            firewall.return_value.load.side_effect=RuntimeError('PF refused')
            with self.assertRaisesRegex(RuntimeError,'PF refused'):prepare_runtime(root,root/'run',os.getuid())
            self.assertFalse((root/'run/GuardExecCanary').exists())
    def pf_case(self,owner,enabled):
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        base=Path(temp.name);patcher=patch('guardlib.BASE',base);patcher.start();self.addCleanup(patcher.stop)
        fw=g.Firewall();fw.preflight=Mock();fw.healthy=Mock(return_value=True)
        if owner:fw.state.write_text(json.dumps(owner))
        calls=[]
        def command(args,*a,**k):
            calls.append(args)
            if args==[g.PF,'-s','info']:return Mock(stdout='Status: '+('Enabled' if enabled else 'Disabled'),stderr='')
            if args==[g.PF,'-E']:return Mock(stdout='',stderr='Token : 456')
            return Mock(stdout='',stderr='')
        with patch('guardlib.boot_session',return_value=BOOT),patch('guardlib.cmd',side_effect=command):fw.load(g.BLOCK)
        return fw,calls
    def test_old_boot_token_is_replaced_after_rule_install(self):
        for enabled in (False,True):
            with self.subTest(enabled=enabled):
                fw,calls=self.pf_case({'token':'123','bootSession':OLD},enabled)
                self.assertEqual(json.loads(fw.state.read_text())['token'],'456')
                self.assertLess(calls.index([g.PF,'-a',g.ANCHOR,'-f','-']),calls.index([g.PF,'-E']))
                self.assertNotIn([g.PF,'-X','123'],calls)
    def test_disabled_pf_is_enabled_even_with_current_disk_owner(self):
        fw,calls=self.pf_case({'token':'123','bootSession':BOOT},False);self.assertIn([g.PF,'-E'],calls)
    def test_live_same_boot_owner_does_not_acquire_extra_references(self):
        fw,calls=self.pf_case({'token':'123','bootSession':BOOT},True)
        self.assertNotIn([g.PF,'-E'],calls);self.assertEqual(json.loads(fw.state.read_text())['token'],'123')
    def test_release_never_uses_other_boots_token(self):
        with tempfile.TemporaryDirectory() as d,patch('guardlib.BASE',Path(d)),patch('guardlib.boot_session',return_value=BOOT),patch('guardlib.cmd',return_value=Mock(stdout='')) as command:
            fw=g.Firewall();fw.state.write_text(json.dumps({'token':'123','bootSession':OLD}));fw.release()
            self.assertNotIn([g.PF,'-X','123'],[c.args[0] for c in command.call_args_list])
    def test_resident_constructor_keeps_restart_gate_result(self):
        import guard_service
        base_init=guard_service.Guard.__init__
        def restarted(self):
            base_init(self);self.state.update(phase='COOLDOWN',strictLaunchGateAvailable=True)
        with patch('guard_service.Guard.__init__',restarted):
            r=make_resident(self)
        self.assertEqual((r.state['phase'],r.state['strictLaunchGateAvailable']),('COOLDOWN',True))
if __name__=='__main__':unittest.main()
