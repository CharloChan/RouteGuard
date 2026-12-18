#!/usr/bin/env python3
"""Install or upgrade the reviewed RouteGuard backend into a paused or stopped root service.
Reads compiled helpers and manifest from dist/ (never from temporary work/).
Safely creates or updates LaunchDaemon plists and /var/run runtime directory when services
were previously stopped/recovered, while strictly refusing any active PF rules or armed state.
"""
import hashlib
import json
import os
import plistlib
import stat
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DAEMON_DIR = ROOT / 'daemon'
DIST_DIR = ROOT / 'dist'
sys.path.insert(0, str(DAEMON_DIR))

from guard_service import request
from guardlib import ANCHOR, BASE, LABEL, PF, RUN, cmd, continuous


def launchd_definition(label):
    if label == LABEL + '.power':
        args = [str(BASE / 'SleepFence')]
    elif label == LABEL:
        args = ['/usr/bin/python3', '-I', str(BASE / 'resident.py'), '--serve']
    else:
        raise ValueError('unknown service label: ' + str(label))
    return {
        'Label': label,
        'ProgramArguments': args,
        'RunAtLoad': True,
        'KeepAlive': True,
        'ThrottleInterval': 2,
        'Umask': 63,
        'StandardOutPath': str(BASE / (label + '.out')),
        'StandardErrorPath': str(BASE / (label + '.err')),
    }


def write_launchd_plist(path, data):
    path = Path(path)
    if path.is_symlink():
        raise RuntimeError('launchd plist is a symlink: ' + str(path))
    encoded = plistlib.dumps(data)
    if path.is_file():
        try:
            if path.read_bytes() == encoded:
                if (path.lstat().st_mode & 0o777) != 0o644:
                    path.chmod(0o644)
                return
        except OSError:
            pass
    tmp = path.with_name(path.name + '.new')
    if tmp.is_symlink():
        raise RuntimeError('launchd temp plist is a symlink: ' + str(tmp))
    tmp.write_bytes(encoded)
    tmp.chmod(0o644)
    tmp.replace(path)


def wait_launchd_unloaded(label, timeout=5.0, poll_interval=0.05):
    """Wait until launchd finishes tearing down a booted-out system job."""
    deadline = continuous() + timeout
    while True:
        probe = cmd(['/bin/launchctl', 'print', 'system/' + label], timeout=5, check=False)
        if probe.returncode != 0:
            return True
        if continuous() >= deadline:
            return False
        time.sleep(poll_interval)


def bootstrap_launchd_service(label, plist_path, attempts=5, retry_delay=0.2):
    """Bootstrap a LaunchDaemon plist, retrying transient launchd bootout/BTM races."""
    last_error = ''
    for attempt in range(1, attempts + 1):
        proc = cmd(['/bin/launchctl', 'bootstrap', 'system', str(plist_path)], timeout=10, check=False)
        if proc.returncode == 0:
            return
        last_error = (proc.stderr or proc.stdout or '').strip()
        if attempt < attempts:
            probe = cmd(['/bin/launchctl', 'print', 'system/' + label], timeout=5, check=False)
            if probe.returncode == 0:
                cmd(['/bin/launchctl', 'bootout', 'system/' + label], timeout=5, check=False)
                wait_launchd_unloaded(label, timeout=2.0)
            time.sleep(retry_delay * attempt)
    raise RuntimeError(f'launchctl bootstrap {label} 失败：{last_error or "unknown error"}')


def require_paused_installation(state, base):
    if state is not None and state.get('phase') != 'PAUSED':
        raise RuntimeError('请先在界面暂停保护，再更新')
    for name in ('pf-owner.json', 'armed', 'lab-test-active', 'owned-santa-rules.json', 'frozen.json'):
        path = base / name
        if path.exists() or path.is_symlink():
            raise RuntimeError('暂停后仍有保护资源记录：' + name)


def review_paused_sources(m):
    # Paused: each start follows the current Clash config, so only the selected nodes decide.
    from configuration import selected_nodes_unchanged

    if not m.get('frontNodeID'):
        return {'valid': True, 'unconfigured': True}
    try:
        selected_nodes_unchanged(m)
    except ValueError as error:
        return {'valid': False, 'reason': str(error)}
    return {'valid': True}


