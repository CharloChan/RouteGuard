import json,tempfile,unittest
from pathlib import Path
from restore_paused_services import validate_recovered,definition,LABELS
class RestoreTests(unittest.TestCase):
 def test_partial_emergency_recovery_cannot_restart_jobs(self):
  for data in ({},{'pfReleased':True},{'originalConfigRestored':True}):
   with tempfile.TemporaryDirectory() as d:
    p=Path(d);(p/'recovery.json').write_text(json.dumps(data))
    with self.assertRaises(RuntimeError):validate_recovered(p)
 def test_pending_protection_resources_refuse_restart(self):
  for name in ('armed','pf-owner.json','owned-santa-rules.json','frozen.json','lab-test-active'):
   with self.subTest(name=name),tempfile.TemporaryDirectory() as d:
    p=Path(d);(p/'recovery.json').write_text('{"pfReleased":true,"originalConfigRestored":true}');(p/name).touch()
    with self.assertRaisesRegex(RuntimeError,name):validate_recovered(p)
 def test_broken_marker_link_is_not_treated_as_absence(self):
  with tempfile.TemporaryDirectory() as d:
   p=Path(d);(p/'recovery.json').write_text('{"pfReleased":true,"originalConfigRestored":true}');(p/'armed').symlink_to(p/'missing')
   with self.assertRaises(RuntimeError):validate_recovered(p)
 def test_success_does_not_delete_or_rewrite_configuration(self):
  with tempfile.TemporaryDirectory() as d:
   p=Path(d);(p/'recovery.json').write_text('{"pfReleased":true,"originalConfigRestored":true}');(p/'configuration.json').write_text('preserved')
   before={x.name:x.read_bytes() for x in p.iterdir()};validate_recovered(p)
   self.assertEqual(before,{x.name:x.read_bytes() for x in p.iterdir()})
 def test_only_reviewed_resident_jobs_no_legacy_test_runner(self):
  power,resident=[definition(x) for x in LABELS]
  self.assertTrue(power['ProgramArguments'][0].endswith('/SleepFence'))
  self.assertEqual(resident['ProgramArguments'][:2],['/usr/bin/python3','-I']);self.assertTrue(resident['ProgramArguments'][2].endswith('/resident.py'))
  with self.assertRaises(ValueError):definition('other.service')
if __name__=='__main__':unittest.main()
