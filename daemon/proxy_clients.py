#!/usr/bin/env python3
"""Universal Mihomo (Clash.Meta) proxy client discovery and adapter layer.

Supports Clash Verge Rev, Clash Party / Mihomo Party, Clash Nyanpasu, FlClash,
and custom local Mihomo Unix-socket or loopback-HTTP controllers, removing any
hardcoded single-client dependency while preserving strict UID-0 / loopback
security boundaries.
"""
import re
from pathlib import Path

from guardlib import _parse_loopback_controller, api, processes

DEFAULT_CORE_PATH = '/Library/Application Support/clash-verge-service/cores/verge-mihomo'

_CORE_BASENAMES = frozenset({'verge-mihomo', 'mihomo', 'mihomo-alpha', 'flclashcore'})


def _home_path(m) -> Path:
    if isinstance(m, dict):
        if m.get('home'):
            return Path(m['home'])
        if m.get('user'):
            return Path('/Users') / m['user']
    return Path.home()


def _uid_value(m) -> int:
    if isinstance(m, dict) and m.get('uid') is not None:
        return int(m['uid'])
    import os
    return os.getuid()


def _extract_yaml_controller_hints(cfg_path: Path):
    """Lightweight read of top-level external-controller(-unix) and secret from a Mihomo YAML file."""
    try:
        text = cfg_path.read_bytes()[:131072].decode('utf-8', 'ignore')
    except OSError:
        return [], ''
    controllers = []
    secret = ''
    for line in text.splitlines():
        if not line or line[0].isspace() or line.lstrip().startswith('#'):
            continue
        m_unix = re.match(r'^external-controller-unix\s*:\s*["\']?([^"\'#\r\n]+?)["\']?\s*(?:#.*)?$', line)
        if m_unix:
            val = m_unix.group(1).strip()
            if val.startswith('/') and val not in controllers:
                controllers.append(val)
            continue
        m_tcp = re.match(r'^external-controller\s*:\s*["\']?([^"\'#\r\n]+?)["\']?\s*(?:#.*)?$', line)
        if m_tcp:
            val = m_tcp.group(1).strip()
            if val:
                if val.startswith(':'):
                    val = '127.0.0.1' + val
                elif val.startswith('0.0.0.0:'):
                    val = '127.0.0.1:' + val.split(':', 1)[1]
                try:
                    if _parse_loopback_controller(val) is not None and val not in controllers:
                        controllers.append(val)
                except ValueError:
                    pass
            continue
        m_sec = re.match(r'^secret\s*:\s*["\']?([^"\'#\r\n]*?)["\']?\s*(?:#.*)?$', line)
        if m_sec:
            secret = m_sec.group(1).strip()
    return controllers, secret


