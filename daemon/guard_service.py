#!/usr/bin/env python3
"""Root IPC transport, transition lock, log rotation, and base chain management.

Only fixed operations are exposed on the configured local user's Unix socket.
Read-only `status` requests may be served directly from an atomic in-memory snapshot
so UI polling never queues behind long-running state transitions.
"""
import concurrent.futures
import ctypes
import fcntl
import hashlib
import json
import os
import queue
import re
import socket
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from guardlib import (
    ANCHOR,
    BASE,
    BLOCK,
    LABEL,
    PF,
    RUN,
    Firewall,
    PowerInterruption,
    ProcessWatch,
    api,
    atomic,
    cmd,
    connections,
    continuous,
    fence_rules,
    processes,
    protected_processes,
    EXIT_PROBES,
    parse_probe_ip,
)
from ipv4_gateway import Gateway

EVENT_LOG_MAX_BYTES = 5 * 1024 * 1024
STATUS_PID_REFRESH = 5.0
EVENT_LOG_BACKUPS = 3
EXIT_PROBE_TIMEOUT = 8
_MAIN_CORE_NAMES = frozenset({'verge-mihomo', 'mihomo', 'clash', 'clash-meta', 'mihomo-alpha'})


def sidecar_auth_error_hint(m, log_path=None):
    """Inspect recent sidecar warnings for Hysteria2 301/auth rejection to surface a clear diagnosis."""
    if not isinstance(m, dict) or m.get('frontTransport') != 'udp':
        return ''
    path = Path(log_path) if log_path is not None else (BASE / 'core.log')
    try:
        with path.open('rb') as handle:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            handle.seek(max(0, size - 4096))
            tail = handle.read().decode('utf-8', 'ignore').lower()
    except OSError:
        return ''
    if 'authentication failed' in tail or 'status code: 301' in tail or 'status=301' in tail:
        return '（前置 Hysteria2 认证被拒 301，请检查节点密码/订阅，或暂停后重新检查配置刷新节点 IP）'
    return ''


class ControlReply(queue.Queue):
    """One serialized action, with a deadline for admission to the state owner."""

    def __init__(self):
        super().__init__(1)
        self.deadline = time.monotonic() + 120
        self.cancelled = threading.Event()

    def expired(self):
        return self.cancelled.is_set() or time.monotonic() >= self.deadline


@contextmanager
def transition():
    """Cross-process exclusive lock coordinating PF/power transitions with SleepFence."""
    with open(BASE / 'transition.lock', 'a') as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def rotate_log(path, max_bytes=EVENT_LOG_MAX_BYTES, backups=EVENT_LOG_BACKUPS):
    """Keep append-only log files bounded in size with fixed rotated backups."""
    path = Path(path)
    try:
        if not path.exists() or path.stat().st_size < max_bytes:
            return False
    except OSError:
        return False
    for index in range(backups, 0, -1):
        older = path.with_name(f'{path.name}.{index}')
        if index == backups:
            older.unlink(missing_ok=True)
        else:
            newer = path.with_name(f'{path.name}.{index + 1}')
            if older.exists():
                older.replace(newer)
    if backups > 0:
        path.replace(path.with_name(f'{path.name}.1'))
    else:
        path.unlink(missing_ok=True)
    return True


_LEASE_WRITE = threading.Lock()
_LEASE_WIDTH = 24


