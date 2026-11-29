"""On-demand, read-only CPU profile of the running daemon, bounded to at most 60 seconds.

The main loop is profiled with cProfile on thread CPU time (functions that only wait cost
nothing). Every other thread is sampled from a helper thread; samples whose innermost frame
is waiting (locks, queues, selectors, sleeps) are counted as idle. Nothing it does changes
protection behaviour.
"""
import cProfile
import collections
import linecache
import os
import pstats
import resource
import sys
import threading
import time

MAX_SECONDS = 60
SAMPLE_INTERVAL = 0.02
_IDLE_FILES = ('threading.py', 'queue.py', 'selectors.py', 'socket.py', 'subprocess.py')


def _waiting(frame):
    if os.path.basename(frame.f_code.co_filename) in _IDLE_FILES:
        return True
    line = linecache.getline(frame.f_code.co_filename, frame.f_lineno)
    return 'sleep(' in line or '.wait(' in line or '.get(timeout' in line


def _location(frame):
    while frame is not None:
        name = frame.f_code.co_filename
        if '/vendor/' not in name and os.path.dirname(name) == os.path.dirname(__file__):
            return f'{os.path.basename(name)}:{frame.f_code.co_name}:{frame.f_lineno}'
        frame = frame.f_back
    return 'other'


class SelfProfile:
    def __init__(self, seconds):
        if not isinstance(seconds, int) or isinstance(seconds, bool) or not 5 <= seconds <= MAX_SECONDS:
            raise ValueError(f'剖析时长需为 5～{MAX_SECONDS} 秒')
        self.seconds = seconds
        self.main_ident = threading.get_ident()
        self.deadline = time.monotonic() + seconds
        self.samples = collections.Counter()
        self.idle_samples = 0
        self.stop = threading.Event()
        self.result = None
        self.profiler = cProfile.Profile(time.thread_time)
        self._cpu0 = self._process_cpu()
        self._main0 = time.thread_time()
        self.sampler = threading.Thread(target=self._sample, daemon=True)
        self.sampler.start()
        self.profiler.enable()  # must be called on the main loop thread

    @staticmethod
    def _process_cpu():
        r = resource.getrusage(resource.RUSAGE_SELF)
        return r.ru_utime + r.ru_stime

    def _sample(self):
        me = threading.get_ident()
        while not self.stop.wait(SAMPLE_INTERVAL):
            for ident, frame in sys._current_frames().items():
                if ident in (me, self.main_ident):
                    continue
                if _waiting(frame):
                    self.idle_samples += 1
                else:
                    self.samples[_location(frame)] += 1

    def due(self):
        return self.result is None and time.monotonic() >= self.deadline

    def finish(self):
        """Called on the main loop thread once due."""
        self.profiler.disable()
        self.stop.set()
        self.sampler.join(1)
        process_cpu = self._process_cpu() - self._cpu0
        main_cpu = time.thread_time() - self._main0
        stats = pstats.Stats(self.profiler)
        rows = []
        for (filename, line, name), (_, calls, tottime, cumtime, _) in stats.stats.items():
            rows.append({'function': f'{os.path.basename(filename)}:{name}:{line}', 'calls': calls,
                         'selfMs': round(tottime * 1000, 1), 'totalMs': round(cumtime * 1000, 1)})
        busy = sum(self.samples.values())
        self.result = {
            'seconds': self.seconds,
            'processCpuPercent': round(process_cpu / self.seconds * 100, 2),
            'mainThreadCpuPercent': round(main_cpu / self.seconds * 100, 2),
            'mainTopSelf': sorted(rows, key=lambda r: -r['selfMs'])[:20],
            'mainTopTotal': sorted(rows, key=lambda r: -r['totalMs'])[:20],
            'otherThreadsBusySamples': busy,
            'otherThreadsIdleSamples': self.idle_samples,
            'otherThreadsTop': [{'location': k, 'samples': v} for k, v in self.samples.most_common(20)],
        }
        return self.result