CLIENT_PROFILES = (
    {
        'id': 'clash-verge',
        'name': 'Clash Verge',
        'apps': ('Clash Verge.app',),
        'downloadURL': 'https://github.com/clash-verge-rev/clash-verge-rev/releases',
        'helpSteps': (
            '在 Clash Verge › 设置 › 系统设置 中开启「服务模式」与「TUN 模式」。',
            '保持 Clash Verge 运行，切回线路保护窗口后将自动复检。',
        ),
        'controllers': lambda uid, home: [
            f'/var/run/clash-verge-service/users/{uid}/verge-mihomo.sock',
            '/tmp/verge/verge-mihomo.sock',
        ],
        'configs': lambda uid, home: [
            home / 'Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/clash-verge.yaml',
            Path('/Library/Application Support/clash-verge-service/users') / str(uid) / 'runtime/config.yaml',
        ],
        'cores': lambda uid, home: [
            Path('/Library/Application Support/clash-verge-service/cores/verge-mihomo'),
            Path('/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo'),
        ],
        'runtimeDirs': lambda uid, home: [
            Path('/Library/Application Support/clash-verge-service/users') / str(uid) / 'runtime',
            home / 'Library/Application Support/io.github.clash-verge-rev.clash-verge-rev',
        ],
    },
    {
        'id': 'mihomo-party',
        'name': 'Clash Party / Mihomo Party',
        'apps': ('Clash Party.app', 'Mihomo Party.app', 'mihomo-party.app'),
        'downloadURL': 'https://github.com/mihomo-party-org/clash-party/releases',
        'helpSteps': (
            '在 Clash Party / Mihomo Party 中开启「虚拟网卡（TUN）」并安装服务模式。',
            '确认核心正常运行后，在线路保护中点击刷新或切换。',
        ),
        'controllers': lambda uid, home: [
            '/tmp/mihomo-party.sock',
            '/tmp/clash-party.sock',
            '/var/run/mihomo-party/mihomo.sock',
            '/var/run/clash-party/mihomo.sock',
        ],
        'configs': lambda uid, home: [
            home / 'Library/Application Support/clash-party/work/config.yaml',
            home / 'Library/Application Support/mihomo-party/work/config.yaml',
            home / 'Library/Application Support/clash-party/config.yaml',
            home / 'Library/Application Support/mihomo-party/config.yaml',
        ],
        'cores': lambda uid, home: [
            Path('/Applications/Clash Party.app/Contents/Resources/sidecar/mihomo'),
            Path('/Applications/Clash Party.app/Contents/Resources/sidecar/mihomo-alpha'),
            Path('/Applications/Mihomo Party.app/Contents/Resources/sidecar/mihomo'),
            Path('/Applications/Mihomo Party.app/Contents/Resources/sidecar/mihomo-alpha'),
        ],
        'runtimeDirs': lambda uid, home: [
            home / 'Library/Application Support/clash-party/work',
            home / 'Library/Application Support/clash-party',
            home / 'Library/Application Support/mihomo-party/work',
            home / 'Library/Application Support/mihomo-party',
        ],
    },
    {
        'id': 'clash-nyanpasu',
        'name': 'Clash Nyanpasu',
        'apps': ('Clash Nyanpasu.app',),
        'downloadURL': 'https://github.com/libnyanpasu/clash-nyanpasu/releases',
        'helpSteps': (
            '在 Clash Nyanpasu 中开启「服务模式」与「TUN 模式」。',
            '确认核心正常运行后，在线路保护中点击刷新或切换。',
        ),
        'controllers': lambda uid, home: [
            '/tmp/nyanpasu-mihomo.sock',
            '/var/run/clash-nyanpasu/mihomo.sock',
        ],
        'configs': lambda uid, home: [
            home / 'Library/Application Support/clash-nyanpasu/clash-config.yaml',
            home / 'Library/Application Support/clash-nyanpasu/config.yaml',
        ],
        'cores': lambda uid, home: [
            Path('/Applications/Clash Nyanpasu.app/Contents/MacOS/mihomo'),
            Path('/Applications/Clash Nyanpasu.app/Contents/MacOS/mihomo-alpha'),
        ],
        'runtimeDirs': lambda uid, home: [
            home / 'Library/Application Support/clash-nyanpasu',
        ],
    },
    {
        'id': 'flclash',
        'name': 'FlClash',
        'apps': ('FlClash.app',),
        'downloadURL': 'https://github.com/chen08209/FlClash/releases',
        'helpSteps': (
            '在 FlClash 中开启「TUN 模式」并授予管理员核心权限。',
            '确认核心正常运行后，在线路保护中点击刷新或切换。',
        ),
        'controllers': lambda uid, home: [
            f'/tmp/FlClashSocket_{uid}.sock',
            '/tmp/FlClashSocket.sock',
        ],
        'configs': lambda uid, home: [
            home / 'Library/Application Support/com.follow.clash/config.yaml',
        ],
        'cores': lambda uid, home: [
            Path('/Applications/FlClash.app/Contents/MacOS/FlClashCore'),
        ],
        'runtimeDirs': lambda uid, home: [
            home / 'Library/Application Support/com.follow.clash',
        ],
    },
)

PROFILE_BY_ID = {p['id']: p for p in CLIENT_PROFILES}


def infer_client_id(m) -> str:
    if isinstance(m, dict) and m.get('proxyClient') in (*PROFILE_BY_ID, 'custom'):
        return m['proxyClient']
    ctrl = str((m or {}).get('controller') or '').lower()
    cfg = str((m or {}).get('originalConfig') or '').lower()
    blob = ctrl + ' ' + cfg
    if 'clash-verge' in blob or 'verge-mihomo' in blob:
        return 'clash-verge'
    if 'mihomo-party' in blob or 'clash-party' in blob:
        return 'mihomo-party'
    if 'nyanpasu' in blob:
        return 'clash-nyanpasu'
    if 'flclash' in blob or 'com.follow.clash' in blob:
        return 'flclash'
    return 'custom' if (ctrl or cfg) else 'clash-verge'


