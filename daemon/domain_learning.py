"""Learn which hostnames each protected app uses, from Clash's own connection records.

A host seen only from a protected app (its processes or its system delegates) is exclusive
and applied automatically at the next activation, as a DOMAIN-SUFFIX rule on that exact host.
A host also seen from any other process is shared and never applied: routing it would move
other apps' traffic too. Exact hosts are learned (no registrable-domain grouping), so a rule
can never widen to a public suffix.
"""
import json
import threading
import time

from guardlib import atomic
from protected_apps import _DOMAIN, owning_app

RETENTION_SECONDS = 30 * 86400
MAX_HOSTS_PER_APP = 64
MAX_SHARED_HOSTS = 5000


def clean_host(value):
    host = (value or '').strip().lower().rstrip('.')
    return host if _DOMAIN.fullmatch(host) else None


def _suffixes(host):
    """host and every parent: a rule on any of them would also capture host."""
    labels = host.split('.')
    return {'.'.join(labels[i:]) for i in range(len(labels))}


class DomainLearner:
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.apps = {}
        self.shared = {}
        self.load_error = None
        # Status is published every second; classification is recomputed only after changes.
        self._exclusive_cache = {}
        if path.exists():
            try:
                data = json.loads(path.read_text())
                self.apps = {k: dict(v) for k, v in data.get('apps', {}).items()}
                self.shared = dict(data.get('shared', {}))
            except (OSError, ValueError, AttributeError) as error:
                # Learning restarts from empty; reported in status rather than hidden.
                self.apps, self.shared = {}, {}
                self.load_error = '已学习网域记录无法读取，已重新开始学习：' + str(error)[:120]

    def record(self, owner, host, now=None):
        host = clean_host(host)
        if not host:
            return False
        now = time.time() if now is None else now
        with self.lock:
            bucket = self.apps.setdefault(owner, {}) if owner else self.shared
            if host not in bucket:
                self._exclusive_cache = {}
            bucket[host] = now
        return True

    def observe(self, connections, m, sockets, now=None):
        now = time.time() if now is None else now
        for conn in connections:
            meta = conn.get('metadata', {})
            owner = owning_app(meta.get('processPath', ''), m) or sockets.get((meta.get('sourceIP'), str(meta.get('sourcePort'))))
            self.record(owner, meta.get('host'), now)
        self._prune(now)
        self.save()

    def _prune(self, now):
        cutoff = now - RETENTION_SECONDS
        with self.lock:
            for app in list(self.apps):
                hosts = {h: t for h, t in self.apps[app].items() if t >= cutoff}
                self.apps[app] = dict(sorted(hosts.items(), key=lambda x: -x[1])[: MAX_HOSTS_PER_APP * 4])
            shared = {h: t for h, t in self.shared.items() if t >= cutoff}
            self.shared = dict(sorted(shared.items(), key=lambda x: -x[1])[:MAX_SHARED_HOSTS])
            self._exclusive_cache = {}

    def save(self):
        # Writers run on the main loop and on the learning job; they share one temp file.
        with self.lock:
            atomic(self.path, {'apps': self.apps, 'shared': self.shared})

    def exclusive(self, app):
        with self.lock:
            cached = self._exclusive_cache.get(app)
            if cached is not None:
                return cached
            hosts = sorted(self.apps.get(app, {}).items(), key=lambda x: -x[1])
            covered = self._exclusive_cache.get(None)
            if covered is None:
                covered = set()
                for other in self.shared:
                    covered |= _suffixes(other)
                self._exclusive_cache[None] = covered
            # A rule on host would capture a shared host if host equals it or is its parent.
            result = [host for host, _ in hosts if host not in covered][:MAX_HOSTS_PER_APP]
            self._exclusive_cache[app] = result
            return result

    def exclusive_map(self, m):
        return {a['path']: self.exclusive(a['path']) for a in (m or {}).get('apps', [])}
