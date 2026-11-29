#!/usr/bin/env python3
"""Offline emergency restore of ONLY RouteGuard's own resources."""
import json
import os
import signal
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from guardlib import BASE, LABEL, Firewall, api, atomic, cmd, processes


def load_manifest(base=BASE):
    """The saved configuration's manifest; before a route is saved, the install manifest."""
    config_path = base / 'configuration.json'
    if config_path.exists():
        data = json.loads(config_path.read_text())
        if isinstance(data, dict) and isinstance(data.get('manifest'), dict):
            return data['manifest']
    return json.loads((base / 'manifest.json').read_text())


def recover():
    result = {'originalConfigRestored': False, 'pfReleased': False, 'at': time.time()}
    if not BASE.exists():
        return {'nothingInstalled': True}
    # Stop our two jobs first; no keepalive can reapply a fence during recovery.
    for label in (LABEL, LABEL + '.power'):
        cmd(['/bin/launchctl', 'bootout', 'system/' + label], check=False)
    for pid, path in processes().items():
        if path == str(BASE / 'mihomo'):
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
    m = load_manifest(BASE)
    # Explicit emergency restoration also removes only our Santa rules and resumes retained apps.
    if (BASE / 'owned-santa-rules.json').exists():
        try:
            from launch_gate import LaunchGate

            LaunchGate(m).release()
            result['launchRulesReleased'] = True
        except Exception as exc:
            result['launchGateError'] = str(exc)
    if (BASE / 'frozen.json').exists():
        for pid, path in json.loads((BASE / 'frozen.json').read_text()).items():
            if processes().get(int(pid)) == path:
                try:
                    os.kill(int(pid), signal.SIGCONT)
                except ProcessLookupError:
                    pass
        (BASE / 'frozen.json').unlink(missing_ok=True)
    # The original on-disk Clash config was never modified. Restore live overlay if possible.
    try:
        api(m, '/configs?force=true', 'PUT', {'payload': Path(m['originalConfig']).read_text()})
        result['originalConfigRestored'] = True
    except Exception as exc:
        result['restoreError'] = str(exc)
    try:
        Firewall().release()
        (BASE / 'armed').unlink(missing_ok=True)
        result['pfReleased'] = True
    except Exception as exc:
        result['pfError'] = str(exc)
    for label in (LABEL, LABEL + '.power'):
        Path('/Library/LaunchDaemons', label + '.plist').unlink(missing_ok=True)
    atomic(BASE / 'recovery.json', result)
    return result


if __name__ == '__main__':
    if os.geteuid() != 0:
        raise SystemExit('请在本机终端使用管理员认证。')
    os.umask(0o077)
    print(json.dumps(recover(), ensure_ascii=False, indent=2))
