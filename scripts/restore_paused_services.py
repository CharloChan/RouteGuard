#!/usr/bin/env python3
"""Restore reviewed, previously installed RouteGuard launch jobs after emergency recovery.
No package replacement, configuration rebasing, automatic arm, or fault injection.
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
from guardlib import ANCHOR, BASE, LABEL, PF, RUN, cmd

LABELS = (LABEL + '.power', LABEL)


def safe_dir(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
        raise RuntimeError('unsafe directory: ' + str(path))


def definition(label):
    if label not in LABELS:
        raise ValueError('unknown service')
    args = [str(BASE / 'SleepFence')] if label == LABEL + '.power' else ['/usr/bin/python3', '-I', str(BASE / 'resident.py'), '--serve']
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


def validate_recovered(base):
    r = json.loads((base / 'recovery.json').read_text())
    if not r.get('pfReleased') or not r.get('originalConfigRestored'):
        raise RuntimeError('此前紧急恢复未确认完成；未启动服务')
    for name in ('armed', 'pf-owner.json', 'owned-santa-rules.json', 'frozen.json', 'lab-test-active'):
        if (base / name).exists() or (base / name).is_symlink():
            raise RuntimeError('仍有保护资源记录：' + name + '；未启动服务')
    return {k: r.get(k) for k in ('at', 'pfReleased', 'originalConfigRestored', 'launchRulesReleased')}


def main():
    if os.geteuid() != 0:
        raise SystemExit('恢复系统服务需要本机管理员认证')
    os.umask(0o077)
    safe_dir(BASE)
    safe_dir(Path('/Library/LaunchDaemons'))
    safe_dir(RUN)

    reviewed = json.loads((DIST_DIR / 'manifest.json').read_text())
    expected = int(reviewed['backendRevision'])
    for name, digest in reviewed['sha256'].items():
        if Path(name).is_absolute() or '..' in Path(name).parts:
            raise RuntimeError('invalid payload path')
        f = BASE / name
        info = f.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022 or hashlib.sha256(f.read_bytes()).hexdigest() != digest:
            raise RuntimeError('已安装文件与核验版本不符：' + name)

    bundle = json.loads((BASE / 'configuration.json').read_text())
    m = bundle['manifest']
    if int(os.environ.get('SUDO_UID', '-1')) != m['uid']:
        raise RuntimeError('caller differs from configured user')
    recovery = validate_recovered(BASE)
    if cmd([PF, '-a', ANCHOR, '-sr']).stdout.strip():
        raise RuntimeError('自有 PF 规则仍存在；未启动服务')

    for label in LABELS:
        p = Path('/Library/LaunchDaemons') / (label + '.plist')
        if p.exists() or p.is_symlink():
            raise RuntimeError('service file already exists')
        if cmd(['/bin/launchctl', 'print', 'system/' + label], check=False).returncode == 0:
            raise RuntimeError('service already loaded')

    created = []
    started = []
    try:
        for marker in ('sleep-ready', 'sleep-trip', 'wake-ready'):
            (RUN / marker).unlink(missing_ok=True)
        for label in LABELS:
            p = Path('/Library/LaunchDaemons') / (label + '.plist')
            fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            created.append(p)
            with os.fdopen(fd, 'wb') as f:
                f.write(plistlib.dumps(definition(label)))
                f.flush()
                os.fsync(f.fileno())
                os.fchmod(f.fileno(), 0o644)
        for label, p in zip(LABELS, created):
            cmd(['/bin/launchctl', 'bootstrap', 'system', str(p)])
            started.append(label)
        deadline = time.monotonic() + 15
        while True:
            try:
                s = request('status', timeout=2)
            except (OSError, ValueError):
                s = None
            if s is not None:
                if s.get('phase') != 'PAUSED' or s.get('recoveryRevision') != expected:
                    raise RuntimeError('服务未保持暂停或版本不符')
                if (RUN / 'sleep-ready').exists():
                    break
            if time.monotonic() > deadline:
                raise RuntimeError('服务就绪超时；未启用保护')
            time.sleep(0.2)
        if json.loads((BASE / 'configuration.json').read_text()) != bundle:
            raise RuntimeError('恢复期间配置发生变化')
        if (BASE / 'armed').exists() or cmd([PF, '-a', ANCHOR, '-sr']).stdout.strip():
            raise RuntimeError('恢复后存在非预期保护规则')
        print(
            json.dumps(
                {
                    'restored': True,
                    'phase': s['phase'],
                    'recoveryRevision': s['recoveryRevision'],
                    'savedChain': s['chain'],
                    'priorRecovery': recovery,
                    'configurationUntouched': True,
                },
                ensure_ascii=False,
            ),
            flush=True,
        )
    except BaseException:
        for label in reversed(started):
            cmd(['/bin/launchctl', 'bootout', 'system/' + label], check=False)
        for p in created:
            p.unlink(missing_ok=True)
        raise


if __name__ == '__main__':
    main()
