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
import signal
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
    NetworkNotReady,
    PowerInterruption,
    ProcessWatch,
    api,
    atomic,
    cmd,
    close_protected_connections,
    connections,
    continuous,
    current_dhcp,
    fence_rules,
    physical_network,
    processes,
    protected_processes,
    stop_protected_apps,
    EXIT_PROBES,
    parse_probe_ip,
)
from ipv4_gateway import Gateway

EVENT_LOG_MAX_BYTES = 5 * 1024 * 1024
STATUS_PID_REFRESH = 5.0
EVENT_LOG_BACKUPS = 3


class ControlReply(queue.Queue):
    """One serialized action, with a deadline for admission to the state owner."""

    def __init__(self):
        super().__init__(1)
        self.deadline = time.monotonic() + 50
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


def write_lease():
    with _LEASE_WRITE:
        tmp = RUN / 'lease.tmp'
        tmp.write_text(str(continuous()))
        tmp.chmod(0o600)
        tmp.replace(RUN / 'lease')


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


def request(action, timeout=55, **params):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(timeout)
        sock.connect(str(RUN / 'control.sock'))
        sock.sendall(json.dumps({'action': action, **params}).encode() + b'\n')
        data = b''
        while b'\n' not in data and len(data) < 1024 * 1024:
            chunk = sock.recv(65536)
            if not chunk:
                break
            data += chunk
        return json.loads(data)


