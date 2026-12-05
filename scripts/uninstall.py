#!/usr/bin/env python3
"""Cleanly uninstall ONLY RouteGuard's own daemons, PF anchor, owned Santa rules,
and install directories. Never alters Clash on-disk configs or Santa itself.
"""
import json
import os
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
for _cand in (HERE / 'daemon', HERE.parent / 'daemon', Path('/Library/Application Support/LocalRouteGuard')):
    if (_cand / 'guardlib.py').is_file():
        sys.path.insert(0, str(_cand))
        break

from guardlib import BASE, RUN
from recovery import recover

def uninstall(base=BASE, run_dir=RUN):
    report = {'recovery': recover(), 'removed': []}
    for path in (run_dir, base):
        if path.exists() and not path.is_symlink():
            shutil.rmtree(path)
            report['removed'].append(str(path))
    sudo_user = os.environ.get('SUDO_USER')
    if sudo_user:
        agent = Path('/Users') / sudo_user / 'Library/LaunchAgents/local.routeguard.app.plist'
        if agent.exists() and not agent.is_symlink():
            agent.unlink(missing_ok=True)
            report['removed'].append(str(agent))
    return report


def main():
    if os.geteuid() != 0:
        raise SystemExit('完整卸载需要本机管理员认证')
    os.umask(0o077)
    print(json.dumps(uninstall(), ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
