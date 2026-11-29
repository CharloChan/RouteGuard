#!/usr/bin/env python3
"""Cleanly uninstall ONLY RouteGuard's own daemons, PF anchor, owned Santa rules,
native messaging host, and install directories. Never alters Clash on-disk configs or Santa itself.
"""
import json
import os
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'daemon'))

from guardlib import BASE, RUN
from recovery import recover

BROWSER_HOST_DIR = Path('/Library/Application Support/LocalRouteGuardBrowser')
NATIVE_MANIFEST = Path('/Library/Google/Chrome/NativeMessagingHosts/local.routeguard.browser.json')


def uninstall(base=BASE, run_dir=RUN, browser_dir=BROWSER_HOST_DIR, native_manifest=NATIVE_MANIFEST):
    report = {'recovery': recover(), 'removed': []}
    if native_manifest.exists() or native_manifest.is_symlink():
        try:
            data = json.loads(native_manifest.read_text())
        except (OSError, ValueError):
            data = {}
        if data.get('path') == str(browser_dir / 'browser_native.py'):
            native_manifest.unlink(missing_ok=True)
            report['removed'].append(str(native_manifest))
    for path in (browser_dir, run_dir, base):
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
