#!/usr/bin/env python3
"""First install on a Mac that has never had RouteGuard: lay down what upgrade_resident.py expects.

Detects the installing user, the Clash Verge service controller, its TUN device and original
config, and the current physical interface; writes manifest.json (no route yet, paused) and a
copy of Clash Verge's service core as the fixed-chain core. Everything is checked before anything
is created. scripts/install.command then runs upgrade_resident.py, the same path as an upgrade,
which installs the payload and starts the services.
"""
import hashlib
import os
import pwd
import re
import shutil
import stat
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'daemon'))

from configuration import free_port
from guardlib import BASE, active_physical_interface, api, atomic

CLASH_CORE = Path('/Library/Application Support/clash-verge-service/cores/verge-mihomo')
CLASH_CONFIG = 'Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/clash-verge.yaml'


def controller_for(uid):
    return Path('/var/run/clash-verge-service/users') / str(uid) / 'verge-mihomo.sock'


def initial_manifest(user, controller, interface, read_configs=api, pick_port=free_port):
    """The manifest of an installed but not yet configured backend: no route, no protected apps."""
    m = {'uid': user.pw_uid, 'gid': user.pw_gid, 'user': user.pw_name, 'home': user.pw_dir,
         'controller': str(controller), 'apps': []}
    tun = read_configs(m, '/configs').get('tun') or {}
    if not tun.get('enable') or not re.fullmatch(r'utun\d+', str(tun.get('device', ''))):
        raise RuntimeError('Clash Verge 的 TUN 模式未开启')
    original = Path(user.pw_dir) / CLASH_CONFIG
    if not original.is_file() or original.is_symlink():
        raise RuntimeError('未找到 Clash Verge 原配置：' + str(original))
    if not re.fullmatch(r'en\d+', interface or ''):
        raise RuntimeError('未找到正在使用的物理网卡（Wi-Fi 或有线）')
    sidecar = pick_port()
    gateway = pick_port()
    while gateway == sidecar:
        gateway = pick_port()
    m.update(originalConfig=str(original), originalHash=hashlib.sha256(original.read_bytes()).hexdigest(),
             interface=interface, tun=tun['device'], sidecarPort=sidecar, gatewayPort=gateway)
    return m


def checked_core(path=CLASH_CORE, owner=0):
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_uid != owner or st.st_mode & 0o022:
        raise RuntimeError('Clash Verge 服务核心不可信：' + str(path))
    return path


def lay_down(base, manifest, core):
    if base.exists() or base.is_symlink():
        raise RuntimeError('已安装过线路保护，请改走升级：' + str(base))
    base.mkdir(mode=0o700)
    base.chmod(0o700)
    target = base / 'mihomo'
    shutil.copyfile(core, target)
    target.chmod(0o700)
    atomic(base / 'manifest.json', manifest)


def detect_proxy_for_install(user, interface, read_configs=api, pick_port=free_port):
    """Detect whichever supported Mihomo-family proxy client is actively running with TUN enabled."""
    from proxy_clients import CLIENT_PROFILES, _probe_profile

    base_m = {'uid': user.pw_uid, 'gid': user.pw_gid, 'user': user.pw_name, 'home': user.pw_dir}

    def probe_fn(ctrl, secret, uid):
        pm = {'controller': ctrl, 'uid': uid}
        if secret:
            pm['controllerSecret'] = secret
        return read_configs(pm, '/configs')

    for prof in CLIENT_PROFILES:
        entry = _probe_profile(prof, base_m, Path('/Applications'), probe_fn)
        if not entry['ready']:
            continue
        if not re.fullmatch(r'en\d+', interface or ''):
            raise RuntimeError('未找到正在使用的物理网卡（Wi-Fi 或有线）')
        original = Path(entry['originalConfig'])
        sidecar = pick_port()
        gateway = pick_port()
        while gateway == sidecar:
            gateway = pick_port()
        m = {
            **base_m,
            'proxyClient': entry['id'],
            'controller': entry['controller'],
            'originalConfig': str(original),
            'originalHash': hashlib.sha256(original.read_bytes()).hexdigest(),
            'interface': interface,
            'tun': entry['tunDevice'],
            'sidecarPort': sidecar,
            'gatewayPort': gateway,
            'apps': [],
        }
        if entry.get('_secret'):
            m['controllerSecret'] = entry['_secret']
        if entry.get('corePath'):
            m['proxyCorePath'] = entry['corePath']
        return m, Path(entry['corePath']) if entry.get('corePath') else CLASH_CORE

    return initial_manifest(user, controller_for(user.pw_uid), interface, read_configs=read_configs, pick_port=pick_port), CLASH_CORE


def main():
    if os.geteuid() != 0 or 'SUDO_UID' not in os.environ:
        raise SystemExit('需要以管理员身份（sudo）运行')
    os.umask(0o077)
    user = pwd.getpwuid(int(os.environ['SUDO_UID']))
    manifest, core_path = detect_proxy_for_install(user, active_physical_interface())
    # Root-owned service core (e.g. Clash Verge) is verified as owner=0; app-bundled sidecar core
    # (e.g. Clash Party / Mihomo Party / Nyanpasu) is verified as regular non-group/world-writable.
    try:
        core = checked_core(core_path, owner=0)
    except RuntimeError:
        st = core_path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid not in (0, user.pw_uid) or st.st_mode & 0o022:
            raise RuntimeError('Mihomo 代理核心不可信：' + str(core_path))
        core = core_path
    lay_down(BASE, manifest, core)
    print(f'已为 {user.pw_name} 建立初始配置（代理 {manifest.get("proxyClient", "clash-verge")}，网卡 {manifest["interface"]}，TUN {manifest["tun"]}，尚未设定线路）。', flush=True)


if __name__ == '__main__':
    main()
