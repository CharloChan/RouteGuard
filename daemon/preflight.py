#!/usr/bin/env python3
"""Read-only prerequisite check shared by scripts/install.command and the app's checklist.

`--json` prints the PreflightReport that app/OnboardingViews.swift decodes. Without it, a terminal
checklist is printed and the exit status says whether installation can proceed (every item but
`daemon` passed). Standalone on purpose: it also runs from inside the app bundle, where the daemon
modules are absent; tests/test_preflight.py keeps the constants below equal to the daemon's own.
"""
import http.client
import json
import os
import shlex
import socket
import subprocess
import sys
from pathlib import Path

HOME = Path.home()
APPLICATIONS = Path('/Applications')
UID = os.getuid()
SANTACTL = Path('/Applications/Santa.app/Contents/MacOS/santactl')
SANTA_EXTENSION = 'com.northpolesec.santa.daemon'
SANTA_TEAM = 'ZMCG7MLDV9'
CLASH_APP = Path('/Applications/Clash Verge.app')
CLASH_CONTROLLER = Path('/var/run/clash-verge-service/users') / str(UID) / 'verge-mihomo.sock'
DIAGNOSTIC_BROWSERS = (
    ('com.google.Chrome', 'Google Chrome', 'Google Chrome.app', 'Contents/MacOS/Google Chrome'),
    ('org.chromium.Chromium', 'Chromium', 'Chromium.app', 'Contents/MacOS/Chromium'),
    ('com.brave.Browser', 'Brave Browser', 'Brave Browser.app', 'Contents/MacOS/Brave Browser'),
    ('com.microsoft.edgemac', 'Microsoft Edge', 'Microsoft Edge.app', 'Contents/MacOS/Microsoft Edge'),
)
SERVICE_LABEL = 'local.routeguard'
SERVICE_PLIST = Path('/Library/LaunchDaemons') / (SERVICE_LABEL + '.plist')
CONTROL_SOCKET = Path('/var/run/local.routeguard/control.sock')
# The app bundle carries this file (written by scripts/build.py in dev builds) to find the source tree
# it was built from; portable builds bundle payload/backend.tar + tools/install_bundled.py instead.
SOURCE_ROOT_FILE = Path(__file__).with_name('source-root')
BUNDLED_PAYLOAD = Path(__file__).resolve().parent.parent / 'payload' / 'backend.tar'
BUNDLED_INSTALLER = Path(__file__).resolve().parent / 'install_bundled.py'
TIMEOUT = 5


def _run(args):
    """(returncode, stdout); a command that cannot run or times out counts as failed."""
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=TIMEOUT, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None, ''
    return p.returncode, p.stdout


class _UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__('localhost', timeout=TIMEOUT)
        self.path = str(path)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(TIMEOUT)
        self.sock.connect(self.path)


def _unix_get(path, url):
    c = _UnixHTTP(path)
    try:
        c.request('GET', url)
        r = c.getresponse()
        body = r.read(4 * 1024 * 1024)
        if r.status != 200:
            raise OSError('status ' + str(r.status))
        return json.loads(body)
    finally:
        c.close()


def _control_status(path):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(TIMEOUT)
        s.connect(str(path))
        s.sendall(b'{"action":"status"}\n')
        data = b''
        while b'\n' not in data and len(data) < 4 * 1024 * 1024:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
    return json.loads(data)


def installer():
    root = Path(SOURCE_ROOT_FILE.read_text().strip()) if SOURCE_ROOT_FILE.is_file() else Path(__file__).resolve().parent.parent
    return root / 'scripts' / 'install.command'


def install_command():
    return shlex.quote(str(installer()))


def item(id, title, reason, passed, detail, **action):
    return {'id': id, 'title': title, 'reason': reason, 'passed': passed, 'detail': detail,
            **{k: v for k, v in action.items() if v is not None}}


def check_xcode():
    ok = _run(['/usr/bin/xcode-select', '-p'])[0] == 0 and sys.version_info >= (3, 9)
    return item('xcode_clt', 'Xcode 命令行工具', '后台与睡眠守护由系统 Python 运行，它随命令行工具安装。',
                ok, '已安装' if ok else '未安装或版本过旧',
                actionKind='copy_command', actionLabel='一键复制安装指令', actionValue='xcode-select --install',
                commandPreview=None if ok else 'xcode-select --install')


