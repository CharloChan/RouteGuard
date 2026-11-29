"""Open files: the daemon's limit covers what its gateways may hold, and watchers never leak.
Running out (EMFILE) makes every check fail and trips protection, so this is a stability rule."""
import gc
import os
import resource
import subprocess
import unittest
from unittest.mock import patch

import resident
from ipv4_gateway import DEFAULT_MAX_CONNECTIONS
from network_watch import CoreProcessWatcher


def open_fds():
    gc.collect()
    return len(os.listdir('/dev/fd'))


class FileLimitTests(unittest.TestCase):
    def test_limit_covers_both_gateways_at_capacity_with_room_for_checks(self):
        # Two gateways (exit probes, protected apps); each tunnel holds the app side and the upstream.
        self.assertGreaterEqual(resident.FD_LIMIT, 2 * DEFAULT_MAX_CONNECTIONS * 2 + 512)

    def test_launchd_default_is_raised(self):
        with patch('resident.resource.getrlimit', return_value=(256, resource.RLIM_INFINITY)), patch(
            'resident.resource.setrlimit'
        ) as setrlimit:
            resident.raise_fd_limit()
        setrlimit.assert_called_once_with(resource.RLIMIT_NOFILE, (resident.FD_LIMIT, resource.RLIM_INFINITY))

    def test_enough_already_is_left_alone(self):
        with patch('resident.resource.getrlimit', return_value=(resident.FD_LIMIT, resource.RLIM_INFINITY)), patch(
            'resident.resource.setrlimit'
        ) as setrlimit:
            resident.raise_fd_limit()
        setrlimit.assert_not_called()

    def test_a_hard_limit_too_low_fails_at_start(self):
        with patch('resident.resource.getrlimit', return_value=(256, 1024)), patch('resident.resource.setrlimit'):
            with self.assertRaisesRegex(RuntimeError, 'open-file limit'):
                resident.raise_fd_limit()

    def test_raises_this_process_for_real(self):
        before = resource.getrlimit(resource.RLIMIT_NOFILE)
        self.addCleanup(resource.setrlimit, resource.RLIMIT_NOFILE, before)
        resource.setrlimit(resource.RLIMIT_NOFILE, (256, before[1]))
        resident.raise_fd_limit()
        self.assertGreaterEqual(resource.getrlimit(resource.RLIMIT_NOFILE)[0], resident.FD_LIMIT)


class WatcherDescriptorTests(unittest.TestCase):
    def test_core_watcher_on_a_process_that_is_gone_keeps_no_descriptors(self):
        gone = subprocess.Popen(['/usr/bin/true'])
        gone.wait()
        watcher = CoreProcessWatcher()
        before = open_fds()
        for _ in range(20):
            self.assertFalse(watcher.start(pid=gone.pid))
        self.assertEqual(open_fds(), before)

    def test_core_watcher_start_and_stop_keep_no_descriptors(self):
        live = subprocess.Popen(['/bin/sleep', '30'])
        self.addCleanup(live.wait)
        self.addCleanup(live.kill)
        watcher = CoreProcessWatcher()
        before = open_fds()
        for _ in range(20):
            self.assertTrue(watcher.start(pid=live.pid))
            watcher.stop()
            watcher._thread.join(2)
        self.assertEqual(open_fds(), before)


if __name__ == '__main__':
    unittest.main()