class Guard:
    """Shared base providing IPC transport, sidecar lifecycle, probing, and atomic restore."""

    def __init__(self):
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
        cached = getattr(self, '_pid_cache', None)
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

    def close_chain(self):
        if self.gateway:
            self.gateway.shutdown()
            self.gateway.server_close()
            self.gateway = None
        if self.core and self.core.poll() is None:
            self.core.terminate()
            try:
                self.core.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.core.kill()
                self.core.wait(timeout=2)
        self.core = None

    def start_sidecar_and_overlay(self):
        """Start the isolated sidecar Mihomo, probe/business gateways, and apply overlay rules."""
        self.close_chain()
        with open(BASE / 'core.log', 'a') as log:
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

        self.gateway = Gateway(
            self.m['gatewayPort'],
            self.m['sidecarPort'],
            auth=getattr(self, 'core_auth', None),
            trace_probes=True,
        )
        threading.Thread(target=self.gateway.serve_forever, daemon=True).start()
        if hasattr(self, 'start_business_gateway'):
            self.start_business_gateway()

        self.overlay = True
        write_lease()
        payload_text = (
            json.dumps(self.bundle['overlay'], ensure_ascii=False)
            if self.bundle
            else (BASE / 'overlay.json').read_text()
        )
        api(self.m, '/configs?force=true', 'PUT', {'payload': payload_text})

    def trip(self, reason):
        start = continuous()
        with transition():
            (BASE / 'armed').touch(mode=0o600)
            self.fw.load(BLOCK)
        if reason == 'sleep':
            self.state.update(phase='SLEEP_HOLD', reason='SLEEP_PENDING_RECHECK', blockedAt=continuous())
            self.emit('SLEEP_HELD')
            return
        self.state.update(phase='BLOCKED', reason=str(reason), blockedAt=continuous())
        killed = stop_protected_apps(self.m)
        self.state['apps'] = killed
        self.emit('TRIPPED', reason=str(reason), blockThenKillMs=round((continuous() - start) * 1000), **killed)

    def baseline_unchanged(self):
        from configuration import SourceValidationCache

        if not hasattr(self, 'source_validation_cache'):
            self.source_validation_cache = SourceValidationCache()
        self.state['sourceValidation'] = self.source_validation_cache.check(self.m)

    def observed_delegate_host(self, owner, host):
        """Hook for the resident's domain learner; the base service does not learn."""

    def checked(self, key, fn, detail=''):
        health = getattr(self, 'health', None)
        return health.run(key, fn, detail) if health else fn()

    def observed_samples(self, samples):
        if getattr(self, 'health', None):
            self.health.samples(samples, self.m['expectedIP'])

    def check_power_interlock(self):
        marker = RUN / 'sleep-trip'
        if marker.exists():
            raise PowerInterruption(marker.read_text().strip())

    def check_structure(self):
        def require(value, reason):
            if not value:
                raise RuntimeError(reason)

        with transition():
            self.check_power_interlock()
            self.checked(
                'firewall',
                lambda: require(self.fw.healthy(fence_rules(self.m, self.fw.maintenance)), 'PF disabled or rules missing'),
                'UID 物理锁规则存在（普通用户禁直出物理口，保留 Clash 分流）',
            )
        self.checked(
            'core',
            lambda: require(self.core and self.core.poll() is None, 'fixed core unavailable'),
            '固定链路核心进程存在',
        )
        if not hasattr(self, 'power_watch'):
            self.power_watch = ProcessWatch(BASE / 'SleepFence')
        self.checked('power', self.power_watch.check, '独立睡眠守护进程存在')
        self.checked('configuration', self.baseline_unchanged, '主配置、规则与所选节点一致')
        cfg = self.checked('main-core', lambda: api(self.m, '/configs'), 'Clash 本机控制接口响应正常')

        def tun_check():
            require(cfg.get('tun', {}).get('enable') and cfg['tun'].get('device') == self.m['tun'], 'TUN disabled or changed')
            require(cmd(['/sbin/ifconfig', self.m['tun']], check=False).returncode == 0, 'TUN missing')
            route = cmd(['/sbin/route', '-n', 'get', '1.1.1.1']).stdout
            require(re.search(r'interface:\s*' + re.escape(self.m['tun']) + r'\s', route), 'TUN route missing')

        self.checked('tun', tun_check, 'TUN 接口及系统路由一致')

        def app_routes():
            rules = api(self.m, '/rules').get('rules', [])
            from leak_checks import priority_rules_ok

            require(priority_rules_ok(rules, self.m), 'protection rules changed')
            from delegates import delegate_sockets
            from protected_apps import matches_service_domain, owning_app

            # System components (WebKit, login sheets) working for a protected app carry its
            # traffic under a shared system path; they are found by responsible process.
            delegated = delegate_sockets(self.m)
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

        def chain_check():
            nodes = api(self.m, '/proxies', sidecar=True)['proxies']
            require(nodes.get('GUARD_EXIT', {}).get('dialer-proxy') == 'GUARD_FRONT', 'chain changed')

        self.checked('chain', chain_check, '落地绑定指定前置；不代表逐跳独立连通性检测')
        return {'configs': cfg, 'rules': rules}

    def probe_connectivity_204(self):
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
            f'socks5h://127.0.0.1:{self.m["gatewayPort"]}',
            '--output',
            '/dev/null',
            '--write-out',
            '%{http_code}',
            'https://www.gstatic.com/generate_204',
        ]
        if getattr(self, 'core_auth', None):
            args += ['--proxy-user', self.core_auth]
        try:
            p = cmd(args, timeout=5, check=False)
            return p.returncode == 0 and p.stdout.strip() == '204'
        except Exception:
            return False

    def probe(self):
        def one(url):
            started = time.monotonic()
            started_at = time.time()
            args = [
                '/usr/bin/curl',
                '-q',
                '-fsS',
                '--max-time',
                '5',
                '--max-filesize',
                '16384',
                '--noproxy',
                '',
                '--proxy',
                f'socks5h://127.0.0.1:{self.m["gatewayPort"]}',
                '--write-out',
                '\n__GUARD_METRICS__%{json}',
                url,
            ]
            if getattr(self, 'core_auth', None):
                args += ['--proxy-user', self.core_auth]
            p = cmd(args, timeout=6, check=False)
            body, _, raw_metrics = p.stdout.partition('\n__GUARD_METRICS__')
            ip = None
            try:
                metrics = json.loads(raw_metrics)
            except ValueError:
                metrics = {}
            if p.returncode == 0:
                ip = parse_probe_ip(body)
            trace = self.gateway.trace.snapshot(started)
            host = next(h for u, h in EXIT_PROBES if u == url)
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

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(one, [url for url, _ in EXIT_PROBES]))
        if results and not any(r.get('code') == 0 and r.get('ip') for r in results):
            c204 = self.probe_connectivity_204()
            for r in results:
                r['connectivity204'] = c204
        return results

    def restore_chain(self):
        if self.overlay:
            disk = Path(self.m['originalConfig'])
            payload = disk.read_text()
            snapshot = hashlib.sha256(payload.encode()).hexdigest()
            api(self.m, '/configs?force=true', 'PUT', {'payload': payload})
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

    def verify_ordinary_connectivity(self):
        from connectivity import check

        result = check()
        self.state.update(ordinaryConnectivity=result, networkRestored=result['status'] == 'passed')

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

    def release_and_restore(self, release):
        monitor = getattr(self, 'connectivity', None)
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

        self.release_and_restore(release)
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

            result = ControlReply()
            self.q.put((obj, result))
            reply = result.get(timeout=50)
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
            server_sock.listen(32)
            self.accept_controls(server_sock)