def _fallback_mihomo_clients():
    return (
        ('Clash Party', ('Clash Party.app', 'Mihomo Party.app', 'mihomo-party.app'),
         ('/tmp/mihomo-party.sock', '/tmp/clash-party.sock', '/var/run/mihomo-party/mihomo.sock', '/var/run/clash-party/mihomo.sock')),
        ('Clash Nyanpasu', ('Clash Nyanpasu.app',),
         ('/tmp/nyanpasu-mihomo.sock', '/var/run/clash-nyanpasu/mihomo.sock')),
        ('FlClash', ('FlClash.app',),
         (f'/tmp/FlClashSocket_{UID}.sock', '/tmp/FlClashSocket.sock')),
    )


def _probe_fallback_mihomo():
    for name, app_names, sockets in _fallback_mihomo_clients():
        installed_app = next(
            (root / app_name for root in (APPLICATIONS, HOME / 'Applications') for app_name in app_names if (root / app_name).is_dir()),
            None,
        )
        if installed_app is None:
            continue
        for sock_path in sockets:
            try:
                tun = _unix_get(Path(sock_path), '/configs').get('tun') or {}
            except (OSError, ValueError, http.client.HTTPException):
                continue
            device = str(tun.get('device', ''))
            if tun.get('enable') and device.startswith('utun') and device[4:].isdigit():
                return name, installed_app, True
        return name, installed_app, False
    return None, None, False


def check_clash():
    def missing(detail, **action):
        return item('clash_tun', 'Mihomo / Clash · TUN 与服务模式', '用于承接日常应用分流，并与固定出口隔离通道协同工作（支持 Clash Verge / Clash Party / Nyanpasu / FlClash）。',
                    False, detail, **action)
    if CLASH_APP.is_dir():
        steps = dict(actionKind='open_url', actionLabel='打开 Clash Verge', actionValue=CLASH_APP.as_uri(),
                     secondaryLabel='如何开启',
                     helpSteps=['在 Clash Verge › 设置 › 系统设置 中开启「服务模式」与「TUN 模式」。',
                                '保持 Clash Verge 运行，切回线路保护窗口后将自动复检。'])
        try:
            tun = _unix_get(CLASH_CONTROLLER, '/configs').get('tun') or {}
        except (OSError, ValueError, http.client.HTTPException):
            fb_name, _, fb_ok = _probe_fallback_mihomo()
            if fb_ok:
                return item('clash_tun', 'Mihomo / Clash · TUN 与服务模式', '用于承接日常应用分流，并与固定出口隔离通道协同工作。',
                            True, f'{fb_name} 运行中')
            return missing('服务模式未开启或 Clash 未运行', **steps)
        device = str(tun.get('device', ''))
        if not tun.get('enable') or not (device.startswith('utun') and device[4:].isdigit()):
            fb_name, _, fb_ok = _probe_fallback_mihomo()
            if fb_ok:
                return item('clash_tun', 'Mihomo / Clash · TUN 与服务模式', '用于承接日常应用分流，并与固定出口隔离通道协同工作。',
                            True, f'{fb_name} 运行中')
            return missing('TUN 模式未开启', **steps)
        return item('clash_tun', 'Mihomo / Clash · TUN 与服务模式', '用于承接日常应用分流，并与固定出口隔离通道协同工作。',
                    True, '运行中')
    fb_name, fb_app, fb_ok = _probe_fallback_mihomo()
    if fb_ok:
        return item('clash_tun', 'Mihomo / Clash · TUN 与服务模式', '用于承接日常应用分流，并与固定出口隔离通道协同工作。',
                    True, f'{fb_name} 运行中')
    if fb_app is not None:
        return missing(f'{fb_name} 未开启服务模式或 TUN', actionKind='open_url', actionLabel=f'打开 {fb_name}',
                       actionValue=fb_app.as_uri(), secondaryLabel='如何开启',
                       helpSteps=[f'在 {fb_name} 中开启「服务模式（root 核心）」与「TUN 模式」。',
                                  '保持代理运行，切回线路保护窗口后将自动复检。'])
    return missing('未检测到应用', actionKind='open_url', actionLabel='前往下载',
                   actionValue='https://github.com/clash-verge-rev/clash-verge-rev/releases')


def santa_extension_enabled():
    code, out = _run(['/usr/bin/systemextensionsctl', 'list'])
    return code == 0 and any(SANTA_TEAM in x and SANTA_EXTENSION in x and '[activated enabled]' in x for x in out.splitlines())


