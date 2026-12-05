"""Learn which hostnames each protected app's system delegates use, from Clash's connection records.

Only connections made by system components (/System/..., such as WebKit networking or login sheets)
attributed via macOS responsible-process lookup are learned into per-app rules. Connections made by
the protected app's own processes are already routed by PROCESS-PATH-REGEX and are NEVER turned into
global DOMAIN-SUFFIX rules (preventing embedded browsers or AI agents from hijacking arbitrary
websites for the entire Mac).

A host seen only from a protected app's system delegates (and not dismissed by the user) is applied
at the next activation as a DOMAIN-SUFFIX rule on that exact host. A host also seen from any
non-protected process is shared and never applied.
"""
import json
import threading
import time

from guardlib import atomic
from protected_apps import _DOMAIN, owning_app

SCHEMA_VERSION = 2
RETENTION_SECONDS = 30 * 86400
MAX_HOSTS_PER_APP = 64
MAX_SHARED_HOSTS = 5000
MAX_DISMISSED_PER_APP = 256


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
        self.dismissed = {}
        self.load_error = None
        self.migrated_from_v1 = False
        # Status is published every second; classification is recomputed only after changes.
        self._exclusive_cache = {}
        if path.exists():
            try:
                data = json.loads(path.read_text())
                version = int(data.get('version', 1))
                self.shared = dict(data.get('shared', {}))
                if version < SCHEMA_VERSION:
                    # Schema v1 learned every host visited by a protected app's own process
                    # (polluting global rules with arbitrary websites browsed inside an app).
                    # Drop legacy per-app entries cleanly while keeping shared-host observations.
                    self.apps = {}
                    self.dismissed = {}
                    self.migrated_from_v1 = True
                else:
                    self.apps = {k: dict(v) for k, v in data.get('apps', {}).items()}
                    self.dismissed = {k: dict(v) for k, v in data.get('dismissed', {}).items()}
            except (OSError, ValueError, TypeError, AttributeError) as error:
                # Learning restarts from empty; reported in status rather than hidden.
                self.apps, self.shared, self.dismissed = {}, {}, {}
                self.load_error = '已学习网域记录无法读取，已重新开始学习：' + str(error)[:120]
        if self.migrated_from_v1:
            try:
                self.save()
            except OSError:
                pass

    def record(self, owner, host, now=None):
        host = clean_host(host)
        if not host:
            return False
        now = time.time() if now is None else now
        with self.lock:
            if owner and host in self.dismissed.get(owner, {}):
                return False
            bucket = self.apps.setdefault(owner, {}) if owner else self.shared
            if host not in bucket:
                self._exclusive_cache = {}
            bucket[host] = now
        return True

    def observe(self, connections, m, sockets, now=None):
        now = time.time() if now is None else now
        for conn in connections:
            meta = conn.get('metadata', {})
            host = meta.get('host')
            delegate_owner = sockets.get((meta.get('sourceIP'), str(meta.get('sourcePort'))))
            if delegate_owner:
                self.record(delegate_owner, host, now)
            elif owning_app(meta.get('processPath', ''), m):
                # Protected app's own process is already matched by PROCESS-PATH-REGEX:
                # never widen its visited hosts into global DOMAIN-SUFFIX rules, and never
                # mark them as shared so its own delegates can still learn its service hosts.
                continue
            else:
                self.record(None, host, now)
        self._prune(now)
        self.save()

    def remove(self, app, host, now=None):
        host = clean_host(host)
        if not app or not host:
            return False
        now = time.time() if now is None else now
        with self.lock:
            removed = self.apps.get(app, {}).pop(host, None) is not None
            dismissed = self.dismissed.setdefault(app, {})
            dismissed[host] = now
            if len(dismissed) > MAX_DISMISSED_PER_APP:
                self.dismissed[app] = dict(sorted(dismissed.items(), key=lambda x: -x[1])[:MAX_DISMISSED_PER_APP])
            self._exclusive_cache = {}
        self.save()
        return removed

    def clear(self, app=None):
        with self.lock:
            if app is None:
                self.apps = {}
                self.dismissed = {}
            else:
                self.apps.pop(app, None)
                self.dismissed.pop(app, None)
            self._exclusive_cache = {}
        self.save()

    def _prune(self, now):
        cutoff = now - RETENTION_SECONDS
        with self.lock:
            for app in list(self.apps):
                hosts = {h: t for h, t in self.apps[app].items() if t >= cutoff}
                self.apps[app] = dict(sorted(hosts.items(), key=lambda x: -x[1])[: MAX_HOSTS_PER_APP * 4])
            shared = {h: t for h, t in self.shared.items() if t >= cutoff}
            self.shared = dict(sorted(shared.items(), key=lambda x: -x[1])[:MAX_SHARED_HOSTS])
            for app in list(self.dismissed):
                items = {h: t for h, t in self.dismissed[app].items() if t >= cutoff}
                self.dismissed[app] = dict(sorted(items.items(), key=lambda x: -x[1])[:MAX_DISMISSED_PER_APP])
            self._exclusive_cache = {}

    def save(self):
        # Writers run on the main loop and on the learning job; they share one temp file.
        with self.lock:
            atomic(
                self.path,
                {
                    'version': SCHEMA_VERSION,
                    'apps': self.apps,
                    'shared': self.shared,
                    'dismissed': self.dismissed,
                },
            )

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
            dismissed = self.dismissed.get(app, {})
            # A rule on host would capture a shared host if host equals it or is its parent.
            result = [host for host, _ in hosts if host not in covered and host not in dismissed][:MAX_HOSTS_PER_APP]
            self._exclusive_cache[app] = result
            return result

    def exclusive_map(self, m):
        return {a['path']: self.exclusive(a['path']) for a in (m or {}).get('apps', [])}
