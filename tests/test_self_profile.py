"""The on-demand self profile is bounded, read-only and reports both threads."""
import time
import unittest
from unittest.mock import Mock, patch

from resident import Resident
from self_profile import SelfProfile
from support import make_resident


class SelfProfileTests(unittest.TestCase):
    def test_bounds(self):
        for bad in (4, 61, True, '10'):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                SelfProfile(bad)

    def test_profiles_main_and_other_threads(self):
        import threading
        stop = threading.Event()
        def busy_worker():
            while not stop.is_set():
                sum(range(2000))
        worker = threading.Thread(target=busy_worker, daemon=True)
        worker.start()
        p = SelfProfile(5)
        p.deadline = time.monotonic() + 0.4
        end = time.monotonic() + 0.4
        while time.monotonic() < end:
            sorted(range(3000), reverse=True)
        self.assertTrue(p.due())
        result = p.finish()
        stop.set()
        self.assertGreater(result['mainThreadCpuPercent'], 0)
        self.assertTrue(any('sorted' in r['function'] for r in result['mainTopSelf']))
        self.assertGreater(result['otherThreadsBusySamples'], 0)
        self.assertFalse(p.due())

    def test_actions_start_report_and_finish_from_tick(self):
        r = make_resident(self)
        r.state = {'phase': 'PAUSED'}
        r.m = {}
        r.config_job = None
        self.assertEqual(r.action({'action': 'profile-result'}), {'profile': 'none'})
        self.assertEqual(r.action({'action': 'profile-start', 'seconds': 5})['profile'], 'started')
        with self.assertRaisesRegex(RuntimeError, '剖析进行中'):
            r.action({'action': 'profile-start', 'seconds': 5})
        self.assertEqual(r.action({'action': 'profile-result'})['profile'], 'running')
        r.self_profile.deadline = 0
        with patch('resident.continuous', return_value=0.0):
            r.tick()
        done = r.action({'action': 'profile-result'})
        self.assertEqual(done['profile'], 'done')
        self.assertIn('processCpuPercent', done)


if __name__ == '__main__':
    unittest.main()