def check_santa_extension(enabled):
    reason = '用于在断网或出口异常时拦截受保护应用启动。'
    if not SANTACTL.is_file():
        return item('santa_ext', 'Santa 系统扩展', reason, False, '未检测到应用',
                    actionKind='open_url', actionLabel='前往下载', actionValue='https://github.com/northpolesec/santa/releases')
    if not enabled:
        return item('santa_ext', 'Santa 系统扩展', reason, False, '需在系统设置允许',
                    actionKind='open_settings', actionLabel='打开系统设置',
                    actionValue='x-apple.systempreferences:com.apple.LoginItems-Settings.extension',
                    secondaryLabel='如何开启',
                    helpSteps=['在「通用 › 登录项与扩展 › 端点安全扩展」中开启 Santa。',
                               '切回线路保护窗口后将自动复检，无需手动刷新。'])
    return item('santa_ext', 'Santa 系统扩展', reason, True, '已启用')


def check_santa_access(enabled):
    # Without Full Disk Access the extension cannot start its Endpoint Security client, so santad
    # never answers santactl: an answer is the observable proof that access was granted.
    ok = enabled and _run([str(SANTACTL), 'status', '--json'])[0] == 0
    detail = '已开启' if ok else '需在系统设置开启' if enabled else '等待系统扩展'
    return item('santa_fda', 'Santa 完全磁盘访问', '让 Santa 核验并拦截受保护应用的启动，不读取你的个人文件。', ok, detail,
                actionKind='open_settings', actionLabel='打开系统设置',
                actionValue='x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles',
                secondaryLabel='如何开启', showsToggleDiagram=True,
                helpSteps=['在「隐私与安全性 › 完全磁盘访问权限」中找到 Santa 并开启开关。',
                           '切回线路保护窗口后将自动复检，无需手动刷新。'])


def check_browser():
    found = next((name for _, name, app, rel in DIAGNOSTIC_BROWSERS for root in (APPLICATIONS, HOME / 'Applications')
                  if os.access(root / app / rel, os.X_OK)), None)
    return item('chrome', 'Google Chrome', '用于启用保护前核验浏览器真实出口 IP，确认无泄露后再放行。',
                found is not None, '已安装' if found == 'Google Chrome' else f'使用 {found}' if found else '未检测到应用',
                actionKind='open_url', actionLabel='前往下载', actionValue='https://www.google.com/chrome/',
                secondaryLabel='复制 brew 指令', secondaryValue='brew install --cask google-chrome')


def has_bundled_installer():
    return BUNDLED_PAYLOAD.is_file() and BUNDLED_INSTALLER.is_file()


def check_daemon():
    # Portable standalone .app bundles install directly from their bundled payload via native admin prompt.
    if has_bundled_installer() and not SOURCE_ROOT_FILE.is_file():
        action = dict(actionKind='open_url', actionLabel='安装后台保护服务', actionValue=BUNDLED_INSTALLER.as_uri())
    else:
        # Opening the .command file runs it in Terminal, which then asks only for the administrator password.
        action = dict(actionKind='open_url', actionLabel='打开安装程序', actionValue=installer().as_uri(),
                      secondaryLabel='复制安装指令', secondaryValue=install_command())
    reason = '用于在底层维护固定出口防火墙规则与休眠唤醒保护；安装后保持待命，不改动原 Clash 配置。'
    if not SERVICE_PLIST.is_file():
        return item('daemon', '安装后台保护服务', reason, False, '尚未安装', **action)
    try:
        ok = 'phase' in _control_status(CONTROL_SOCKET)
    except (OSError, ValueError):
        ok = False
    return item('daemon', '安装后台保护服务', reason, ok, '已安装' if ok else '已安装但未响应', **({} if ok else action))


def report():
    santa = santa_extension_enabled()
    items = [check_xcode(), check_clash(), check_santa_extension(santa), check_santa_access(santa), check_browser(), check_daemon()]
    return {'ready': all(x['passed'] for x in items), 'items': items}


def main(argv):
    r = report()
    if '--json' in argv:
        print(json.dumps(r, ensure_ascii=False))
        return 0
    for x in r['items']:
        print(('  ✓ ' if x['passed'] else '  ✗ ') + x['title'] + ' — ' + x['detail'])
        if not x['passed'] and x['id'] != 'daemon':
            if x.get('actionKind') == 'copy_command':
                print('      终端运行：' + x['actionValue'])
            elif x.get('actionValue'):
                print('      打开：' + x['actionValue'])
            for step in x.get('helpSteps', []):
                print('      ' + step)
    return 0 if all(x['passed'] for x in r['items'] if x['id'] != 'daemon') else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