def client_display_name(client_id: str) -> str:
    prof = PROFILE_BY_ID.get(client_id)
    if prof:
        return prof['name']
    return '自定义 Mihomo 核心'


def active_client_summary(m) -> dict:
    cid = infer_client_id(m)
    return {
        'id': cid,
        'name': client_display_name(cid),
        'controller': str((m or {}).get('controller') or ''),
        'originalConfig': str((m or {}).get('originalConfig') or ''),
        'tun': str((m or {}).get('tun') or ''),
        'corePath': str((m or {}).get('proxyCorePath') or ''),
        'hasSecret': bool((m or {}).get('controllerSecret')),
    }


def _default_probe(controller: str, secret: str, uid: int):
    probe_m = {'controller': controller, 'uid': uid}
    if secret:
        probe_m['controllerSecret'] = secret
    return api(probe_m, '/configs')


def _find_installed_app(profile, applications: Path, home: Path):
    for root in (applications, home / 'Applications'):
        for app_name in profile['apps']:
            cand = root / app_name
            if cand.is_dir():
                return cand
    return None


def _find_first_config(profile, uid: int, home: Path):
    for cand in profile['configs'](uid, home):
        try:
            if cand.is_file() and not cand.is_symlink():
                return cand
        except OSError:
            continue
    return None


def _find_core_binary(profile, uid: int, home: Path, running_procs=None):
    for cand in profile['cores'](uid, home):
        try:
            if cand.is_file() and not cand.is_symlink():
                return str(cand)
        except OSError:
            continue
    if running_procs:
        for path in running_procs.values():
            name = Path(path).name.lower()
            if name in _CORE_BASENAMES and any(tok in path.lower() for tok in profile['id'].split('-')):
                return path
    return ''


def detect_active_core_path(m, running_procs=None) -> str:
    """Resolve the active Mihomo main-core executable path for CoreProcessWatcher."""
    explicit = str((m or {}).get('proxyCorePath') or '').strip()
    if explicit and Path(explicit).is_file():
        return explicit
    cid = infer_client_id(m)
    prof = PROFILE_BY_ID.get(cid)
    uid = _uid_value(m)
    home = _home_path(m)
    procs = processes() if running_procs is None else running_procs
    if prof:
        found = _find_core_binary(prof, uid, home, running_procs=procs)
        if found:
            return found
    for path in procs.values():
        if Path(path).name.lower() in _CORE_BASENAMES and '/LocalRouteGuard/' not in path:
            return path
    return explicit or DEFAULT_CORE_PATH


def _probe_profile(profile, m, applications: Path, probe_fn, running_procs=None):
    uid = _uid_value(m)
    home = _home_path(m)
    app_path = _find_installed_app(profile, applications, home)
    cfg_path = _find_first_config(profile, uid, home)
    hint_ctrls, hint_secret = _extract_yaml_controller_hints(cfg_path) if cfg_path else ([], '')
    candidates = []
    for c in list(profile['controllers'](uid, home)) + hint_ctrls:
        if c and c not in candidates:
            candidates.append(c)

    running = False
    tun_ok = False
    tun_device = ''
    active_ctrl = candidates[0] if candidates else ''
    used_secret = ''
    for ctrl in candidates:
        sec = hint_secret if not ctrl.startswith('/') else ''
        try:
            cfg = probe_fn(ctrl, sec, uid)
        except Exception:
            continue
        running = True
        active_ctrl = ctrl
        used_secret = sec
        tun = (cfg or {}).get('tun') or {}
        dev = str(tun.get('device', ''))
        if tun.get('enable') and re.fullmatch(r'utun\d+', dev):
            tun_ok = True
            tun_device = dev
        break

    core_path = _find_core_binary(profile, uid, home, running_procs=running_procs)
    ready = bool(running and tun_ok and cfg_path)
    if ready:
        reason = f'运行中（{tun_device}）'
    elif not app_path and not running:
        reason = '未安装'
    elif not running:
        reason = '未运行或未开启服务/控制接口'
    elif not tun_ok:
        reason = 'TUN 模式未开启'
    else:
        reason = '未找到运行配置文件'

    return {
        'id': profile['id'],
        'name': profile['name'],
        'installed': bool(app_path or running),
        'appPath': str(app_path) if app_path else '',
        'running': running,
        'tunEnabled': tun_ok,
        'tunDevice': tun_device,
        'controller': active_ctrl,
        'originalConfig': str(cfg_path) if cfg_path else '',
        'corePath': core_path,
        'ready': ready,
        'reason': reason,
        '_secret': used_secret,
    }


