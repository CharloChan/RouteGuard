"""Declared lease budgets: long steps keep SleepFence's lease fresh only within their bound."""
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import MagicMock, Mock, patch

import guard_service
import resident
from guard_service import LeaseBudget, write_lease
from resident import Resident
from support import make_resident


class LeaseBudgetTests(unittest.TestCase):
    def test_lease_is_refreshed_only_until_the_declared_bound(self):
        writes = []
        budget = LeaseBudget(lambda: writes.append(time.monotonic()), interval=0.03)
        with budget.within(0.5):
            start = time.monotonic()
            time.sleep(0.95)
        late = [t for t in writes if t - start > 0.65]
        self.assertGreater(len(writes), 3)
        self.assertEqual(late, [])

    def test_leaving_the_step_stops_coverage(self):
        writes = []
        budget = LeaseBudget(lambda: writes.append(1), interval=0.02)
        with budget.within(10):
            time.sleep(0.15)
        count = len(writes)
        time.sleep(0.20)
        self.assertGreater(count, 0)
        self.assertEqual(len(writes), count)

    def test_long_steps_declare_their_budgets(self):
        cases = (
            ('arm', '_arm', (), resident.ARM_LEASE_BUDGET),
            ('recheck_hold', '_recheck_hold', (), resident.RECHECK_LEASE_BUDGET),
            ('_handle_transient_probe_timeout', '_verify_transient', ([],), resident.VERIFY_LEASE_BUDGET),
        )
        for outer, inner, args, seconds in cases:
            with self.subTest(step=outer):
                r = make_resident(self)
                r.lease_budget = Mock()
                r.lease_budget.within.return_value = MagicMock()
                setattr(r, inner, Mock(return_value='done'))
                self.assertEqual(getattr(r, outer)(*args), 'done')
                r.lease_budget.within.assert_called_once_with(seconds)

    def test_budgets_stay_below_a_minute_scale_bound(self):
        # Coverage is bounded: a hung daemon is still caught within a few minutes at most.
        for value in (resident.VERIFY_LEASE_BUDGET, resident.RECHECK_LEASE_BUDGET, resident.ARM_LEASE_BUDGET):
            self.assertLessEqual(value, 180)

    def test_write_lease_updates_fixed_width_file_in_place_without_inode_churn(self):
        with tempfile.TemporaryDirectory() as d:
            run = Path(d)
            lease = run / 'lease'
            # Simulate legacy longer variable-length lease file before upgrade.
            lease.write_text('123456.789123456789123456789')
            with patch.object(guard_service, 'RUN', run), patch.object(guard_service, 'continuous', return_value=12345.678):
                write_lease()
            st1 = lease.stat()
            text1 = lease.read_text()
            self.assertEqual(len(text1), guard_service._LEASE_WIDTH)
            self.assertEqual(text1, text1.strip())
            self.assertAlmostEqual(float(text1), 12345.678, places=3)
            self.assertEqual(st1.st_mode & 0o777, 0o600)

            with patch.object(guard_service, 'RUN', run), patch.object(guard_service, 'continuous', return_value=98765.432):
                write_lease()
            st2 = lease.stat()
            text2 = lease.read_text()
            self.assertEqual(st1.st_ino, st2.st_ino)
            self.assertEqual(len(text2), guard_service._LEASE_WIDTH)
            self.assertAlmostEqual(float(text2), 98765.432, places=3)
            self.assertFalse((run / 'lease.tmp').exists())


if __name__ == '__main__':
    unittest.main()
