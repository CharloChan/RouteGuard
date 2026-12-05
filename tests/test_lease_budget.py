"""Declared lease budgets: long steps keep SleepFence's lease fresh only within their bound."""
import time
import unittest
from unittest.mock import MagicMock, Mock

import resident
from guard_service import LeaseBudget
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


if __name__ == '__main__':
    unittest.main()