def discover_clients(m, applications=Path('/Applications'), probe=None):
    """Discover all supported Mihomo-family proxy clients on this Mac (secrets stripped)."""
    probe_fn = probe or _default_probe
    current = active_client_summary(m)
    results = []
    for prof in CLIENT_PROFILES:
        entry = _probe_profile(prof, m, Path(applications), probe_fn)
        entry.pop('_secret', None)
        entry['active'] = (
            entry['id'] == current['id']
            and (not current['controller'] or entry['controller'] == current['controller'])
        )
        results.append(entry)
    return results


def resolve_selection(m, selection: dict, applications=Path('/Applications'), probe=None):
    """Verify and resolve a user-selected proxy client (built-in ID or custom Mihomo endpoint)."""
    from configuration import read_yaml

    if not isinstance(selection, dict):
        raise ValueError('无效的代理客户端请求')
    probe_fn = probe or _default_probe
    uid = _uid_value(m)
    cid = str(selection.get('clientID') or '').strip()

    if cid in PROFILE_BY_ID:
        entry = _probe_profile(PROFILE_BY_ID[cid], m, Path(applications), probe_fn)
        if not entry['running']:
            raise ValueError(f'{entry["name"]} 未运行或控制接口不可达，请先启动并开启服务模式')
        if not entry['tunEnabled']:
            raise ValueError(f'{entry["name"]} 的 TUN 模式未开启')
        if not entry['originalConfig']:
            raise ValueError(f'未找到 {entry["name"]} 的配置文件')
        ctrl = entry['controller']
        secret = entry['_secret']
        cfg_path = Path(entry['originalConfig'])
        tun_device = entry['tunDevice']
        core_path = entry['corePath']
    elif cid == 'custom':
        ctrl = str(selection.get('controller') or '').strip()
        raw_cfg = str(selection.get('originalConfig') or '').strip()
        secret = str(selection.get('secret') or '').strip()
        if not ctrl:
            raise ValueError('请填写本机控制接口（Unix Socket 路径或 127.0.0.1:端口）')
        if not raw_cfg:
            raise ValueError('请填写 Mihomo 配置文件路径')
        if not ctrl.startswith('/'):
            _parse_loopback_controller(ctrl)
        cfg_path = Path(raw_cfg).expanduser()
        if not cfg_path.is_absolute() or cfg_path.is_symlink() or not cfg_path.is_file():
            raise ValueError('配置文件必须是存在的实体绝对路径文件')
        try:
            cfg = probe_fn(ctrl, secret, uid)
        except Exception as exc:
            raise ValueError('无法连接自定义 Mihomo 控制接口：' + str(exc)[:120]) from exc
        tun = (cfg or {}).get('tun') or {}
        tun_device = str(tun.get('device', ''))
        if not tun.get('enable') or not re.fullmatch(r'utun\d+', tun_device):
            raise ValueError('自定义 Mihomo 核心尚未开启 TUN 模式')
        core_path = str(selection.get('corePath') or '').strip()
    else:
        raise ValueError('不支持的代理客户端类型：' + cid)

    _, orig_hash = read_yaml(cfg_path)
    out = {
        'proxyClient': cid,
        'controller': ctrl,
        'originalConfig': str(cfg_path),
        'originalHash': orig_hash,
        'tun': tun_device,
    }
    if secret:
        out['controllerSecret'] = secret
    if core_path:
        out['proxyCorePath'] = core_path
    return out
