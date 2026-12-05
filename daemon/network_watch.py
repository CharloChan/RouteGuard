#!/usr/bin/env python3
"""Event-driven macOS network/DHCP/DNS change watcher backed by a single idle `scutil` session.

Consumes 0% CPU while idle and signals immediately (<10 ms) when configd updates IPv4,
DNS, or the watched physical interface, eliminating high-frequency polling forks.
Falls back cleanly to periodic verification if `scutil` is unavailable.
"""
import os
import re
import select
import subprocess
import threading


class NetworkWatcher:
    def __init__(self, interface=None):
        self.interface = interface
        self.changed = threading.Event()
        self._stop = threading.Event()
        self._proc = None
        self._thread = None
        self.active = False

    def start(self, interface=None):
        if interface is not None:
            self.interface = interface
        if not self.interface or not re.fullmatch(r'en\d+', self.interface):
            return False
        self.stop()
        self._stop.clear()
        self.changed.clear()
        try:
            proc = subprocess.Popen(
                ['/usr/sbin/scutil'],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                bufsize=1,
            )
        except OSError:
            return False

        commands = (
            'n.add State:/Network/Global/IPv4\n'
            'n.add State:/Network/Global/DNS\n'
            f'n.add State:/Network/Interface/{self.interface}/IPv4\n'
            f'n.add State:/Network/Interface/{self.interface}/Link\n'
            'n.watch\n'
        )
        try:
            proc.stdin.write(commands)
            proc.stdin.flush()
        except OSError:
            for stream in (proc.stdin, proc.stdout):
                try:
                    if stream:
                        stream.close()
                except OSError:
                    pass
            try:
                proc.kill()
                proc.wait(timeout=1.5)
            except (OSError, subprocess.TimeoutExpired):
                pass
            return False

        self._proc = proc
        self.active = True
        self._thread = threading.Thread(target=self._reader, args=(proc,), daemon=True)
        self._thread.start()
        return True

    def _reader(self, proc):
        try:
            for line in proc.stdout:
                if self._stop.is_set():
                    break
                text = line.strip()
                if 'Permission denied' in text or 'not active' in text:
                    self.active = False
                    break
                if 'notification callback' in text or 'changedKey' in text:
                    self.changed.set()
        except (OSError, ValueError):
            pass
        finally:
            self.active = False
            try:
                if proc.stdout:
                    proc.stdout.close()
            except OSError:
                pass

    def consume_change(self):
        if self.changed.is_set():
            self.changed.clear()
            return True
        return False

    def stop(self):
        self._stop.set()
        self.active = False
        proc = self._proc
        thread = self._thread
        self._proc = None
        self._thread = None
        if proc is not None:
            try:
                if proc.stdin:
                    proc.stdin.close()
            except OSError:
                pass
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except (OSError, subprocess.TimeoutExpired):
                try:
                    proc.kill()
                    proc.wait(timeout=1.5)
                except (OSError, subprocess.TimeoutExpired):
                    pass
            if thread is not None and thread is not threading.current_thread():
                thread.join(timeout=1.0)
            try:
                if proc.stdout and not proc.stdout.closed:
                    proc.stdout.close()
            except (OSError, ValueError):
                pass


class CoreProcessWatcher:
    """Zero-CPU macOS kqueue(EVFILT_PROC/NOTE_EXIT) watcher for the main Clash core PID."""

    def __init__(self, target_path='/Library/Application Support/clash-verge-service/cores/verge-mihomo'):
        self.target_path = target_path
        self.exited = threading.Event()
        self.pid = None
        self.active = False
        self._stop = threading.Event()
        self._thread = None
        self._kq = None
        self._pipe = None

    def start(self, pid=None):
        self.stop()
        if pid is None:
            from guardlib import processes

            found = [p for p, path in processes().items() if path == self.target_path]
            if len(found) != 1:
                return False
            pid = found[0]
        if not hasattr(select, 'kqueue'):
            return False
        self._stop.clear()
        self.exited.clear()
        kq = r_fd = w_fd = None
        try:
            kq = select.kqueue()
            r_fd, w_fd = os.pipe()
            events = [
                select.kevent(
                    int(pid),
                    filter=select.KQ_FILTER_PROC,
                    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                    fflags=select.KQ_NOTE_EXIT,
                ),
                select.kevent(
                    r_fd,
                    filter=select.KQ_FILTER_READ,
                    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                ),
            ]
            kq.control(events, 0, 0)
        except OSError:
            # The process may already be gone (ESRCH): release everything opened for it.
            if kq is not None:
                kq.close()
            for fd in (r_fd, w_fd):
                if fd is not None:
                    os.close(fd)
            return False

        self.pid = int(pid)
        self._kq = kq
        self._pipe = (r_fd, w_fd)
        self.active = True
        self._thread = threading.Thread(target=self._wait, args=(kq, r_fd, int(pid)), daemon=True)
        self._thread.start()
        return True

    def _wait(self, kq, r_fd, pid):
        try:
            triggered = kq.control(None, 2, None)
            if not self._stop.is_set():
                for ev in triggered:
                    if ev.filter == select.KQ_FILTER_PROC and ev.ident == pid:
                        self.exited.set()
                        break
        except OSError:
            pass
        finally:
            self.active = False
            try:
                kq.close()
            except OSError:
                pass
            try:
                os.close(r_fd)
            except OSError:
                pass

    def consume_exit(self):
        if self.exited.is_set():
            self.exited.clear()
            return True
        return False

    def stop(self):
        self._stop.set()
        self.active = False
        self.pid = None
        pipe = self._pipe
        self._pipe = None
        if pipe is not None:
            _, w_fd = pipe
            try:
                os.write(w_fd, b'x')
            except OSError:
                pass
            try:
                os.close(w_fd)
            except OSError:
                pass
