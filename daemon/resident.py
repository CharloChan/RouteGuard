#!/usr/bin/env python3
"""RouteGuard root resident daemon (Phase 2 unified state machine).

Key invariants:
- Single clean state machine (no legacy GUARDED_LAB / phase-swapping hacks).
- Fail-closed PF + Santa AUTH_EXEC + SleepFence power interlock.
- Tiered, event-driven scheduling (scutil NetworkWatcher + 1.5s structural cadence +
  lock-free cached status snapshots) to keep idle background CPU < 1%.
- Zero-interference isolated Chrome CDP self-check on activation and wake.
- Transparent A/B fault tiering: security violations trip immediately; transient
  exit-probe timeouts in freeze-verify mode immediately halt business traffic and
  SIGSTOP protected apps for one bounded verification probe before killing.
"""
import concurrent.futures
import contextlib
import copy
import hashlib
import json
import os
import queue
import re
import resource
import secrets
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from chrome_probe import BrowserInconclusive, chrome_available, run_isolated_chrome_probe
from configuration import daily_capabilities, follow_interface, refresh_bundle, validate_daily_apps
from delegates import delegate_sockets
from domain_learning import DomainLearner
from connectivity import Connectivity
from guard_service import Guard, LeaseBudget, request, rotate_log, sidecar_auth_error_hint, transition, write_lease
from guardlib import (
    ANCHOR,
    BASE,
    BLOCK,
    PF,
    RUN,
    EXIT_PROBE_HOSTS,
    EnvironmentChange,
    NetworkNotReady,
    PauseRequested,
    PowerInterruption,
    ProcessWatch,
    active_physical_interface,
    api,
    atomic,
    close_protected_connections,
    close_unrouted_service_connections,
    cmd,
    continuous,
    fence_rules,
    exit_verdict,
    physical_network,
    processes,
    system_dns_no_third_party_vpn,
    system_proxy_off_lan,
    protected_processes,
    stop_protected_apps,
)
from health import CheckFailure, Health, describe
from ipv4_gateway import DEFAULT_MAX_CONNECTIONS, Gateway
from launch_gate import LaunchGate, LaunchGateInventoryDrift
from leak_checks import probes
from lifecycle import ALLOWED_COOLDOWN_SECONDS, COOLDOWN_SECONDS, Cooldown
from network_watch import CoreProcessWatcher, NetworkWatcher
from proxy_clients import (
    active_client_summary,
    client_display_name,
    detect_active_core_path,
    discover_clients,
    resolve_selection,
)
from redact import redact_data
from self_profile import SelfProfile

_REAL_SLEEP = time.sleep
BACKEND_REVISION = 62
STRUCTURE_CHECK_INTERVAL = 3.0
LEASE_INTERVAL = 2.0
STATUS_CACHE_INTERVAL = 1.0
IDLE_STATUS_CACHE_INTERVAL = 3.0
EXIT_PROBE_INTERVAL = 45.0
# A probe bounds itself (DoH up to ~20 s over two endpoints, curl 8 s, 204 diagnosis 5 s);
# this only catches a job that never returns, measured from when it actually starts.
EXIT_PROBE_HUNG_AFTER = 45.0
TRANSIENT_VERIFY_ATTEMPTS = 2
TRANSIENT_VERIFY_RETRY_DELAY = 2.0
WAKE_EXIT_RETRY_DELAY = 2.0
# Declared upper bounds for long synchronous steps, during which the lease stays fresh.
# Each is the sum of the step's own bounded timeouts with margin; past it SleepFence acts.
# Arm and recheck include up to two Chrome self-check attempts (each: start 30 s, CDP list 4 s,
# script 10 s, teardown 4 s).
VERIFY_LEASE_BUDGET = 90.0
RECHECK_LEASE_BUDGET = 150.0
ARM_LEASE_BUDGET = 180.0
LEAK_PROBE_INTERVAL = 30.0
# Learning reads Clash's connection list while paused (normal use) and while guarded.
DOMAIN_LEARN_INTERVAL = 10.0
SECURITY_CHECK_INTERVAL = 10.0
SECURITY_CHECK_TIMEOUT = 35.0
INVENTORY_CHECK_TIMEOUT = 120.0
LOCKED_SECURITY_CHECK_INTERVAL = 5.0
ORDINARY_LOCKED_SECURITY_CHECK_INTERVAL = 15.0
ORDINARY_LOCKED_PROCESS_CHECK_INTERVAL = 1.0
ORDINARY_LOCKED_PROOF_INTERVAL = 30.0
# Wait briefly after PF BLOCK so Santa can finish hashing large binaries (~200-400 ms) in AUTH_EXEC
# before stop_protected_apps() sends SIGTERM.
AUTH_EXEC_SETTLE_SECONDS = 1.0
# configd notifies network changes immediately; this poll only backs up a missed notification.
NETWORK_POLL_ACTIVE_INTERVAL = 15.0
NETWORK_POLL_FALLBACK_INTERVAL = 3.0
IDLE_CHECK_INTERVAL = 15.0
# While paused, the saved configuration follows the current Clash config so a start can succeed.
START_READINESS_INTERVAL = 5.0
# The user-session app reports real input (keys, clicks, scrolls, actual pointer movement)
# every 15 s; remote-desktop keep-alive tickles do not count. Older reports are not trusted.
INPUT_REPORT_FRESH = 45.0
ALLOWED_IDLE_MINUTES = (0, 10, 15, 20, 30, 60)
MAX_PRESETS = 16
BROWSER_EVIDENCE_ROWS = ('browser', 'browser-dns', 'webrtc', 'privacy')

# Every phase x event has one explicit outcome. Events: 'sleep' (power interlock),
# 'network' (physical network changed / not ready), 'failure' (anything else).
#   hold -> block, lock and freeze protected targets, then recheck (no kill)
#   trip -> whole-machine block, lock and kill protected targets
#   keep -> stay in the current phase; it already blocks or has nothing to protect
_FENCE_PHASES = ('CHECKING', 'BROWSER_CHECKING', 'GUARDED', 'WAKE_CHECKING', 'WAKE_BROWSER_CHECKING')
_FENCE_EVENTS = {'sleep': 'hold', 'network': 'hold', 'failure': 'trip'}
_BLOCKED_EVENTS = {'sleep': 'keep', 'network': 'keep', 'failure': 'trip'}
_INERT_EVENTS = {'sleep': 'keep', 'network': 'keep', 'failure': 'keep'}
TRANSITIONS = {
    'CHECKING': _FENCE_EVENTS,
    'BROWSER_CHECKING': _FENCE_EVENTS,
    'GUARDED': _FENCE_EVENTS,
    'WAKE_CHECKING': _FENCE_EVENTS,
    'WAKE_BROWSER_CHECKING': _FENCE_EVENTS,
    'SLEEP_HOLD': _BLOCKED_EVENTS,
    'BLOCKED': _BLOCKED_EVENTS,
    'COOLDOWN': _BLOCKED_EVENTS,
    'WAITING_FOR_CORE': _BLOCKED_EVENTS,
    'WAITING_FOR_NETWORK': _BLOCKED_EVENTS,
    'RESTORING': _BLOCKED_EVENTS,
    'ORDINARY_LOCKED': _BLOCKED_EVENTS,
    'ERROR': _INERT_EVENTS,
    'PAUSED': _INERT_EVENTS,
}


def failure_kind(error):
    if isinstance(error, PowerInterruption) and error.reason == 'sleep':
        return 'sleep'
    if isinstance(error, EnvironmentChange):
        return 'network'
    return 'failure'


def read_hid_idle_seconds():
    """Read hardware keyboard/mouse idle seconds via IOHIDSystem (works from root LaunchDaemon)."""
    try:
        out = cmd(['/usr/sbin/ioreg', '-r', '-c', 'IOHIDSystem'], timeout=3, check=False).stdout
    except Exception:
        return None
    match = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', out)
    return int(match.group(1)) / 1e9 if match else None


# launchd starts daemons with a soft limit of 256 open files. Each gateway tunnel holds two (the app
# side and the upstream), so protected apps with many idle keep-alive connections ran the daemon out
# of descriptors; every check then failed with EMFILE and protection tripped. The limit covers both
# gateways (exit probes, protected apps) at capacity, plus room for checks, pipes and the control socket.
FD_LIMIT = 2 * DEFAULT_MAX_CONNECTIONS * 2 + 1024


def raise_fd_limit(limit=FD_LIMIT):
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft >= limit:
        return
    if hard != resource.RLIM_INFINITY and hard < limit:
        raise RuntimeError(f'open-file limit {hard} is below the {limit} the gateways need')
    resource.setrlimit(resource.RLIMIT_NOFILE, (limit, hard))