def load_verified_payload(manifest_path=DIST_DIR / 'manifest.json', daemon_dir=DAEMON_DIR, dist_dir=DIST_DIR):
    manifest = json.loads(manifest_path.read_text())
    payload = {}
    for name, expected_sha in manifest['sha256'].items():
        if Path(name).is_absolute() or '..' in Path(name).parts:
            raise RuntimeError('invalid payload path: ' + name)
        source_path = (dist_dir / name) if name in ('GuardExecCanary', 'SleepFence') else (daemon_dir / name)
        if not source_path.is_file():
            raise RuntimeError('missing build artifact (run scripts/build.py first): ' + str(source_path))
        data = source_path.read_bytes()
        if hashlib.sha256(data).hexdigest() != expected_sha:
            raise RuntimeError('reviewed payload changed: ' + name)
        payload[name] = data
    return manifest, payload


def main():
    if os.geteuid() != 0:
        raise SystemExit('需要本机管理员认证')
    os.umask(0o077)
    config_file = BASE / 'configuration.json'
    m = json.loads(config_file.read_text())['manifest'] if config_file.exists() else json.loads((BASE / 'manifest.json').read_text())
    if int(os.environ.get('SUDO_UID', '-1')) != m['uid']:
        raise RuntimeError('different installer user')
    st = BASE.lstat()
    if st.st_uid != 0 or st.st_mode & 0o077 or not stat.S_ISDIR(st.st_mode):
        raise RuntimeError('unsafe root directory')

    manifest, payload = load_verified_payload()
    expected_revision = int(manifest['backendRevision'])

    from launch_gate import LaunchGate

    LaunchGate(m).available()

    # Handle both running (must be PAUSED) and stopped/post-recovery installations safely.
    try:
        state = request('status', timeout=3)
    except (FileNotFoundError, ConnectionRefusedError, OSError):
        state = None
        print('未检测到运行中的旧后台，按停机/恢复后安全模式核验并重建服务。', flush=True)

    require_paused_installation(state, BASE)
    if cmd([PF, '-a', ANCHOR, '-sr'], check=False).stdout.strip():
        raise RuntimeError('自有 PF 规则仍存在，请先暂停保护或执行紧急恢复')

    configuration_review = review_paused_sources(m)
    print(
        '仅更新程序；已保存配置未改写。'
        + ('尚未设定线路。' if configuration_review.get('unconfigured')
           else '原配置校验通过。' if configuration_review['valid']
           else '线路配置已变化，更新后请在应用重新检查并保存后再启用。'),
        flush=True,
    )

    cmd(['/bin/launchctl', 'bootout', 'system/' + LABEL], timeout=10, check=False)
    cmd(['/bin/launchctl', 'bootout', 'system/' + LABEL + '.power'], timeout=10, check=False)
    wait_launchd_unloaded(LABEL, timeout=5.0)
    wait_launchd_unloaded(LABEL + '.power', timeout=5.0)

    for name, data in payload.items():
        target = BASE / (name + '.new')
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        target.write_bytes(data)
        target.chmod(0o700 if name in ('GuardExecCanary', 'SleepFence') else 0o600)
        if name == 'GuardExecCanary':
            target.chmod(0o755)
        target.replace(BASE / name)

    # Ensure volatile /var/run directory exists with safe root-owned 0755 permissions.
    RUN.mkdir(mode=0o755, exist_ok=True)
    run_info = RUN.lstat()
    if not stat.S_ISDIR(run_info.st_mode) or run_info.st_uid != 0 or run_info.st_mode & 0o022:
        raise RuntimeError('unsafe runtime directory: ' + str(RUN))
    RUN.chmod(0o755)

    canary_run = RUN / 'GuardExecCanary'
    canary_run.write_bytes(payload['GuardExecCanary'])
    canary_run.chmod(0o755)
    for marker in ('sleep-trip', 'wake-at', 'wake-ready', 'sleep-ready'):
        (RUN / marker).unlink(missing_ok=True)

    power_plist = Path('/Library/LaunchDaemons', LABEL + '.power.plist')
    main_plist = Path('/Library/LaunchDaemons', LABEL + '.plist')
    write_launchd_plist(power_plist, launchd_definition(LABEL + '.power'))
    write_launchd_plist(main_plist, launchd_definition(LABEL))

    bootstrap_launchd_service(LABEL + '.power', power_plist)
    bootstrap_launchd_service(LABEL, main_plist)

    deadline = continuous() + 15
    while continuous() < deadline:
        try:
            if request('status', timeout=2).get('recoveryRevision') == expected_revision and (RUN / 'sleep-ready').exists():
                break
        except Exception:
            pass
        time.sleep(0.2)
    else:
        raise RuntimeError('new backend not ready')
    print(f'保护后台已更新至修订 {expected_revision} 并已启动（保持暂停）。请在应用中检查并启用。', flush=True)


if __name__ == '__main__':
    main()