def write_lease():
    """Update SleepFence's lease in-place using a fixed-width ASCII float.

    A single 24-byte `pwrite` into the existing inode avoids creating and renaming
    a temporary APFS file on every tick (which previously dirtied ~2.15 GB/day of
    SSD pages + metadata journal churn) while remaining single-block atomic.
    """
    with _LEASE_WRITE:
        path = RUN / 'lease'
        payload = f'{continuous():0{_LEASE_WIDTH}.3f}'.encode('ascii')
        fd = os.open(str(path), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            st = os.fstat(fd)
            if (st.st_mode & 0o777) != 0o600:
                os.fchmod(fd, 0o600)
            if st.st_size != len(payload):
                os.ftruncate(fd, len(payload))
            os.pwrite(fd, payload, 0)
        finally:
            os.close(fd)


class LeaseBudget:
    """Keep the SleepFence lease fresh during one declared long step, never past its bound.

    A step that is still running when its budget ends stops being covered, so a hung
    daemon is still caught by SleepFence; only the declared, bounded duration is trusted.
    """

    def __init__(self, writer, interval=1.0):
        self.writer = writer
        self.interval = interval
        self._until = 0.0
        self._lock = threading.Lock()
        self._thread = None

    def _run(self):
        while True:
            time.sleep(self.interval)
            with self._lock:
                covered = continuous() < self._until
            if covered:
                self.writer()

    @contextmanager
    def within(self, seconds):
        with self._lock:
            previous = self._until
            self._until = max(previous, continuous() + seconds)
            if self._thread is None:
                self._thread = threading.Thread(target=self._run, daemon=True)
                self._thread.start()
        self.writer()
        try:
            yield
        finally:
            with self._lock:
                self._until = previous


def request(action, timeout=125, **params):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(timeout)
        sock.connect(str(RUN / 'control.sock'))
        sock.sendall(json.dumps({'action': action, **params}).encode() + b'\n')
        data = b''
        while b'\n' not in data and len(data) < 4 * 1024 * 1024:
            chunk = sock.recv(65536)
            if not chunk:
                break
            data += chunk
        return json.loads(data)


def probe_connectivity_204(gateway_port, core_auth):
    """Diagnostic-only check over the same fixed gateway when both IP services fail.
    Distinguishes 'exit blocks the IP echo services' from 'proxy chain unreachable'; never authorizes traffic.
    """
    args = [
        '/usr/bin/curl',
        '-q',
        '-sS',
        '--max-time',
        '4',
        '--noproxy',
        '',
        '--proxy',
        f'socks5h://127.0.0.1:{gateway_port}',
        '--output',
        '/dev/null',
        '--write-out',
        '%{http_code}',
        'https://www.gstatic.com/generate_204',
    ]
    if core_auth:
        args += ['--proxy-user', core_auth]
    try:
        p = cmd(args, timeout=5, check=False)
        return p.returncode == 0 and p.stdout.strip() == '204'
    except Exception:
        return False

def probe_exit(gateway, gateway_port, core_auth, probes=None, check_204=True, timeout_seconds=EXIT_PROBE_TIMEOUT):
    """One round over selected IP echo services through the fixed gateway, with per-request trace."""
    targets = tuple(probes) if probes is not None else EXIT_PROBES

    def one(item):
        url, host = item
        started = time.monotonic()
        started_at = time.time()
        args = [
            '/usr/bin/curl',
            '-q',
            '-fsS',
            '--max-time',
            str(int(timeout_seconds)),
            '--max-filesize',
            '16384',
            '--noproxy',
            '',
            '--proxy',
            f'socks5h://127.0.0.1:{gateway_port}',
            '--write-out',
            '\n__GUARD_METRICS__%{json}',
            url,
        ]
        if core_auth:
            args += ['--proxy-user', core_auth]
        p = cmd(args, timeout=int(timeout_seconds) + 1, check=False)
        body, _, raw_metrics = p.stdout.partition('\n__GUARD_METRICS__')
        ip = None
        try:
            metrics = json.loads(raw_metrics)
        except ValueError:
            metrics = {}
        if p.returncode == 0:
            ip = parse_probe_ip(body)
        trace = gateway.trace.snapshot(started)
        trace['unidentified'] = [r for r in trace['requests'] if 'host' not in r]
        trace['requests'] = [r for r in trace['requests'] if r.get('host') == host]
        return {
            'service': url,
            'ip': ip,
            'code': p.returncode,
            'error': p.stderr[-200:],
            'startedAt': started_at,
            'finishedAt': time.time(),
            'gatewayTrace': trace,
            'timing': {k: metrics.get(k) for k in ('time_connect', 'time_appconnect', 'time_starttransfer', 'time_total')},
        }

    if len(targets) == 1:
        results = [one(targets[0])]
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(targets))) as pool:
            results = list(pool.map(one, targets))
    if check_204 and results and not any(r.get('code') == 0 and r.get('ip') for r in results):
        c204 = probe_connectivity_204(gateway_port, core_auth)
        for r in results:
            r['connectivity204'] = c204
    return results