class Resident(Guard):
    def __init__(self):
        self.business_gateway = None
        self.core_auth = None
        self.startup_browser_verified = False
        self.browser_last_evidence = None
        self.browser_generation = None
        self.chrome_probe_runner = run_isolated_chrome_probe
        self.network_watcher = NetworkWatcher()
        self.core_watcher = CoreProcessWatcher()

        self.health = Health()
        self.connectivity = Connectivity()
        self.cooldown = Cooldown()
        self.frozen = {}
        self._transient_frozen = False

        self.last_structure = 0.0
        self.last_network_check = 0.0
        self.last_lease = 0.0
        self.last_status_refresh = 0.0
        self.last_security = 0.0
        self.last_locked_scan = 0.0
        self.last_wake_check = 0.0
        self.last_inventory = 0.0
        self.last_leak = 0.0
        self.last_proof = 0.0
        self.last_warm = 0.0
        self.last_idle_check = 0.0
        self.idle_baseline_continuous = 0.0
        self.idle_reader = read_hid_idle_seconds

        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=6)
        # The exit check is security-critical: it never queues behind other background jobs.
        self.exit_pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
        self.lease_budget = LeaseBudget(write_lease, interval=2.5)
        self.inventory_job = None
        self.security_job = None
        self.leak_job = None
        self.proof_job = None
        self.ip_job = None
        self.warm_job = None

        config_path = BASE / 'configuration.json'
        initial = (
            json.loads(config_path.read_text())['manifest']
            if config_path.exists()
            else json.loads((BASE / 'manifest.json').read_text())
        )
        self.gate = LaunchGate(initial)
        self.gate.heartbeat = write_lease
        self.config_job = None
        self.candidate = None
        self.config_error = None
        self.config_generation = 0

        self.idle_exit_minutes = self._load_idle_exit_minutes()
        self.input_report = None
        self.cooldown_seconds = self._load_cooldown_seconds()
        self.cooldown.duration = self.cooldown_seconds
        self.keep_awake = self._load_keep_awake()
        self._keep_awake_proc = None
        self.allow_mesh_lan = self._load_allow_mesh_lan()
        self.presets = self._load_presets()
        self.fault_history = self._load_fault_history()
        self.learner = DomainLearner(BASE / 'learned-domains.json')
        self.learn_job = None
        self.last_learn = 0.0
        self.last_start_readiness = -START_READINESS_INTERVAL
        self.browser_evidence_valid = False
        self.self_profile = None
        self.allow_fault_injection = False
        if self.fault_history:
            self.health.fault = self.fault_history[-1]

        super().__init__()
        self.state.update(
            automaticRestoreEnabled=True,
            coverage='UID 物理锁 / Clash 原订阅分流保留 / 固定双跳 / 独立隔离 Chrome 自检 / 普通用户直连探针；远端权威 DNS、STUN 收包未覆盖',
        )
        self.publish_status_cache()

    def _load_idle_exit_minutes(self):
        settings_path = BASE / 'settings.json'
        if settings_path.exists():
            try:
                value = int(json.loads(settings_path.read_text()).get('idleExitMinutes', 0))
                if value in ALLOWED_IDLE_MINUTES:
                    return value
            except (OSError, ValueError, TypeError):
                pass
        return 0

    def _save_idle_exit_minutes(self, minutes):
        if not isinstance(minutes, int) or isinstance(minutes, bool) or minutes not in ALLOWED_IDLE_MINUTES:
            raise ValueError('无效的闲置退出时长')
        self.idle_exit_minutes = minutes
        settings_path = BASE / 'settings.json'
        data = {}
        if settings_path.exists():
            try:
                data = json.loads(settings_path.read_text())
            except (OSError, ValueError):
                data = {}
        data['idleExitMinutes'] = minutes
        atomic(settings_path, data)

    def _load_cooldown_seconds(self):
        settings_path = BASE / 'settings.json'
        if settings_path.exists():
            try:
                value = int(json.loads(settings_path.read_text()).get('cooldownSeconds', COOLDOWN_SECONDS))
                if value in ALLOWED_COOLDOWN_SECONDS:
                    return value
            except (OSError, ValueError, TypeError):
                pass
        return COOLDOWN_SECONDS

    def _save_cooldown_seconds(self, seconds):
        if not isinstance(seconds, int) or isinstance(seconds, bool) or seconds not in ALLOWED_COOLDOWN_SECONDS:
            raise ValueError('无效的恢复冷却时长，仅支持 5 / 10 / 15 / 30 秒')
        self.cooldown_seconds = seconds
        self.cooldown.duration = seconds
        settings_path = BASE / 'settings.json'
        data = {}
        if settings_path.exists():
            try:
                data = json.loads(settings_path.read_text())
            except (OSError, ValueError):
                data = {}
        data['cooldownSeconds'] = seconds
        atomic(settings_path, data)

    def _input_monitor_active(self, now):
        report = self.input_report
        return bool(report and report['monitor'] and now - report['at'] <= INPUT_REPORT_FRESH)

    def idle_seconds(self, now):
        """Seconds without real user input. Falls back to the system HID counter, which remote
        desktop keep-alives can reset, only when the app's input monitor is not reporting."""
        if self._input_monitor_active(now):
            report = self.input_report
            return report['idle'] + (now - report['at'])
        reader = self.idle_reader
        return reader()

    def _load_keep_awake(self):
        settings_path = BASE / 'settings.json'
        if settings_path.exists():
            try:
                return bool(json.loads(settings_path.read_text()).get('keepAwake', False))
            except (OSError, ValueError, TypeError):
                pass
        return False

    def _save_keep_awake(self, enabled):
        if not isinstance(enabled, bool):
            raise ValueError('无效的防休眠选项')
        self.keep_awake = enabled
        settings_path = BASE / 'settings.json'
        data = {}
        if settings_path.exists():
            try:
                data = json.loads(settings_path.read_text())
            except (OSError, ValueError):
                data = {}
        data['keepAwake'] = enabled
        atomic(settings_path, data)
        self._sync_keep_awake()

    def _load_allow_mesh_lan(self):
        settings_path = BASE / 'settings.json'
        if settings_path.exists():
            try:
                return bool(json.loads(settings_path.read_text()).get('allowMeshLan', False))
            except (OSError, ValueError, TypeError):
                pass
        return False

    def _current_fence_rules(self):
        if getattr(self, 'allow_mesh_lan', False):
            return fence_rules(self.m, self.fw.maintenance, allow_mesh_lan=True)
        return fence_rules(self.m, self.fw.maintenance)

    def _save_allow_mesh_lan(self, enabled):
        if not isinstance(enabled, bool):
            raise ValueError('无效的组网内网放行选项')
        previous = bool(getattr(self, 'allow_mesh_lan', False))
        self.allow_mesh_lan = enabled
        if self.state.get('phase') == 'GUARDED' and self.m:
            try:
                with transition():
                    self.check_power_interlock()
                    self.fw.load(self._current_fence_rules())
                    write_lease()
            except Exception:
                self.allow_mesh_lan = previous
                raise
        settings_path = BASE / 'settings.json'
        data = {}
        if settings_path.exists():
            try:
                data = json.loads(settings_path.read_text())
            except (OSError, ValueError):
                data = {}
        data['allowMeshLan'] = enabled
        atomic(settings_path, data)

    def _sync_keep_awake(self, force_off=False):
        """Hold a lightweight `caffeinate -i -w <pid>` idle-sleep assertion ONLY while GUARDED and enabled."""
        desired = (not force_off) and bool(self.keep_awake) and self.state.get('phase') == 'GUARDED'
        proc = self._keep_awake_proc
        if desired:
            if proc is None or proc.poll() is not None:
                try:
                    self._keep_awake_proc = subprocess.Popen(
                        ['/usr/bin/caffeinate', '-i', '-w', str(os.getpid())],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                except OSError:
                    self._keep_awake_proc = None
        elif proc is not None:
            try:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=2)
            except OSError:
                pass
            self._keep_awake_proc = None

    def _load_presets(self):
        presets_path = BASE / 'presets.json'
        if not presets_path.exists():
            return []
        try:
            rows = json.loads(presets_path.read_text())
            return rows if isinstance(rows, list) else []
        except (OSError, ValueError):
            return []

    def _save_presets(self):
        atomic(BASE / 'presets.json', self.presets[:MAX_PRESETS])

    def save_current_preset(self, name):
        clean = str(name).strip()
        if not clean or len(clean) > 64 or any(ord(c) < 32 for c in clean):
            raise ValueError('方案名称需为 1–64 个有效字符')
        if not self.m.get('frontNodeID') or not self.m.get('landingNodeID'):
            raise RuntimeError('当前配置尚未保存具体节点，无法收藏')
        entry = {
            'id': secrets.token_hex(8),
            'name': clean,
            'frontID': self.m['frontNodeID'],
            'landingID': self.m['landingNodeID'],
            'chain': list(self.m.get('expectedChain', [])),
            'expectedIP': self.m.get('expectedIP', ''),
            'apps': [a['path'] for a in self.m.get('apps', []) if isinstance(a, dict) and a.get('path')],
            'savedAt': time.time(),
        }
        updated = [p for p in self.presets if p.get('name') != clean]
        if len(updated) >= MAX_PRESETS:
            raise ValueError(f'最多收藏 {MAX_PRESETS} 个保护方案')
        updated.append(entry)
        self.presets = updated
        self._save_presets()
        return entry

    def delete_preset(self, preset_id):
        before = len(self.presets)
        self.presets = [p for p in self.presets if p.get('id') != preset_id]
        if len(self.presets) == before:
            raise ValueError('未找到指定的收藏方案')
        self._save_presets()

    def export_sanitized_diagnostics(self):
        """Return a deeply redacted diagnostic report (never includes credentials, tokens, emails, or local usernames)."""
        snap = self.status()
        snap.pop('candidate', None)
        report = {
            'exportedAt': time.time(),
            'backendRevision': BACKEND_REVISION,
            'status': snap,
            'faults': list(self.fault_history[-20:]),
            'recentEvents': list(self.events[-50:]),
            'pfRules': cmd([PF, '-a', ANCHOR, '-sr'], check=False).stdout.splitlines(),
        }
        return redact_data(report)

    def _load_fault_history(self):
        faults_path = BASE / 'faults.jsonl'
        if not faults_path.exists():
            return []
        rows = []
        try:
            for line in faults_path.read_text().splitlines()[-50:]:
                if line.strip():
                    rows.append(json.loads(line))
        except (OSError, ValueError):
            return []
        return rows

    def _persist_fault(self, fault):
        if not fault:
            return
        self.fault_history = (self.fault_history + [fault])[-50:]
        faults_path = BASE / 'faults.jsonl'
        try:
            rotate_log(faults_path)
            with open(faults_path, 'a') as f:
                f.write(json.dumps(fault, ensure_ascii=False) + '\n')
            os.chmod(faults_path, 0o600)
        except OSError:
            pass

    def status(self):
        return {
            **super().status(),
            'recoveryRevision': BACKEND_REVISION,
            'capabilities': daily_capabilities(self.m),
            'browser': self.browser_status(),
            'networkMaintenance': self.fw.maintenance,
            'cooldownSeconds': self.cooldown_seconds,
            'ordinaryConnectivity': self.connectivity.value,
            'connectivityHistory': self.connectivity.history,
            'cooldownRemaining': self.cooldown.remaining(continuous()),
            'cooldownDeadline': self.cooldown.deadline,
            'configurationRevision': self.m.get('configurationRevision'),
            'protectedApps': self.m.get('apps', []),
            'frontNodeID': self.m.get('frontNodeID'),
            'landingNodeID': self.m.get('landingNodeID'),
            'candidate': self.candidate_status(),
            'expectedIP': self.m.get('expectedIP'),
            'chain': self.m.get('expectedChain'),
            'frozenPids': list(self.frozen),
            'idleExitMinutes': self.idle_exit_minutes,
            'idleSource': 'input-monitor' if self._input_monitor_active(continuous()) else 'system-hid',
            'keepAwake': bool(self.keep_awake),
            'allowMeshLan': bool(getattr(self, 'allow_mesh_lan', False)),
            'presets': list(self.presets),
            'faultHistoryCount': len(self.fault_history),
            'checks': self.health.export(self.state['phase']),
            'lastFault': self.health.fault,
            'frontEndpoint': f"{self.m['frontIP']}:{self.m['frontPort']}" if self.m.get('frontIP') else None,
            'landingEndpoint': self.m.get('landingIP'),
            'proxyClient': active_client_summary(self.m),
            'recovery': self.recovery_status(),
            'holdKind': self.state.get('holdKind'),
            'startBlocked': self.state.get('startBlocked') if self.state['phase'] == 'PAUSED' else None,
            'guardedSince': self.state.get('guardedSince') if self.state['phase'] == 'GUARDED' else None,
            **self.domain_status(),
        }

    def browser_status(self):
        phase = self.state.get('phase')
        active = phase in ('BROWSER_CHECKING', 'WAKE_BROWSER_CHECKING')
        return {
            'active': active,
            'generation': self.browser_generation,
            'chromeAvailable': chrome_available(home=self.m.get('home')),
            'checkedAt': (self.browser_last_evidence or {}).get('checkedAt'),
            'completed': self.startup_browser_verified,
            'scope': '启用与唤醒时拉起独立临时 Chrome 自检；不改动日常 Chrome',
            'coverage': '独立隔离 Chrome 本机 DNS 路径、ICE 正向对照与候选地址；未验证远端权威 DNS / STUN 收包',
        }

    def recovery_status(self):
        phase = self.state['phase']
        apps = self.state.get('apps', {})
        return {
            'phase': phase,
            'networkBlocked': phase in (
                'BLOCKED',
                'COOLDOWN',
                'WAITING_FOR_CORE',
                'WAITING_FOR_NETWORK',
                'SLEEP_HOLD',
                'WAKE_CHECKING',
            )
            or (phase == 'ERROR' and self.state.get('recoveryFailure', {}).get('blockVerified', False)),
            'appsExited': apps.get('stableZero')
            if phase in ('BLOCKED', 'COOLDOWN', 'WAITING_FOR_CORE', 'WAITING_FOR_NETWORK', 'RESTORING', 'ORDINARY_LOCKED')
            else None,
            'remainingPids': apps.get('remaining', []) if phase in ('BLOCKED', 'COOLDOWN') else [],
            'launchLocked': self.state.get('strictLaunchGateAvailable', False) if phase not in ('PAUSED', 'GUARDED') else False,
            'networkRestored': self.state.get('networkRestored', False),
            'networkReleased': self.state.get('networkReleased', False),
            'frozenCount': len(self.frozen),
        }

    def observed_leaks(self):
        if self.state['leaks'].get('reverified'):
            self.emit('LEAK_PROBE_REVERIFIED', error=self.state['leaks']['reverified'])
        self.health.leaks(self.state['leaks'])

    def _record_leak_probe_failure(self, error):
        reason = describe(error)
        if self.health:
            for key in ('tcp-leak', 'dns-leak', 'ipv6-leak', 'dns-tcp-leak'):
                self.health.record(key, 'failed', reason)
        return CheckFailure('tcp-leak', reason)

    def _run_leak_probes(self, escape_reason):
        try:
            result = probes(self.m)
        except Exception as exc:
            raise self._record_leak_probe_failure(exc) from exc
        self.state['leaks'] = result
        self.observed_leaks()
        if not result['ok']:
            failed_key = next(
                (
                    key
                    for key, field in (
                        ('tcp-leak', 'physicalTCPBlocked'),
                        ('dns-leak', 'physicalDNSBlocked'),
                        ('ipv6-leak', 'physicalIPv6Blocked'),
                    )
                    if result.get(field) is not True
                ),
                'dns-tcp-leak',
            )
            raise CheckFailure(failed_key, escape_reason)
        return result

    def gatecheck(self, blocked, proof=True):
        self.checked('launch', lambda: self.gate.verify(blocked, proof=proof), '启动拦截组件与规则已核对')
        self.state['strictLaunchGateAvailable'] = True
        self.state['launchProof'] = self.gate.lastEvidence
        if proof and self.state['launchProof'] and self.health:
            self.health.record('launch-proof', detail='执行拒绝事件已核验（允许使用 15 秒内证据）')

    def _prepare_and_record_gate(self, detail='启动拦截组件与规则已核对'):
        self.checked('launch', self.gate.prepare, detail)
        self.state['strictLaunchGateAvailable'] = True
        self.state['launchProof'] = self.gate.lastEvidence
        if self.health:
            self.health.record('integrity', detail='应用可执行文件与签名基线已核验')
            if self.state['launchProof']:
                self.health.record('launch-proof', detail='执行拒绝事件已核验（允许使用 15 秒内证据）')

    def _wait_inventory_settle(self, max_wait=2.0):
        """Wait briefly for an on-quit bundle replacement (e.g. Sparkle update) to finish swapping."""
        from protected_apps import inventory_stat_signature

        deadline = time.monotonic() + max_wait
        prev = None
        while time.monotonic() < deadline:
            time.sleep(0.25)
            write_lease()
            cur = inventory_stat_signature(self.m, [])
            if cur is not None and cur == prev:
                return
            prev = cur

    def freeze(self):
        for _ in range(3):
            for pid, path in protected_processes(self.m).items():
                if processes().get(pid) == path:
                    try:
                        os.kill(pid, signal.SIGSTOP)
                        self.frozen[pid] = path
                    except ProcessLookupError:
                        pass
            time.sleep(0.05)
        atomic(BASE / 'frozen.json', self.frozen)

    def thaw(self):
        for pid, path in self.frozen.items():
            if processes().get(int(pid)) == path:
                try:
                    os.kill(int(pid), signal.SIGCONT)
                except ProcessLookupError:
                    pass
        self.frozen = {}
        (BASE / 'frozen.json').unlink(missing_ok=True)

    def business_permitted(self):
        return self.state.get('phase') == 'GUARDED' and self.startup_browser_verified and not self._transient_frozen

    def start_business_gateway(self):
        self.business_gateway = Gateway(
            0,
            self.m['sidecarPort'],
            auth=self.core_auth,
            permitted=self.business_permitted,
        )
        for proxy in self.bundle['overlay']['proxies']:
            if proxy.get('name') == 'GUARD_FIXED_V4':
                proxy['port'] = self.business_gateway.server_address[1]
        threading.Thread(target=self.business_gateway.serve_forever, daemon=True).start()

    def close_chain(self):
        if self.business_gateway:
            self.business_gateway.shutdown()
            self.business_gateway.server_close()
            self.business_gateway = None
        super().close_chain()

    def _prepare_runtime_credentials(self):
        if not self.bundle:
            raise RuntimeError('请先保存应用与线路配置')
        apps = self.m.get('apps', [])
        validate_daily_apps(apps, self.m)
        self.core_auth = 'guard:' + secrets.token_hex(32)
        self.bundle = copy.deepcopy(self.bundle)
        self.bundle['sidecar']['authentication'] = [self.core_auth]
        self.bundle['overlay']['rules'] = list(self.bundle['overlay']['rules'])
        for proxy in self.bundle['overlay'].get('proxies', []):
            if proxy.get('name') == 'GUARD_FIXED_V4':
                proxy.update(username='guard', password=self.core_auth.split(':', 1)[1])

    def _check_pause_requested(self):
        ev = getattr(self, '_pause_requested', None)
        if ev is not None and ev.is_set():
            raise PauseRequested('收到暂停保护请求，中止当前检查')

    def _sleep_interruptible(self, seconds):
        self._check_pause_requested()
        if seconds <= 0:
            return
        ev = getattr(self, '_pause_requested', None)
        # Respect mocked time.sleep in unit tests while staying instantly wakeable by pause in production.
        if ev is not None and time.sleep is _REAL_SLEEP:
            if ev.wait(timeout=float(seconds)):
                raise PauseRequested('收到暂停保护请求，中止当前检查')
            return
        time.sleep(float(seconds))
        self._check_pause_requested()

    def _run_chrome_self_check(self, wake=False):
        self._check_pause_requested()
        self.startup_browser_verified = False
        self.browser_generation = secrets.token_hex(16)
        self.state.update(
            phase='WAKE_BROWSER_CHECKING' if wake else 'BROWSER_CHECKING',
            reason='正在运行独立隔离 Chrome WebRTC 与 DNS 自检',
        )
        self.health.record('browser', 'pending', '独立临时 Chrome 正在执行 WebRTC 与 DNS 自检')
        self.emit('BROWSER_RESTRICTED_CHECK_STARTED', generation=self.browser_generation)

        # Same rule as the exit probe: a run that only did not finish is run once more; any
        # evidence (external candidate, wrong DNS answer) fails at once. Targets stay locked meanwhile.
        for attempt in (1, 2):
            self._check_pause_requested()
            try:
                evidence = self.chrome_probe_runner(
                    uid=self.m['uid'],
                    gid=self.m['gid'],
                    sidecar_port=self.m['sidecarPort'],
                    core_auth=self.core_auth,
                    heartbeat=write_lease,
                    cancel_check=self._check_pause_requested,
                )
                break
            except PauseRequested:
                raise
            except BrowserInconclusive as error:
                if attempt == 2:
                    raise CheckFailure(error.check, f'{error}（已复核一次）') from error
                self.emit('BROWSER_CHECK_REVERIFY', check=error.check, error=str(error))
        self.browser_last_evidence = evidence
        self.health.record('browser', detail='独立隔离 Chrome 自检已通过并自动清理；日常 Chrome 未受改动')
        self.health.record(
            'browser-dns',
            detail='本轮随机域名由独立 Chrome 提交至一次性诊断代理，经固定链路 DoH 返回匹配 NXDOMAIN',
            evidence=[{'label': '外部覆盖', 'value': '未核验权威 DNS 收包'}],
        )
        webrtc_detail = (
            'Chrome 策略（disable_non_proxied_udp）已禁用非代理 UDP/STUN；getStats 仅见本机 TCP 占位候选，3 秒观察未发现外部 ICE 候选'
            if evidence.get('controlMode') == 'policy-disable-non-proxied-udp'
            else '本机 DataChannel 正向对照通过；3 秒观察未发现外部 ICE 候选'
        )
        self.health.record(
            'webrtc',
            detail=webrtc_detail,
            evidence=[
                {'label': '候选数', 'value': str(evidence['candidateCount'])},
                {'label': '外部覆盖', 'value': '没有远端 STUN 收包证据'},
            ],
        )
        for key in BROWSER_EVIDENCE_ROWS:
            if key in self.health.rows:
                self.health.rows[key]['cadence'] = 'activation'
        self.browser_evidence_valid = True
        self._enter_guarded(wake)

    def _enter_guarded(self, wake):
        self.check_structure(force=True)
        with transition():
            self.check_power_interlock()
            self.checked('launch', self.gate.allow_apps, '启动拦截组件与规则已核对')
            self.startup_browser_verified = True
            self._transient_frozen = False
            self.state.update(phase='GUARDED', reason=None, guardedSince=time.time())
            self.state.pop('holdKind', None)
            if wake:
                self.thaw()
        self.network_watcher.start(self.m['interface'])
        self.core_watcher.target_path = detect_active_core_path(self.m)
        self.core_watcher.start()
        self._sync_keep_awake()
        self.emit('WAKE_RECHECK_PASSED' if wake else 'ALL_CHECKS_PASSED')

    def trip(self, reason):
        if isinstance(reason, PowerInterruption):
            reason = reason.reason
        # 1. Immediately revoke local business gateway tunnels at 0 ms before any subprocess call.
        self.startup_browser_verified = False
        self._transient_frozen = False
        if self.business_gateway:
            self.business_gateway.close_tunnels()

        # 2. Enforce kernel PF BLOCK (fail-closed). If PF load fails, still proceed to lock Santa & kill targets.
        pf_block_error = None
        try:
            with transition():
                (BASE / 'armed').touch(mode=0o600)
                self.fw.load(BLOCK)
        except Exception as exc:
            pf_block_error = exc

        self.network_watcher.stop()
        self.core_watcher.stop()
        self._sync_keep_awake(force_off=True)
        self.health.trip(reason)
        self._persist_fault(self.health.fault)
        self.state.pop('holdKind', None)
        self.state.update(
            phase='ERROR' if pf_block_error else 'BLOCKED',
            reason=str(reason),
            networkRestored=False,
            networkReleased=False,
            blockedAt=continuous(),
        )
        self.connectivity.invalidate()
        self.cooldown.deadline = None
        self.leak_job = None
        self.proof_job = None
        self.ip_job = None
        self.warm_job = None
        self.inventory_job = None
        self.security_job = None
        self.last_proof = continuous()

        # 3. Lock target execution via Santa AUTH_EXEC before terminating processes so they cannot respawn.
        try:
            self.gate.block()
            self.state['strictLaunchGateAvailable'] = True
            self.state.pop('gateError', None)
        except LaunchGateInventoryDrift:
            # Protected app updated on disk (e.g. Sparkle on-quit update). Re-verify TeamID/codesign
            # and lock the new binaries alongside the old rules so cooldown can restore ordinary network.
            try:
                self.gate.prepare()
                self.state['strictLaunchGateAvailable'] = True
                self.state.pop('gateError', None)
                self.emit('APP_UPDATED_ON_STOP_REPREPARED')
            except Exception as exc:
                self.state.update(strictLaunchGateAvailable=False, gateError=str(exc))
        except Exception as exc:
            self.state.update(strictLaunchGateAvailable=False, gateError=str(exc))

        # 4. Kill all protected apps, CLIs, and companion daemons (and reset controlling TTYs).
        apps = stop_protected_apps(self.m)
        self.frozen = {}
        (BASE / 'frozen.json').unlink(missing_ok=True)
        self.state['apps'] = apps
        self.state['appsExitedAt'] = continuous() if apps.get('stableZero', False) else None

        # 5. Drain residual protected proxy connections in Clash Mihomo. PF already blocks them, so a
        # failure here does not stop the trip; it is reported instead of being counted as zero.
        try:
            self.state.update(faultClosedConnections=len(close_protected_connections(self.m)), faultCloseError=None)
        except Exception as exc:
            self.state.update(faultClosedConnections=None, faultCloseError=str(exc)[:160])

        if pf_block_error is not None:
            self.emit('TRIP_PF_BLOCK_FAILED', reason=str(reason), error=str(pf_block_error), **apps)
            raise pf_block_error

        # 6. Only enter cooldown once PF BLOCK, Santa lock, and stableZero process exit are all confirmed.
        self.cooldown.start(
            self.state['appsExitedAt'] or continuous(),
            self.state['strictLaunchGateAvailable'],
            apps.get('stableZero', False),
        )
        if self.cooldown.deadline is not None:
            self.state['phase'] = 'COOLDOWN'
        self.emit('BLOCKED_THEN_LOCKED_AND_CLOSED', reason=str(reason), closedConnections=self.state['faultClosedConnections'], closeError=self.state['faultCloseError'], **apps)

    def hold(self, kind):
        """No proxy fault: block the machine, lock and freeze targets, recheck later (never kill)."""
        self.startup_browser_verified = False
        self._transient_frozen = False
        if self.business_gateway:
            self.business_gateway.close_tunnels()
        with transition():
            (BASE / 'armed').touch(mode=0o600)
            self.fw.load(BLOCK)
        self.network_watcher.stop()
        self.core_watcher.stop()
        self._sync_keep_awake(force_off=True)
        self.gate.block()
        self.state['strictLaunchGateAvailable'] = True
        self.freeze()
        sleep_marker = RUN / 'sleep-trip'
        self.sleep_since = sleep_marker.stat().st_mtime - 1 if sleep_marker.exists() else time.time() - 1
        self.connectivity.invalidate()
        self.cooldown.deadline = None
        self.leak_job = None
        self.proof_job = None
        self.ip_job = None
        self.warm_job = None
        self.inventory_job = None
        self.security_job = None
        self.state.update(
            phase='SLEEP_HOLD',
            holdKind=kind,
            reason='等待完整唤醒后自动复检' if kind == 'sleep' else '物理网络变化，网络就绪后自动复检',
            networkRestored=False,
            networkReleased=False,
            blockedAt=continuous(),
        )
        self.emit('SLEEP_HELD_APPS_FROZEN' if kind == 'sleep' else 'NETWORK_HELD_APPS_FROZEN')

    def _lease_covered(self, seconds):
        budget = self.lease_budget
        return budget.within(seconds) if budget else contextlib.nullcontext()

    def arm(self):
        with self._lease_covered(ARM_LEASE_BUDGET):
            return self._arm()

    def _arm(self):
        if self.state['phase'] not in ('PAUSED', 'ORDINARY_LOCKED'):
            raise RuntimeError('当前状态不能启动检查')
        if self.config_job:
            raise RuntimeError('配置检查进行中，请等待或取消')
        if not self.m.get('apps'):
            raise RuntimeError('请先添加并保存受保护应用')
        self.candidate = None
        self.config_generation += 1
        self.health.begin()
        self.checked('launch', self.gate.available)
        # Before this start's credentials enter the bundle: the saved file never holds them.
        self.checked('configuration', self.align_saved_configuration)
        # From here on the main config of this start is pinned: any change is a fault.
        self.checked('configuration', self.baseline_unchanged)
        self.follow_current_interface()
        self._prepare_runtime_credentials()
        self.power_watch = ProcessWatch(BASE / 'SleepFence')
        self.checked('network', lambda: physical_network(self.m['interface']), '物理网络、DHCP 与系统 DNS 配置就绪')
        cfg = api(self.m, '/configs')
        if not cfg.get('tun', {}).get('enable') or cfg['tun'].get('device') != self.m['tun']:
            raise RuntimeError('baseline TUN differs')
        if not (RUN / 'sleep-ready').exists():
            raise RuntimeError('power/lease helper unavailable')

        with transition():
            self.checked('firewall', lambda: self.fw.prepare_network(self.m['interface']), '本地 DHCP 地址维护规则已准备')
        self.connectivity.invalidate()
        self.state.update(phase='CHECKING', networkRestored=False, networkReleased=False, reason='启动前检查')
        self.publish_status_cache()

        try:
            self._check_pause_requested()
            # Lock protected targets via Santa and confirm stableZero BEFORE loading PF fence_rules
            # once — avoiding a TUN-less BLOCK window and double `pfctl -F states` that stutters
            # non-protected remote desktop sessions (e.g. UURemote).
            # prepare() already invokes block() -> verify(True); no redundant second full hash pass.
            self._prepare_and_record_gate()
            self._check_pause_requested()
            self.startup_browser_verified = False
            self.browser_evidence_valid = False
            self._transient_frozen = False
            self.cooldown.deadline = None
            self.emit('ARMING')

            apps = stop_protected_apps(self.m)
            self.state['apps'] = apps
            if not apps.get('stableZero'):
                raise RuntimeError('受保护应用进程未稳定退出')
            self._check_pause_requested()
            # Sparkle/Squirrel updaters often replace the .app bundle right when SIGTERM arrives.
            # Catch and re-lock the updated same-TeamID binaries before bringing up the fence so
            # allow_apps() never trips on stale hashes.
            if self.gate.inventory_drifted() is True:
                self._wait_inventory_settle()
                self._prepare_and_record_gate('应用退出时更新，已重新核验并锁定新版程序')
                self.emit('APP_UPDATED_ON_STOP_REPREPARED')
            self._check_pause_requested()
            self.state['oldProtectedConnectionsClosed'] = len(close_protected_connections(self.m))
            (RUN / 'sleep-trip').unlink(missing_ok=True)
            (RUN / 'wake-at').unlink(missing_ok=True)
            atomic(BASE / 'sidecar.json', self.bundle['sidecar'])
            self.start_sidecar_and_overlay()
            self._check_pause_requested()
            self.state['preexistingServiceConnectionsClosed'] = len(close_unrouted_service_connections(self.m))

            with transition():
                (BASE / 'armed').touch(mode=0o600)
                self.check_power_interlock()
                self.fw.load(self._current_fence_rules())
                write_lease()

            self._check_pause_requested()
            self.check_structure(force=True)
            self._check_pause_requested()
            self.verified_exit_samples('启用检查')

            self._check_pause_requested()
            self._run_leak_probes('physical egress canary escaped')

            self._check_pause_requested()
            self.health.record('privacy', detail='独立隔离 Chrome 实例未改动日常浏览器策略')
            self._run_chrome_self_check(wake=False)

            now = continuous()
            self.last_probe = now
            self.last_structure = now
            self.last_network_check = now
            self.last_security = now
            self.last_leak = now
            self.last_lease = now
            self.last_idle_check = now
            self.idle_baseline_continuous = now
            write_lease()
        except PauseRequested:
            self.emit('ARM_CANCELLED_BY_PAUSE')
            self.pause()
            return
        except Exception as exc:
            self.tick_failure(exc)
            raise

    def align_saved_configuration(self):
        """Before a start: follow the current Clash config while the selected nodes are unchanged."""
        if not self.bundle:
            return []
        learner = self.learner
        changes = refresh_bundle(self.bundle, learner.exclusive_map(self.m) if learner else None)
        if changes:
            atomic(BASE / 'configuration.json', self.bundle)
            self.m = self.bundle['manifest']
            self.gate = LaunchGate(self.m)
            self.gate.heartbeat = write_lease
        if 'baseline' in changes:
            self.emit('CONFIGURATION_REBASED', rules=len(self.bundle['overlay'].get('rules', [])))
        if 'apps' in changes:
            self.emit(
                'COMPANION_RULES_REFRESHED',
                apps=[{'name': a.get('name'), 'extraPrefixes': a.get('extraPrefixes', [])} for a in self.m.get('apps', [])],
            )
        return changes

    def check_start_readiness(self):
        """While paused: align with the current Clash config ahead of the start, so the app can say
        before the user presses start whether it will succeed. Apps are refreshed at the start."""
        try:
            need_align = hashlib.sha256(Path(self.m['originalConfig']).read_bytes()).hexdigest() != self.m['originalHash']
            if not need_align and self.learner is not None:
                expected_domains = self.learner.exclusive_map(self.m)
                if any(list(a.get('learnedDomains') or []) != expected_domains.get(a.get('path'), []) for a in self.m.get('apps', [])):
                    need_align = True
            if need_align:
                self.align_saved_configuration()
            self.baseline_unchanged()
            system_dns_no_third_party_vpn(self.m.get('tun'))
        except (ValueError, OSError) as error:
            self.state['startBlocked'] = str(error)
        else:
            self.state['startBlocked'] = None

    def warm_probe_dns(self, refresh=False):
        gateway = self.gateway
        if gateway is None:
            raise RuntimeError('probe DNS gateway unavailable')
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            jobs = [pool.submit(gateway.resolve, host, refresh=refresh) for host in EXIT_PROBE_HOSTS]
            for job in jobs:
                job.result()

    def probe(self, steady=False):
        # DNS is not judged on its own: the gateway resolves each probe host, so a DNS failure
        # is a probe that got no IP and follows the exit rule (one bounded re-probe, then trip).
        # The health row still names the DNS stage from the gateway trace.
        if threading.current_thread() is threading.main_thread():
            write_lease()
        return super().probe(steady=steady)

    def verified_exit_samples(self, step, retry_delay=0.0):
        """Exit check for synchronous steps. A wrong IP fails at once; a probe that only timed
        out gets one bounded re-probe, the same rule as the steady-state freeze-and-verify.
        A timeout is not a leak: the structure check just before has confirmed that protected
        traffic can only take the fixed chain, so it simply stalls while we look again."""
        expected = self.m['expectedIP']
        for attempt in (1, 2):
            self._check_pause_requested()
            samples = self.probe()
            self.state['samples'] = samples
            self.observed_samples(samples)
            verdict = exit_verdict(samples, expected)
            if verdict == 'confirmed':
                return samples
            if verdict == 'mismatch':
                raise CheckFailure('exit', f'{step}：出口 IP 与预期基准不符')
            if attempt == 1:
                self.emit(
                    'EXIT_PROBE_TIMEOUT_REVERIFY',
                    step=step,
                    samples=[{'service': s.get('service'), 'code': s.get('code'), 'ip': s.get('ip')} for s in samples],
                )
                if retry_delay > 0:
                    self._sleep_interruptible(retry_delay)
        hint = sidecar_auth_error_hint(self.m)
        raise CheckFailure('exit', f'{step}：复核后出口仍超时或失败{hint}')

    def _handle_transient_probe_timeout(self, failed_samples):
        with self._lease_covered(VERIFY_LEASE_BUDGET):
            return self._verify_transient(failed_samples)

    def _verify_transient(self, failed_samples):
        """Tier-B handler: freeze business traffic & apps immediately, then run up to 2 bounded verify probes."""
        self._transient_frozen = True
        if self.business_gateway:
            self.business_gateway.close_tunnels()
        self.freeze()
        self.emit(
            'TRANSIENT_PROBE_TIMEOUT_FROZEN',
            samples=[{'service': s.get('service'), 'code': s.get('code'), 'ip': s.get('ip')} for s in failed_samples],
        )
        verify_samples = None
        for attempt in range(1, TRANSIENT_VERIFY_ATTEMPTS + 1):
            self._check_pause_requested()
            self.check_structure(force=True)
            verify_samples = self.probe()
            self.state['samples'] = verify_samples
            self.observed_samples(verify_samples)
            verdict = exit_verdict(verify_samples, self.m['expectedIP'])
            if verdict == 'mismatch':
                raise CheckFailure('exit', '冻结复核时出口 IP 与预期基准不符')
            if verdict == 'confirmed':
                break
            if attempt < TRANSIENT_VERIFY_ATTEMPTS:
                self.check_power_interlock()
                self._sleep_interruptible(TRANSIENT_VERIFY_RETRY_DELAY)
        else:
            hint = sidecar_auth_error_hint(self.m)
            raise CheckFailure('exit', f'冻结复核后两个出口检测服务仍无回应{hint}')
        self.check_structure(force=True)
        with transition():
            self.check_power_interlock()
            self.thaw()
            self._transient_frozen = False
        self.last_probe = continuous()
        self.emit('TRANSIENT_PROBE_RECOVERED', samples=verify_samples)

    def _started_probe(self, clock):
        clock['started'] = continuous()
        return self.probe(steady=True)

    def poll_exit_probe(self, now):
        if self.ip_job:
            job, clock = self.ip_job
            if job.done():
                samples = job.result()
                self.ip_job = None
                self.state['samples'] = samples
                self.observed_samples(samples)
                self.last_probe = continuous()
                verdict = exit_verdict(samples, self.m['expectedIP'])
                if verdict == 'confirmed':
                    return
                # Tier A: any observed wrong IP is an immediate security violation.
                if verdict == 'mismatch':
                    raise CheckFailure('exit', '出口 IP 与预期基准不符')
                # Tier B: pure timeout/no-response while structure is intact. The handler cuts
                # business traffic and freezes targets before its one bounded verification.
                self._handle_transient_probe_timeout(samples)
                return
            started = clock.get('started')
            if started is not None and now - started > EXIT_PROBE_HUNG_AFTER:
                raise CheckFailure('exit', '出口检测任务未返回；故障位置未确定')
            # The dedicated worker is still busy with an earlier probe that never returned:
            # exit monitoring would otherwise stop without any failure.
            if started is None and now - clock['submitted'] > EXIT_PROBE_HUNG_AFTER:
                raise CheckFailure('exit', '出口检测线程被未返回的上一轮占用；故障位置未确定')
        elif now - self.last_probe > EXIT_PROBE_INTERVAL:
            clock = {'submitted': now}
            pool = self.exit_pool or self.pool
            self.ip_job = (pool.submit(self._started_probe, clock), clock)

    def verify_ordinary_connectivity(self):
        self.state['networkRestored'] = False
        self.connectivity.start(self.pool)

    def recovery_network_ready(self):
        try:
            policy = physical_network(self.m['interface'])
        except NetworkNotReady as error:
            if self.state['phase'] != 'WAITING_FOR_NETWORK':
                self.state.update(
                    phase='WAITING_FOR_NETWORK',
                    networkReleased=False,
                    networkRestored=False,
                    reason=str(error) + '；网络阻断和应用锁保持',
                )
                self.emit('RECOVERY_WAITING_FOR_NETWORK')
            self.note_interface_moved()
            write_lease()
            return False
        if policy != self.fw.maintenance:
            with transition():
                self.fw.prepare_network(self.m['interface'])
                self.fw.load(BLOCK)
                if self.fw.maintenance != policy:
                    raise RuntimeError('准备 DHCP 维护规则时网络再次变化，未放行')
            self.emit('RECOVERY_NETWORK_POLICY_UPDATED', policy=policy)
        if self.state['phase'] == 'WAITING_FOR_NETWORK':
            self.emit('RECOVERY_NETWORK_READY')
        return True

    def restore_ordinary(self, after_denied_launch=False):
        self.gatecheck(True)
        if protected_processes(self.m):
            raise RuntimeError('受保护应用 respawned; restoration refused')
        if after_denied_launch:
            # Stable exit and the Santa denial are already confirmed; no further wait is needed.
            self.cooldown.deadline = continuous()
        elif self.state['phase'] == 'ORDINARY_LOCKED':
            return
        if self.cooldown.deadline is None or continuous() < self.cooldown.deadline:
            raise RuntimeError('完整恢复等待尚未完成，拒绝恢复联网')
        try:
            if not self.recovery_network_ready():
                return
            ready = self.restoration_ready()
        except Exception as error:
            verified = self.fw.healthy(BLOCK)
            self.state.update(
                phase='ERROR',
                networkReleased=False,
                networkRestored=False,
                reason='恢复前置条件核验失败，未执行恢复：' + str(error),
                recoveryFailure={'at': time.time(), 'reason': str(error), 'blockVerified': verified},
            )
            self.emit('RECOVERY_PREREQUISITE_FAILED')
            raise
        if not ready:
            if self.state['phase'] != 'WAITING_FOR_CORE':
                self.state.update(
                    phase='WAITING_FOR_CORE',
                    networkReleased=False,
                    networkRestored=False,
                    reason='等待 Clash 核心启动；网络阻断和应用锁保持',
                )
                self.emit('RECOVERY_WAITING_FOR_CORE')
            write_lease()
            return
        if self.state['phase'] == 'WAITING_FOR_CORE':
            self.emit('RECOVERY_CORE_READY')

        def release():
            self.gatecheck(True)
            if protected_processes(self.m):
                raise RuntimeError('受保护应用 running immediately before restore')
            cmd([PF, '-a', ANCHOR, '-f', '-'], '')
            cmd([PF, '-F', 'states'])
            if cmd([PF, '-a', ANCHOR, '-sr']).stdout.strip():
                raise RuntimeError('PF fence not cleared')
            owner = json.loads((BASE / 'pf-owner.json').read_text())
            owner['ruleHash'] = hashlib.sha256(b'').hexdigest()
            atomic(BASE / 'pf-owner.json', owner)
            (RUN / 'sleep-trip').unlink(missing_ok=True)
            write_lease()

        self.release_and_restore(release)
        self.cooldown.deadline = None
        self.state.update(
            phase='ORDINARY_LOCKED',
            networkReleased=True,
            networkRestored=False,
            reason='网络阻断已解除，受保护应用启动仍锁定',
        )
        self.verify_ordinary_connectivity()
        self.emit('ORDINARY_RELEASED_APPS_LOCKED')

    def pause(self):
        ev = getattr(self, '_pause_requested', None)
        if ev is not None:
            ev.clear()
        self.candidate = None
        self.config_generation = self.config_generation + 1
        self.config_error = None
        self.startup_browser_verified = False
        self._transient_frozen = False
        self.network_watcher.stop()
        self.core_watcher.stop()
        self._sync_keep_awake(force_off=True)
        if (BASE / 'armed').exists():
            with transition():
                self.fw.load(BLOCK)
        # Release PF and restore Clash overlay BEFORE unlocking protected targets: if a live
        # proxy core refuses restoration and re-blocks PF, targets stay strictly locked.
        super().pause()
        self.gate.release()
        self.state['strictLaunchGateAvailable'] = False
        self.state.pop('apps', None)
        self.state.pop('appsExitedAt', None)
        self.state.pop('holdKind', None)
        self.cooldown.deadline = None
        self.thaw()
        self.health.active = False
        self.cooldown.deadline = None
        self.leak_job = None
        self.proof_job = None
        self.ip_job = None
        self.warm_job = None
        self.inventory_job = None
        self.security_job = None
        self.state['strictLaunchGateAvailable'] = False
        self.state.pop('gateError', None)
        (RUN / 'sleep-trip').unlink(missing_ok=True)
        (RUN / 'wake-at').unlink(missing_ok=True)
        self.publish_status_cache()

    def _touch_lease(self):
        """Renew SleepFence's lease between completed sub-checks while a fence is active."""
        if self.state.get('phase') in _FENCE_PHASES:
            self._refresh_lease(force=True)

    def check_structure(self, force=False):
        now = continuous()
        self._touch_lease()
        # The physical network is checked first: a Wi-Fi switch also disturbs TUN routes for a
        # moment, and that must be classified as an environment change (hold), not a proxy fault.
        watcher = self.network_watcher
        net_changed = watcher.consume_change() if watcher else False
        interval = NETWORK_POLL_ACTIVE_INTERVAL if (watcher and watcher.active) else NETWORK_POLL_FALLBACK_INTERVAL
        if force or net_changed or now - self.last_network_check >= interval:
            def network_check():
                try:
                    policy = physical_network(self.m['interface'])
                except NetworkNotReady as error:
                    raise EnvironmentChange(str(error)) from error
                if policy != self.fw.maintenance:
                    raise EnvironmentChange('物理网络或 DHCP 服务器已变化，保持冻结并重新复检')
                system_dns_no_third_party_vpn(self.m.get('tun'))

            self.checked('network', network_check, '物理网络与当前 DHCP 维护规则一致')
            self.last_network_check = now
            self._touch_lease()
        snapshot = super().check_structure()

        def require(value, reason):
            if not value:
                raise RuntimeError(reason)

        cfg = snapshot['configs']
        self.checked('configuration', lambda: require(cfg.get('mode') == 'rule', '规则模式已改变'), '配置基准及规则模式一致')
        self.checked('ipv6-policy', lambda: require(cfg.get('ipv6') is False, 'global IPv6 protection changed'), '全局 IPv6 已禁用')

        def udp_check():
            from leak_checks import priority_rules_ok

            require(priority_rules_ok(snapshot['rules'], self.m), '受保护应用 UDP denial rule changed')

        self.checked('udp', udp_check, '应用 UDP 拒绝规则未被修改或禁用')
        self.checked('lan-proxy', system_proxy_off_lan, '系统代理未指向区域网路主机')
        self.last_structure = now
        return snapshot

    @staticmethod
    def _is_full_or_remote_wake(domain_text):
        """Return True for interactive FullWake or intentional remote/network wake, False for DarkWake/Maintenance."""
        if '"IOPMUserIsActive" = Yes' in domain_text:
            return True
        wake_match = re.search(r'"Wake Type"\s*=\s*"([^"]+)"', domain_text)
        if not wake_match:
            return False
        wake_type = wake_match.group(1).strip().lower()
        dark_tokens = ('darkwake', 'maintenance', 'sleepservice', 'rtc', 'alarm', 'scheduled')
        if any(tok in wake_type for tok in dark_tokens):
            return False
        if '"CurrentPowerState"=4' in domain_text or '"CurrentPowerState" = 4' in domain_text:
            return True
        return False

    def wake_ready(self):
        """Instant native IOKit wake detection: SleepFence writes RUN/wake-at on
        kIOMessageSystemHasPoweredOn, and IOPMrootDomain distinguishes FullWake/remote wake
        from background DarkWake/Maintenance. Zero slow `pmset -g log` full-history parsing.
        """
        marker = RUN / 'wake-at'
        if not marker.exists():
            return False
        try:
            wake_at = float(marker.read_text().strip())
        except (OSError, ValueError):
            return False
        if wake_at < self.sleep_since:
            return False
        try:
            domain = cmd(['/usr/sbin/ioreg', '-r', '-c', 'IOPMrootDomain', '-d', '1'], timeout=3, check=False).stdout
        except subprocess.TimeoutExpired:
            return False
        if not self._is_full_or_remote_wake(domain):
            return False
        try:
            physical_network(self.m['interface'])
        except NetworkNotReady:
            self.note_interface_moved()
            return False
        return True

    def hold_ready(self):
        if self.state.get('holdKind') == 'network':
            try:
                physical_network(self.m['interface'])
            except NetworkNotReady:
                self.note_interface_moved()
                return False
            return True
        return self.wake_ready()

    def follow_current_interface(self):
        """Each start uses the interface the Mac uses now (Wi-Fi today, Ethernet tomorrow). Anything that
        is not a physical en* interface keeps the saved one, so the network check that follows fails."""
        current = active_physical_interface()
        if not self.bundle or not re.fullmatch(r'en\d+', current or ''):
            return
        previous = self.m['interface']
        if follow_interface(self.bundle, current):
            atomic(BASE / 'configuration.json', self.bundle)
            self.m = self.bundle['manifest']
            self.emit('INTERFACE_FOLLOWED', previous=previous, interface=current)

    def note_interface_moved(self):
        """While waiting for the saved interface: if the Mac now uses another one, waiting cannot end,
        so say what to do. Rules and frozen apps stay as they are; the next start follows it."""
        current = active_physical_interface()
        if not re.fullmatch(r'en\d+', current or '') or current == self.m['interface']:
            return
        reason = f'网卡已从 {self.m["interface"]} 变为 {current}，请暂停后重新启用'
        if self.state.get('reason') != reason:
            self.state['reason'] = reason
            self.emit('INTERFACE_MOVED', saved=self.m['interface'], current=current)

    def recheck_hold(self):
        with self._lease_covered(RECHECK_LEASE_BUDGET):
            return self._recheck_hold()

    def _recheck_hold(self):
        """Recheck after a sleep or network hold. Chrome runs again only when its evidence
        can have changed: a different physical network, or no completed check this activation."""
        self._check_pause_requested()
        kept = {k: self.health.rows[k] for k in BROWSER_EVIDENCE_ROWS if k in self.health.rows}
        self.health.begin()
        self.startup_browser_verified = False
        self._transient_frozen = False
        self.state.update(phase='WAKE_CHECKING', reason='复检中，受保护应用保持冻结')
        self.emit('WAKE_RECHECK_STARTED', holdKind=self.state.get('holdKind'))
        write_lease()
        self.gate.proofAt = None
        self.gatecheck(True)
        self._check_pause_requested()
        self.baseline_unchanged()
        try:
            network_changed = physical_network(self.m['interface']) != self.fw.maintenance
        except NetworkNotReady as error:
            raise EnvironmentChange(str(error)) from error
        if network_changed:
            with transition():
                self.fw.prepare_network(self.m['interface'])
                self.fw.load(BLOCK)
            self.emit('HOLD_NETWORK_POLICY_UPDATED', policy=self.fw.maintenance)
        self._check_pause_requested()
        close_protected_connections(self.m)
        # A DoH connection kept alive across sleep or a network change only times out; the cache stays.
        self.gateway.resolve.close()
        if self.business_gateway:
            self.business_gateway.resolve.close()
        # Drop stale pre-sleep QUIC/UDP (e.g. Hysteria2) and half-open TCP sessions inside the
        # sidecar Mihomo process so wake exit probing starts on a clean transport handshake.
        if self.core is not None:
            self.restart_sidecar()
        self._check_pause_requested()
        with transition():
            (RUN / 'sleep-trip').unlink(missing_ok=True)
            (RUN / 'wake-at').unlink(missing_ok=True)
            self.fw.load(self._current_fence_rules())
            write_lease()
        self.check_structure(force=True)
        self._check_pause_requested()
        self.verified_exit_samples('唤醒复检', retry_delay=WAKE_EXIT_RETRY_DELAY)
        write_lease()
        self._check_pause_requested()
        self._run_leak_probes('wake leak canary escaped')
        self._check_pause_requested()
        if network_changed or not self.browser_evidence_valid:
            self.health.record('privacy', detail='独立隔离 Chrome 实例未改动日常浏览器策略')
            self._run_chrome_self_check(wake=True)
        else:
            self.health.rows.update(kept)
            self.emit('WAKE_BROWSER_CHECK_SKIPPED', reason='same physical network and configuration')
            self._enter_guarded(wake=True)
        now = continuous()
        self.last_probe = now
        self.last_security = now
        self.last_structure = now
        self.last_lease = now
        self.last_idle_check = now
        self.idle_baseline_continuous = now

    def candidate_status(self):
        from configuration import public_candidate

        if self.config_job:
            return {'state': 'checking'}
        if self.candidate and time.time() < self.candidate['expiresAt']:
            return public_candidate(self.candidate)
        return {'state': 'error', 'error': self.config_error} if self.config_error else {'state': 'none'}

    def poll_configuration(self):
        if self.config_job and self.config_job[0].done():
            job, generation = self.config_job
            self.config_job = None
            try:
                value = job.result()
                if generation == self.config_generation and self.state['phase'] == 'PAUSED':
                    self.candidate = value
                    self.config_error = None
                    self.emit('CONFIGURATION_CHECK_PASSED')
            except Exception as exc:
                if generation == self.config_generation:
                    self.config_error = str(exc)
                    self.emit('CONFIGURATION_CHECK_FAILED', reason=str(exc))

    def configuration_action(self, name, obj):
        from configuration import digest, prepare_candidate, public_catalog, validate_protection_sources
        from protected_apps import inventory

        if self.state['phase'] != 'PAUSED':
            raise RuntimeError('请先暂停保护，再修改应用或线路')
        if name == 'configuration-catalog':
            return {**self.status(), 'catalog': public_catalog(self.m)}
        if name == 'configuration-inspect-target':
            if set(obj) != {'action', 'path'} or not isinstance(obj['path'], str):
                raise ValueError('无效的目标路径请求')
            from protected_apps import inspect_app

            info = inspect_app(obj['path'], self.m)
            if info.get('bundleID') == 'com.google.Chrome':
                raise ValueError('Google Chrome 当前是检测组件，不能同时加入业务退出名单')
            return {'target': {**info, 'eligible': True, 'reason': ''}}
        if name == 'configuration-cancel':
            self.config_generation += 1
            self.candidate = None
            self.config_error = None
            return self.status()
        if name == 'configuration-probe':
            if self.config_job:
                raise RuntimeError('已有配置检查进行中')
            if set(obj) != {'action', 'selection'} or not isinstance(obj['selection'], dict):
                raise ValueError('无效的配置请求')
            self.gate.available()
            self.config_generation += 1
            self.candidate = None
            self.config_error = None
            self.config_job = (
                self.pool.submit(prepare_candidate, copy.deepcopy(self.m), obj['selection']),
                self.config_generation,
            )
            self.emit('CONFIGURATION_CHECK_STARTED')
            return self.status()
        if name == 'configuration-commit':
            c = self.candidate
            if set(obj) != {'action', 'token', 'expectedIP'} or not c or time.time() > c['expiresAt']:
                raise ValueError('检查结果已失效，请重新检查')
            if obj['token'] != c['token'] or obj['expectedIP'] != c['bundle']['manifest']['expectedIP']:
                raise ValueError('确认的出口与检查结果不一致')
            new = c['bundle']['manifest']
            validate_daily_apps(new.get('apps', []), self.m)
            validate_protection_sources(new)
            if digest(inventory(new)) != new['appInventoryDigest']:
                raise ValueError('配置或应用在检查后发生变化，请重新检查')
            if self.gate.owned():
                raise RuntimeError('暂停后仍有启动规则，不能切换应用范围')
            atomic(BASE / 'configuration.json', c['bundle'])
            self.bundle = c['bundle']
            self.m = new
            self.gate = LaunchGate(new)
            self.gate.heartbeat = write_lease
            self.candidate = None
            self.config_generation += 1
            self.config_error = None
            self.state.pop('samples', None)
            self.state.pop('leaks', None)
            self.state.pop('launchProof', None)
            # Just validated against the current Clash config; the next paused check confirms it.
            self.state['startBlocked'] = None
            self.emit('CONFIGURATION_SAVED')
            return self.status()
        raise ValueError('unsupported configuration action')

    def action(self, name):
        obj = name if isinstance(name, dict) else {'action': name}
        name = obj['action']
        if name.startswith('configuration-'):
            return self.configuration_action(name, obj)
        if name == 'set-idle-exit':
            if set(obj) != {'action', 'minutes'}:
                raise ValueError('unexpected request parameters')
            self._save_idle_exit_minutes(obj['minutes'])
            self.idle_baseline_continuous = continuous()
            self.emit('IDLE_EXIT_UPDATED', minutes=self.idle_exit_minutes)
            return self.status()
        if name == 'profile-start':
            # Read-only diagnostics: profiles this daemon for a bounded time, changes nothing.
            if set(obj) != {'action', 'seconds'}:
                raise ValueError('unexpected request parameters')
            current = self.self_profile
            if current is not None and current.result is None:
                raise RuntimeError('剖析进行中')
            self.self_profile = SelfProfile(obj['seconds'])
            return {'profile': 'started', 'seconds': obj['seconds']}
        if name == 'profile-result':
            if set(obj) != {'action'}:
                raise ValueError('unexpected request parameters')
            current = self.self_profile
            if current is None:
                return {'profile': 'none'}
            return {'profile': 'done', **current.result} if current.result else {'profile': 'running'}
        if name == 'input-activity':
            if set(obj) != {'action', 'monitor', 'idleSeconds'} or not isinstance(obj['monitor'], bool):
                raise ValueError('unexpected request parameters')
            idle = obj['idleSeconds']
            if obj['monitor'] and (isinstance(idle, bool) or not isinstance(idle, (int, float)) or not 0 <= idle < 10 ** 7):
                raise ValueError('无效的闲置秒数')
            self.input_report = {'at': continuous(), 'monitor': obj['monitor'], 'idle': float(idle) if obj['monitor'] else None}
            return self.status()
        if name == 'set-keep-awake':
            if set(obj) != {'action', 'enabled'}:
                raise ValueError('unexpected request parameters')
            self._save_keep_awake(obj['enabled'])
            self.emit('KEEP_AWAKE_UPDATED', enabled=self.keep_awake)
            return self.status()
        if name == 'set-allow-mesh-lan':
            if set(obj) != {'action', 'enabled'}:
                raise ValueError('unexpected request parameters')
            self._save_allow_mesh_lan(obj['enabled'])
            self.emit('ALLOW_MESH_LAN_UPDATED', enabled=self.allow_mesh_lan)
            return self.status()
        if name == 'set-cooldown-seconds':
            if set(obj) != {'action', 'seconds'}:
                raise ValueError('unexpected request parameters')
            self._save_cooldown_seconds(obj['seconds'])
            self.emit('COOLDOWN_SECONDS_UPDATED', seconds=self.cooldown_seconds)
            return self.status()
        if name == 'preset-save':
            if set(obj) != {'action', 'name'}:
                raise ValueError('unexpected request parameters')
            entry = self.save_current_preset(obj['name'])
            self.emit('PRESET_SAVED', name=entry['name'])
            return self.status()
        if name == 'preset-delete':
            if set(obj) != {'action', 'id'}:
                raise ValueError('unexpected request parameters')
            self.delete_preset(obj['id'])
            self.emit('PRESET_DELETED', id=obj['id'])
            return self.status()
        if name == 'domain-remove':
            if set(obj) != {'action', 'app', 'host'} or not isinstance(obj['app'], str) or not isinstance(obj['host'], str):
                raise ValueError('unexpected request parameters')
            if self.state['phase'] != 'PAUSED':
                raise RuntimeError('请先暂停保护，再管理已学网域')
            if self.learner:
                self.learner.remove(obj['app'], obj['host'])
                self.align_saved_configuration()
            self.emit('DOMAIN_REMOVED', app=obj['app'], host=obj['host'])
            return self.status()
        if name == 'domain-clear':
            if set(obj) - {'action', 'app'} or (obj.get('app') is not None and not isinstance(obj.get('app'), str)):
                raise ValueError('unexpected request parameters')
            if self.state['phase'] != 'PAUSED':
                raise RuntimeError('请先暂停保护，再管理已学网域')
            app_path = obj.get('app')
            if self.learner:
                self.learner.clear(app_path)
                self.align_saved_configuration()
            self.emit('DOMAINS_CLEARED', app=app_path)
            return self.status()
        if name == 'proxy-clients':
            if set(obj) != {'action'}:
                raise ValueError('unexpected request parameters')
            return {'clients': discover_clients(self.m), 'current': active_client_summary(self.m)}
        if name == 'proxy-select':
            allowed_keys = {'action', 'clientID', 'controller', 'originalConfig', 'secret', 'corePath'}
            if set(obj) - allowed_keys or not isinstance(obj.get('clientID'), str):
                raise ValueError('unexpected request parameters')
            if self.state['phase'] != 'PAUSED':
                raise RuntimeError('请先暂停保护，再切换对接的代理核心')
            if self.config_job:
                raise RuntimeError('配置检查进行中，请等待或取消')
            resolved = resolve_selection(self.m, obj)
            self.candidate = None
            self.config_generation += 1
            self.config_error = None
            for k in ('proxyClient', 'controller', 'originalConfig', 'originalHash', 'tun'):
                self.m[k] = resolved[k]
            if resolved.get('controllerSecret'):
                self.m['controllerSecret'] = resolved['controllerSecret']
            else:
                self.m.pop('controllerSecret', None)
            if resolved.get('proxyCorePath'):
                self.m['proxyCorePath'] = resolved['proxyCorePath']
            else:
                self.m.pop('proxyCorePath', None)
            self.core_watcher.target_path = detect_active_core_path(self.m)
            # Rebase existing saved bundle onto the newly selected proxy client's config if its nodes
            # still exist; otherwise keep the user's protected apps and clear only stale route nodes.
            if self.bundle:
                bm = self.bundle['manifest']
                for k in ('proxyClient', 'controller', 'originalConfig', 'originalHash', 'tun'):
                    bm[k] = self.m[k]
                if 'controllerSecret' in self.m:
                    bm['controllerSecret'] = self.m['controllerSecret']
                else:
                    bm.pop('controllerSecret', None)
                if 'proxyCorePath' in self.m:
                    bm['proxyCorePath'] = self.m['proxyCorePath']
                else:
                    bm.pop('proxyCorePath', None)
                try:
                    self.align_saved_configuration()
                except ValueError:
                    self.bundle = None
                    for stale in ('frontNodeID', 'landingNodeID', 'frontIP', 'frontPort', 'frontTransport',
                                  'landingIP', 'expectedIP', 'expectedChain', 'sourceHashes', 'configurationRevision'):
                        self.m.pop(stale, None)
                    (BASE / 'configuration.json').unlink(missing_ok=True)
                    atomic(BASE / 'manifest.json', self.m)
                else:
                    atomic(BASE / 'manifest.json', self.m)
            else:
                atomic(BASE / 'manifest.json', self.m)
            self.state['startBlocked'] = None
            self.emit(
                'PROXY_CLIENT_UPDATED',
                proxyClient=resolved['proxyClient'],
                name=client_display_name(resolved['proxyClient']),
                tun=resolved['tun'],
            )
            return self.status()
        if name == 'fault-history':
            if set(obj) != {'action'}:
                raise ValueError('unexpected request parameters')
            return {'faults': list(self.fault_history)}
        if name == 'export-diagnostics':
            if set(obj) != {'action'}:
                raise ValueError('unexpected request parameters')
            return self.export_sanitized_diagnostics()
        if name == 'recheck':
            if set(obj) != {'action'}:
                raise ValueError('unexpected request parameters')
            if self.state['phase'] != 'GUARDED':
                raise RuntimeError('仅保护中可立即复检')
            try:
                with self._lease_covered(RECHECK_LEASE_BUDGET):
                    self._manual_recheck()
            except Exception as exc:
                # Same outcome as a failure found by the main loop.
                self.tick_failure(exc)
                raise
            self.last_probe = continuous()
            self.last_leak = self.last_probe
            self.emit('MANUAL_RECHECK_PASSED')
            return self.status()
        if set(obj) != {'action'}:
            raise ValueError('unexpected request parameters')
        if name in ('status', 'diagnostics'):
            return super().action(name)
        if name == 'arm':
            self.arm()
        elif name == 'pause':
            self.pause()
        elif name == 'trip':
            self.trip('手动故障实验')
        elif name in ('fault-fixed-core', 'fault-tun', 'fault-main-core'):
            if os.environ.get('ROUTEGUARD_ENABLE_FAULT_INJECTION') != '1' and not self.allow_fault_injection:
                raise ValueError('fault injection is disabled in production service')
            if self.state['phase'] != 'GUARDED':
                raise RuntimeError('not guarded')
            if name == 'fault-fixed-core':
                self.core.kill()
                self.core.wait(timeout=3)
                self.emit('INJECTED_FIXED_CORE_CRASH')
            elif name == 'fault-tun':
                api(self.m, '/configs', 'PATCH', {'tun': {'enable': False}})
                self.emit('INJECTED_TUN_DISABLE')
            elif name == 'fault-main-core':
                allowed = detect_active_core_path(self.m)
                pids = [p for p, x in processes().items() if x == allowed]
                if len(pids) != 1:
                    raise RuntimeError('unique production core not found')
                os.kill(pids[0], signal.SIGKILL)
                self.emit('INJECTED_MAIN_CORE_CRASH', pid=pids[0])
        else:
            raise ValueError('unsupported action')
        return self.status()

    def _manual_recheck(self):
        self.check_structure(force=True)
        self.verified_exit_samples('手动复检')
        self._run_leak_probes('物理出口泄漏探针发现放行')

    def handle_locked_launch(self, ordinary=False):
        entries = protected_processes(self.m)
        if not entries:
            return False
        since = time.time()
        with self._lease_covered(30.0):
            with transition():
                self.fw.load(BLOCK)
            # Large protected binaries (e.g. ~290 MB CLIs) can spend ~200-400 ms paused inside
            # kernel ES_EVENT_TYPE_AUTH_EXEC while Santa hashes them. Now that PF BLOCK is active,
            # give Santa a brief window to finish its kernel DENY before sending SIGTERM.
            settle_until = time.monotonic() + AUTH_EXEC_SETTLE_SECONDS
            while time.monotonic() < settle_until and protected_processes(self.m):
                time.sleep(0.05)
            apps = stop_protected_apps(self.m)
            denied = self.gate.confirm_denied_processes(entries, since)
            if not apps.get('stableZero') or denied is None:
                self.trip('锁定期间出现未核实为拒绝执行的受保护应用进程')
                return True
            self.gatecheck(True)
            self.emit('BLOCKED_LAUNCH_CONFIRMED', pids=list(denied))
            if ordinary:
                # The BLOCK above was only for verification: the launch was denied and nothing runs,
                # so ordinary traffic is released again instead of staying blocked.
                self.restore_ordinary(after_denied_launch=True)
            return True

    def _learn_once(self):
        from guardlib import connections

        conns = connections(self.m)
        self.learner.observe(conns, self.m, delegate_sockets(self.m))

    def poll_domain_learning(self):
        """Observation only: it never changes rules or protection state."""
        learner = self.learner
        if learner is None or not self.m.get('apps'):
            return
        job = self.learn_job
        if job is not None:
            if not job.done():
                return
            self.learn_job = None
            error = job.exception()
            if error is None:
                self.state.pop('learningError', None)
            else:
                self.state['learningError'] = '网域学习暂时无法读取 Clash 连接：' + str(error)[:160]
        now = continuous()
        if self.state.get('phase') in ('PAUSED', 'GUARDED') and now - self.last_learn >= DOMAIN_LEARN_INTERVAL:
            self.last_learn = now
            self.learn_job = self.pool.submit(self._learn_once)

    def observed_delegate_host(self, owner, host):
        learner = self.learner
        if learner and learner.record(owner, host):
            learner.save()

    def domain_status(self):
        learner = self.learner
        if learner is None:
            return {}
        apps = [a['path'] for a in self.m.get('apps', [])]
        return {
            'learnedDomains': {a: learner.exclusive(a) for a in apps},
            'learningError': self.state.get('learningError') or learner.load_error,
        }

    def _refresh_lease(self, force=False):
        """Renew SleepFence lease using a fresh continuous clock so slow ticks never skip renewal."""
        now = continuous()
        if force or now - self.last_lease >= LEASE_INTERVAL:
            write_lease()
            self.last_lease = continuous()

    def tick(self):
        profile = self.self_profile
        if profile is not None and profile.due():
            profile.finish()
        self.poll_configuration()
        self.poll_domain_learning()
        if self.connectivity.poll():
            self.state['networkRestored'] = self.connectivity.value['status'] == 'passed'
            self.emit('ORDINARY_CONNECTIVITY_CHECKED', result=self.connectivity.value)
            self.publish_status_cache()

        now = continuous()
        phase = self.state['phase']
        cache_interval = IDLE_STATUS_CACHE_INTERVAL if phase in ('PAUSED', 'ORDINARY_LOCKED') else STATUS_CACHE_INTERVAL
        if now - self.last_status_refresh >= cache_interval:
            self.publish_status_cache()
            self.last_status_refresh = now
        if phase == 'PAUSED':
            if self.bundle and now - self.last_start_readiness >= START_READINESS_INTERVAL:
                self.last_start_readiness = now
                self.check_start_readiness()
            return
        if phase == 'ERROR':
            # Terminal until the user pauses, but never unguarded. The lease is deliberately not
            # refreshed: if BLOCK cannot be verified, the fence marker stays and SleepFence keeps
            # re-applying BLOCK independently; once verified, the marker goes and it stops.
            if (BASE / 'armed').exists() and now - self.last_structure >= STRUCTURE_CHECK_INTERVAL:
                self.last_structure = now
                if self.fw.healthy(BLOCK):
                    self.fw.fence_marker.unlink(missing_ok=True)
                else:
                    self.fw.load(BLOCK)
            return

        # SleepFence writes this marker only while fence rules are loaded (single stat call).
        marker = RUN / 'sleep-trip'
        if marker.exists() and TRANSITIONS[phase]['sleep'] != 'keep':
            raise PowerInterruption(marker.read_text().strip())

        if self.proof_job and self.proof_job.done():
            self.state['launchProof'] = self.checked('launch-proof', self.proof_job.result)
            self.proof_job = None
            self.last_proof = now
            self.health.record('launch-proof', detail='已匹配执行拒绝事件的进程、路径和文件哈希')
            self.gate.lastEvidence = self.state['launchProof']
            self.gate.proofAt = time.monotonic()

        proof_interval = ORDINARY_LOCKED_PROOF_INTERVAL if phase == 'ORDINARY_LOCKED' else 10.0
        if (
            phase in ('GUARDED', 'COOLDOWN', 'WAITING_FOR_CORE', 'WAITING_FOR_NETWORK', 'ORDINARY_LOCKED')
            and not self.proof_job
            and now - self.last_proof > proof_interval
        ):
            def prove():
                gate = LaunchGate(self.m)
                gate.denial_test()
                return gate.lastEvidence

            self.proof_job = self.pool.submit(prove)

        if phase == 'GUARDED':
            # Tiered structural check (every 1.5s or immediately on OS network notification).
            watcher = self.network_watcher
            core_watcher = self.core_watcher
            if core_watcher and core_watcher.consume_exit():
                raise CheckFailure('main-core', 'Clash 主核心进程已意外退出')
            if (watcher and watcher.changed.is_set()) or now - self.last_structure >= STRUCTURE_CHECK_INTERVAL:
                self.check_structure()
                self._refresh_lease()
            if self.security_job:
                job, started = self.security_job
                if job.done():
                    self.checked('launch', job.result, '启动拦截组件与规则已核对')
                    self.state['strictLaunchGateAvailable'] = True
                    self.security_job = None
                    self.last_security = continuous()
                elif continuous() - started > SECURITY_CHECK_TIMEOUT:
                    raise CheckFailure('launch', '启动拦截组件检查超时')
            elif now - self.last_security > SECURITY_CHECK_INTERVAL:
                self.security_job = (self.pool.submit(self.gate.verify, False, False), continuous())
            if self.inventory_job:
                job, started = self.inventory_job
                if job.done():
                    self.checked('integrity', job.result, '所选应用的签名程序清单未变化')
                    self.inventory_job = None
                    self.last_inventory = now
                elif now - started > INVENTORY_CHECK_TIMEOUT:
                    raise CheckFailure('integrity', '应用完整性检查超时')
            elif now - self.last_inventory > 15:
                self.inventory_job = (self.pool.submit(self.gate.unchanged), now)

            if self.warm_job and self.warm_job.done():
                try:
                    self.warm_job.result()
                except Exception as error:
                    # Refreshing only keeps probes fast. A host that then cannot resolve makes the
                    # next exit probe fail, and the exit rule decides; a refresh never trips.
                    self.emit('DNS_REFRESH_FAILED', error=describe(error))
                else:
                    self.state['dnsWarmup'] = 'ready'
                self.warm_job = None
                self.last_warm = now
            if not self.warm_job and now - self.last_warm > 5 and self.gateway.resolve.needs_refresh(EXIT_PROBE_HOSTS):
                self.warm_job = self.pool.submit(self.warm_probe_dns, True)

            self.poll_exit_probe(now)

            if self.leak_job and self.leak_job.done():
                try:
                    result = self.leak_job.result()
                except Exception as exc:
                    self.leak_job = None
                    raise self._record_leak_probe_failure(exc) from exc
                self.leak_job = None
                self.state['leaks'] = result
                self.observed_leaks()
                if not result['ok']:
                    failed_key = next(
                        (
                            key
                            for key, field in (
                                ('tcp-leak', 'physicalTCPBlocked'),
                                ('dns-leak', 'physicalDNSBlocked'),
                                ('ipv6-leak', 'physicalIPv6Blocked'),
                            )
                            if result.get(field) is not True
                        ),
                        'dns-tcp-leak',
                    )
                    raise CheckFailure(failed_key, '物理出口泄漏探针发现放行')
            if not self.leak_job and now - self.last_leak > LEAK_PROBE_INTERVAL:
                self.leak_job = self.pool.submit(probes, self.m)
                self.last_leak = now

            idle_minutes = self.idle_exit_minutes
            if idle_minutes > 0 and now - self.last_idle_check >= IDLE_CHECK_INTERVAL:
                self.last_idle_check = now
                awake_elapsed = max(0.0, now - self.idle_baseline_continuous)
                if awake_elapsed >= idle_minutes * 60 and protected_processes(self.m):
                    idle = self.idle_seconds(now)
                    if idle is not None and min(idle, awake_elapsed) >= idle_minutes * 60:
                        raise RuntimeError(f'超过 {idle_minutes} 分钟无操作，已自动阻断并清退受保护应用')

        elif phase in ('COOLDOWN', 'BLOCKED'):
            if now - self.last_structure >= STRUCTURE_CHECK_INTERVAL:
                if not self.fw.healthy(BLOCK):
                    self.fw.load(BLOCK)
                self.last_structure = now
            if self.handle_locked_launch():
                return
            if now - self.last_security > LOCKED_SECURITY_CHECK_INTERVAL:
                try:
                    self.gatecheck(True, proof=False)
                except CheckFailure as exc:
                    if isinstance(exc.__cause__, LaunchGateInventoryDrift):
                        try:
                            self._prepare_and_record_gate('应用在锁定期间更新，已重新锁定新版程序')
                            self.state.pop('gateError', None)
                            self.emit('APP_UPDATED_ON_STOP_REPREPARED')
                        except Exception as prep_exc:
                            self.state.update(strictLaunchGateAvailable=False, gateError=str(prep_exc), phase='BLOCKED')
                            self.cooldown.deadline = None
                        else:
                            if not protected_processes(self.m):
                                self.cooldown.start(continuous(), True, True)
                            if self.cooldown.deadline is not None:
                                self.state['phase'] = 'COOLDOWN'
                    else:
                        self.state.update(strictLaunchGateAvailable=False, gateError=str(exc), phase='BLOCKED')
                        self.cooldown.deadline = None
                except Exception as exc:
                    self.state.update(strictLaunchGateAvailable=False, gateError=str(exc), phase='BLOCKED')
                    self.cooldown.deadline = None
                else:
                    self.state.pop('gateError', None)
                    if not protected_processes(self.m):
                        self.cooldown.start(continuous(), True, True)
                    if self.cooldown.deadline is not None:
                        self.state['phase'] = 'COOLDOWN'
                self.last_security = continuous()
            if not protected_processes(self.m) and self.cooldown.may_restore(
                continuous(),
                self.state.get('strictLaunchGateAvailable', False),
                True,
            ):
                self.restore_ordinary()

        elif phase == 'ORDINARY_LOCKED':
            last_scan = getattr(self, 'last_locked_scan', 0.0)
            if now - last_scan >= ORDINARY_LOCKED_PROCESS_CHECK_INTERVAL:
                self.last_locked_scan = now
                if self.handle_locked_launch(ordinary=True):
                    return
            sec_interval = (
                ORDINARY_LOCKED_SECURITY_CHECK_INTERVAL
                if self.state.get('strictLaunchGateAvailable')
                else LOCKED_SECURITY_CHECK_INTERVAL
            )
            if now - self.last_security > sec_interval:
                self.gatecheck(True, proof=False)
                self.last_security = continuous()

        elif phase in ('WAITING_FOR_CORE', 'WAITING_FOR_NETWORK'):
            if now - self.last_structure >= STRUCTURE_CHECK_INTERVAL:
                if not self.fw.healthy(BLOCK):
                    raise RuntimeError('等待主核心或网络期间阻断规则异常')
                self.last_structure = now
            if protected_processes(self.m):
                raise RuntimeError('等待恢复期间受保护应用意外运行')
            if now - self.last_security > 2:
                self.last_security = now
                self.restore_ordinary()

        elif phase == 'SLEEP_HOLD':
            if now - self.last_structure >= STRUCTURE_CHECK_INTERVAL:
                if not self.fw.healthy(BLOCK):
                    self.fw.load(BLOCK)
                self.last_structure = now
            if now - self.last_wake_check > 1:
                self.last_wake_check = now
                if self.hold_ready():
                    self.recheck_hold()

        if phase in _FENCE_PHASES:
            self._refresh_lease()

    def tick_failure(self, error):
        """The single entry for every check failure, from the main loop or a user action."""
        phase = self.state.get('phase')
        kind = failure_kind(error)
        outcome = TRANSITIONS.get(phase, _FENCE_EVENTS)[kind]
        if outcome == 'keep':
            if self.state.get('recoveryFailure'):
                self.emit('RECOVERY_STOPPED_NO_RETRY')
            else:
                self.emit('EVENT_KEPT_IN_PHASE', phase=phase, kind=kind, reason=str(error))
            return
        if outcome == 'hold':
            try:
                self.hold(kind)
            except Exception as exc:
                self.trip(exc)
            return
        self.trip(error)

    def serve(self):
        threading.Thread(target=self.socket_loop, daemon=True).start()
        while True:
            try:
                self.tick()
            except PauseRequested:
                # A user pause arrived mid-recheck/verify: skip fault escalation and pause immediately.
                self.emit('RECHECK_CANCELLED_BY_PAUSE')
                self.pause()
            except Exception as exc:
                try:
                    self.tick_failure(exc)
                except Exception as fatal:
                    self.state.update(phase='ERROR', reason='无法核验阻断: ' + str(fatal))
                    self.emit('FAILURE_UNVERIFIED')
            try:
                wait_timeout = 1.0 if self.state.get('phase') in ('PAUSED', 'ORDINARY_LOCKED') else 0.25
                name, result = self.q.get(timeout=wait_timeout)
                if result.expired():
                    continue
                try:
                    reply = self.action(name)
                    self.publish_status_cache()
                    result.put(reply)
                except Exception as exc:
                    self.emit('ACTION_FAILED', action=name, error=str(exc))
                    result.put({'error': str(exc), **self.status()})
            except queue.Empty:
                pass


if __name__ == '__main__':
    if '--serve' in sys.argv:
        if os.geteuid() != 0:
            raise SystemExit('requires root installer')
        from boot_runtime import prepare_runtime

        os.umask(0o077)
        raise_fd_limit()
        prepare_runtime()
        Resident().serve()
    else:
        print(json.dumps(request(sys.argv[1] if len(sys.argv) > 1 else 'status'), ensure_ascii=False, indent=2))
