import copy,tempfile,unittest
from pathlib import Path
from unittest.mock import patch
from upgrade_resident import require_paused_installation,review_paused_sources
class PausedUpdateTests(unittest.TestCase):
 def test_active_state_never_qualifies_for_program_update(self):
  with tempfile.TemporaryDirectory() as d:
   for phase in ('GUARDED','CHECKING','ORDINARY_LOCKED','COOLDOWN','ERROR'):
    with self.assertRaises(RuntimeError):require_paused_installation({'phase':phase},Path(d))
 def test_paused_with_leftover_resources_is_rejected(self):
  for name in ('armed','pf-owner.json','lab-test-active','owned-santa-rules.json','frozen.json'):
   with tempfile.TemporaryDirectory() as d:
    p=Path(d);(p/name).touch()
    with self.assertRaises(RuntimeError):require_paused_installation({'phase':'PAUSED'},p)
 def test_stale_sources_remain_stale_and_do_not_rebase(self):
  m={'originalHash':'old','frontNodeID':'old-node'};before=copy.deepcopy(m)
  with patch('configuration.selected_nodes_unchanged',side_effect=ValueError('changed')) as check:
   self.assertFalse(review_paused_sources(m)['valid']);self.assertEqual(m,before);check.assert_called_once_with(m)
 def test_unconfigured_install_skips_review(self):
  with patch('configuration.selected_nodes_unchanged') as check:
   self.assertEqual(review_paused_sources({}),{'valid':True,'unconfigured':True});check.assert_not_called()
 def test_io_failure_is_not_silently_treated_as_config_edit(self):
  with patch('configuration.selected_nodes_unchanged',side_effect=PermissionError()):
   with self.assertRaises(PermissionError):review_paused_sources({'frontNodeID':'node'})
if __name__=='__main__':unittest.main()