class Guard:
    """Shared base providing IPC transport, sidecar lifecycle, probing, and atomic restore."""

    def __init__(self):
        from configuration import SourceValidationCache

        self._pid_cache = None
        self.source_validation_cache = SourceValidationCache()
        self.power_watch = ProcessWatch(BASE / 'SleepFence')
        config_file = BASE / 'configuration.json'
        self.bundle = json.loads(config_file.read_text()) if config_file.exists() else None
        self.m = self.bundle['manifest'] if self.bundle else json.loads((BASE / 'manifest.json').read_text())
        self.fw = Firewall()
        self.events = []
        self.core = None
        self.gateway = None
        self.state = {
            'phase': 'PAUSED',
            'strictLaunchGateAvailable': False,
            'automaticRestoreEnabled': False,
        }
        self.q = queue.Queue()
        self._pause_requested = threading.Event()
        self._probe_index = 0
        self.last_probe = 0
        self.last_tick = continuous()
        self.overlay = (BASE / 'armed').exists()
        self._status_lock = threading.Lock()
        self._cached_status = None
        if (BASE / 'armed').exists():
            self.trip('SERVICE_RESTART')
        self.emit('SERVICE_STARTED')

    def publish_status_cache(self, snap=None):
        data = snap if snap is not None else self.status()
        with self._status_lock:
            self._cached_status = data
        return data

    def cached_status(self):
        with self._status_lock:
            return self._cached_status

    def emit(self, event, **details):
        row = {'at': time.time(), 'continuous': continuous(), 'event': event, **details}
        self.events.append(row)
        if len(self.events) > 200:
            self.events = self.events[-200:]
        log_path = BASE / 'events.jsonl'
        rotate_log(log_path)
        with open(log_path, 'a') as f:
            f.write(json.dumps(row, ensure_ascii=False) + '\n')
        try:
            os.chmod(log_path, 0o600)
        except OSError:
            pass
        snap = self.publish_status_cache()
        atomic(BASE / 'status.json', snap)

    def _protected_pids(self):
        # Display only (the published snapshot); protection decisions always scan live.
        now = continuous()
        cached = self._pid_cache
        if cached is None or now - cached[0] >= STATUS_PID_REFRESH:
            cached = (now, list(protected_processes(self.m)))
            self._pid_cache = cached
        return cached[1]

    def status(self):
        return {
            **self.state,
            'events': self.events[-12:],
            'protectedPids': self._protected_pids(),
        }

    def _terminate_sidecar_process(self):
        if self.core and self.core.poll() is None:
            self.core.terminate()
            try:
                self.core.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.core.kill()
                self.core.wait(timeout=2)
        self.core = None

    def close_chain(self):
        if self.gateway:
            self.gateway.shutdown()
            self.gateway.server_close()
            self.gateway = None
        self._terminate_sidecar_process()

    def _spawn_sidecar_process(self):
        core_log = BASE / 'core.log'
        rotate_log(core_log)
        with open(core_log, 'a') as log:
            try:
                os.chmod(core_log, 0o600)
            except OSError:
                pass
            self.core = subprocess.Popen(
                [str(BASE / 'mihomo'), '-d', str(BASE / 'sidecar'), '-f', str(BASE / 'sidecar.json')],
                stdout=log,
                stderr=log,
            )
        ready_start = continuous()
        deadline = time.monotonic() + 15
        ready_error = 'not started'
        while time.monotonic() < deadline:
            if self.core.poll() is not None:
                raise RuntimeError('fixed core failed')
            try:
                api(self.m, '/version', sidecar=True)
                break
            except Exception as exc:
                ready_error = type(exc).__name__ + ': ' + str(exc)[:180]
                write_lease()
                time.sleep(0.1)
        else:
            raise RuntimeError('fixed core not ready: ' + ready_error)
        self.emit('FIXED_CORE_READY', ms=round((continuous() - ready_start) * 1000))
        os.chmod(RUN / 'core.sock', 0o600)

    def restart_sidecar(self):
        """Recycle only the sidecar Mihomo process (dropping stale pre-sleep QUIC/TCP sessions)
        while preserving gateway ports and main Clash overlay rules."""
        self._terminate_sidecar_process()
        self._spawn_sidecar_process()

    def start_sidecar_and_overlay(self):
        """Start the isolated sidecar Mihomo, probe/business gateways, and apply overlay rules."""
        self.close_chain()
        self._spawn_sidecar_process()

        self.gateway = Gateway(
            self.m['gatewayPort'],
            self.m['sidecarPort'],
            auth=self.core_auth,
            trace_probes=True,
        )
        threading.Thread(target=self.gateway.serve_forever, daemon=True).start()
        self.start_business_gateway()

        self.overlay = True
        write_lease()
        payload_text = (
            json.dumps(self.bundle['overlay'], ensure_ascii=False)
            if self.bundle
            else (BASE / 'overlay.json').read_text()
        )
        api(self.m, '/configs?force=true', 'PUT', {'payload': payload_text})

    def baseline_unchanged(self):
        self.state['sourceValidation'] = self.source_validation_cache.check(self.m)

    def checked(self, key, fn, detail=''):
        health = self.health
        return health.run(key, fn, detail) if health else fn()

    def observed_samples(self, samples):
        self.health.samples(samples, self.m['expectedIP'])

    def check_power_interlock(self):
        marker = RUN / 'sleep-trip'
        if marker.exists():
            raise PowerInterruption(marker.read_text().strip())

    def _touch_lease(self):
        """Renew SleepFence's lease between completed sub-checks while a fence is active."""
        if self.state.get('phase') in ('GUARDED', 'CHECKING', 'WAKE_CHECKING'):
            write_lease()

    def check_structure(self):
        def require(value, reason):
            if not value:
                raise RuntimeError(reason)

        with transition():
            self.check_power_interlock()
            allow_mesh = bool(getattr(self, 'allow_mesh_lan', False))
            expected_fence = (
                fence_rules(self.m, self.fw.maintenance, allow_mesh_lan=True)
                if allow_mesh
                else fence_rules(self.m, self.fw.maintenance)
            )
            self.checked(
                'firewall',
                lambda: require(self.fw.healthy(expected_fence), 'PF disabled or rules missing'),
                'UID 物理锁规则存在（普通用户禁直出物理口，保留 Clash 分流）',
            )
        self._touch_lease()
        self.checked(
            'core',
            lambda: require(self.core and self.core.poll() is None, 'fixed core unavailable'),
            '固定链路核心进程存在',
        )
        self.checked('power', self.power_watch.check, '独立睡眠守护进程存在')
        self.checked('configuration', self.baseline_unchanged, '主配置、规则与所选节点一致')
        cfg = self.checked('main-core', lambda: api(self.m, '/configs'), 'Clash 本机控制接口响应正常')

        def tun_check():
            require(cfg.get('tun', {}).get('enable') and cfg['tun'].get('device') == self.m['tun'], 'TUN disabled or changed')
            require(cmd(['/sbin/ifconfig', self.m['tun']], check=False).returncode == 0, 'TUN missing')
            route = cmd(['/sbin/route', '-n', 'get', '1.1.1.1']).stdout
            require(re.search(r'interface:\s*' + re.escape(self.m['tun']) + r'\s', route), 'TUN route missing')

        self.checked('tun', tun_check, 'TUN 接口及系统路由一致')
        self._touch_lease()

        def app_routes():
            rules = api(self.m, '/rules').get('rules', [])
            from leak_checks import priority_rules_ok

            require(priority_rules_ok(rules, self.m), 'protection rules changed')
            from delegates import delegate_sockets
            from protected_apps import matches_service_domain, owning_app

            # System components (WebKit, login sheets) working for a protected app carry its
            # traffic under a shared system path; they are found by responsible process.
            delegated = delegate_sockets(self.m, heartbeat=self._touch_lease)
            for conn in connections(self.m):
                meta = conn.get('metadata', {})
                proc_path = meta.get('processPath', '')
                owner = delegated.get((meta.get('sourceIP'), str(meta.get('sourcePort'))))
                if (
                    owner
                    or owning_app(proc_path, self.m)
                    or matches_service_domain(meta.get('host', ''), self.m)
                ):
                    chains = conn.get('chains', [])
                    if chains and all(x in ('REJECT', 'REJECT-DROP') for x in chains):
                        continue
                    if owner and 'GUARD_FIXED_V4' not in chains:
                        # Learn the host now so the next activation routes it, then fail.
                        self.observed_delegate_host(owner, meta.get('host'))
                        component = proc_path.rsplit('/', 1)[-1] or '系统组件'
                        raise RuntimeError(f'受保护应用经 {component} 连接 {meta.get("host") or meta.get("destinationIP")} 未走固定链路')
                    if 'GUARD_FIXED_V4' not in chains:
                        name = proc_path.rsplit('/', 1)[-1] or '未知进程'
                        target = meta.get('host') or meta.get('destinationIP') or '未知目标'
                        raise RuntimeError(f'受保护流量未走固定链路：{name} → {target}（线路 {" > ".join(chains) or "无"}）')
            return rules

        rules = self.checked('app-route', app_routes, '优先规则与当前可见应用连接已核对')
        self._touch_lease()

        def chain_check():
            nodes = api(self.m, '/proxies', sidecar=True)['proxies']
            require(nodes.get('GUARD_EXIT', {}).get('dialer-proxy') == 'GUARD_FRONT', 'chain changed')

        self.checked('chain', chain_check, '落地绑定指定前置；不代表逐跳独立连通性检测')
        self._touch_lease()
        return {'configs': cfg, 'rules': rules}

    def probe(self, steady=False):
        if not steady or len(EXIT_PROBES) <= 1:
            return probe_exit(self.gateway, self.m['gatewayPort'], self.core_auth)
        idx = getattr(self, '_probe_index', 0)
        self._probe_index = idx + 1
        primary = EXIT_PROBES[idx % len(EXIT_PROBES)]
        first = probe_exit(self.gateway, self.m['gatewayPort'], self.core_auth, probes=(primary,), check_204=False)
        sample = first[0] if first else {}
        if sample.get('ip') is not None:
            return first
        # Primary provider timed out/errored: immediately cross-check the remaining provider(s)
        # before concluding the chain stalled, avoiding false freezes from single-provider rate limits.
        others = tuple(item for item in EXIT_PROBES if item != primary)
        backup = probe_exit(self.gateway, self.m['gatewayPort'], self.core_auth, probes=others, check_204=False)
        combined = first + backup
        if not any(r.get('code') == 0 and r.get('ip') for r in combined):
            c204 = probe_connectivity_204(self.m['gatewayPort'], self.core_auth)
            for r in combined:
                r['connectivity204'] = c204
        return combined

    def _main_core_running(self):
        """Return True if any non-sidecar Mihomo/Clash main proxy core process is currently alive."""
        procs = processes()
        configured = str((self.m or {}).get('proxyCorePath') or '').strip()
        for path in procs.values():
            if not path or '/LocalRouteGuard/' in path:
                continue
            if configured and path == configured:
                return True
            if Path(path).name.lower() in _MAIN_CORE_NAMES:
                return True
        return False

    def restore_chain(self, allow_dead_core=False):
        if self.overlay:
            disk = Path(self.m['originalConfig'])
            payload = disk.read_text()
            snapshot = hashlib.sha256(payload.encode()).hexdigest()
            try:
                api(self.m, '/configs?force=true', 'PUT', {'payload': payload})
            except (FileNotFoundError, ConnectionRefusedError):
                if allow_dead_core and not self._main_core_running():
                    # Explicit user pause while main proxy core is completely stopped:
                    # no in-memory overlay exists and originalConfig on disk is untouched.
                    self.overlay = False
                    self.emit('ORIGINAL_CONFIGURATION_SKIPPED_CORE_STOPPED')
                    cmd(['/usr/bin/dscacheutil', '-flushcache'], check=False)
                    cmd(['/usr/bin/killall', '-HUP', 'mDNSResponder'], check=False)
                    self.close_chain()
                    return
                raise
            if hashlib.sha256(disk.read_bytes()).hexdigest() != snapshot:
                raise RuntimeError('configuration changed during restore')
            restored = api(self.m, '/rules').get('rules', [])
            if any(r.get('proxy') == 'GUARD_FIXED_V4' for r in restored):
                raise RuntimeError('original rules not restored')
            self.overlay = False
            self.emit('ORIGINAL_CONFIGURATION_RESTORED')
            cmd(['/usr/bin/dscacheutil', '-flushcache'], check=False)
            cmd(['/usr/bin/killall', '-HUP', 'mDNSResponder'], check=False)
        self.close_chain()

    def restoration_ready(self):
        if not self.overlay:
            return True
        try:
            version = api(self.m, '/version')
        except (FileNotFoundError, ConnectionRefusedError):
            return False
        if not isinstance(version, dict) or not isinstance(version.get('version'), str) or not version['version']:
            raise RuntimeError('主核心就绪响应无效，未解除阻断')
        return True

    def release_and_restore(self, release, allow_dead_core=False):
        monitor = self.connectivity
        if monitor:
            monitor.invalidate()
        with transition():
            try:
                release()
                self.state.update(
                    phase='RESTORING',
                    networkReleased=True,
                    networkRestored=False,
                    networkReleasedAt=continuous(),
                )
                write_lease()
                self.emit('NETWORK_RELEASED_CONFIGURATION_PENDING')
                if allow_dead_core:
                    self.restore_chain(allow_dead_core=True)
                else:
                    self.restore_chain()
                self.state.pop('recoveryFailure', None)
                write_lease()
            except Exception as error:
                self.state.update(
                    phase='ERROR',
                    networkReleased=False,
                    networkRestored=False,
                    reason='恢复失败，网络阻断待核验',
                    recoveryFailure={'at': time.time(), 'reason': str(error), 'blockVerified': False},
                )
                (BASE / 'armed').touch(mode=0o600)
                self.fw.load(BLOCK)
                if not self.fw.healthy(BLOCK):
                    raise RuntimeError('恢复失败后未能核实阻断规则') from error
                self.state['recoveryFailure']['blockVerified'] = True
                self.state.update(
                    phase='ERROR',
                    networkReleased=False,
                    networkRestored=False,
                    reason='恢复配置失败，已重新阻断：' + str(error),
                )
                self.emit('RESTORE_FAILED_NETWORK_REBLOCKED', reason=str(error))
                raise

    def pause(self):
        with transition():
            if (BASE / 'armed').exists():
                self.fw.load(BLOCK)

        def release():
            (BASE / 'armed').unlink(missing_ok=True)
            self.fw.release()

        self.release_and_restore(release, allow_dead_core=True)
        self.state.update(phase='PAUSED', reason=None, networkReleased=True, networkRestored=False)
        self.verify_ordinary_connectivity()
        self.emit('PAUSED_NETWORK_RELEASED')

    def action(self, name):
        if isinstance(name, dict):
            name = name['action']
        if name == 'status':
            return self.status()
        if name == 'diagnostics':
            return {
                'status': self.status(),
                'pfEnabled': self.fw.healthy() if (BASE / 'pf-owner.json').exists() else None,
                'dnsCache': {'queries': self.gateway.resolve.queries, 'hits': self.gateway.resolve.hits} if self.gateway else None,
                'powerHelperRunning': str(BASE / 'SleepFence') in processes().values(),
                'ownRules': cmd([PF, '-a', ANCHOR, '-vvsr']).stdout,
                'powerJob': cmd(['/bin/launchctl', 'print', 'system/' + LABEL + '.power'], check=False).stdout[-800:],
            }
        raise ValueError('unsupported action')

    def control_client(self, client, slots):
        """Serve read-only status from atomic snapshot without blocking on state-owner queue."""
        result = None
        try:
            client.settimeout(3)
            uid = ctypes.c_uint()
            gid = ctypes.c_uint()
            if ctypes.CDLL(None).getpeereid(client.fileno(), ctypes.byref(uid), ctypes.byref(gid)) or uid.value not in (0, self.m['uid']):
                raise PermissionError('peer rejected')
            data = b''
            while b'\n' not in data and len(data) < 16384:
                chunk = client.recv(1024)
                if not chunk:
                    break
                data += chunk
            obj = json.loads(data)
            if b'\n' not in data or not isinstance(obj, dict) or not isinstance(obj.get('action'), str) or len(data) > 16384:
                raise ValueError('invalid request')

            # Fast path: serve read-only status from latest published snapshot without queueing.
            if obj == {'action': 'status'}:
                snap = self.cached_status()
                if snap is not None:
                    client.sendall(json.dumps(snap, ensure_ascii=False).encode() + b'\n')
                    return

            if obj.get('action') == 'pause':
                # Signal any in-flight start/wake/verify step to abort promptly so pause never queues for minutes.
                self._pause_requested.set()
            result = ControlReply()
            self.q.put((obj, result))
            reply = result.get(timeout=120)
            client.sendall(json.dumps(reply, ensure_ascii=False).encode() + b'\n')
        except Exception:
            try:
                client.sendall(b'{"error":"control request failed"}\n')
            except OSError:
                pass
        finally:
            if result:
                result.cancelled.set()
            client.close()
            slots.release()

    def accept_controls(self, server_sock, stop=None):
        slots = threading.BoundedSemaphore(32)
        server_sock.settimeout(0.25)
        while stop is None or not stop.is_set():
            try:
                client, _ = server_sock.accept()
            except socket.timeout:
                continue
            if not slots.acquire(blocking=False):
                try:
                    client.sendall(b'{"error":"control capacity exceeded"}\n')
                except OSError:
                    pass
                finally:
                    client.close()
                continue
            threading.Thread(target=self.control_client, args=(client, slots), daemon=True).start()

    def socket_loop(self):
        path = RUN / 'control.sock'
        path.unlink(missing_ok=True)
        with socket.socket(socket.AF_UNIX) as server_sock:
            server_sock.bind(str(path))
            os.chown(path, self.m['uid'], self.m['gid'])
            os.chmod(path, 0o600)
            server_sock.listen(128)
            self.accept_controls(server_sock)
